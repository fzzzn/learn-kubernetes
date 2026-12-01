# AGENTS.md

This repository is infrastructure and documentation, not an application. There
is no build, test suite, linter, or CI. Verification means `tofu` checks plus
commands against a live cluster.

## What is where

- `infra/` - OpenTofu that provisions one control plane and three workers on
  OpenStack. `compute.tf` renders `infra/cloud-init/kubernetes.yaml` through
  `templatefile`; that cloud-init script is the entire bootstrap (CA, audit
  policy, kubeadm, Gateway API CRDs, Cilium, CCM, Cinder CSI). Changing
  Kubernetes behaviour usually means editing this file, not a separate manifest.
- `manifests/` - Post-bootstrap cluster add-on manifests, Helm values, and
  Argo CD App-of-Apps definitions (`agent-substrate/`, `argocd/`, `ax/`,
  `cert-manager/`, `headlamp/`, `metrics-server/`, `observability/`,
  `sealed-secrets/`, `security/`). Nothing here is applied by cloud-init;
  `scripts/install-addons.sh` bootstraps Sealed Secrets and Argo CD, which
  reconciles the rest from `origin/main`, and `scripts/pre-destroy.sh` tears
  them down in order.
- `workloads/` - Application workloads (`wordpress/`), kept separate from
  cluster add-ons so `manifests/` applies cleanly without any app deployed.
- `docs/` - English prose. `docs/README.md` is the index; `readme.md` is the
  short landing page. Keep both link tables in sync when adding a doc.

`infra/terraform.tfvars`, `infra/terraform.tfstate`, and
`infra/sealed-secrets-key.yaml` exist locally and are gitignored. Never commit
them or paste their contents (credentials, VM password, bootstrap token, or
Sealed Secrets private key).

## Verify before claiming a change works

```bash
tofu -chdir=infra fmt -check     # formatting
tofu -chdir=infra validate       # syntax and references
tofu -chdir=infra plan -detailed-exitcode   # 0 = no drift, 2 = changes pending
```

There is no way to test cloud-init short of `destroy` + `apply`, and that is the
user's call. Do not run `tofu apply` or `destroy` unless asked; they replace VMs.

Cluster checks that need a live context:

```bash
kubectl -n kube-system exec ds/cilium -- cilium-dbg status   # NOT `cilium status -o json`
kubectl -n monitoring get certificate,challenge,gateway
```

`cilium status --wait` fails while the CCM is down, because node addresses are
published by the CCM.

## Gotchas that cost real time

- **kubeadm heredocs.** `infra/cloud-init/kubernetes.yaml` holds two
  `<<'KUBEADM'` blocks (init and join) inside the YAML `content: |` block. The
  body and the closing `KUBEADM` line sit at exactly 6 spaces; the opener is one
  level deeper because it is inside an `if`. A mis-indented edit silently
  produces a broken kubeadm config that only fails on a fresh boot. After
  editing, extract the block, substitute the `${...}` variables, and parse it
  with a YAML loader.
- **`kube_proxy_replacement` is not switchable in place.** It changes the kubeadm
  invocation and Cilium flags, so flipping it requires `destroy` + `apply`. It
  also enables Hubble. Gateway API and Hubble both need it `true`.
- **CoreDNS is patched after kubeadm, and `kubeadm upgrade apply` undoes it.**
  `infra/cloud-init/kubernetes.yaml` scales `deployment/coredns` to one replica
  per node and replaces the preferred anti-affinity with a required one, with
  `maxSurge: 0` (a surge pod has no host left to land on under a required host
  rule, so the rollout would stall). The replica count uses the `node_count`
  template variable, not `kubectl get nodes`, because the control plane patches
  before any worker joins. Re-run both commands after every control-plane
  upgrade; the snippet is in `docs/upgrade.md`. A `coredns` PDB with
  `min-available: 2` is applied alongside it: a required host rule leaves an
  evicted pod `Pending` while its node is cordoned, and the PDB stops a drain
  from taking the last replica.
- **Control-plane metrics** must be rebound to `0.0.0.0`
  (`bind-address` for controller-manager and scheduler,
  `listen-metrics-urls` for etcd). Without it Prometheus reports them `DOWN`.
  `kubeProxy.enabled: false` in the values file is deliberate: kube-proxy does
  not exist in this mode.
- **`lifecycle { ignore_changes = [security_groups] }` in `infra/compute.tf` is
  load bearing.** The CCM attaches its own `lb-sg-*` group to node ports;
  removing the block makes the next `apply` detach it and break LB to NodePort
  traffic. Add security group rules in `infra/security.tf` instead.
- **`providerID` is immutable.** After a partial `apply` that replaced
  instances, the Node object must be deleted so kubelet re-registers.
- **Docs are 7-bit ASCII.** Diagrams use `+ - |`. Keep it that way.
- **Never print a rendered bootstrap or `terraform.tfvars`.** The cloud-init
  script carries the bootstrap token, the CCM app credential, and the subnet
  and network IDs. `cat`, `diff` against a live copy, and `tofu console` on the
  full `templatefile` all leak real secrets into logs and transcripts. Inspect
  with `grep -c`, `stat`, or `kubectl get ... -o jsonpath` on non-secret fields
  instead. Rotate any credential that has already been printed.
- **The bootstrap script is `0600` on purpose.** It used to be `0755`, which
  let `fauzan` and `ubuntu` read the app credential and token without sudo. A
  plain user shell on a node is a lower bar than it looks. The bootstrap token
  is `--ttl 1h`, not `--ttl 0`; with auto-approved CSRs an immortal token plus
  a public 6443 is a node-registration hole.
- **`admin_cidr` defaults to `0.0.0.0/0`.** SSH and 6443 are otherwise open to
  the internet. Set it per environment; it is the only knob that closes them.
