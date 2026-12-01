# Architecture

How the cluster is put together: the OpenStack and Kubernetes topology, the
pinned component versions, the terminology, and the automated bootstrap flow.

- Automated deploy: [setup.md](setup.md)
- Manual build: [manual-setup.md](manual-setup.md)
- Teardown and rebuild: [rebuild.md](rebuild.md)
- OpenTofu layout: [infrastructure.md](infrastructure.md)

## Contents

1. [Topology](#topology)
2. [Components and versions](#components-and-versions)
3. [Terminology](#terminology)
4. [How the automation works](#how-the-automation-works)

## Topology

### OpenStack layer

```text
                            Internet / workstation
                                      |
                                      v
               +---------------------------------------------+
               |          External network: public           |
               |         floating IP pool 160.20.x.x         |
               +---------------------------------------------+
                                      |
                                      v
                            +-------------------+
                            |   kube-vrouter    |
                            | external gateway  |
                            |       SNAT        |
                            +-------------------+
                                      | 192.168.10.1
                                      v
+----------------------------------------------------------------------------+
| kube-network / kube-subnet 192.168.10.0/24                                 |
|                                                                            |
| +--------------------+  +--------------------+  +--------------------+     |
| | kube-control-plane |  | kube-worker-1      |  | kube-worker-2      |     |
| | 192.168.10.10      |  | 192.168.10.11      |  | 192.168.10.12      | ... |
| | + floating IP      |  | + floating IP      |  | + floating IP      |     |
| +--------------------+  +--------------------+  +--------------------+     |
|                                                                            |
+----------------------------------------------------------------------------+

Managed per workload, outside the node network:
+------------------------------------+  +------------------------------------+
| Octavia load balancer              |  | Cinder volume                      |
| one per LoadBalancer Service       |  | one per PersistentVolumeClaim      |
| VIP on kube-subnet + FIP           |  | attached to the running node       |
+------------------------------------+  +------------------------------------+
```

The control plane always gets a floating IP for SSH, and it is added to the API
server certificate SANs so `kubectl` works from outside. Workers get one only
when `worker_floating_ips = true` (the variable default; this environment sets
it `false`); without it, reach them through the control plane with `ssh -J`,
which needs a forwarded or on-disk key for the worker.

### Kubernetes layer

```text
+---------------------------- control plane -----------------------------+
| kube-apiserver :6443      etcd :2379                                   |
| kube-controller-manager   kube-scheduler          kubelet :10250       |
| cilium-agent              cilium-envoy            cilium-operator      |
| coredns (one per node)    openstack-cloud-controller-manager           |
| openstack-cinder-csi-nodeplugin                                        |
+------------------------------------------------------------------------+
+------------------------------- workers --------------------------------+
| kubelet :10250            cilium-agent            cilium-envoy         |
| coredns (one per node)    openstack-cinder-csi-nodeplugin              |
| openstack-cinder-csi-controllerplugin                                  |
| add-ons (cert-manager, metrics-server, observability, headlamp)        |
+------------------------------------------------------------------------+
```

### Bootstrap sequence

```text
cloud-init runs on every node at first boot
  |
  +- swap off, overlay/br_netfilter modules, sysctl
  +- containerd with SystemdCgroup = true
  +- kubelet, kubeadm, kubectl 1.36.6 (held)
  |
  +- control plane
  |    +- write pre-generated CA + audit policy -> kubeadm init --config
  |    +- kubeadm token create <token>   -> lets workers join
  |    +- /etc/kubernetes/cloud.conf     -> Secret kube-system/cloud-config
  |    +- Gateway API CRDs + cilium install + DaemonSet rollout
  |    +- helm install CCM (node, node-lifecycle, service)
  |    +- helm install Cinder CSI
  |    +- scale/patch CoreDNS + PDB + wait for Ready nodes + cilium status
  |    +- configure-backup.sh -> etcd-snapshot.timer + initial snapshot
  |
  +- workers
       +- verify CA hash + kubeadm join --config, retried until ready
```

### Traffic flows

```text
1. kubectl           -> https://<cp-floating-ip>:6443 -> kube-apiserver
2. Pod -> Pod        -> Cilium eBPF/VXLAN, 10.244.0.0/16
3. ClusterIP Service -> Cilium eBPF datapath -> Pod
4. LoadBalancer      -> Octavia VIP (+ floating IP) -> node:NodePort
                        -> Cilium eBPF / Envoy -> Pod
5. PVC               -> Cinder CSI -> Cinder API -> volume -> attach -> mount
6. Node bootstrap    -> CCM -> OpenStack API -> providerID + node addresses
                        + remove the uninitialized taint
```

Setting `kube_proxy_replacement = false` switches Service and NodePort routing
in steps 3 and 4 back to kube-proxy iptables and disables Gateway API and Hubble.

## Components and versions

| Component | Version | Source |
|---|---|---|
| Ubuntu | 26.04.1 LTS (kernel 7.0) | `image_name` |
| Kubernetes (kubelet, kubeadm, kubectl) | 1.36.6 | `pkgs.k8s.io` |
| etcd | 3.6.8-0 | kubeadm |
| CoreDNS | 1.14.2 | kubeadm |
| Gateway API CRDs | 1.6.3 | `gateway_api_version` |
| Cilium | 1.20.5 | Cilium CLI |
| Cilium CLI | 0.20.3 | GitHub release |
| Helm | 3.19.0 | get.helm.sh |
| OpenStack CCM | chart 2.36.5, app v1.36.0 | cloud-provider-openstack |
| Cinder CSI | chart 2.36.5, app v1.36.0 | cloud-provider-openstack |
| kubeadm API | `v1beta4` | kubeadm |
| containerd | 2.2.2 | Ubuntu package |

The bootstrap versions above are pinned in `infra/variables.tf`. The post-boot
add-ons are pinned in `scripts/install-addons.sh` and their respective guides:

| Add-on | Version in this cluster |
|---|---|
| cert-manager | chart 1.21.3 |
| kube-prometheus-stack | chart 93.5.0 (app v0.95.2) |
| Loki | chart 7.7.0 (app 3.6.20) |
| Alloy | chart 1.16.0 (app v1.22.0) |
| metrics-server | chart 3.14.0 (app 0.9.0) |
| Headlamp | chart 0.46.0 (app 0.46.0) |
| Argo CD | chart 10.20.2 (app v3.6.3) |
| Sealed Secrets | chart 2.22.0 (app 0.41.2) |
| Agent Substrate | v1.0.0 (gVisor) |
| Google AX | v0.4.0-rc.2 |

Their install steps and GitOps layout are in [tls.md](tls.md),
[observability.md](observability.md), [metrics-server.md](metrics-server.md),
[headlamp.md](headlamp.md), [gitops.md](gitops.md), and [ax.md](ax.md). An example
stateful application workload (`wordpress:7.1.5-apache` + `mariadb:11.8.9`) is
documented separately in [wordpress.md](wordpress.md).

## Terminology

### OpenStack

| Term | Meaning |
|---|---|
| Project / tenant | OpenStack account that owns the resources and pays quota. |
| Region | API endpoint group, `RegionOne` here. |
| Application credential | ID + secret pair used instead of a password for API auth. |
| Network | Layer 2 domain, `kube-network`. |
| Subnet | Layer 3 range on a network, `kube-subnet` `192.168.10.0/24`. |
| Router | Provides SNAT and the gateway between the subnet and the external network. |
| Floating IP | Public address from the external network, NATed to a private port. |
| Security group | Stateful firewall rules attached to ports/instances. |
| Flavor | CPU/RAM sizing, `gv.l-3`. |
| Image | Boot disk template, Ubuntu 26.04 here. |
| Boot volume | Cinder volume created from the image and attached as the system disk. |
| Octavia | OpenStack load-balancer service (Neutron LBaaS successor). |
| Amphora | Octavia provider that runs load balancers in dedicated VMs. |
| OVN provider | Octavia provider that implements load balancing inside OVN. |
| Cinder | OpenStack block storage service. |
| Availability zone | Placement domain, `nova` for instances here. |

### Kubernetes

| Term | Meaning |
|---|---|
| Control plane | Nodes running the API server, etcd, scheduler, and controller manager. |
| Worker | Node that runs application pods. |
| kubelet | Node agent that starts containers from pod specs. |
| kube-apiserver | Single entry point for all cluster API traffic, port 6443. |
| etcd | Key-value store holding all cluster state. |
| kube-scheduler | Assigns pods to nodes. |
| kube-controller-manager | Runs built-in control loops. |
| kube-proxy | Programs iptables/IPVS for Service traffic when `kube_proxy_replacement = false` (absent by default here). |
| CNI | Container network interface; Cilium is the implementation here. |
| CSI | Container storage interface; Cinder CSI is the implementation here. |
| CCM | Cloud controller manager; bridges Kubernetes and OpenStack. |
| providerID | `openstack:///<instance-uuid>` set by the CCM on each node. |
| Taint / toleration | Scheduling restriction; the CCM removes the cloud-provider taint. |
| Pod CIDR | Range pods get IPs from, `10.244.0.0/16`. |
| Service | Stable virtual IP in front of pods. |
| ClusterIP | Service reachable only inside the cluster. |
| NodePort | Service exposed on every node in `30000-32767`. |
| LoadBalancer | Service exposed through a cloud load balancer (Octavia here). |
| PV / PVC | PersistentVolume (real storage) and PersistentVolumeClaim (request). |
| StorageClass | Template for dynamic volume provisioning. |
| kubeconfig | File holding API endpoint, certificate, and credentials. |
| RBAC | Role-based access control for API operations. |

### kubeadm and Cilium

| Term | Meaning |
|---|---|
| `InitConfiguration` | kubeadm config for `kubeadm init`. |
| `ClusterConfiguration` | Cluster-wide kubeadm config (subnet, version, SANs). |
| `JoinConfiguration` | kubeadm config for `kubeadm join`. |
| `v1beta4` | kubeadm config API version used by Kubernetes 1.36. |
| `nodeRegistration.name` | Node name; must match the OpenStack instance name for the CCM. |
| `kubeletExtraArgs` | List of `{name, value}` passed to kubelet; sets `cloud-provider=external`. |
| `extraArgs` | List of `{name, value}` that overrides control-plane or etcd flags; used to expose their metrics. |
| Bootstrap token | Short-lived credential that lets workers join. |
| `kubeProxyReplacement=true` | Cilium handles Service and Gateway API traffic in eBPF (default; `false` leaves Service handling to kube-proxy). |
| Cluster-pool IPAM | Cilium allocates pod IPs from `clusterPoolIPv4PodCIDRList`. |
| Cilium agent / operator | Per-node datapath agent and cluster-wide controller. |
| cilium-envoy | Envoy daemon used for L7 policy and ingress features. |

## How the automation works

`infra/compute.tf` renders `infra/cloud-init/kubernetes.yaml` with
`templatefile` and passes the result as instance user data. The script runs once
per node and branches on `is_control_plane`:

- Control plane: initializes the cluster, publishes the bootstrap token,
  installs Cilium, the CCM, and Cinder CSI.
- Workers: retry `kubeadm join` until the API server answers and the token
  exists.

To reproduce these steps by hand, see [manual-setup.md](manual-setup.md).
