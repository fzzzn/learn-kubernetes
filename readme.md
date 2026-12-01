# Learn Kubernetes

Notes from my Kubernetes learning journey, plus a working reference for a
kubeadm cluster on OpenStack provisioned with OpenTofu: one control plane,
three workers, Cilium, the OpenStack cloud controller manager with Octavia load
balancers, and Cinder CSI.

## Quick start

```bash
tofu -chdir=infra init
tofu -chdir=infra plan
tofu -chdir=infra apply
```

Credentials go in `infra/terraform.tfvars` (see
[docs/infrastructure.md](docs/infrastructure.md)). The node bootstrap runs
through cloud-init; no manual post-boot step is required. To deploy cluster
add-ons and workloads via GitOps (Sealed Secrets + Argo CD), run
`scripts/install-addons.sh` afterwards; see [docs/gitops.md](docs/gitops.md).

## Documentation

| Document | What it covers |
|---|---|
| [docs/architecture.md](docs/architecture.md) | Topology, component versions, terminology, bootstrap flow. |
| [docs/setup.md](docs/setup.md) | Deploy and verify the cluster. |
| [docs/infrastructure.md](docs/infrastructure.md) | OpenTofu layout and operations. |
| [docs/manual-setup.md](docs/manual-setup.md) | Build the cluster by hand. |
| [docs/upgrade.md](docs/upgrade.md) | Upgrade Kubernetes, Cilium, and the OpenStack add-ons. |
| [docs/control-plane.md](docs/control-plane.md) | etcd snapshots, audit logging, and control-plane recovery. |
| [docs/security.md](docs/security.md) | Metadata blocking, CA-verified joins, network policies, and Pod Security. |
| [docs/rebuild.md](docs/rebuild.md) | Tear down and rebuild. |
| [docs/tls.md](docs/tls.md) | Terminate TLS with Cilium Gateway API and cert-manager. |
| [docs/observability.md](docs/observability.md) | Grafana, Prometheus, Loki, Alloy, and Hubble access over HTTPS. |
| [docs/metrics-server.md](docs/metrics-server.md) | `kubectl top`, HPA, and VPA support. |
| [docs/wordpress.md](docs/wordpress.md) | WordPress and MariaDB, exposed over HTTPS with upgrades. |
| [docs/headlamp.md](docs/headlamp.md) | Headlamp web UI, exposed through the same Gateway. |
| [docs/gitops.md](docs/gitops.md) | Argo CD App-of-Apps and Sealed Secrets GitOps workflow. |
| [docs/ax.md](docs/ax.md) | Agent Substrate and Google AX sandboxed agent runtime. |

## Repository layout

```text
docs/                     Documentation
infra/                    OpenTofu configuration
  cloud-init/             First-boot node bootstrap
  *.tf                    Network, compute, security, variables, outputs
manifests/                Cluster add-on manifests, Helm values, and Argo CD apps
  agent-substrate/        Agent Substrate CRDs, PKI SealedSecrets, platform, and WorkerPool
  argocd/                 Argo CD values, Gateway routes, and App-of-Apps
  ax/                     AX control plane (ax-server, ax-postgres, SealedSecret)
  cert-manager/           cert-manager Helm values (Gateway API HTTP-01 solver)
  headlamp/               Headlamp web UI values, TLS Certificate, and HTTPRoutes
  metrics-server/         metrics API for kubectl top and HPA
  observability/          Grafana, Prometheus, Loki, Alloy, ServiceMonitors, Gateway
    dashboards/           Grafana dashboard ConfigMaps
  sealed-secrets/         Sealed Secrets controller values and encrypted Secrets
  security/               Cluster-wide Cilium network policies
workloads/                Example application workloads
  wordpress/              WordPress and MariaDB, TLS Certificate, HTTPRoutes, and network policy
scripts/                  Helper scripts for add-on install and pre-destroy cleanup
```

## References

- [JustHumanz/Kube-dojo](https://github.com/JustHumanz/Kube-dojo)
