#!/usr/bin/env bash
# Install pinned post-bootstrap add-ons in the order required by docs/rebuild.md.
# Usage:
#   scripts/install-addons.sh [--with-wordpress] [--with-rancher]
set -euo pipefail

GATEWAY_API_VERSION="${GATEWAY_API_VERSION:-v1.6.3}"
CERT_MANAGER_VERSION="${CERT_MANAGER_VERSION:-v1.21.3}"
KUBE_PROMETHEUS_STACK_VERSION="${KUBE_PROMETHEUS_STACK_VERSION:-93.5.0}"
LOKI_VERSION="${LOKI_VERSION:-7.7.0}"
ALLOY_VERSION="${ALLOY_VERSION:-1.16.0}"
METRICS_SERVER_VERSION="${METRICS_SERVER_VERSION:-3.14.0}"
RANCHER_VERSION="${RANCHER_VERSION:-2.15.3}"

WITH_WORDPRESS=false
WITH_RANCHER=false
for arg in "$@"; do
  case "$arg" in
    --with-wordpress) WITH_WORDPRESS=true ;;
    --with-rancher)   WITH_RANCHER=true ;;
    *)
      echo "Unknown option: $arg" >&2
      echo "Usage: $0 [--with-wordpress] [--with-rancher]" >&2
      exit 1
      ;;
  esac
done

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "==> Ensuring Gateway API CRDs (${GATEWAY_API_VERSION})"
kubectl apply --server-side \
  -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"

echo "==> Adding Helm repositories"
helm repo add jetstack https://charts.jetstack.io
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo add grafana https://grafana.github.io/helm-charts
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/
if [ "$WITH_RANCHER" = "true" ]; then
  helm repo add rancher-stable https://releases.rancher.com/server-charts/stable
fi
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

if [ "$WITH_WORDPRESS" = "true" ]; then
  echo "==> Deploying WordPress and MariaDB"
  kubectl apply -f "${REPO_ROOT}/manifests/wordpress/wordpress.yaml"
fi

if [ "$WITH_RANCHER" = "true" ]; then
  echo "==> Installing Rancher (${RANCHER_VERSION})"
  kubectl create namespace cattle-system --dry-run=client -o yaml | kubectl apply -f -
  helm upgrade --install rancher rancher-stable/rancher \
    --namespace cattle-system \
    --version "${RANCHER_VERSION}" \
    --values "${REPO_ROOT}/manifests/rancher/values.yaml" \
    --wait --timeout 10m
  kubectl apply -f "${REPO_ROOT}/manifests/rancher/gateway-route.yaml"
fi

echo "==> Add-on installation complete."
echo "Gateway LoadBalancer Service:"
kubectl -n monitoring get service cilium-gateway-public
