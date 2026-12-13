#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Deploy Ephemeral Preview Environment (AWS Cloud or Local Floci/K3d)
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-aws.sh
source "${SCRIPT_DIR}/lib-aws.sh"

MODE="${DEPLOY_MODE:-cloud}"

# Check for --local or --floci flag
if [ "${1:-}" = "--local" ] || [ "${1:-}" = "--floci" ]; then
  MODE="local"
  shift
elif [ "${FLOCI:-false}" = "true" ] || [ "${LOCAL:-false}" = "true" ]; then
  MODE="local"
fi

PR_NUMBER="${1:-}"
IMAGE_TAG="${2:-latest}"
EXPLICIT_INSTANCE_ID="${3:-}"
REGION="${4:-${AWS_REGION:-ap-south-1}}"
EXPLICIT_HOST_SUFFIX="${5:-}"
CHART_DIR="${6:-myapp-chart}"

# Validate inputs
if [ -z "${PR_NUMBER}" ] || ! [[ "${PR_NUMBER}" =~ ^[0-9]+$ ]]; then
  echo "Error: PR_NUMBER must be a valid positive integer. Received: '${PR_NUMBER}'" >&2
  exit 1
fi

if [ -z "${IMAGE_TAG}" ] || ! [[ "${IMAGE_TAG}" =~ ^[a-zA-Z0-9_.-]+$ ]]; then
  echo "Error: IMAGE_TAG contains invalid characters. Received: '${IMAGE_TAG}'" >&2
  exit 1
fi

if [ ! -d "${CHART_DIR}" ]; then
  echo "Error: Helm chart directory '${CHART_DIR}' not found." >&2
  exit 1
fi

# ==============================================================================
# LOCAL / FLOCI MODE (Zero-Cost Local Emulation)
# ==============================================================================
if [ "${MODE}" = "local" ]; then
  DEFAULT_LOCAL_HOST="172.17.0.1.nip.io"
  HOST_SUFFIX="${EXPLICIT_HOST_SUFFIX:-${INGRESS_HOST_SUFFIX:-${DEFAULT_LOCAL_HOST}}}"
  NAMESPACE="pr-${PR_NUMBER}"
  RELEASE_NAME="pr-${PR_NUMBER}"
  LOCAL_IMAGE="ephemeral-platform:${IMAGE_TAG}"

  echo "============================================================"
  echo "Initiating LOCAL / FLOCI Ephemeral Deployment for PR #${PR_NUMBER}"
  echo "Target Cluster:   k3d-platform (Local K3s)"
  echo "Image Tag:        ${IMAGE_TAG}"
  echo "Host Suffix:      ${HOST_SUFFIX}"
  echo "============================================================"

  echo "=== [Local] Building Docker image ${LOCAL_IMAGE} ==="
  docker build -t "${LOCAL_IMAGE}" .

  if command -v k3d >/dev/null 2>&1 && k3d cluster list | grep -q "platform"; then
    echo "=== [Local] Importing image into k3d cluster 'platform' ==="
    k3d image import "${LOCAL_IMAGE}" -c platform
  fi

  echo "=== [Local] Ensuring namespace ${NAMESPACE} exists ==="
  kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -

  echo "=== [Local] Running helm upgrade --install ==="
  helm upgrade --install "${RELEASE_NAME}" "${CHART_DIR}" \
    --namespace "${NAMESPACE}" \
    --set prNumber="${PR_NUMBER}" \
    --set image.repository="ephemeral-platform" \
    --set image.tag="${IMAGE_TAG}" \
    --set image.pullPolicy="Never" \
    --set ingress.hostSuffix="${HOST_SUFFIX}" \
    --wait \
    --timeout=2m0s

  echo "=== [Local] Verifying Deployment Rollout ==="
  kubectl rollout status deployment/"${RELEASE_NAME}-myapp-chart" -n "${NAMESPACE}" --timeout=60s

  echo "=== [Local] Active Ingress Route ==="
  kubectl get ingress -n "${NAMESPACE}"

  echo "============================================================"
  echo "Local ephemeral preview environment deployed for PR #${PR_NUMBER}!"
  echo "Preview URL: http://pr-${PR_NUMBER}.${HOST_SUFFIX}"
  echo "============================================================"
  exit 0
fi

# ==============================================================================
# AWS CLOUD MODE (Production AWS SSM & ECR Deployment)
# ==============================================================================
INSTANCE_ID=$(resolve_ec2_instance_id "${REGION}" "${EXPLICIT_INSTANCE_ID}")
HOST_SUFFIX=$(resolve_host_suffix "${REGION}" "${INSTANCE_ID}" "${EXPLICIT_HOST_SUFFIX}")

