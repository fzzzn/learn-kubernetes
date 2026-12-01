#!/usr/bin/env bash
# Bootstrap Sealed Secrets and Argo CD, then apply the root App-of-Apps
# (`manifests/argocd/root-app.yaml`) so Argo CD reconciles all cluster add-ons
# and workloads in sync-wave order. See docs/gitops.md and docs/rebuild.md.
# Usage:
#   scripts/install-addons.sh
set -euo pipefail

GATEWAY_API_VERSION="${GATEWAY_API_VERSION:-v1.6.3}"
SEALED_SECRETS_VERSION="${SEALED_SECRETS_VERSION:-2.22.0}"
ARGOCD_VERSION="${ARGOCD_VERSION:-10.20.2}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SEALED_SECRETS_KEY_FILE="${SEALED_SECRETS_KEY_FILE:-${REPO_ROOT}/infra/sealed-secrets-key.yaml}"

echo "==> Ensuring Gateway API CRDs (${GATEWAY_API_VERSION})"
kubectl apply --server-side \
  -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"

echo "==> Adding Helm repositories"
helm repo add sealed-secrets https://bitnami.github.io/sealed-secrets
helm repo add argo https://argoproj.github.io/argo-helm
helm repo update

if [ -f "${SEALED_SECRETS_KEY_FILE}" ]; then
  echo "==> Restoring Sealed Secrets master key into kube-system"
  kubectl -n kube-system apply -f "${SEALED_SECRETS_KEY_FILE}"
fi

echo "==> Installing Sealed Secrets (${SEALED_SECRETS_VERSION})"
helm upgrade --install sealed-secrets-controller sealed-secrets/sealed-secrets \
  --namespace kube-system \
  --version "${SEALED_SECRETS_VERSION}" \
  --values "${REPO_ROOT}/manifests/sealed-secrets/values.yaml" \
  --wait --timeout 5m

if [ ! -f "${SEALED_SECRETS_KEY_FILE}" ]; then
  echo "==> Backing up Sealed Secrets master key to ${SEALED_SECRETS_KEY_FILE}"
  for _ in $(seq 1 15); do
    if [ -n "$(kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key=active -o name)" ]; then
      break
    fi
    sleep 2
  done
  (umask 077 && kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key=active -o yaml > "${SEALED_SECRETS_KEY_FILE}")
fi

echo "==> Installing Argo CD (${ARGOCD_VERSION})"
helm upgrade --install argocd argo/argo-cd \
  --namespace argocd --create-namespace \
  --version "${ARGOCD_VERSION}" \
  --values "${REPO_ROOT}/manifests/argocd/values.yaml" \
  --wait --timeout 5m

echo "==> Applying Argo CD root App-of-Apps"
kubectl apply -f "${REPO_ROOT}/manifests/argocd/root-app.yaml"

echo "==> GitOps bootstrap complete."
echo "Watch Argo CD reconcile add-ons and workloads:"
echo "  kubectl -n argocd get applications.argoproj.io -w"
echo "Initial Argo CD admin password:"
echo "  kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo"
