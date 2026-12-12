#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Teardown Ephemeral Preview Environment (AWS Cloud or Local Floci/K3d)
# ==============================================================================

MODE="${DEPLOY_MODE:-cloud}"

if [ "${1:-}" = "--local" ] || [ "${1:-}" = "--floci" ]; then
  MODE="local"
  shift
elif [ "${FLOCI:-false}" = "true" ] || [ "${LOCAL:-false}" = "true" ]; then
  MODE="local"
fi

PR_NUMBER="${1:-}"
INSTANCE_ID="${2:-${AWS_INSTANCE_ID:-i-005c9b6a5f6851ad9}}"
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

  echo "✅ Local ephemeral preview environment for PR #${PR_NUMBER} has been torn down."
  exit 0
fi

# ==============================================================================
# AWS CLOUD TEARDOWN
# ==============================================================================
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
REMOTE_B64=$(echo "${REMOTE_SCRIPT}" | base64 -w 0)
SHELL_EXEC="echo \"${REMOTE_B64}\" | base64 -d | bash"

PARAMETERS_JSON=$(python3 -c '
import json, sys
print(json.dumps({"commands": [sys.argv[1]]}))
' "${SHELL_EXEC}")

echo "Sending teardown command to SSM..."

COMMAND_ID=$(aws ssm send-command \
  --instance-ids "${INSTANCE_ID}" \
  --document-name "AWS-RunShellScript" \
  --parameters "${PARAMETERS_JSON}" \
  --comment "Teardown preview for PR #${PR_NUMBER}" \
  --region "${REGION}" \
  --query "Command.CommandId" \
  --output text)

echo "SSM Command dispatched: ${COMMAND_ID}"
echo "Polling execution status..."

MAX_ATTEMPTS=30
INTERVAL=2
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
      echo "✅ Ephemeral preview environment for PR #${PR_NUMBER} has been torn down."
      exit 0
    else
      echo "❌ Teardown failed on remote host with response code ${RESPONSE_CODE}." >&2
      exit 1
    fi
  fi
  
  echo "Attempt ${i}/${MAX_ATTEMPTS}: Status is ${STATUS}..."
done

echo "❌ Timeout waiting for SSM command ${COMMAND_ID} to complete." >&2
exit 1
