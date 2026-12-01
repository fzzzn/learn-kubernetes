# GitOps with Argo CD and Sealed Secrets

Argo CD (`v3.6.3`, chart `10.20.2`) in `argocd` and Bitnami Sealed Secrets
(`0.41.2`, chart `2.22.0`) in `kube-system` reconcile all post-bootstrap cluster
add-ons and application workloads from `origin/main`
(`https://github.com/fzzzn/learn-kubernetes.git`).

- **Layer 0 (bootstrap, never in Argo CD):** OpenTofu +
  `infra/cloud-init/kubernetes.yaml` (`kubeadm`, CoreDNS, Gateway API CRDs,
  Cilium, OpenStack CCM, Cinder CSI).
- **Layer 1 (cluster add-ons):** `manifests/` (`sealed-secrets`, `argocd`,
  `cert-manager`, `metrics-server`, `security/`, `observability/`, `headlamp/`).
- **Layer 2 (workloads):** `workloads/` (`wordpress/`).

## Bootstrap and master key backup

`scripts/install-addons.sh` bootstraps the two GitOps controllers and applies
the root App-of-Apps:

```bash
scripts/install-addons.sh
```

What it does:

1. Ensures the pinned Gateway API CRDs (`v1.6.3`) exist.
2. Restores `infra/sealed-secrets-key.yaml` into `kube-system` if present, then
   installs `sealed-secrets-controller`. On a brand-new cluster without a key
   file, it exports the generated active sealing key to
   `infra/sealed-secrets-key.yaml` (`0600`, gitignored).
3. Installs non-HA `argocd` with `manifests/argocd/values.yaml` (single replicas,
   `server.insecure: true` behind Envoy, `ClusterIP` Service, Prometheus metrics
   enabled, Dex/Notifications/commitServer disabled).
4. Applies `manifests/argocd/root-app.yaml` (`Application/cluster-root`).

Keep `infra/sealed-secrets-key.yaml` backed up outside the cluster (just like
`infra/terraform.tfvars`). Without it, a `tofu destroy` + `apply` rebuild
generates a new sealing key that cannot decrypt the `SealedSecret`s in Git.

## App-of-Apps and sync waves

`manifests/argocd/root-app.yaml` watches `manifests/argocd/apps/` with
`prune: true` and `selfHeal: true`, deploying child `Application`s in wave order:

| Wave | Applications | Why this order |
|---|---|---|
| `-1` | `sealed-secrets`, `argocd`, `cert-manager`, `metrics-server`, `network-policies` | Controllers, CRDs (`ServerSideApply=true`), and cluster-wide Cilium policies must exist before workloads. |
| `0` | `observability-secrets` | Creates `monitoring` namespace and `SealedSecret`s (`kube-prometheus-stack-grafana`, `hubble-auth`) before Grafana or Gateway deploys. |
| `1` | `kube-prometheus-stack` | Installs Prometheus Operator CRDs (`ServiceMonitor`, `PodMonitor`, `PrometheusRule`) with `ServerSideApply=true`, `RespectIgnoreDifferences=true` for webhook `caBundle`, and `admissionWebhooks.certManager.enabled: true`. |
| `2` | `loki` | Installs single-binary Loki (`ServerSideApply=true`) and its push endpoint before Alloy starts shipping logs. |
| `3` | `alloy`, `observability-config`, `headlamp`, `argocd-routes`, `agent-substrate-bootstrap` | Ships logs, applies `gateway.yaml`, `servicemonitors.yaml`, and dashboards, exposes Headlamp/Argo CD routes, and installs Substrate CRDs + PKI `SealedSecret`s. |
| `4` | `wordpress`, `agent-substrate-podcert` | Deploys `workloads/wordpress/` and `podcertificate-controller` (`PodCertificateRequest` signer). |
| `5` | `agent-substrate` | Deploys Substrate Postgres, `ate-api-server`, `ate-idp-server`, `ate-controller`, `atenet-router`, `atenet-egress`, `atelet`, `k8s-credential-provider`, and `rustfs`. |
| `6` | `agent-substrate-workers`, `ax` | Deploys the gVisor `WorkerPool` (`ate-workers`) and AX (`ax-postgres`, `ax-server` in `ax-system`). |

Argo CD pulls from `origin/main` on GitHub. Local commits do not deploy until
pushed (`git push origin main`). `argocd-application-controller` sets a `1536Mi`
memory limit in `manifests/argocd/values.yaml` because holding live cluster
state and OpenAPI schemas while server-side-applying `kube-prometheus-stack`
CRDs OOM-kills a `512Mi` limit.

## Sealing and rotating secrets

Use `kubeseal` against the cluster (or with `--cert` fetched from the
controller) so plaintext never enters Git.

Rotate WordPress credentials (`workloads/wordpress/sealed-secret.yaml`):

```bash
kubectl -n wordpress create secret generic wordpress \
  --from-literal=mariadb-root-password='<new-root-pw>' \
  --from-literal=mariadb-password='<new-db-pw>' \
  --from-literal=wordpress-password='<new-wp-pw>' \
  --dry-run=client -o yaml |
  kubeseal --format yaml > workloads/wordpress/sealed-secret.yaml
```

Rotate Grafana admin or Hubble basic-auth credentials in
`manifests/sealed-secrets/secrets/monitoring.yaml` by re-sealing
`kube-prometheus-stack-grafana` (`admin-user`, `admin-password`) or
`hubble-auth` (`htpasswd`), then commit and push.

If `SealedSecret` adopts an already-existing `Secret`, annotate the live
`Secret` with `sealedsecrets.bitnami.com/managed=true` first so the controller
takes ownership in place.

## Access the Argo CD UI

Argo CD is published at `https://argocd.local.my.id` through `Gateway/public`
(point an `A` or `CNAME` record for `argocd.local.my.id` at the Gateway
floating IP from `kubectl -n monitoring get service cilium-gateway-public`).

Read the initial `admin` password:

```bash
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d; echo
```

For the `argocd` CLI through Envoy Gateway (`HTTPRoute`), pass `--grpc-web`:

```bash
argocd login argocd.local.my.id --grpc-web --username admin
```

Local access without DNS or TLS:

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:80
```

## Add a new workload

1. Put the Kubernetes manifests (and any `SealedSecret`s) under
   `workloads/<app>/`.
2. Add a child `Application` in `manifests/argocd/apps/<app>.yaml` (wave `"4"`).
3. If the app needs HTTPS through `Gateway/public`, add its HTTP/HTTPS
   listeners in `manifests/observability/gateway.yaml` and a `Certificate` +
   `HTTPRoute` pair in `workloads/<app>/gateway-route.yaml`.
4. Commit and push to `origin/main`.

## Verify and tear down

```bash
kubectl -n argocd get applications.argoproj.io
kubectl get sealedsecret -A
kubectl -n monitoring get certificate,gateway
```

Before `tofu -chdir=infra destroy`, always run `scripts/pre-destroy.sh`. It
deletes all Argo CD `Application`s **first** so `selfHeal` cannot recreate
`Gateway/public` (and its Octavia load balancer) while tearing down.
