#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Cleanup Stale Preview Namespaces on K3s via AWS SSM
# ==============================================================================

MAX_HOURS="${1:-24}"
INSTANCE_ID="${2:-${AWS_INSTANCE_ID:-i-005c9b6a5f6851ad9}}"
REGION="${3:-${AWS_REGION:-ap-south-1}}"

echo "============================================================"
echo "Cleaning up stale preview environments older than ${MAX_HOURS} hours"
echo "Target Instance: ${INSTANCE_ID} (${REGION})"
echo "============================================================"

REMOTE_SCRIPT=$(cat << 'EOF'
set -euo pipefail
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml

MAX_HOURS="__MAX_HOURS__"
CUTOFF_SEC=$((MAX_HOURS * 3600))
NOW_SEC=$(date +%s)

echo "=== [SSM] Scanning for preview namespaces (pr-*) ==="
NAMESPACES=$(kubectl get namespaces -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.creationTimestamp}{"\n"}{end}' | grep '^pr-[0-9]' || true)

if [ -z "${NAMESPACES}" ]; then
  echo "No preview namespaces found."
  exit 0
fi

while read -r NS CREATED; do
  [ -z "${NS}" ] && continue
  
  CREATED_SEC=$(date -d "${CREATED}" +%s 2>/dev/null || date -jf "%Y-%m-%dT%H:%M:%SZ" "${CREATED}" +%s 2>/dev/null || echo 0)
  AGE_SEC=$((NOW_SEC - CREATED_SEC))
  AGE_HOURS=$((AGE_SEC / 3600))
  
  echo "Checking namespace '${NS}' (Age: ${AGE_HOURS}h, Created: ${CREATED})..."
  
  if [ "${AGE_SEC}" -gt "${CUTOFF_SEC}" ]; then
    echo "🚨 Namespace '${NS}' is older than ${MAX_HOURS}h. Tearing down..."
    RELEASE_NAME="${NS}"
    helm uninstall "${RELEASE_NAME}" -n "${NS}" 2>/dev/null || true
    kubectl delete namespace "${NS}" --wait=false 2>/dev/null || true
    echo "Cleaned up stale namespace: ${NS}"
  else
    echo "Namespace '${NS}' is active and within retention period (${AGE_HOURS}h < ${MAX_HOURS}h)."
  fi
done <<< "${NAMESPACES}"

echo "=== [SSM] Stale cleanup completed ==="
EOF
)

REMOTE_SCRIPT="${REMOTE_SCRIPT//__MAX_HOURS__/${MAX_HOURS}}"
REMOTE_B64=$(echo "${REMOTE_SCRIPT}" | base64 -w 0)
SHELL_EXEC="echo \"${REMOTE_B64}\" | base64 -d | bash"

PARAMETERS_JSON=$(python3 -c '
import json, sys
print(json.dumps({"commands": [sys.argv[1]]}))
' "${SHELL_EXEC}")

COMMAND_ID=$(aws ssm send-command \
  --instance-ids "${INSTANCE_ID}" \
  --document-name "AWS-RunShellScript" \
  --parameters "${PARAMETERS_JSON}" \
  --comment "Cleanup stale preview environments" \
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
  
  if [ "${STATUS}" = "Success" ] || [ "${STATUS}" = "Failed" ] || [ "${STATUS}" = "Cancelled" ] || [ "${STATUS}" = "TimedOut" ]; then
    echo "Command finished with status: ${STATUS}"
    echo "${PARSED}" | tail -n +2
    exit 0
  fi
done

echo "Timeout waiting for cleanup command." >&2
exit 1
