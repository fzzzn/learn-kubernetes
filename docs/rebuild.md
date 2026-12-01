# Tear Down and Rebuild

Use this when the cluster needs a clean slate: a `cloud-init/kubernetes.yaml`
change, a rebuild after a failed upgrade, or a cluster that cannot be repaired
in place. To upgrade in place instead, see [upgrade.md](upgrade.md).

## Choose the right scope

| Goal | Command | Result |
|---|---|---|
| New nodes, keep network and floating IPs | `tofu -chdir=infra apply` | Instances are replaced because `user_data` changed, but the boot volumes are reused, so the OS is not clean. |
| Everything new | `tofu -chdir=infra destroy`, then `apply` | New network, security groups, floating IPs, boot volumes, VM password, and bootstrap token. |

Only the second option gives a genuinely fresh operating system. The rest of
this document covers that path.

## Stale provider ID after `apply`

The first option replaces the instances but keeps the boot volumes, so kubelet
reconnects with its existing certificates and the Node object survives. Its
`spec.providerID` still points at the instance that was deleted, so the CCM
cannot read the new one and stops refreshing the node:

```text
E1119 09:55:15.354301 12 node_controller.go:288] Error getting instance metadata for node addresses: instance not found
```

The symptom is an `EXTERNAL-IP` that no longer exists, for example a floating IP
that was removed by `worker_floating_ips = false`.

`spec.providerID` is immutable once set, so it cannot be patched. Delete the
Node object and let kubelet register it again, one node at a time:

```bash
kubectl delete node kube-worker-1
kubectl get nodes -w
```

Kubelet re-registers within a few minutes with an empty `providerID`, and the
CCM fills it from the current instance. Restart kubelet on that worker if the
node does not come back. Pods on the node are recreated by their DaemonSets;
the VM, its boot volume, and its data are untouched.

## Before destroying

LoadBalancer Services and PersistentVolumeClaims create OpenStack resources
that Terraform does not manage. Delete them first, or they survive the teardown
and keep consuming quota. Run `scripts/pre-destroy.sh` to execute the full
GitOps-safe teardown order below:

1. Delete all Argo CD `Application`s **first** so `selfHeal` does not recreate
   `Gateway/public` or workloads mid-teardown:

```bash
kubectl -n argocd delete applications.argoproj.io --all --wait=true
```

2. Delete `Gateway/public` before any remaining `LoadBalancer` Services
   (Cilium owns `cilium-gateway-public` and recreates it if only the Service is
   deleted):

```bash
kubectl get gateway --all-namespaces
kubectl -n monitoring delete gateway public

kubectl get service --all-namespaces \
  -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace} {.metadata.name}{"\n"}{end}' |
  while read -r namespace name; do
    kubectl -n "${namespace}" delete service "${name}"
  done
```

Octavia deletes asynchronously, and `destroy` cannot remove the subnet while a
load balancer still uses it. Wait until this list is empty:

```bash
openstack loadbalancer list
```

3. Stop operators and stateful workloads before deleting PVCs. A PVC carries
   the `pvc-protection` finalizer until no pod mounts it, so deleting it while
   Prometheus or Loki still runs leaves every claim in `Terminating` and waits
   forever:

```bash
kubectl -n monitoring delete deploy/kube-prometheus-stack-operator --ignore-not-found --wait=true
kubectl -n monitoring delete prometheus,alertmanager,sts,deploy,ds --all --ignore-not-found --wait=true
kubectl -n wordpress delete deploy --all --ignore-not-found --wait=true
helm -n argocd uninstall argocd || true
kubectl delete namespace wordpress headlamp monitoring argocd
```

Deleting the `wordpress` namespace also removes its routes, and Cilium drops
those listeners' backends while the Gateway itself stays up for Grafana and
Hubble.

Scaling to zero is not enough. A `Prometheus` custom resource sets the StatefulSet
replica count back to one, so the pod, and sometimes a new claim, come back.
Verify that nothing still mounts a claim:

```bash
kubectl get pods --all-namespaces -o json |
  jq -r '.items[] | select(.spec.volumes[]?.persistentVolumeClaim) |
    "\(.metadata.namespace)/\(.metadata.name)"'
```

Delete the remaining claims. With the default `csi-cinder-sc-delete` StorageClass
this also removes the Cinder volumes:

```bash
kubectl get pvc --all-namespaces
kubectl delete pvc --all-namespaces --all
```
(When running manually without `scripts/pre-destroy.sh`, also delete any
`workerpools.ate.dev` and workloads in `ax-system`, `ate-system`, and
`podcertificate-controller-system` before deleting those namespaces.)

Claims using `csi-cinder-sc-retain` keep their volumes by design. Delete those
volumes manually if they are no longer needed:

```bash
openstack volume list
openstack volume delete <volume-id>
```

