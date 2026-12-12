#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Deploy Ephemeral Preview Environment (AWS Cloud or Local Floci/K3d)
# ==============================================================================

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
INSTANCE_ID="${3:-${AWS_INSTANCE_ID:-i-005c9b6a5f6851ad9}}"
REGION="${4:-${AWS_REGION:-ap-south-1}}"
HOST_SUFFIX="${5:-${INGRESS_HOST_SUFFIX:-}}"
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
  HOST_SUFFIX="${HOST_SUFFIX:-${DEFAULT_LOCAL_HOST}}"
  NAMESPACE="pr-${PR_NUMBER}"
  RELEASE_NAME="pr-${PR_NUMBER}"
  LOCAL_IMAGE="ephemeral-platform:${IMAGE_TAG}"

  echo "============================================================"
  echo "Initiating LOCAL / FLOCI Ephemeral Deployment for PR #${PR_NUMBER}"
  echo "Target Cluster:   k3d-platform (Local K3s)"
  echo "Image Tag:        ${IMAGE_TAG}"
  echo "Host Suffix:      ${HOST_SUFFIX}"
  echo "============================================================"

  # 1. Build Docker image locally if needed
  echo "=== [Local] Building Docker image ${LOCAL_IMAGE} ==="
  docker build -t "${LOCAL_IMAGE}" .

  # 2. Import image directly into local k3d cluster
  if which k3d >/dev/null 2>&1 && k3d cluster list | grep -q "platform"; then
    echo "=== [Local] Importing image into k3d cluster 'platform' ==="
    k3d image import "${LOCAL_IMAGE}" -c platform
  fi

  # 3. Create or ensure namespace exists
  echo "=== [Local] Ensuring namespace ${NAMESPACE} exists ==="
  kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -

  # 4. Deploy Helm chart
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

  # 5. Verify rollout
  echo "=== [Local] Verifying Deployment Rollout ==="
  kubectl rollout status deployment/"${RELEASE_NAME}-myapp-chart" -n "${NAMESPACE}" --timeout=60s

  echo "=== [Local] Active Ingress Route ==="
  kubectl get ingress -n "${NAMESPACE}"

  echo "============================================================"
  echo "✅ Local ephemeral preview environment deployed for PR #${PR_NUMBER}!"
  echo "Preview URL: http://pr-${PR_NUMBER}.${HOST_SUFFIX}"
  echo "============================================================"
  exit 0
fi

# ==============================================================================
# AWS CLOUD MODE (Production AWS SSM & ECR Deployment)
# ==============================================================================
HOST_SUFFIX="${HOST_SUFFIX:-13.127.119.179.nip.io}"

echo "============================================================"
echo "Initiating AWS CLOUD Ephemeral Deployment for PR #${PR_NUMBER}"
echo "Target Instance:  ${INSTANCE_ID} (${REGION})"
echo "Image Tag:        ${IMAGE_TAG}"
echo "Host Suffix:      ${HOST_SUFFIX}"
echo "============================================================"

# Package chart into base64 payload to ensure EC2 gets exact repo state
CHART_PAYLOAD=$(tar -czf - -C "$(dirname "${CHART_DIR}")" "$(basename "${CHART_DIR}")" | base64 -w 0)

# Construct remote execution script
REMOTE_SCRIPT=$(cat << 'EOF'
set -euo pipefail

PR_NUMBER="__PR_NUMBER__"
IMAGE_TAG="__IMAGE_TAG__"
REGION="__REGION__"
HOST_SUFFIX="__HOST_SUFFIX__"
ECR_REGISTRY="__ECR_REGISTRY__"
CHART_PAYLOAD="__CHART_PAYLOAD__"

# Extra validation inside remote environment
if ! [[ "${PR_NUMBER}" =~ ^[0-9]+$ ]] || ! [[ "${IMAGE_TAG}" =~ ^[a-zA-Z0-9_.-]+$ ]]; then
  echo "Security validation failed for PR number or image tag." >&2
  exit 1
fi

export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
NAMESPACE="pr-${PR_NUMBER}"
RELEASE_NAME="pr-${PR_NUMBER}"
ECR_REPO="${ECR_REGISTRY}/ephemeral-platform"

echo "=== [SSM] Deploying PR #${PR_NUMBER} in namespace ${NAMESPACE} ==="

# 1. Create or ensure namespace exists
kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -

# 2. Refresh ECR imagePullSecret in the namespace
echo "=== [SSM] Refreshing ECR secret ==="
ECR_PASSWORD=$(aws ecr get-login-password --region "${REGION}")
kubectl create secret docker-registry ecr-secret \
  --namespace="${NAMESPACE}" \
  --docker-server="${ECR_REGISTRY}" \
  --docker-username=AWS \
  --docker-password="${ECR_PASSWORD}" \
  --dry-run=client -o yaml | kubectl apply -f -

# 3. Unpack chart
DEPLOY_DIR=$(mktemp -d /tmp/platform-deploy-XXXXXX)
trap 'rm -rf "${DEPLOY_DIR}"' EXIT
echo "${CHART_PAYLOAD}" | base64 -d | tar -xzf - -C "${DEPLOY_DIR}"

# 4. Helm upgrade --install
echo "=== [SSM] Running helm upgrade --install ==="
helm upgrade --install "${RELEASE_NAME}" "${DEPLOY_DIR}/myapp-chart" \
  --namespace "${NAMESPACE}" \
  --set prNumber="${PR_NUMBER}" \
  --set image.repository="${ECR_REPO}" \
  --set image.tag="${IMAGE_TAG}" \
  --set ingress.hostSuffix="${HOST_SUFFIX}" \
  --wait \
  --timeout=2m0s

# 5. Verify rollout
echo "=== [SSM] Verifying Deployment Rollout ==="
kubectl rollout status deployment/"${RELEASE_NAME}-myapp-chart" -n "${NAMESPACE}" --timeout=60s

echo "=== [SSM] Active Ingress Route ==="
kubectl get ingress -n "${NAMESPACE}"

echo "=== [SSM] Deployment Complete ==="
EOF
)

