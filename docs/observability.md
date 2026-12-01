# Observability

Metrics and logs on top of the cluster: Prometheus and Grafana for metrics,
Loki for logs, and Grafana Alloy to ship them. This is an add-on, not part of
the bootstrap, so the cluster stays usable if a chart fails.

Values files live in `manifests/observability/`. Run the commands from the
repository root, on a machine with `helm` and a working kubeconfig.

| Release | Chart | What it does |
|---|---|---|
| `kube-prometheus-stack` | `prometheus-community/kube-prometheus-stack` | Prometheus, Grafana, node-exporter, kube-state-metrics, default dashboards |
| `loki` | `grafana/loki` | Log storage, single binary, Cinder volume |
| `alloy` | `grafana/alloy` | DaemonSet that tails pod logs and pushes them to Loki |

> Promtail reached end of life in March 2026 and receives no security fixes.
> Alloy is its replacement and does the same job.

## Prerequisites

- The cluster is up and `cilium status` is healthy.
- The `csi-cinder-sc-delete` StorageClass exists, which the bootstrap creates.
- For the Gateway exposure below, Cilium must run with kube-proxy replacement
  (`kube_proxy_replacement = true`). Cilium's Gateway API controller does not
  work with kube-proxy.

## Install

`scripts/install-addons.sh` bootstraps Sealed Secrets and Argo CD, and
`manifests/argocd/root-app.yaml` reconciles the observability stack from
`origin/main` in sync-wave order (`observability-secrets` at wave `0`,
`kube-prometheus-stack` at wave `1`, `loki` at wave `2`, and `alloy` +
`observability-config` at wave `3`; see [gitops.md](gitops.md)).

```bash
kubectl -n argocd get applications.argoproj.io
```

The Loki chart ships ten official dashboards (Writes, Reads, Chunks,
Operational, and so on) plus their recording rules. The `alloy-dashboard`
ConfigMap adds one dashboard for Alloy. Grafana's sidecar imports every
ConfigMap labelled `grafana_dashboard: "1"` in its namespace.

Loki comes before Alloy (wave `2` before wave `3`) so the push endpoint already
exists.

## Resource limits

Every values file in `manifests/observability/`, `manifests/headlamp/`, and
`manifests/argocd/` sets requests and a memory limit, sized from peaks measured
on this cluster rather than from the chart defaults (which set none at all):

| Workload | Peak seen | Limit |
|---|---|---|
| Prometheus | 1543Mi | 2Gi |
| Argo CD controller | >512Mi | 1536Mi |
| Grafana | 558Mi | 768Mi |
| Loki | 264Mi | 512Mi |
| Alloy (per node) | 236Mi | 384Mi |
| Prometheus Operator | 55Mi | 256Mi |
| Alertmanager | 53Mi | 128Mi |
| kube-state-metrics | 52Mi | 192Mi |
| Loki canary | 33Mi | 64Mi |
| node-exporter | 21Mi | 128Mi |
| Headlamp | 17Mi | 128Mi |
| Loki gateway, Grafana sidecars | ~80Mi | 64Mi / 128Mi |

Out of 75 running containers across 43 pods, 31 carry a memory limit and 44
have none, while requests total 2.25 cores / 2.68Gi against roughly 10.3Gi in
use across the four 8Gi nodes (32Gi total). Of the 44 unlimited containers, 34
are `kube-system` control-plane, CNI, and CSI containers (where a tight memory
limit risks cluster self-healing), 3 are `cert-manager`, and 7 are `monitoring`
reloader/rules sidecars (`config-reloader` on Prometheus, Alertmanager, and
Alloy, plus `loki-sc-rules` on Loki).

The Prometheus and Alertmanager `config-reloader` sidecars cannot be limited
this way: the `Prometheus` and `Alertmanager` custom resources have no field for
container resources. They use about 24Mi.

Raising one of these means editing the values file, committing, and pushing to
`origin/main` so Argo CD rolls out the updated pod spec. Limits do not apply
retroactively to running pods.

## Verify

```bash
kubectl -n monitoring get pods
kubectl -n monitoring get pvc
```

