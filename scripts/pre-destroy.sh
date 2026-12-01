#!/usr/bin/env bash
# Clean up OpenStack-backed cluster resources (Octavia load balancers and Cinder
# volumes) in the required order before running `tofu -chdir=infra destroy`.
# See docs/rebuild.md and docs/gitops.md.
set -euo pipefail

echo "==> 1. Deleting Argo CD Applications (so selfHeal does not recreate Gateway/workloads)"
if kubectl get crd applications.argoproj.io >/dev/null 2>&1; then
  kubectl -n argocd delete applications.argoproj.io --all --ignore-not-found --wait=true
fi

echo "==> 2. Deleting Gateways before LoadBalancer Services (so Cilium does not recreate Services)"
kubectl -n monitoring delete gateway public --ignore-not-found

echo "==> 3. Deleting remaining LoadBalancer Services"
kubectl get service --all-namespaces \
  -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace} {.metadata.name}{"\n"}{end}' |
  while read -r namespace name; do
    [ -z "${namespace:-}" ] && continue
    kubectl -n "${namespace}" delete service "${name}" --ignore-not-found
  done

echo "==> 4. Stopping operators and workloads that mount PVCs"
for rel in alloy loki kube-prometheus-stack; do
  if helm -n monitoring status "$rel" >/dev/null 2>&1; then
    helm -n monitoring uninstall "$rel"
  fi
done
if helm -n headlamp status headlamp >/dev/null 2>&1; then
  helm -n headlamp uninstall headlamp
fi
kubectl -n monitoring delete deploy/kube-prometheus-stack-operator --ignore-not-found --wait=true
kubectl -n monitoring delete prometheus,alertmanager,sts,deploy,ds --all --ignore-not-found --wait=true
kubectl -n wordpress delete deploy --all --ignore-not-found --wait=true
if kubectl get crd workerpools.ate.dev >/dev/null 2>&1; then
  kubectl delete workerpools.ate.dev --all-namespaces --all --ignore-not-found --wait=true
fi
kubectl -n ax-system delete sts,deploy --all --ignore-not-found --wait=true
kubectl -n ate-system delete sts,deploy,ds --all --ignore-not-found --wait=true
if helm -n argocd status argocd >/dev/null 2>&1; then
  helm -n argocd uninstall argocd
fi

echo "==> 5. Deleting workload and add-on namespaces and remaining PVCs"
kubectl delete namespace wordpress headlamp monitoring ax-system ate-workers ate-system podcertificate-controller-system argocd --ignore-not-found --wait=true

kubectl delete pvc --all-namespaces --all --wait=true

echo "==> In-cluster OpenStack resources cleaned up."
echo "Verify 'openstack loadbalancer list' is empty before 'tofu -chdir=infra destroy'."
