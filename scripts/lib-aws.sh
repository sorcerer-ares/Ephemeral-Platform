#!/usr/bin/env bash
# Shared AWS discovery and SSM dispatch helpers for ephemeral-platform scripts.

DEFAULT_HOST_ROLE_TAG="${AWS_HOST_ROLE_TAG:-ephemeral-preview-host}"

resolve_aws_account_id() {
  if [ -n "${AWS_ACCOUNT_ID:-}" ]; then
    echo "${AWS_ACCOUNT_ID}"
    return 0
  fi

  local account_id
  account_id=$(aws sts get-caller-identity --query "Account" --output text 2>/dev/null || true)
  if [ -z "${account_id}" ] || [ "${account_id}" = "None" ]; then
    echo "Error: Unable to determine AWS Account ID via 'aws sts get-caller-identity'." >&2
    return 1
  fi
  echo "${account_id}"
}

resolve_ec2_instance_id() {
  local region="$1"
  local explicit_id="${2:-${AWS_INSTANCE_ID:-}}"
  local role_tag="${AWS_HOST_ROLE_TAG:-${DEFAULT_HOST_ROLE_TAG}}"

  if [ -n "${explicit_id}" ]; then
    echo "${explicit_id}"
    return 0
  fi

  local instance_id
  instance_id=$(aws ec2 describe-instances \
    --region "${region}" \
    --filters \
      "Name=tag:Role,Values=${role_tag}" \
      "Name=instance-state-name,Values=running" \
    --query "sort_by(Reservations[].Instances[], &LaunchTime)[-1].InstanceId" \
    --output text 2>/dev/null || true)

  if [ -z "${instance_id}" ] || [ "${instance_id}" = "None" ]; then
    echo "Error: No running EC2 instance found with tag Role=${role_tag} in ${region}. Set AWS_INSTANCE_ID or pass it explicitly." >&2
    return 1
  fi
  echo "${instance_id}"
}

resolve_host_suffix() {
  local region="$1"
  local instance_id="$2"
  local explicit_suffix="${3:-${INGRESS_HOST_SUFFIX:-}}"

  if [ -n "${explicit_suffix}" ]; then
    echo "${explicit_suffix}"
    return 0
  fi

  local public_ip
  public_ip=$(aws ec2 describe-instances \
    --region "${region}" \
    --instance-ids "${instance_id}" \
    --query "Reservations[0].Instances[0].PublicIpAddress" \
    --output text 2>/dev/null || true)

  if [ -z "${public_ip}" ] || [ "${public_ip}" = "None" ]; then
    echo "Error: Instance '${instance_id}' has no public IPv4 address. Set INGRESS_HOST_SUFFIX explicitly." >&2
    return 1
  fi
  echo "${public_ip}.nip.io"
}

dispatch_and_wait_ssm() {
  local instance_id="$1"
  local region="$2"
  local comment="$3"
  local remote_script="$4"
  local max_attempts="${5:-30}"
  local interval="${6:-2}"

  local remote_b64 shell_exec parameters_json command_id
  remote_b64=$(printf '%s' "${remote_script}" | base64 -w 0)
  shell_exec="echo \"${remote_b64}\" | base64 -d | bash"

  parameters_json=$(python3 -c '
import json, sys
print(json.dumps({"commands": [sys.argv[1]]}))
' "${shell_exec}")

  command_id=$(aws ssm send-command \
    --instance-ids "${instance_id}" \
    --document-name "AWS-RunShellScript" \
    --parameters "${parameters_json}" \
    --comment "${comment}" \
    --region "${region}" \
    --query "Command.CommandId" \
    --output text)

  echo "SSM Command dispatched: ${command_id}"
  echo "Polling execution status..."

  local i invocation_raw parsed status response_code
  for ((i=1; i<=max_attempts; i++)); do
    sleep "${interval}"

    invocation_raw=$(aws ssm get-command-invocation \
      --command-id "${command_id}" \
      --instance-id "${instance_id}" \
      --region "${region}" \
      --output json 2>/dev/null || echo "{}")

    parsed=$(python3 -c '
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
except Exception:
    print("Error\t-1")
' "${invocation_raw}")

    status=$(echo "${parsed}" | head -n 1 | cut -f 1)
    response_code=$(echo "${parsed}" | head -n 1 | cut -f 2)

    if [ "${status}" = "Success" ] || [ "${status}" = "Failed" ] || [ "${status}" = "Cancelled" ] || [ "${status}" = "TimedOut" ]; then
      echo "Command finished with status: ${status}"
      echo "${parsed}" | tail -n +2

      if [ "${status}" = "Success" ] && [ "${response_code}" -eq 0 ]; then
        return 0
      else
        echo "Error: Remote command failed with response code ${response_code}." >&2
        return 1
      fi
    fi

    echo "Attempt ${i}/${max_attempts}: Status is ${status}..."
  done

  echo "Error: Timeout waiting for SSM command ${command_id} to complete." >&2
  return 1
}
