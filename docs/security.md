# Security

How node bootstrap credentials, metadata endpoints, control-plane metrics, and
pod network boundaries are locked down in this cluster.

- Network security groups: [infrastructure.md](infrastructure.md#security-groups)
- Audit log and etcd backups: [control-plane.md](control-plane.md)
- Public TLS and Hubble basic auth: [tls.md](tls.md), [observability.md](observability.md)

## Bootstrap and metadata boundaries

OpenStack exposes each instance's cloud-init `user_data` over plain HTTP at
`http://169.254.169.254/openstack/latest/user_data`. Two layers keep workloads
from reading credentials from it:

1. **Control-plane-only secrets in `infra/compute.tf`.** The OpenStack
   application credential and the cluster CA private key (`ca_key_b64`) are
   passed only to `kube-control-plane`; worker `user_data` receives empty
   strings for those fields. Workers receive only the public CA certificate
   (`ca_cert_b64`) and the one-hour bootstrap token.
2. **Metadata egress block in `manifests/security/network-policies.yaml`.** The
   `block-cloud-metadata` `CiliumClusterwideNetworkPolicy` drops pod egress to
   `169.254.169.254/32` with `egressDeny` and `enableDefaultDeny.egress: false`.
   Without `enableDefaultDeny.egress: false`, Cilium still puts every matched
   pod into default-deny egress (`policy-verdict:none EGRESS DENIED`) and cuts
   off `kube-apiserver`, CoreDNS, and webhook calls across the cluster.

## Verified worker joins

`infra/providers.tf` generates the Kubernetes CA (`tls_private_key.kubernetes_ca`
and `tls_self_signed_cert.kubernetes_ca`). On first boot:

- The control plane writes `/etc/kubernetes/pki/ca.crt` and `ca.key` before
  `kubeadm init`, so kubeadm signs all cluster certificates with that CA.
- Workers compute the SHA-256 SPKI hash of `ca.crt` with `openssl` and join via
  `caCertHashes` instead of `unsafeSkipCAVerification: true`.

## Control-plane metrics isolation

`kube-controller-manager` (`10257`), `kube-scheduler` (`10259`), and `etcd`
(`2381`) bind to `0.0.0.0` so Prometheus can scrape them over the node IP. The
`restrict-control-plane-metrics` `CiliumClusterwideNetworkPolicy` denies egress
to those ports on `host` and `remote-node` entities from every namespace except
`monitoring` and `kube-system`.

## Workload isolation and Pod Security

- **MariaDB network policy.** `wordpress-mariadb` in
  `workloads/wordpress/wordpress.yaml` accepts TCP `3306` only from pods
  labelled `app: wordpress` in the `wordpress` namespace. Keeping workload
  policies inside `workloads/` lets `manifests/security/network-policies.yaml`
  apply cleanly on a fresh cluster before any optional application is deployed.
- **Pod Security Admission.** The `wordpress` namespace enforces the Kubernetes
  `baseline` profile and warns/audits against `restricted`.
- **Default seccomp.** `KubeletConfiguration` sets `seccompDefault: true` on fresh
  builds. Nodes booted before that change keep `seccompDefault: false` in
  `/var/lib/kubelet/config.yaml` until rebuilt or refreshed via
  `kubeadm upgrade node phase kubelet-config` and a kubelet restart (verify via
  `/api/v1/nodes/<node>/proxy/configz`); workload manifests (`wordpress`,
  `headlamp`) already set `seccompProfile.type: RuntimeDefault` explicitly.
- **Encrypted Secrets in Git.** Application and observability credentials are
  stored as Bitnami `SealedSecret`s (`workloads/wordpress/sealed-secret.yaml`
  and `manifests/sealed-secrets/secrets/monitoring.yaml`) rather than plaintext
  `Secret`s; see [gitops.md](gitops.md).

## Verify

`manifests/argocd/apps/network-policies.yaml` (wave `-1`) reconciles
`manifests/security/network-policies.yaml` from `origin/main`. Verify the sync
and active policies with:

```bash
kubectl -n argocd get application network-policies
kubectl get ciliumclusterwidenetworkpolicy,ciliumnetworkpolicy -A
```

Confirm that a pod cannot read OpenStack metadata (`curl` should time out or fail
to connect) and cannot scrape unauthenticated etcd metrics:

```bash
kubectl run netcheck --rm -it --restart=Never --image=curlimages/curl:8.13.0 -- \
  curl -sS --max-time 3 http://169.254.169.254/openstack/latest/meta_data.json

kubectl run netcheck --rm -it --restart=Never --image=curlimages/curl:8.13.0 -- \
  curl -sS --max-time 3 http://192.168.10.10:2381/metrics
```

Expected: both commands time out (`exit code 28`), while Prometheus in
`monitoring` keeps `kube-etcd` `UP` and WordPress continues reaching MariaDB.
Watch dropped packets live with Hubble:

```bash
kubectl -n kube-system exec ds/cilium -- hubble observe --verdict DROPPED --last 10
```
