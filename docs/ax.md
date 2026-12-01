# Agent Substrate and AX

[Agent Substrate](https://github.com/agent-substrate/substrate) (`v1.0.0`) and
[Google AX](https://github.com/google/ax) (`v0.4.0-rc.2`) run sandboxed,
checkpointable AI agent tasks on this cluster using gVisor (`runsc`), reconciled
from `origin/main` by Argo CD ([gitops.md](gitops.md)).

- **Agent Substrate (`ate-system`, `podcertificate-controller-system`,
  `ate-workers`):** Manages `gvisor` sandboxes (`SandboxConfig/gvisor-default`),
  snapshots idle actors to RustFS, issues per-actor SPIFFE certificates and
  JWTs, and mediates egress credentials.
- **AX (`ax-system`):** Runs `ax-server` and `ax-postgres` on top of Substrate
  and exposes `Task`, `Workspace`, `Model`, and `Gateway` primitives to your
  workstation via the `ax` CLI and `ax studio`.

## Kubernetes prerequisites

Agent Substrate uses `ClusterTrustBundle`, `ClusterTrustBundleProjection`, and
`PodCertificateRequest` (`certificates.k8s.io/v1beta1`), plus
`net.ipv4.conf.all.proxy_arp = 1` on nodes. Both `infra/cloud-init/kubernetes.yaml`
and the live cluster enable these flags on `kube-apiserver`,
`kube-controller-manager`, and `kubelet`.

## GitOps layout and sync waves

Argo CD reconciles both stacks in four waves (`manifests/argocd/apps/`):

| Wave | Application | Namespace | What it deploys |
|---|---|---|---|
| `3` | `agent-substrate-bootstrap` | `ate-system` | Substrate CRDs (`ServerSideApply=true`) and `SealedSecret`s for PodCertificate CA pools, actor JWT/CA pools, and Substrate Postgres mTLS DSNs. |
| `4` | `agent-substrate-podcert` | `podcertificate-controller-system` | `podcertificate-controller` (`PodCertificateRequest` signer). |
| `5` | `agent-substrate` | `ate-system` | `SandboxConfig/gvisor-default`, Substrate Postgres (`setup.sql` via `postStart`), `ate-api-server`, `ate-idp-server`, `ate-controller`, `atenet-router`, `atenet-egress`, `atelet`, `k8s-credential-provider`, and `rustfs`. |
| `6` | `agent-substrate-workers` | `ate-workers` | `WorkerPool/ax-workers` (2 gVisor worker replicas). |
| `6` | `ax` | `ax-system` | `SealedSecret/ax-postgres`, `ax-postgres` (10Gi Cinder PVC), and `ax-server`. |

`ax-server` is intentionally `ClusterIP`-only and **not** exposed on
`Gateway/public`, because `ax-server` has no caller authentication yet. Your
laptop reaches it over your authenticated `~/.kube/config`.

## Use from your laptop

Install the `ax` CLI (`v0.4.0-rc.2`) locally:

```bash
curl -fsSL https://raw.githubusercontent.com/google/ax/main/install.sh | AX_VERSION=v0.4.0-rc.2 sh
export PATH="$HOME/.ax/bin:$PATH"
```

`ax` uses your active `~/.kube/config` context (`https://160.20.105.61:6443`)
automatically:

```bash
ax get tasks
ax apply -f task.yaml
ax resume task <name>
ax ssh <name> -- ls -la /workspace
ax suspend task <name>
ax studio                               # local web UI on http://127.0.0.1:8080
```

## Seal LLM API keys

`k8s-credential-provider` only injects Secrets in `ax-system` (or `default`)
that carry `ax.io/credential: "true"`. Seal API keys with `kubeseal`:

```bash
kubectl -n ax-system create secret generic openai-api-key \
  --from-literal=api-key='<secret-value>' \
  --dry-run=client -o json |
  jq '.metadata.labels={"ax.io/credential":"true"}' |
  kubeseal --format yaml > manifests/ax/openai-secret.yaml
```

Commit and push `manifests/ax/openai-secret.yaml` so Argo CD syncs it into
`ax-system`.

## Verify

```bash
kubectl -n argocd get applications.argoproj.io
kubectl -n podcertificate-controller-system get pods
kubectl -n ate-system get pods
kubectl -n ate-workers get workerpool,pods
kubectl -n ax-system get pods,pvc
ax get tasks
```
