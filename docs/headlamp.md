# Headlamp

Headlamp 0.46.0 runs in the `headlamp` namespace and is published at
`https://headlamp.local.my.id` through the shared `public` Gateway. It is a
lightweight Kubernetes web UI (~17Mi measured peak, 128Mi limit, zero CRDs, zero
admission webhooks) reconciled by Argo CD (`manifests/argocd/apps/headlamp.yaml`)
after `scripts/install-addons.sh`; nothing in `infra/` depends on it.

`manifests/argocd/apps/headlamp.yaml` (wave `3`) deploys both the `headlamp`
`0.46.0` chart with `manifests/headlamp/values.yaml` and
`manifests/headlamp/gateway-route.yaml` from `origin/main` after
`scripts/install-addons.sh` runs:

```bash
kubectl -n argocd get application headlamp
kubectl -n headlamp rollout status deploy/headlamp
```

`headlamp-tls` lives in `monitoring` (defined in
`manifests/headlamp/gateway-route.yaml`) so `Gateway/public` can read its Secret
without a cross-namespace `ReferenceGrant`. The `headlamp-http` listener admits
both `headlamp` and `monitoring`, the second for the cert-manager HTTP-01
solver route.

Point an `A` record for `headlamp.local.my.id` at the Gateway floating IP before
the certificate can issue:

```bash
kubectl -n monitoring get service cilium-gateway-public
```

## Values worth knowing

`manifests/headlamp/values.yaml` sets the following options:

| Setting | Why |
|---|---|
| `config.inCluster: true` | Connects Headlamp to the local cluster API server. |
| `config.enableHelm: true` | Enables Helm release inspection inside the UI. |
| `config.unsafeUseServiceAccountToken: false` | Requires every user to sign in with a token rather than granting anonymous access through the pod's own ServiceAccount. |
| `clusterRoleBinding` (`create: true`, `clusterRoleName: cluster-admin`) | Binds the `headlamp` ServiceAccount to `cluster-admin` via `headlamp-admin`. |
| `securityContext` | Runs as non-root `100:101` with `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, and `seccompProfile: RuntimeDefault`. |
| `resources` | Reserves `25m` CPU / `32Mi` memory and caps the pod at `200m` / `128Mi`. |

## Sign in

Generate a short-lived ServiceAccount token and paste it into
`https://headlamp.local.my.id`:

```bash
kubectl -n headlamp create token headlamp --duration=24h
```

Tokens expire automatically after the requested duration. For read-only access,
create a separate ServiceAccount bound to the built-in `view` ClusterRole instead
of `cluster-admin`.

To reach the UI locally without DNS or TLS, port-forward the Service and open
<http://localhost:4466>:

```bash
kubectl -n headlamp port-forward svc/headlamp 4466:80
```

## Verify

```bash
kubectl -n headlamp get pods,httproute
kubectl -n monitoring get certificate headlamp-tls
curl -I http://headlamp.local.my.id
curl -s -o /dev/null -w '%{http_code}\n' https://headlamp.local.my.id/
```

Expected: the `headlamp` pod is `1/1 Running`, `headlamp-tls` is `READY=True`
once DNS points to the Gateway, HTTP returns `301` to HTTPS, and HTTPS returns
`200`.

## Upgrade and uninstall

Upgrade Headlamp by bumping `targetRevision` in
`manifests/argocd/apps/headlamp.yaml` (or editing `manifests/headlamp/values.yaml`),
committing, and pushing to `origin/main` so Argo CD rolls out the change.

To uninstall, delete `manifests/argocd/apps/headlamp.yaml` (and the
`headlamp-*` listeners in `manifests/observability/gateway.yaml` if retiring
the hostname), commit, and push so `cluster-root` prunes the `Application` and
stops `selfHeal`, then remove the routes and namespace:

```bash
kubectl delete -f manifests/headlamp/gateway-route.yaml
kubectl delete namespace headlamp
```