- **The audit policy is read once, at apiserver start.** On fresh boot
  `configure-audit.sh` writes `/etc/kubernetes/audit/policy.yaml` before
  `kubeadm init`, and `ClusterConfiguration` mounts it via `extraArgs` /
  `extraVolumes` so `kubeadm upgrade apply` preserves it. Editing `policy.yaml`
  later changes nothing until `configure-audit.sh` stamps `AUDIT_POLICY_HASH`
  into the container env to force a restart (~40s of API downtime). kubeadm
  keeps every flag in `command` with `args` empty, so appending to `args`
  crash-loops the API server (it ran the binary twice). Mount the policy as a
  single file, not a directory over `/etc/kubernetes/audit` -- `/etc/kubernetes`
  is already a mount.
- **Audit policy default must stay `None`.** Logging every verb, or leaving a
  trailing `- level: Metadata`, produced ~1.5 GB/day here, almost all of it
  lease updates and agent reads. Those drowned the events the log exists for.
  Exclude leases, authorization probes, and health endpoints; keep every secret,
  RBAC, and mutating-verb record. Audit log rotation is 50 MB x 5 + current.
- **The distro `etcdctl` cannot restore.** 3.5 ships without
  `snapshot restore` and without `etcdutl`. Verify snapshots with the cluster's
  own image: `ctr run --rm ... registry.k8s.io/etcd:3.6.8-0 etcdutl snapshot
  restore`. `snapshot status` alone is not a restore test.
- **An apiserver restart makes ~14 workloads crash-loop once, then recover.**
  They hold a failed `10.96.0.1:443` connection and exit; the delay before they
  retry is kubelet's crash backoff, which kubelet caps at 5 minutes by default.
  With `crashLoopBackOff.maxContainerRestartPeriod: 60s` (set in the
  KubeletConfiguration rendered by cloud-init) they all recover on their own in
  about 70 seconds; no `delete pod` is needed. The cap lives in
  `/var/lib/kubelet/config.yaml`, NOT in the `kubelet-config` ConfigMap alone:
  patching the ConfigMap and restarting kubelet changes nothing. Run
  `kubeadm upgrade node phase kubelet-config` (then restart kubelet) on every
  node, and confirm with `kubectl get --raw
  /api/v1/nodes/<node>/proxy/configz`. If pods still sit for minutes after an
  apiserver restart, this setting is why.
- **Cilium `egressDeny` still enables default-deny egress unless told not to.**
  Attaching any `egress` or `egressDeny` rule to a pod switches it into
  `policy-verdict:none EGRESS DENIED` for all other destinations (cutting off
  `kube-apiserver`, CoreDNS, and admission webhooks) unless the policy sets
  `enableDefaultDeny: {egress: false, ingress: false}`. Keep that on blocklist
  policies in `manifests/security/network-policies.yaml`.
- **Alloy River configs use `//` comments and need a node selector.** `#` is an
  illegal character in `.alloy` files and crash-loops the DaemonSet. Without a
  `spec.nodeName` selector on `discovery.kubernetes "pods"`, every Alloy pod
  tails every pod across the cluster and duplicates logs per node.

## Teardown and rebuild order

`cert-manager` and the observability stack are not part of the bootstrap
(Gateway API CRDs and Cilium `gatewayAPI.enabled=true` are, when
`kube_proxy_replacement = true`); every `destroy` + `apply` requires
reinstalling them (`scripts/install-addons.sh`). Full sequence is in
`docs/rebuild.md` (`scripts/pre-destroy.sh`). Two ordering rules that break if
ignored:

1. Delete Argo CD `Application`s (`kubectl -n argocd delete applications.argoproj.io --all`)
   and the Gateway (`kubectl -n monitoring delete gateway public`) before
   deleting LoadBalancer Services, otherwise Argo CD `selfHeal` or Cilium
   recreates the Service/Gateway.
2. Uninstall any remaining Helm releases and workloads before deleting PVCs. A
   mounted claim keeps the `pvc-protection` finalizer and sits in `Terminating`
   forever. Scaling Prometheus to zero does not help: the `Prometheus` CR
   restores the replica.

## Conventions

- Docs in English, chat replies in Indonesian or English.
- Keep commits logical and scoped; do not push unless asked (note Argo CD
  reconciles from `origin/main` when GitOps changes are pushed).
- One Gateway (`public` in `monitoring`) serves `grafana.local.my.id`,
  `hubble.local.my.id`, `wordpress.local.my.id`, `headlamp.local.my.id`, and
  `argocd.local.my.id` through one Octavia LB.
  `manifests/observability/gateway.yaml` is the only exposure manifest; do not
  reintroduce a second Gateway without asking, it costs another LB and floating
  IP.
- The HTTP-01 solver is bound to a single Gateway, so one `Certificate` carries
  Grafana and Hubble, and one broken DNS record blocks both. WordPress,
  Headlamp, and Argo CD each have their own Certificate and listener pair
  (`wordpress-tls` in `workloads/wordpress/gateway-route.yaml`, `headlamp-tls`
  in `manifests/headlamp/gateway-route.yaml`, `argocd-tls` in
  `manifests/argocd/gateway-route.yaml`), so a missing record for any of them
  cannot stall that renewal.
- Routes from outside `monitoring` need an explicit `allowedRoutes` selector on
  their listener. New hostnames get their own listener; widening `from: Same`
  would let any namespace attach to the Grafana/Hubble listeners.
- An HTTP listener that redirects a hostname to HTTPS also swallows the
  `/.well-known/acme-challenge/` path and breaks HTTP-01. Such a listener must
  also admit the `monitoring` namespace so the cert-manager solver route can
  match that path before the redirect.
