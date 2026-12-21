#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Teardown Ephemeral Preview Environment on AWS EC2 (K3s + Helm) via AWS SSM
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib-aws.sh
source "${SCRIPT_DIR}/lib-aws.sh"

PR_NUMBER="${1:-}"
EXPLICIT_INSTANCE_ID="${2:-}"
REGION="${3:-${AWS_REGION:-ap-south-1}}"

if [ -z "${PR_NUMBER}" ] || ! [[ "${PR_NUMBER}" =~ ^[0-9]+$ ]]; then
  echo "Error: PR_NUMBER must be a valid positive integer. Received: '${PR_NUMBER}'" >&2
  exit 1
fi

INSTANCE_ID=$(resolve_ec2_instance_id "${REGION}" "${EXPLICIT_INSTANCE_ID}")

echo "============================================================"
echo "Initiating AWS Teardown for PR #${PR_NUMBER}"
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
