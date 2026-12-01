# Documentation

| Document | What it covers |
|---|---|
| [architecture.md](architecture.md) | OpenStack and Kubernetes topology, component versions, terminology, bootstrap and traffic flow. |
| [setup.md](setup.md) | Deploy the cluster with OpenTofu, then verify nodes, storage, load balancers, and kubeconfig. |
| [infrastructure.md](infrastructure.md) | The `infra/` OpenTofu layout, defaults, outputs, storage, and security groups. |
| [manual-setup.md](manual-setup.md) | Build the same cluster by hand, step by step, without OpenTofu or cloud-init. |
| [upgrade.md](upgrade.md) | Upgrade Kubernetes, Cilium, the OpenStack CCM, and Cinder CSI, in place or by rebuilding. |
| [control-plane.md](control-plane.md) | etcd snapshots, audit logging, and what a single control plane still does not protect against. |
| [security.md](security.md) | Metadata blocking, CA-verified joins, Cilium network policies, and Pod Security Admission. |
| [rebuild.md](rebuild.md) | Clean up in-cluster resources, destroy the stack, and rebuild from scratch. |
| [tls.md](tls.md) | Terminate TLS with Cilium Gateway API and cert-manager. |
| [observability.md](observability.md) | Metrics, logs, dashboards, resource limits, and public HTTPS access to Grafana and Hubble. |
| [metrics-server.md](metrics-server.md) | Enable `kubectl top`, HPA, and VPA with the metrics API, and why Prometheus does not replace it. |
| [wordpress.md](wordpress.md) | Deploy WordPress and MariaDB, expose the site over HTTPS, and upgrade it. |
| [headlamp.md](headlamp.md) | Install Headlamp web UI on the cluster and expose it through the shared Gateway. |
| [gitops.md](gitops.md) | Manage add-ons and workloads with Argo CD App-of-Apps and Sealed Secrets. |
| [ax.md](ax.md) | Run sandboxed AI agents with Agent Substrate and Google AX from your laptop. |

## Suggested reading order

1. [architecture.md](architecture.md) to understand what gets built.
2. [setup.md](setup.md) to build it.
3. [infrastructure.md](infrastructure.md) when changing the OpenTofu configuration.
4. [rebuild.md](rebuild.md) when the cluster needs a clean slate.
5. [upgrade.md](upgrade.md) when moving to a newer Kubernetes or Cilium release.
6. [control-plane.md](control-plane.md) before trusting the cluster with anything
   you cannot rebuild, or when you need to know who changed a Secret.
7. [security.md](security.md) to enforce metadata, control-plane metrics, and
   workload network guardrails.
8. [tls.md](tls.md) when exposing an application over HTTPS.
9. [observability.md](observability.md) when you want metrics and logs.
10. [metrics-server.md](metrics-server.md) when `kubectl top` or an autoscaler is needed.
11. [wordpress.md](wordpress.md) when you want to run a real workload on it.
12. [headlamp.md](headlamp.md) when you want a lightweight web UI over the cluster.
13. [gitops.md](gitops.md) when reconciling add-ons and workloads from Git with Argo CD and Sealed Secrets.
14. [ax.md](ax.md) when running sandboxed AI agent tasks with Agent Substrate and AX.

Use [manual-setup.md](manual-setup.md) as a reference for the bootstrap, or when
building the cluster without the automation.