if [ -n "${ECR_REGISTRY:-}" ]; then
  RESOLVED_ECR_REGISTRY="${ECR_REGISTRY}"
else
  ACCOUNT_ID=$(resolve_aws_account_id)
  RESOLVED_ECR_REGISTRY="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"
fi
RESOLVED_ECR_REPOSITORY="${ECR_REPOSITORY:-ephemeral-platform}"

echo "============================================================"
echo "Initiating AWS CLOUD Ephemeral Deployment for PR #${PR_NUMBER}"
echo "Target Instance:  ${INSTANCE_ID} (${REGION})"
echo "Image Tag:        ${IMAGE_TAG}"
echo "ECR Registry:     ${RESOLVED_ECR_REGISTRY}/${RESOLVED_ECR_REPOSITORY}"
echo "Host Suffix:      ${HOST_SUFFIX}"
echo "============================================================"

# Package chart into base64 payload to ensure EC2 gets exact repo state
CHART_PAYLOAD=$(tar -czf - -C "$(dirname "${CHART_DIR}")" "$(basename "${CHART_DIR}")" | base64 -w 0)

REMOTE_SCRIPT=$(cat << 'EOF'
set -euo pipefail

PR_NUMBER="__PR_NUMBER__"
IMAGE_TAG="__IMAGE_TAG__"
REGION="__REGION__"
HOST_SUFFIX="__HOST_SUFFIX__"
ECR_REGISTRY="__ECR_REGISTRY__"
ECR_REPOSITORY="__ECR_REPOSITORY__"
CHART_PAYLOAD="__CHART_PAYLOAD__"

if ! [[ "${PR_NUMBER}" =~ ^[0-9]+$ ]] || ! [[ "${IMAGE_TAG}" =~ ^[a-zA-Z0-9_.-]+$ ]]; then
  echo "Security validation failed for PR number or image tag." >&2
  exit 1
fi

export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
NAMESPACE="pr-${PR_NUMBER}"
RELEASE_NAME="pr-${PR_NUMBER}"
ECR_REPO="${ECR_REGISTRY}/${ECR_REPOSITORY}"

echo "=== [SSM] Deploying PR #${PR_NUMBER} in namespace ${NAMESPACE} ==="

kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -

echo "=== [SSM] Refreshing ECR secret ==="
ECR_PASSWORD=$(aws ecr get-login-password --region "${REGION}")
kubectl create secret docker-registry ecr-secret \
  --namespace="${NAMESPACE}" \
  --docker-server="${ECR_REGISTRY}" \
  --docker-username=AWS \
  --docker-password="${ECR_PASSWORD}" \
  --dry-run=client -o yaml | kubectl apply -f -

DEPLOY_DIR=$(mktemp -d /tmp/platform-deploy-XXXXXX)
trap 'rm -rf "${DEPLOY_DIR}"' EXIT
echo "${CHART_PAYLOAD}" | base64 -d | tar -xzf - -C "${DEPLOY_DIR}"

echo "=== [SSM] Running helm upgrade --install ==="
helm upgrade --install "${RELEASE_NAME}" "${DEPLOY_DIR}/myapp-chart" \
  --namespace "${NAMESPACE}" \
  --set prNumber="${PR_NUMBER}" \
  --set image.repository="${ECR_REPO}" \
  --set image.tag="${IMAGE_TAG}" \
  --set ingress.hostSuffix="${HOST_SUFFIX}" \
  --wait \
  --timeout=2m0s

echo "=== [SSM] Verifying Deployment Rollout ==="
kubectl rollout status deployment/"${RELEASE_NAME}-myapp-chart" -n "${NAMESPACE}" --timeout=60s

echo "=== [SSM] Active Ingress Route ==="
kubectl get ingress -n "${NAMESPACE}"

echo "=== [SSM] Deployment Complete ==="
EOF
)

REMOTE_SCRIPT="${REMOTE_SCRIPT//__PR_NUMBER__/${PR_NUMBER}}"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__IMAGE_TAG__/${IMAGE_TAG}}"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__REGION__/${REGION}}"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__HOST_SUFFIX__/${HOST_SUFFIX}}"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__ECR_REGISTRY__/${RESOLVED_ECR_REGISTRY}}"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__ECR_REPOSITORY__/${RESOLVED_ECR_REPOSITORY}}"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__CHART_PAYLOAD__/${CHART_PAYLOAD}}"

echo "Sending deployment command to SSM..."
dispatch_and_wait_ssm "${INSTANCE_ID}" "${REGION}" "Deploy preview for PR #${PR_NUMBER}" "${REMOTE_SCRIPT}" 40 3

echo "Ephemeral preview environment deployed successfully for PR #${PR_NUMBER}!"
echo "Preview URL: http://pr-${PR_NUMBER}.${HOST_SUFFIX}"
