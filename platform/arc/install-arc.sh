#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export KUBECONFIG="${KUBECONFIG:-${ROOT_DIR}/.kube/config}"

ARC_CHART_VERSION="${ARC_CHART_VERSION:-0.15.1}"
GITHUB_OWNER="${GITHUB_OWNER:-iamywl}"
ARC_REPOS="${ARC_REPOS:-vol1_Infra K_startup NOVELER}"
ARC_SYSTEMS_NS="${ARC_SYSTEMS_NS:-arc-systems}"
ARC_RUNNERS_NS="${ARC_RUNNERS_NS:-arc-runners}"
ARC_SECRET_NAME="${ARC_SECRET_NAME:-github-arc-pat}"

if [[ ! -f "${KUBECONFIG}" ]]; then
  echo "[arc] ERROR: KUBECONFIG not found at ${KUBECONFIG}" >&2
  exit 1
fi

TOKEN="${GITHUB_TOKEN:-}"
if [[ -z "${TOKEN}" ]] && command -v gh >/dev/null 2>&1; then
  TOKEN="$(gh auth token 2>/dev/null || true)"
fi

if [[ -z "${TOKEN}" ]]; then
  echo "[arc] ERROR: Set GITHUB_TOKEN or authenticate with 'gh auth login' first." >&2
  exit 1
fi

echo "[arc] Ensuring namespaces (${ARC_SYSTEMS_NS}, ${ARC_RUNNERS_NS})..."
kubectl create namespace "${ARC_SYSTEMS_NS}" --dry-run=client -o yaml | kubectl apply -f -
kubectl create namespace "${ARC_RUNNERS_NS}" --dry-run=client -o yaml | kubectl apply -f -

echo "[arc] Upserting Kubernetes secret ${ARC_RUNNERS_NS}/${ARC_SECRET_NAME}..."
kubectl -n "${ARC_RUNNERS_NS}" create secret generic "${ARC_SECRET_NAME}" \
  --from-literal="github_token=${TOKEN}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
unset TOKEN GITHUB_TOKEN

echo "[arc] Installing gha-runner-scale-set-controller (${ARC_CHART_VERSION}) into ${ARC_SYSTEMS_NS}..."
helm upgrade --install arc \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller \
  --version "${ARC_CHART_VERSION}" \
  -n "${ARC_SYSTEMS_NS}" \
  -f "${ROOT_DIR}/platform/arc/controller-values.yaml" \
  --wait --timeout 5m

CONTROLLER_SA="$(kubectl -n "${ARC_SYSTEMS_NS}" get sa -l app.kubernetes.io/instance=arc -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
if [[ -z "${CONTROLLER_SA}" ]]; then
  CONTROLLER_SA="arc-gha-rs-controller"
fi
echo "[arc] Controller ServiceAccount: ${ARC_SYSTEMS_NS}/${CONTROLLER_SA}"

for repo in ${ARC_REPOS}; do
  release_name="arc-$(printf '%s' "${repo}" | tr '[:upper:]_' '[:lower:]-')"
  echo "[arc] Installing runner scale set '${release_name}' -> https://github.com/${GITHUB_OWNER}/${repo}..."
  helm upgrade --install "${release_name}" \
    oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set \
    --version "${ARC_CHART_VERSION}" \
    -n "${ARC_RUNNERS_NS}" \
    -f "${ROOT_DIR}/platform/arc/runner-scale-set-values.yaml" \
    --set "githubConfigUrl=https://github.com/${GITHUB_OWNER}/${repo}" \
    --set "runnerScaleSetName=${release_name}" \
    --set "controllerServiceAccount.namespace=${ARC_SYSTEMS_NS}" \
    --set "controllerServiceAccount.name=${CONTROLLER_SA}" \
    --wait --timeout 5m
done

echo "[arc] Deployment complete. Current ARC status:"
kubectl -n "${ARC_SYSTEMS_NS}" get pods
kubectl -n "${ARC_RUNNERS_NS}" get pods,autoscalingrunnersets
