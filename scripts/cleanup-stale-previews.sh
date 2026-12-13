#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Cleanup Stale Preview Namespaces on K3s via AWS SSM (or Local Mode)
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

MAX_HOURS="${1:-24}"
EXPLICIT_INSTANCE_ID="${2:-}"
REGION="${3:-${AWS_REGION:-ap-south-1}}"

if ! [[ "${MAX_HOURS}" =~ ^[0-9]+$ ]]; then
  echo "Error: MAX_HOURS must be a positive integer. Received: '${MAX_HOURS}'" >&2
  exit 1
fi

CLEANUP_BODY=$(cat << 'EOF'
set -euo pipefail

MAX_HOURS="__MAX_HOURS__"
CUTOFF_SEC=$((MAX_HOURS * 3600))
NOW_SEC=$(date +%s)

echo "=== Scanning for preview namespaces (pr-*) ==="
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
    echo "Namespace '${NS}' is older than ${MAX_HOURS}h. Tearing down..."
    RELEASE_NAME="${NS}"
    helm uninstall "${RELEASE_NAME}" -n "${NS}" 2>/dev/null || true
    kubectl delete namespace "${NS}" --wait=false 2>/dev/null || true
    echo "Cleaned up stale namespace: ${NS}"
  else
    echo "Namespace '${NS}' is active and within retention period (${AGE_HOURS}h <= ${MAX_HOURS}h)."
  fi
done <<< "${NAMESPACES}"

echo "=== Stale cleanup completed ==="
EOF
)

CLEANUP_BODY="${CLEANUP_BODY//__MAX_HOURS__/${MAX_HOURS}}"

if [ "${MODE}" = "local" ]; then
  echo "============================================================"
  echo "Cleaning up LOCAL stale preview environments older than ${MAX_HOURS} hours"
  echo "============================================================"
  bash -c "${CLEANUP_BODY}"
  exit 0
fi

INSTANCE_ID=$(resolve_ec2_instance_id "${REGION}" "${EXPLICIT_INSTANCE_ID}")

echo "============================================================"
echo "Cleaning up stale preview environments older than ${MAX_HOURS} hours"
echo "Target Instance: ${INSTANCE_ID} (${REGION})"
echo "============================================================"

REMOTE_SCRIPT="export KUBECONFIG=/etc/rancher/k3s/k3s.yaml"$'\n'"${CLEANUP_BODY}"
dispatch_and_wait_ssm "${INSTANCE_ID}" "${REGION}" "Cleanup stale preview environments" "${REMOTE_SCRIPT}" 30 2
