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

echo "==> 3. Uninstalling Helm releases that mount PVCs or expose Gateway routes"
for rel in alloy loki kube-prometheus-stack; do
  if helm -n monitoring status "$rel" >/dev/null 2>&1; then
    helm -n monitoring uninstall "$rel"
  fi
done

if helm -n headlamp status headlamp >/dev/null 2>&1; then
  helm -n headlamp uninstall headlamp
fi

echo "==> 4. Deleting workload and add-on namespaces and remaining PVCs"
kubectl delete namespace wordpress headlamp monitoring --ignore-not-found --wait=true

kubectl delete pvc --all-namespaces --all --wait=true

echo "==> In-cluster OpenStack resources cleaned up."
echo "Verify 'openstack loadbalancer list' is empty before 'tofu -chdir=infra destroy'."
