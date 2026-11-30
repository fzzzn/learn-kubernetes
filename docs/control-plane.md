# Control plane durability

Two things keep a single-control-plane cluster recoverable: a copy of etcd that
restores, and a record of who changed what. Both are configured by cloud-init on
the control plane only, via `/usr/local/bin/configure-backup.sh` and
`/usr/local/bin/configure-audit.sh`. Both scripts are idempotent and both exit
immediately on workers.

Neither script replaces high availability. With one control plane the cluster
still stops when that VM stops; see [architecture.md](architecture.md).

## etcd snapshots

`configure-backup.sh` installs `etcd-client`, writes
`/usr/local/bin/etcd-snapshot.sh`, and enables `etcd-snapshot.timer`.

| Item | Value |
|---|---|
| Schedule | every 6 hours, at `00/6:17` |
| Destination | `/var/backups/etcd/etcd-<timestamp>.db.gz`, mode `0600` |
| Retention | 7 days (`find -mtime +7 -delete`) |
| Credentials | `/etc/kubernetes/pki/etcd/{ca,server}.crt|key` |
| Timer | `Persistent=true`, so a missed run does not slip |

The first snapshot is taken immediately when the script runs, so a fresh node is
never without one.

Each run also writes `etcd_snapshot_last_success_timestamp_seconds` and
`etcd_snapshot_last_size_bytes` to `/var/lib/node_exporter/textfile_collector/etcd_snapshot.prom`,
which `prometheus-node-exporter` scrapes (`EtcdSnapshotStale` fires if no
snapshot succeeds within 8 hours). To ship snapshots off-node (for example to
OpenStack Swift or S3), place an executable script at
`/etc/etcd-backup-upload.sh`; `etcd-snapshot.sh` passes the `.db.gz` path as `$1`.

### Verify a snapshot restores

`etcdctl snapshot status` alone is not a restore test. Restore the snapshot into
a throwaway data directory with the version-matched `etcdutl`:

```bash
sudo bash -c '
  export ETCDCTL_API=3
  rm -rf /tmp/restore-test && mkdir -p /tmp/restore-test
  gunzip -c /var/backups/etcd/etcd-<timestamp>.db.gz > /tmp/restore-test/snap.db
  ctr -n k8s.io run --rm --net-host \
    --mount type=bind,src=/tmp/restore-test,dst=/work,options=rbind:rw \
    registry.k8s.io/etcd:3.6.8-0 restore-test \
    etcdutl snapshot restore /work/snap.db --data-dir=/work/data
  ls /work/data/member
'
```

A successful run prints `restored snapshot` and leaves `member/snap/db`. The
distro `etcdctl` 3.5 has no `snapshot restore` and no `etcdutl`, which is why the
cluster's own etcd image is used.

Restoring in place is the same command with `--data-dir=/var/lib/etcd` on a
stopped kubelet, followed by moving `/etc/kubernetes/manifests/etcd.yaml` back in.

## API server audit log

`configure-audit.sh` writes `/etc/kubernetes/audit/policy.yaml` and patches
`/etc/kubernetes/manifests/kube-apiserver.yaml`.

| Flag | Value |
|---|---|
| `--audit-policy-file` | `/etc/kubernetes/audit/policy.yaml` |
| `--audit-log-path` | `/var/log/kubernetes/audit.log` |
| `--audit-log-format` | `json` |
| `--audit-log-maxsize` | `50` (MB) |
| `--audit-log-maxbackup` | `5` |

Worst case on disk is 6 files x 50 MB, and old files rotate out.

### What is recorded

| Recorded | Skipped |
|---|---|
| Every `secrets`, `configmaps`, `serviceaccounts` access | `leases` update/patch (leader election) |
| Every RBAC change | `selfsubjectaccessreviews`, `subjectaccessreviews`, `tokenreviews` |
| Every mutating verb (`create`, `update`, `patch`, `delete`) | `/healthz`, `/livez`, `/readyz`, `/metrics`, `/version` |
| Nothing else: the default rule is `None` | routine `get`/`list`/`watch` by agents |

The default is deliberately `None`. Logging every read produced roughly 1.5 GB
per day on this cluster, almost all of it agents polling `pods`, `nodes`, and
authorization checks, which buried the events an audit trail exists for. With
reads excluded the log grows about 1 MB per minute and stays readable.

Request and response bodies are never logged. A `Secret` body in an audit log is
the same credential leak in a different file.

### The policy is read once, at startup

On first boot `configure-audit.sh` runs before `kubeadm init` and writes
`policy.yaml`, while `ClusterConfiguration` in `kubeadm-init.yaml` declares the
audit `extraArgs` and `extraVolumes` natively. That avoids a post-boot API
restart and ensures `kubeadm upgrade apply` preserves audit logging.

