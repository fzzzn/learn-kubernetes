# Infrastructure

The OpenTofu configuration in `infra/`: what each file does, the defaults, the
bootstrap flow, and the operational commands.

- Cluster architecture: [architecture.md](architecture.md)
- Automated deploy: [setup.md](setup.md)
- Upgrade: [upgrade.md](upgrade.md)
- Manual build: [manual-setup.md](manual-setup.md)
- Teardown and rebuild: [rebuild.md](rebuild.md)

## Layout

- `infra/providers.tf` - OpenTofu and provider configuration, including generated VM passwords and the cluster CA.
- `infra/variables.tf` - Deployment inputs, defaults, and CIDR/version validations.
- `infra/terraform.tfvars.example` - Starter template for `infra/terraform.tfvars`.
- `infra/network.tf` - Private network, subnet, router, and floating IP allocation.
- `infra/compute.tf` - Kubernetes nodes, boot volumes, and floating IP associations.
- `infra/security.tf` - Cluster, control-plane, and NodePort security groups.
- `infra/outputs.tf` - Network, node IP, floating IP, ID, and password outputs.
- `infra/cloud-init/kubernetes.yaml` - First-boot bootstrap for the configured SSH user,
  containerd, kubeadm, Gateway API CRDs, Cilium, the OpenStack CCM with Octavia
  load balancers, and Cinder CSI.

## Cluster Defaults

The configuration creates one control-plane node and three workers:

| Node | Private IP |
|---|---|
| `kube-control-plane` | `192.168.10.10` |
| `kube-worker-1` | `192.168.10.11` |
| `kube-worker-2` | `192.168.10.12` |
| `kube-worker-3` | `192.168.10.13` |

Private IP allocation starts at `node_ip_start` and continues sequentially. Set
`control_plane_flavor_name` and `worker_flavor_name` independently in
`terraform.tfvars` when different flavors are required.

## Bootstrap

Each node runs `infra/cloud-init/kubernetes.yaml` on first boot. The control plane
initializes kubeadm, creates the bootstrap token, and installs Cilium through
the Cilium CLI. Workers retry `kubeadm join` against the control-plane private
IP until the API server is reachable and the token exists.

Cilium is installed with `kubeProxyReplacement` set from
`kube_proxy_replacement` (default `true`), which runs `kubeadm init` with
`--skip-phases=addon/kube-proxy`, points Cilium at the control-plane address
(`k8sServiceHost`/`k8sServicePort`), installs the Gateway API CRDs
(`gateway_api_version`), and enables Gateway API, Hubble (relay, UI, and
OpenMetrics), and Cilium Prometheus metrics. Setting `kube_proxy_replacement` to
`false` leaves kube-proxy in charge of Service traffic and disables Hubble and
Gateway API.

kubeadm binds the controller-manager and scheduler metrics to `127.0.0.1` and
does not expose etcd metrics, so nothing outside the node can scrape them. The
bootstrap overrides that with `bind-address: 0.0.0.0` for both components and
`listen-metrics-urls: http://0.0.0.0:2381` for etcd. The cluster security group
already allows node-to-node traffic, so no extra rule is needed.

