#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Teardown Ephemeral Preview Environment (AWS Cloud or Local Floci/K3d)
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-aws.sh
source "${SCRIPT_DIR}/lib-aws.sh"

MODE="${DEPLOY_MODE:-cloud}"

if [ "${1:-}" = "--local" ] || [ "${1:-}" = "--floci" ]; then
  MODE="local"
  shift
elif [ "${FLOCI:-false}" = "true" ] || [ "${LOCAL:-false}" = "true" ]; then
  MODE="local"
fi

PR_NUMBER="${1:-}"
EXPLICIT_INSTANCE_ID="${2:-}"
REGION="${3:-${AWS_REGION:-ap-south-1}}"

if [ -z "${PR_NUMBER}" ] || ! [[ "${PR_NUMBER}" =~ ^[0-9]+$ ]]; then
  echo "Error: PR_NUMBER must be a valid positive integer. Received: '${PR_NUMBER}'" >&2
  exit 1
fi

NAMESPACE="pr-${PR_NUMBER}"
RELEASE_NAME="pr-${PR_NUMBER}"

# ==============================================================================
# LOCAL / FLOCI TEARDOWN
# ==============================================================================
if [ "${MODE}" = "local" ]; then
  echo "============================================================"
  echo "Initiating LOCAL Teardown for PR #${PR_NUMBER}"
  echo "Target Namespace: ${NAMESPACE}"
  echo "============================================================"

  echo "=== [Local] Uninstalling Helm release ${RELEASE_NAME} ==="
  helm uninstall "${RELEASE_NAME}" --namespace "${NAMESPACE}" 2>/dev/null || true

  echo "=== [Local] Deleting namespace ${NAMESPACE} ==="
  kubectl delete namespace "${NAMESPACE}" --wait=false 2>/dev/null || true

  echo "Local ephemeral preview environment for PR #${PR_NUMBER} has been torn down."
  exit 0
fi

# ==============================================================================
# AWS CLOUD TEARDOWN
# ==============================================================================
INSTANCE_ID=$(resolve_ec2_instance_id "${REGION}" "${EXPLICIT_INSTANCE_ID}")

echo "============================================================"
echo "Initiating AWS CLOUD Teardown for PR #${PR_NUMBER}"
echo "Target Instance:  ${INSTANCE_ID} (${REGION})"
echo "============================================================"

REMOTE_SCRIPT=$(cat << 'EOF'
set -euo pipefail

PR_NUMBER="__PR_NUMBER__"

if ! [[ "${PR_NUMBER}" =~ ^[0-9]+$ ]]; then
  echo "Security validation failed for PR number." >&2
  exit 1
fi

export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
NAMESPACE="pr-${PR_NUMBER}"
RELEASE_NAME="pr-${PR_NUMBER}"

echo "=== [SSM] Tearing down release ${RELEASE_NAME} in namespace ${NAMESPACE} ==="
helm uninstall "${RELEASE_NAME}" --namespace "${NAMESPACE}" 2>/dev/null || true

echo "=== [SSM] Deleting namespace ${NAMESPACE} ==="
kubectl delete namespace "${NAMESPACE}" --wait=false 2>/dev/null || true

echo "=== [SSM] Teardown Complete ==="
EOF
)

REMOTE_SCRIPT="${REMOTE_SCRIPT//__PR_NUMBER__/${PR_NUMBER}}"

echo "Sending teardown command to SSM..."
dispatch_and_wait_ssm "${INSTANCE_ID}" "${REGION}" "Teardown preview for PR #${PR_NUMBER}" "${REMOTE_SCRIPT}" 30 2

echo "Ephemeral preview environment for PR #${PR_NUMBER} has been torn down."