Editing `policy.yaml` on a running node changes nothing; the API server does not
re-read it. Re-running `configure-audit.sh` afterwards stamps
`AUDIT_POLICY_HASH` into the container `env` and lets kubelet restart the static
pod when the hash changes. Expect roughly 40 seconds of API downtime while the
pod restarts.

### What the restart costs downstream

Every API server restart makes about 14 workloads crash once: the CCM,
cert-manager and its cainjector, the Rancher and Fleet controllers, gitjob,
helmops, capi, kube-state-metrics, and cilium-operator. They hold a failed
connection to the `kubernetes` ClusterIP and exit.

They recover by themselves; the only question is how long kubelet waits before
the next attempt. Kubelet's backoff doubles up to a five minute ceiling, which
is why these pods used to sit in `CrashLoopBackOff` long after the API was
healthy and looked stuck.

The bootstrap now sets `crashLoopBackOff.maxContainerRestartPeriod: 60s` in the
KubeletConfiguration. Measured on this cluster: API down 37 seconds, all 14
workloads back with zero manual intervention after 72 seconds.

Two things to know if you change it:

- The value is read from `/var/lib/kubelet/config.yaml`, not from the
  `kubelet-config` ConfigMap. Patching the ConfigMap and restarting kubelet
  alone changes nothing; run `kubeadm upgrade node phase kubelet-config` on each
  node, then restart kubelet.
- Confirm what a node actually runs, rather than trusting the file:

```bash
kubectl get --raw /api/v1/nodes/kube-control-plane/proxy/configz \
  | jq .kubeletconfig.crashLoopBackOff
```

A 60 second cap trades a little retry pressure for a much shorter recovery. A
genuinely broken pod still backs off, just no further than a minute.

### Measured tradeoff

A pod that exits immediately, so the backoff ceiling is all that is left:

| Attempt | Gap before it |
|---|---|
| 1, 2 | 1 s |
| 3 | 15 s |
| 4 | 29 s |
| 5 | 55 s |
| 6 onward | 76 s, 73 s, 69 s, 61 s |

The gaps stop growing at about a minute. With the kubelet default they would
have kept doubling to 5 minutes, so a permanently broken pod now gets roughly
five times more retry attempts per hour. That is the whole trade: faster
recovery for a workload that was fine, more log noise and more restart churn
from one that is genuinely broken.

Nothing else changes. Backoff still resets after the container stays up, it is
still per container, and a pod that is healthy never sees it.

If a broken workload is flooding the log, raise `maxContainerRestartPeriod`
rather than removing it; a cap of 5 minutes is the kubelet default and remains
reasonable once recovery time stops mattering.

### Two ways this has broken

- **`command` versus `args`.** kubeadm writes every flag into `command` and
  leaves `args` empty. Appending the audit flags to `args` makes the container
  run the binary twice over and crash-loops the API server. The script keeps a
  single list in `command` and removes `args` entirely.
- **Mounting a directory over `/etc/kubernetes/audit`.** `kube-apiserver.yaml`
  already mounts `/etc/kubernetes`; nesting another directory mount inside it is
  fragile. The policy is mounted as a single file at
  `/etc/kubernetes/audit/policy.yaml` instead.

If the API server does not come back after a run, restore the backup the script
does not make for you; keep one by hand before the first run:

```bash
sudo cp /etc/kubernetes/manifests/kube-apiserver.yaml /root/kube-apiserver.yaml.bak
```

## Reading the log

```bash
ssh fauzan@<control-plane> 'sudo tail -f /var/log/kubernetes/audit.log' \
  | jq -c '{verb, user: .user.username, res: .objectRef.resource, name: .objectRef.name}'
```

Who deleted a Secret:

```bash
sudo grep '"verb":"delete"' /var/log/kubernetes/audit.log \
  | jq -c 'select(.objectRef.resource=="secrets") | {t: .requestReceivedTimestamp, u: .user.username, n: .objectRef.name}'
```

When the observability stack is installed, Alloy on the control plane tails
`/var/log/kubernetes/audit.log` into Loki under `{job="kube-apiserver-audit"}`
with 7-day retention (see [observability.md](observability.md)).

## What this still does not give you

- **High availability.** One control plane remains a single point of failure.
- **Off-cluster etcd storage by default.** Snapshots stay on `/var/backups/etcd`
  unless `/etc/etcd-backup-upload.sh` is configured to copy them to external
  object storage.
- **Long-term archival.** On-disk audit rotation is 300 MB and Loki keeps 7 days.
