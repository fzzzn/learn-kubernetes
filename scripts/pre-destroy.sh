#!/usr/bin/env bash
# Clean up OpenStack-backed cluster resources (Octavia load balancers and Cinder
# volumes) in the required order before running `tofu -chdir=infra destroy`.
# See docs/rebuild.md.
set -euo pipefail

echo "==> 1. Deleting Gateways before LoadBalancer Services (so Cilium does not recreate Services)"
kubectl -n monitoring delete gateway public --ignore-not-found

echo "==> 2. Deleting remaining LoadBalancer Services"
kubectl get service --all-namespaces \
  -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace} {.metadata.name}{"\n"}{end}' |
  while read -r namespace name; do
    [ -z "${namespace:-}" ] && continue
    kubectl -n "${namespace}" delete service "${name}" --ignore-not-found
  done

echo "==> 3. Uninstalling Helm releases that mount PVCs"
for rel in alloy loki kube-prometheus-stack; do
  if helm -n monitoring status "$rel" >/dev/null 2>&1; then
    helm -n monitoring uninstall "$rel"
  fi
done

if helm -n cattle-system status rancher >/dev/null 2>&1; then
  helm -n cattle-system uninstall rancher
fi

echo "==> 4. Deleting workload namespaces and remaining PVCs"
kubectl delete namespace wordpress monitoring --ignore-not-found --wait=true

cattle_ns=$(kubectl get ns -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | grep '^cattle-' || true)
if [ -n "$cattle_ns" ]; then
  # shellcheck disable=SC2086
  kubectl delete namespace $cattle_ns --ignore-not-found
fi

kubectl delete pvc --all-namespaces --all --wait=true

echo "==> In-cluster OpenStack resources cleaned up."
echo "Verify 'openstack loadbalancer list' is empty before 'tofu -chdir=infra destroy'."