# Substitute placeholders safely
ECR_REGISTRY="357919579947.dkr.ecr.${REGION}.amazonaws.com"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__PR_NUMBER__/${PR_NUMBER}}"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__IMAGE_TAG__/${IMAGE_TAG}}"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__REGION__/${REGION}}"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__HOST_SUFFIX__/${HOST_SUFFIX}}"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__ECR_REGISTRY__/${ECR_REGISTRY}}"
REMOTE_SCRIPT="${REMOTE_SCRIPT//__CHART_PAYLOAD__/${CHART_PAYLOAD}}"

REMOTE_B64=$(echo "${REMOTE_SCRIPT}" | base64 -w 0)
SHELL_EXEC="echo \"${REMOTE_B64}\" | base64 -d | bash"

PARAMETERS_JSON=$(python3 -c '
import json, sys
print(json.dumps({"commands": [sys.argv[1]]}))
' "${SHELL_EXEC}")

echo "Sending deployment command to SSM..."

COMMAND_ID=$(aws ssm send-command \
  --instance-ids "${INSTANCE_ID}" \
  --document-name "AWS-RunShellScript" \
  --parameters "${PARAMETERS_JSON}" \
  --comment "Deploy preview for PR #${PR_NUMBER}" \
  --region "${REGION}" \
  --query "Command.CommandId" \
  --output text)

echo "SSM Command dispatched: ${COMMAND_ID}"
echo "Polling execution status..."

MAX_ATTEMPTS=40
INTERVAL=3
STATUS="Pending"

for ((i=1; i<=MAX_ATTEMPTS; i++)); do
  sleep "${INTERVAL}"
  
  INVOCATION_RAW=$(aws ssm get-command-invocation \
    --command-id "${COMMAND_ID}" \
    --instance-id "${INSTANCE_ID}" \
    --region "${REGION}" \
    --output json 2>/dev/null || echo "{}")
  
  PARSED=$(python3 -c '
import json, sys
try:
    data = json.loads(sys.argv[1])
    status = data.get("Status", "Pending")
    code = data.get("ResponseCode", -1)
    stdout = data.get("StandardOutputContent", "")
    stderr = data.get("StandardErrorContent", "")
    print(f"{status}\t{code}")
    if status in ["Success", "Failed", "Cancelled", "TimedOut"]:
        print("---STDOUT---")
        print(stdout)
        print("---STDERR---")
        print(stderr)
except Exception as e:
    print(f"Error\t-1")
' "${INVOCATION_RAW}")
  
  STATUS=$(echo "${PARSED}" | head -n 1 | cut -f 1)
  RESPONSE_CODE=$(echo "${PARSED}" | head -n 1 | cut -f 2)
  
  if [ "${STATUS}" = "Success" ] || [ "${STATUS}" = "Failed" ] || [ "${STATUS}" = "Cancelled" ] || [ "${STATUS}" = "TimedOut" ]; then
    echo "Command finished with status: ${STATUS}"
    echo "${PARSED}" | tail -n +2
    
    if [ "${STATUS}" = "Success" ] && [ "${RESPONSE_CODE}" -eq 0 ]; then
      echo "✅ Ephemeral preview environment deployed successfully for PR #${PR_NUMBER}!"
      echo "Preview URL: http://pr-${PR_NUMBER}.${HOST_SUFFIX}"
      exit 0
    else
      echo "❌ Deployment failed on remote host with response code ${RESPONSE_CODE}." >&2
      exit 1
    fi
  fi
  
  echo "Attempt ${i}/${MAX_ATTEMPTS}: Status is ${STATUS}..."
done

echo "❌ Timeout waiting for SSM command ${COMMAND_ID} to complete." >&2
exit 1