Expected:

- every pod `Running`, with one `alloy-*` pod per node
- three claims `Bound`: Prometheus, Loki, and Grafana, all on
  `csi-cinder-sc-delete`

Check that Alloy is reading logs:

```bash
kubectl -n monitoring logs ds/alloy --tail=20
```

Check that Prometheus scrapes both:

```bash
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090
```

Open <http://localhost:9090/targets>. The `alloy` and `loki` targets must be
`UP`; the Alloy dashboard has no data until they are. `kube-controller-manager`,
`kube-scheduler`, and `kube-etcd` are `UP` as well, because the bootstrap rebinds
those metrics endpoints to `0.0.0.0`. There is no `kube-proxy` target: the values
file disables that monitor for kube-proxy-free clusters.

## Open Grafana

```bash
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80
```

Open <http://localhost:3000> and log in as `admin` with the password from
`SealedSecret/kube-prometheus-stack-grafana` in
`manifests/sealed-secrets/secrets/monitoring.yaml` (referenced via
`grafana.admin.existingSecret`).

`admin-password` only seeds an empty database on first boot. To rotate the
password on an existing volume, run:

```bash
kubectl -n monitoring exec deploy/kube-prometheus-stack-grafana -c grafana -- \
  grafana cli admin reset-admin-password '<new-password>'
```

