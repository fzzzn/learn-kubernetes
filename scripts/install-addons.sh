#!/usr/bin/env bash
# Install pinned post-bootstrap cluster add-ons in the order required by
# docs/rebuild.md. Optional application workloads (such as WordPress) are
# deployed separately from `workloads/`.
# Usage:
#   scripts/install-addons.sh
set -euo pipefail

GATEWAY_API_VERSION="${GATEWAY_API_VERSION:-v1.6.3}"
CERT_MANAGER_VERSION="${CERT_MANAGER_VERSION:-v1.21.3}"
KUBE_PROMETHEUS_STACK_VERSION="${KUBE_PROMETHEUS_STACK_VERSION:-93.5.0}"
LOKI_VERSION="${LOKI_VERSION:-7.7.0}"
ALLOY_VERSION="${ALLOY_VERSION:-1.16.0}"
METRICS_SERVER_VERSION="${METRICS_SERVER_VERSION:-3.14.0}"
HEADLAMP_VERSION="${HEADLAMP_VERSION:-0.46.0}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "==> Ensuring Gateway API CRDs (${GATEWAY_API_VERSION})"
kubectl apply --server-side \
  -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"

echo "==> Adding Helm repositories"
helm repo add jetstack https://charts.jetstack.io
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo add grafana https://grafana.github.io/helm-charts
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/
helm repo add headlamp https://kubernetes-sigs.github.io/headlamp/
helm repo update

echo "==> Installing cert-manager (${CERT_MANAGER_VERSION})"
helm upgrade --install cert-manager jetstack/cert-manager \
  --namespace cert-manager --create-namespace \
  --version "${CERT_MANAGER_VERSION}" \
  --set crds.enabled=true \
  --set config.gatewayAPI.enabled=true \
  --wait --timeout 5m

echo "==> Installing metrics-server (${METRICS_SERVER_VERSION})"
helm upgrade --install metrics-server metrics-server/metrics-server \
  --namespace kube-system \
  --version "${METRICS_SERVER_VERSION}" \
  --values "${REPO_ROOT}/manifests/metrics-server/values.yaml" \
  --wait --timeout 5m

echo "==> Creating monitoring namespace and observability stack"
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -

helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  --namespace monitoring \
  --version "${KUBE_PROMETHEUS_STACK_VERSION}" \
  --values "${REPO_ROOT}/manifests/observability/kube-prometheus-stack-values.yaml" \
  --wait --timeout 10m

helm upgrade --install loki grafana/loki \
  --namespace monitoring \
  --version "${LOKI_VERSION}" \
  --values "${REPO_ROOT}/manifests/observability/loki-values.yaml" \
  --wait --timeout 10m

helm upgrade --install alloy grafana/alloy \
  --namespace monitoring \
  --version "${ALLOY_VERSION}" \
  --values "${REPO_ROOT}/manifests/observability/alloy-values.yaml" \
  --wait --timeout 5m

kubectl apply -f "${REPO_ROOT}/manifests/observability/dashboards/"
kubectl apply -f "${REPO_ROOT}/manifests/observability/servicemonitors.yaml"
kubectl apply -f "${REPO_ROOT}/manifests/observability/gateway.yaml"
kubectl apply -f "${REPO_ROOT}/manifests/security/network-policies.yaml"

echo "==> Installing Headlamp (${HEADLAMP_VERSION})"
helm upgrade --install headlamp headlamp/headlamp \
  --namespace headlamp --create-namespace \
  --version "${HEADLAMP_VERSION}" \
  --values "${REPO_ROOT}/manifests/headlamp/values.yaml" \
  --wait --timeout 5m
kubectl apply -f "${REPO_ROOT}/manifests/headlamp/gateway-route.yaml"

echo "==> Add-on installation complete."
echo "Gateway LoadBalancer Service:"
kubectl -n monitoring get service cilium-gateway-public