The variable only takes effect on a fresh cluster. An existing node keeps its
kubelet configuration and kube-proxy DaemonSet, so switch it with `destroy`
then `apply`, not by replacing instances. Verify the result with
[setup.md](setup.md#verify-kube-proxy-replacement).

The Cilium pod CIDR is set from `pod_network_cidr` and must match the kubeadm
`networking.podSubnet` value.

Kubelet runs with `cloud-provider=external` on every node, so kubelet does not
publish node addresses; the CCM does. Until it runs, the API server cannot
proxy to kubelets and `cilium status` fails with
`dial tcp: lookup <node> on <resolver>: no such host`. The bootstrap therefore
waits only for the Cilium DaemonSet rollout, then writes
`/etc/kubernetes/cloud.conf` from the OpenStack application credential, stores
it in the `cloud-config` Secret, and installs the OpenStack CCM and Cinder CSI
Helm charts from `https://kubernetes.github.io/cloud-provider-openstack`.
`cilium status --wait` runs last, after the CCM has published node addresses.

The CCM runs the `cloud-node`, `cloud-node-lifecycle`, and `service`
controllers. It sets each node's OpenStack provider ID, removes the
external-cloud-provider taint, and provisions Octavia load balancers for
`type: LoadBalancer` Services. The VIP is created on the private subnet
(`subnet-id`) and assigned a floating IP from the external network
(`floating-network-id`). With `manage-security-groups = true` the CCM creates
one security group per Service, and the cluster security group allows NodePort
traffic from the private subnet so the load balancer can reach the backends.
`openstack_lb_provider` pins the Octavia provider and defaults to the cloud
default; `ovn` also switches `lb-method` to `SOURCE_IP_PORT`. Because the OVN
provider preserves the client source IP, widen the NodePort ingress rule (or
set `loadBalancerSourceRanges` on the Service) when using it. Cinder CSI is
installed with the snapshotter disabled; it creates the
`csi-cinder-sc-delete` default StorageClass and `csi-cinder-sc-retain`.

The Kubernetes, Cilium, Helm, and OpenStack cloud-provider versions are pinned
in `infra/variables.tf` with `kubernetes_version`, `cilium_version`,
`cilium_cli_version`, `helm_version`, and
`openstack_cloud_provider_chart_version`.

## Storage

Each node has a boot volume named `<node-name>-boot` using the configured
`volume_type` and `volume_size`. Boot volumes are managed separately and are
not deleted automatically when an instance is destroyed.

The Cinder CSI driver provisions persistent volumes through the OpenStack
Block Storage API. It uses the same `cloud-config` Secret as the CCM and
creates two StorageClasses:

- `csi-cinder-sc-delete` - default, `reclaimPolicy: Delete`
- `csi-cinder-sc-retain` - `reclaimPolicy: Retain`

The Cinder controller plugin schedules on a worker, so it stays `Pending` until
the first worker joins. The node plugin runs on every node, including the
control plane.

## Security Groups

- `<cluster>-security-group` is attached to every node and allows node-to-node
  traffic plus SSH.
- `<cluster>-control-plane-security-group` is attached to the control plane
  and allows the Kubernetes API on 6443.
- The cluster group also allows TCP 30000-32767 from `subnet_cidr`, so Octavia
  load balancers can reach the NodePorts of the backends.

SSH and the API are the only two ports open to the internet, and both are
restricted to `admin_cidr`. The default is `0.0.0.0/0`, which keeps a fresh
`apply` usable from anywhere but leaves the API and SSH exposed. Set it to your
own address:

```bash
# in infra/terraform.tfvars
admin_cidr = "203.0.113.10/32"
```

A wide-open 6443 is not merely noise. The bootstrap token lets any holder join a
node, and `kubeadm:node-autoapprove-bootstrap` issues its client certificate
without review. The token is created with a one-hour TTL for that reason, and
`/usr/local/bin/bootstrap-kubernetes.sh`, which contains it, is written `0600`
so unprivileged local users cannot read it.

LoadBalancer Services do not need a pre-created security group. The CCM creates
and manages one per Service (`manage-security-groups`) and removes it when the
Service is deleted.

The CCM also attaches that `lb-sg-*` group to the port of every node behind the
load balancer. `infra/compute.tf` therefore ignores changes to
`security_groups`; without it, the next `apply` would detach the group and
break load balancer to NodePort traffic. The trade-off is that editing the
`security_groups` list of a node no longer has an effect on existing
instances; change the rules in `infra/security.tf` instead.

## Deploy

Run commands from the repository root:

```bash
# Initialize OpenTofu and install required providers.
tofu -chdir=infra init
# Format OpenTofu configuration files.
tofu -chdir=infra fmt
# Validate syntax and resource references.
tofu -chdir=infra validate
# Preview infrastructure changes without applying them.
tofu -chdir=infra plan
# Create or update infrastructure after confirmation.
tofu -chdir=infra apply
```

The provider authenticates with an OpenStack application credential. Set
`openstack_application_credential_id` and
`openstack_application_credential_secret` in `terraform.tfvars` or provide
them through `TF_VAR_` environment variables:

```bash
export TF_VAR_openstack_application_credential_id="your-id"
export TF_VAR_openstack_application_credential_secret="your-secret"
```

Review the plan before applying changes. Changing node keys or names can cause
OpenTofu to replace existing instances and their associated resources.

For the full deploy and verification walkthrough, see [setup.md](setup.md). To
tear everything down and rebuild from a clean slate, see [rebuild.md](rebuild.md).

## Useful Outputs

```bash
# Display the floating IP of each node that has one.
tofu -chdir=infra output vm_floating_ips
# Display the private IP for each Kubernetes node.
tofu -chdir=infra output vm_access_ips
# Display the OpenStack server ID for each Kubernetes node.
tofu -chdir=infra output vm_ids
# Display only the generated VM password value.
tofu -chdir=infra output -raw vm_password
```

The VM password output is sensitive. Do not copy it into source control or
shared logs.

## SSH

Use the configured OpenStack key pair and the generated `fauzan` user:

```bash
ssh fauzan@<floating-ip>
```

Workers get a floating IP only when `worker_floating_ips` is `true`, which is
the variable default (this environment sets it `false`). Set it to `false` in
`terraform.tfvars` to save public addresses and reach workers through the
control plane instead:

```bash
ssh -J fauzan@<control-plane-floating-ip> fauzan@192.168.10.11
```

The jump host needs a usable private key for the worker; an agent-forwarded key
works, and so does a key on disk. Without one the worker answers
`Permission denied (publickey,password)` even though the port is open, which
looks like a firewall problem and is not.

Disabling the worker floating IPs replaces the worker instances once, because
the address is part of each node's `user_data`. The boot volumes are reused, so
the OS is not reinstalled, and the control plane is not replaced.

Cloud-init runs on first boot. Changes to `infra/cloud-init/kubernetes.yaml`
require recreating the instance or otherwise rerunning cloud-init. Recreating an
instance keeps its Node object, so clear the stale `providerID` as described in
[rebuild.md](rebuild.md).

## Security

- Keep `terraform.tfvars` and `terraform.tfstate` private.
- Keep OpenStack application credentials out of source control and terminal
  logs. Generated VM passwords and the cluster CA private key are stored in
  Terraform state.
- The OpenStack application credential and CA private key are embedded only in
  the control-plane node's cloud-init user data; worker user data receives
  neither. Apply `manifests/security/network-policies.yaml` so pods cannot query
  `169.254.169.254` (see [security.md](security.md)).
- Use a remote encrypted state backend for shared or production deployments.