and re-seal `kube-prometheus-stack-grafana` with `kubeseal` + `git push` so
future rebuilds match (see [gitops.md](gitops.md#sealing-and-rotating-secrets)).

Grafana keeps its database on a 1Gi Cinder volume, so the password, extra users,
API keys, and dashboard edits survive pod restarts. Keep a placeholder in the
repository and never commit the real password.

- **Dashboards** contain the Kubernetes and node dashboards, the ten Loki
  dashboards, and the `Alloy` dashboard.
- **Explore** with the `Loki` datasource: `{namespace="kube-system"}` shows logs
  from the control-plane components, and `{job="kube-apiserver-audit"}` shows
  API server audit records shipped from `/var/log/kubernetes/audit.log`.
- **Explore** with the `Prometheus` datasource: `up` shows every scrape target,
  including Cilium, Hubble, cert-manager, Argo CD, and Sealed Secrets from
  `servicemonitors.yaml` (which also defines certificate expiry alerts), and
  `etcd_snapshot_last_success_timestamp_seconds` tracks etcd backups from the
  host textfile collector.

## Expose Grafana and Hubble with Gateway API

`manifests/observability/gateway.yaml` publishes all five hostnames through one
Cilium Gateway, so they share a single Octavia load balancer and floating IP:

| Hostname | Backend |
|---|---|
| `grafana.local.my.id` | `kube-prometheus-stack-grafana` |
| `hubble.local.my.id` | `hubble-auth`, an nginx proxy in front of `hubble-ui` |
| `wordpress.local.my.id` | `wordpress` in the `wordpress` namespace |
| `headlamp.local.my.id` | `headlamp` in the `headlamp` namespace |
| `argocd.local.my.id` | `argocd-server` in the `argocd` namespace |

Credentials for `kube-prometheus-stack-grafana` and `hubble-auth` are stored
as `SealedSecret`s in `manifests/sealed-secrets/secrets/monitoring.yaml` (see
[gitops.md](gitops.md)).

This needs Cilium's kube-proxy replacement (`kube_proxy_replacement = true`,
which already enables the Gateway API CRDs, `gatewayAPI.enabled=true`, and
Hubble during bootstrap) plus cert-manager with `config.gatewayAPI.enabled=true`,
as described in [tls.md](tls.md). Reinstall cert-manager after a rebuild (or run
`scripts/install-addons.sh`).

Hubble itself is enabled by `kube_proxy_replacement = true`. Both Services must
exist before its routes work:

```bash
kubectl -n kube-system get service hubble-ui hubble-relay
```

The file contains a `letsencrypt-prod` ClusterIssuer whose HTTP-01 solver points
at the `public` Gateway. If you already created one from [tls.md](tls.md), keep a
single copy and use the same ACME email in both places, otherwise the apply
overwrites the existing issuer.

One `Certificate` carries Grafana and Hubble, because `gatewayHTTPRoute.parentRefs`
accepts a single Gateway. Renewal fails for both names if either `A` record is
missing. WordPress, Headlamp, and Argo CD each have their own Certificate
(`wordpress-tls` in `workloads/wordpress/gateway-route.yaml`, `headlamp-tls` in
`manifests/headlamp/gateway-route.yaml`, `argocd-tls` in
`manifests/argocd/gateway-route.yaml`) and listener pair
(`wordpress-http`/`wordpress-https`, `headlamp-http`/`headlamp-https`,
`argocd-http`/`argocd-https`), so a missing record for any of them only affects
that site, and each Certificate is only requested when its route manifest is
applied.

Those listener pairs also accept routes from `monitoring`, because the HTTP-01
solver route lives there and must match `/.well-known/acme-challenge/` before the
HTTP listener's redirect to HTTPS. Without it the challenge answers `301` and
never validates.

Edit the ACME email in `manifests/observability/gateway.yaml` if needed, commit,
and push to `origin/main` so Argo CD (`observability-config`, wave `3`)
reconciles the Gateway, `ClusterIssuer`, and routes.

Read the floating IP and point the `A` records for all five names at it:

```bash
kubectl -n monitoring get service cilium-gateway-public
```

Then watch the certificates and the Gateway:

```bash
kubectl -n monitoring get certificate,challenge
kubectl -n monitoring get gateway public
```

Expected: `public-tls` (plus `headlamp-tls`, `argocd-tls`, and `wordpress-tls`
once their route manifests are applied and DNS is pointed) become ready,
the Gateway reports `PROGRAMMED=True` for active listeners, all hostnames serve
a valid certificate, and `http://` redirects with `301`.

```bash
kubectl get httproute -A
curl -I https://grafana.local.my.id
curl -s -o /dev/null -w '%{http_code}\n' https://hubble.local.my.id/
curl -s -o /dev/null -w '%{http_code}\n' -u admin:changeme https://hubble.local.my.id/
curl -I https://wordpress.local.my.id
curl -I https://headlamp.local.my.id
curl -I https://argocd.local.my.id
```

The Hubble requests return `401` without credentials and `200` with them. Open
`https://hubble.local.my.id`, log in, and pick a namespace. Flows appear once
there is traffic; the connection indicator in the header turns green when the UI
reaches `hubble-relay`. An empty list usually means the namespace filter matches
nothing rather than a broken relay.

HTTP-01 needs every name to resolve to the load balancer from the public
internet and port 80 to be reachable. If the names are internal only, use a
DNS-01 solver or a self-signed issuer instead. The floating IP changes on a
rebuild, so update all five records afterwards.

> Hubble UI has no authentication of its own, so the manifest puts an nginx
> proxy (`hubble-auth`) in front of it with HTTP basic auth.

To rotate the basic-auth credential, generate a new `SealedSecret/hubble-auth`
with `openssl passwd -apr1` + `kubeseal` in
`manifests/sealed-secrets/secrets/monitoring.yaml`, commit, and push to
`origin/main` (`sealed-secrets-controller` updates `Secret/hubble-auth`, which
nginx re-reads on every request):

```bash
printf 'admin:%s\n' "$(openssl passwd -apr1 'new-password')" > /tmp/htpasswd
kubectl -n monitoring create secret generic hubble-auth \
  --from-file=htpasswd=/tmp/htpasswd --dry-run=client -o yaml |
  kubeseal --format yaml
rm -f /tmp/htpasswd
```

Basic auth is one shared credential with no logout and no per-user audit. For
single sign-on, replace `hubble-auth` with `oauth2-proxy` in front of the same
Service and keep the route unchanged.

To remove the exposure, delete `manifests/observability/gateway.yaml` (or
`manifests/argocd/apps/observability-config.yaml`) in Git and push before
deleting `Gateway/public`, otherwise Argo CD `selfHeal` recreates it (see
`scripts/pre-destroy.sh`). Cilium then deletes the Octavia load balancer and its
floating IP.

## Uninstall

To remove the observability stack while keeping the cluster, delete the
observability `Application` files (`alloy.yaml`, `loki.yaml`,
`kube-prometheus-stack.yaml`, `observability-config.yaml`,
`observability-secrets.yaml`) from `manifests/argocd/apps/` and push to
`origin/main` so `cluster-root` stops `selfHeal`, then run:

```bash
kubectl -n monitoring delete gateway public
kubectl -n monitoring delete deploy/kube-prometheus-stack-operator --ignore-not-found --wait=true
kubectl -n monitoring delete prometheus,alertmanager,sts,deploy,ds --all --ignore-not-found --wait=true
kubectl delete namespace monitoring
```

For a full cluster teardown, run `scripts/pre-destroy.sh` instead.

All three claims use `csi-cinder-sc-delete`, so deleting the namespace also
deletes the Cinder volumes. Nothing is left behind. Deleting the namespace also
removes the public Gateway and the Hubble auth proxy, and Cilium then deletes the
Octavia load balancer behind it.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `no org id` in Grafana or Alloy logs | Loki runs with multi-tenancy (`auth_enabled: true`) and the request has no `X-Scope-OrgID` header. | The values file sets `loki.auth_enabled: false`. Commit and push `loki-values.yaml` so Argo CD syncs Loki. |
| Grafana shows no logs | Alloy cannot reach Loki, or the datasource URL is wrong. | `kubectl -n monitoring logs ds/alloy` and check the push URL. |
| PVC stays `Pending` | The StorageClass name does not exist. | `kubectl get storageclass` and fix `storageClassName` in the values files. |
| Browser keeps asking for the Hubble password | The Secret holds a different htpasswd than the one you type, or the browser cached an old credential | Re-seal `hubble-auth` in `manifests/sealed-secrets/secrets/monitoring.yaml`, push to `origin/main`, and reopen the page in a private window. |
| Hubble UI loads but shows no flows | `hubble-relay` is not ready, or the selected namespace is idle | `kubectl -n kube-system get pods -l k8s-app=hubble-relay` and pick another namespace. |
| `Certificate` stays `READY=False` for a public hostname | The DNS `A` record is missing or still cached, so HTTP-01 cannot validate | `dig +short @1.1.1.1 <hostname>`, fix the record, then `kubectl -n <namespace> delete challenge --all`. |
| `Challenge` self-check fails with `no such host` while `dig` resolves | The solver validates from inside the cluster through CoreDNS, not from your workstation. A record created seconds ago is not cached yet. | Wait a few minutes and let cert-manager retry, or restart the order with `kubectl -n monitoring delete challenge --all`. |
| WordPress returns `404` on the load balancer but works with `port-forward` | No HTTPRoute is attached, or the route is in a namespace its listener does not allow | `kubectl -n wordpress get httproute` and compare `allowedRoutes` on the `wordpress-http`/`wordpress-https` listeners. |

## Notes

- Prometheus and Loki both keep 7 days of data (`retention: 7d` and
  `retention_period: 168h` with the Loki compactor enabled). Raise both settings
  and the PVC sizes in the values files if you need more.
- Alloy tolerates the `control-plane` taint and filters pod discovery to
  `spec.nodeName = $K8S_NODE_NAME`, so every node ships its own pods once rather
  than duplicating streams across DaemonSet replicas.
- Loki runs in single-binary mode with filesystem storage, which is enough for a
  lab. A production setup uses object storage and the scalable deployment mode.
- Loki, Alloy, Cilium, and cert-manager are scraped through ServiceMonitors and
  PodMonitors labelled `release: kube-prometheus-stack`. That label must match
  the Helm release name of the Grafana stack; if you rename it, update the
  values files and `servicemonitors.yaml` together.
- The values file sets `grafana.ini.server.root_url` to the public hostname, so
  links in alerts and emails work. Change it if you use a different domain.
- All public hostnames share one Octavia load balancer and floating IP. Each
  additional Gateway costs another pair, so check your quota before adding one.