If a claim stays `Terminating` anyway, `kubectl -n monitoring describe pvc <name>`
names the finalizer, and the pod that still mounted it was missed above. Delete
that pod, not the finalizer.

## Destroy

```bash
tofu -chdir=infra destroy
```

This removes everything in the state:

- Kubernetes instances and their boot volumes
- floating IPs and their associations
- the private network, subnet, router, and router interface
- the cluster and control-plane security groups and their rules
- the generated VM password and bootstrap token

It does not touch `terraform.tfvars`, the external network, or the image, and it
does not delete resources created inside the cluster (see above).

If a destroy fails part way through, fix the reported resource and run it again.
Re-running is safe because Terraform only acts on what is left in the state.

## Check for leftovers

```bash
openstack server list
openstack volume list
openstack floating ip list
openstack network list
openstack router list
openstack security group list
```

Any `kube-*` entry that remains is either unmanaged or was created outside
Terraform. Remove it before rebuilding if the names would collide. The Octavia
list requires the `python-octaviaclient` plugin:

```bash
openstack loadbalancer list
```

## Rebuild

```bash
tofu -chdir=infra apply
```

The bootstrap is fully automated: containerd, kubeadm, Cilium, the OpenStack
CCM (including Octavia load balancers), and Cinder CSI are installed from
`infra/cloud-init/kubernetes.yaml`. The base cluster needs no manual post-boot
step. Optional add-ons are not part of the bootstrap; see
[Reinstall in-cluster add-ons](#reinstall-in-cluster-add-ons).

New floating IPs and a new VM password are generated on every rebuild. The
control plane always gets one; workers get one each when
`worker_floating_ips = true`:

```bash
tofu -chdir=infra output vm_floating_ips
tofu -chdir=infra output -raw vm_password
```

## Verify the new cluster

Watch the control-plane bootstrap:

```bash
ssh fauzan@<control-plane-floating-ip>
sudo cloud-init status --wait
sudo tail -f /var/log/cloud-init-output.log
```

Then follow the verification and kubeconfig sections of
[setup.md](setup.md). The old workstation kubeconfig points at the previous
floating IP, so refresh it before running `kubectl`.

## Reinstall in-cluster add-ons

`destroy` + `apply` replaces the VMs, so every resource stored inside the
cluster is gone. Run `scripts/install-addons.sh` (which restores
`infra/sealed-secrets-key.yaml` if present, installs Sealed Secrets and
Argo CD, and applies `manifests/argocd/root-app.yaml` to reconcile all add-ons
and workloads) or follow the individual guides below:

| Add-on | Install guide |
|---|---|
| Argo CD App-of-Apps and Sealed Secrets | [gitops.md](gitops.md) |
| cert-manager (Gateway API CRDs and Cilium `gatewayAPI.enabled` are already enabled at bootstrap when `kube_proxy_replacement = true`) | [tls.md](tls.md) |
| Grafana, Prometheus, Loki, Alloy, ServiceMonitors, and the public Gateway | [observability.md](observability.md) |
| Cluster-wide Cilium network policies (metadata and control-plane metrics) | [security.md](security.md) |
| metrics-server, for `kubectl top` and HPA | [metrics-server.md](metrics-server.md) |
| Headlamp web UI | [headlamp.md](headlamp.md) |

Application workloads in `workloads/` (such as WordPress, [wordpress.md](wordpress.md))
are reconciled automatically by Argo CD as wave `4`.

Install them in that order. The Gateway references the `cilium` GatewayClass and
the `letsencrypt-prod` issuer described in tls.md. The Cilium upgrade there uses
`--reuse-values`, so the kube-proxy-free settings from cloud-init are preserved.
Gateway API and Hubble both need `kube_proxy_replacement = true`; with it off,
the Gateway never becomes `PROGRAMMED`.

The cluster is fully functional without them; nothing in `infra/` depends on
these add-ons.

## Reconnect DNS

The Gateway's floating IP is created by the CCM, not by Terraform, so it changes
on every rebuild. Nothing resolves to the new load balancer until the records are
updated, and HTTP-01 cannot validate before that:

```bash
kubectl -n monitoring get service cilium-gateway-public
```

Point the `A` records for `grafana.local.my.id`, `hubble.local.my.id`,
`wordpress.local.my.id`, `headlamp.local.my.id`, and `argocd.local.my.id` at
that address, then wait for the certificates:

```bash
kubectl -n monitoring get certificate,challenge
```

`public-tls` stays `READY=False` and the Gateway exposes only port 80 until both
names resolve to the new address. One `Certificate` carries Grafana and Hubble,
so a missing record blocks the other one too. WordPress, Headlamp, and Argo CD
each have their own Certificate (`wordpress-tls`, `headlamp-tls`, `argocd-tls`),
so a missing record for any of them only affects that one site.
