#!/usr/bin/env python3
"""
platformctl - Developer Self-Service CLI for Ephemeral Preview Environments
Supports both:
  1. AWS Cloud Mode (via AWS SSM and dynamic EC2 tag discovery)
  2. Local / Floci Mode (via local k3d/K3s and Floci emulator)
"""

import argparse
import base64
import json
import os
import re
import subprocess
import sys
import time

DEFAULT_REGION = os.getenv("AWS_REGION", "ap-south-1")
DEFAULT_ROLE_TAG = os.getenv("AWS_HOST_ROLE_TAG", "ephemeral-preview-host")
DEFAULT_LOCAL_HOST = "172.17.0.1.nip.io"


def validate_pr_number(pr_number: str) -> None:
    if not re.match(r"^[0-9]+$", str(pr_number)):
        print(f"Error: PR number must be a positive integer. Got: '{pr_number}'", file=sys.stderr)
        sys.exit(1)


def validate_image_tag(tag: str) -> None:
    if not re.match(r"^[a-zA-Z0-9_.-]+$", tag):
        print(f"Error: Image tag contains invalid characters. Got: '{tag}'", file=sys.stderr)
        sys.exit(1)


def is_local_mode(args) -> bool:
    return (
        getattr(args, "local", False)
        or getattr(args, "floci", False)
        or os.getenv("FLOCI", "").lower() == "true"
        or os.getenv("LOCAL", "").lower() == "true"
    )


def resolve_instance_id(args, region: str) -> str:
    explicit = getattr(args, "instance", None) or os.getenv("AWS_INSTANCE_ID")
    if explicit:
        return explicit

    role_tag = getattr(args, "role_tag", None) or DEFAULT_ROLE_TAG
    proc = subprocess.run(
        [
            "aws", "ec2", "describe-instances",
            "--region", region,
            "--filters",
            f"Name=tag:Role,Values={role_tag}",
            "Name=instance-state-name,Values=running",
            "--query", "sort_by(Reservations[].Instances[], &LaunchTime)[-1].InstanceId",
            "--output", "text",
        ],
        capture_output=True,
        text=True,
    )
    instance_id = proc.stdout.strip()
    if proc.returncode != 0 or not instance_id or instance_id == "None":
        print(
            f"Error: No running EC2 instance found with tag Role={role_tag} in {region}. "
            "Pass --instance or set AWS_INSTANCE_ID.",
            file=sys.stderr,
        )
        sys.exit(1)
    return instance_id


def resolve_cloud_host_suffix(args, instance_id: str, region: str) -> str:
    explicit = getattr(args, "host_suffix", None) or os.getenv("INGRESS_HOST_SUFFIX")
    if explicit:
        return explicit

    proc = subprocess.run(
        [
            "aws", "ec2", "describe-instances",
            "--region", region,
            "--instance-ids", instance_id,
            "--query", "Reservations[0].Instances[0].PublicIpAddress",
            "--output", "text",
        ],
        capture_output=True,
        text=True,
    )
    public_ip = proc.stdout.strip()
    if proc.returncode != 0 or not public_ip or public_ip == "None":
        print(
            f"Error: Instance '{instance_id}' has no public IPv4 address. "
            "Pass --host-suffix or set INGRESS_HOST_SUFFIX.",
            file=sys.stderr,
        )
        sys.exit(1)
    return f"{public_ip}.nip.io"


def run_ssm_command(commands: list, instance_id: str, region: str, comment: str = "platformctl execution") -> dict:
    """Executes a command on the target EC2 node via AWS SSM and waits for completion."""
    shell_script = "\n".join(commands)
    b64_script = base64.b64encode(shell_script.encode("utf-8")).decode("utf-8")
    remote_exec = f"echo '{b64_script}' | base64 -d | bash"

    send_cmd = [
        "aws", "ssm", "send-command",
        "--instance-ids", instance_id,
        "--document-name", "AWS-RunShellScript",
        "--parameters", json.dumps({"commands": [remote_exec]}),
        "--comment", comment,
        "--region", region,
        "--query", "Command.CommandId",
        "--output", "text",
    ]

    proc = subprocess.run(send_cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        print(f"Error dispatching SSM command: {proc.stderr.strip()}", file=sys.stderr)
        sys.exit(1)

    command_id = proc.stdout.strip()

    for _ in range(40):
        time.sleep(2)
        get_cmd = [
            "aws", "ssm", "get-command-invocation",
            "--command-id", command_id,
            "--instance-id", instance_id,
            "--region", region,
            "--output", "json",
        ]
        poll_proc = subprocess.run(get_cmd, capture_output=True, text=True)
        if poll_proc.returncode != 0:
            continue

        try:
            data = json.loads(poll_proc.stdout)
            status = data.get("Status", "Pending")
            if status in ["Success", "Failed", "Cancelled", "TimedOut"]:
                return data
        except Exception:
            pass

    print(f"Timeout waiting for SSM command {command_id}.", file=sys.stderr)
    sys.exit(1)


def cmd_status(args):
    if is_local_mode(args):
        print("=== [Mode: Local / Floci] Checking Local K3s Status ===")
        if args.pr:
            validate_pr_number(args.pr)
            ns = f"pr-{args.pr}"
            subprocess.run(["kubectl", "get", "namespace", ns], check=False)
            subprocess.run(["kubectl", "get", "pods,services,ingress,resourcequota", "-n", ns])
        else:
            print("Listing all active preview ingress routes:")
            subprocess.run(["kubectl", "get", "ingress", "-A"])
        return

    region = args.region or DEFAULT_REGION
    instance_id = resolve_instance_id(args, region)

    if args.pr:
        validate_pr_number(args.pr)
        ns = f"pr-{args.pr}"
        print(f"=== [Mode: AWS Cloud] Checking Preview Status for PR #{args.pr} (Namespace: {ns}) ===")
        commands = [
            "export KUBECONFIG=/etc/rancher/k3s/k3s.yaml",
            f"kubectl get namespace {ns} || exit 0",
            f"kubectl get pods,services,ingress,resourcequota -n {ns}",
        ]
    else:
        print("=== [Mode: AWS Cloud] Listing All Active Preview Environments ===")
        commands = [
            "export KUBECONFIG=/etc/rancher/k3s/k3s.yaml",
            "kubectl get namespaces -l app.kubernetes.io/managed-by=Helm",
            "kubectl get ingress -A | grep -E 'pr-[0-9]+' || echo 'No active preview ingress routes found.'",
        ]

    res = run_ssm_command(commands, instance_id, region, comment="platformctl status")
    stdout = res.get("StandardOutputContent", "")
    stderr = res.get("StandardErrorContent", "")
    if stdout:
        print(stdout)
    if stderr:
        print(stderr, file=sys.stderr)


def cmd_deploy(args):
    validate_pr_number(args.pr)
    tag = args.image_tag or "latest"
    validate_image_tag(tag)

    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    deploy_script = os.path.join(repo_root, "scripts", "deploy-preview.sh")

    if not os.path.exists(deploy_script):
        print(f"Error: Deployment script not found at {deploy_script}", file=sys.stderr)
        sys.exit(1)

    if is_local_mode(args):
        host_suffix = args.host_suffix or os.getenv("INGRESS_HOST_SUFFIX") or DEFAULT_LOCAL_HOST
        print(f"Deploying PR #{args.pr} locally with tag '{tag}'...")
        subprocess.run([
            deploy_script,
            "--local",
            str(args.pr),
            tag,
            "local",
            "us-east-1",
            host_suffix,
        ], check=True)
    else:
        region = args.region or DEFAULT_REGION
        instance_id = resolve_instance_id(args, region)
        host_suffix = resolve_cloud_host_suffix(args, instance_id, region)
        print(f"Deploying PR #{args.pr} to AWS Cloud ({instance_id}) with tag '{tag}'...")
        subprocess.run([
            deploy_script,
            str(args.pr),
            tag,
            instance_id,
            region,
            host_suffix,
        ], check=True)


def cmd_destroy(args):
    validate_pr_number(args.pr)
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    teardown_script = os.path.join(repo_root, "scripts", "teardown-preview.sh")

    if not os.path.exists(teardown_script):
        print(f"Error: Teardown script not found at {teardown_script}", file=sys.stderr)
        sys.exit(1)

    if is_local_mode(args):
        print(f"Tearing down local preview environment for PR #{args.pr}...")
        subprocess.run([teardown_script, "--local", str(args.pr)], check=True)
    else:
        region = args.region or DEFAULT_REGION
        instance_id = resolve_instance_id(args, region)
        print(f"Tearing down cloud preview environment for PR #{args.pr} on {instance_id}...")
        subprocess.run([teardown_script, str(args.pr), instance_id, region], check=True)


def cmd_logs(args):
    validate_pr_number(args.pr)
    ns = f"pr-{args.pr}"
    tail = args.tail or 50

    if is_local_mode(args):
        print(f"Fetching local logs for PR #{args.pr} (last {tail} lines)...")
        subprocess.run(["kubectl", "logs", "-n", ns, "-l", "app.kubernetes.io/name=myapp-chart", f"--tail={tail}"])
        return

    region = args.region or DEFAULT_REGION
    instance_id = resolve_instance_id(args, region)

    commands = [
        "export KUBECONFIG=/etc/rancher/k3s/k3s.yaml",
        f"kubectl logs -n {ns} -l app.kubernetes.io/name=myapp-chart --tail={tail}",
    ]

    print(f"Fetching cloud logs for PR #{args.pr} (last {tail} lines)...")
    res = run_ssm_command(commands, instance_id, region, comment="platformctl logs")
    stdout = res.get("StandardOutputContent", "")
    stderr = res.get("StandardErrorContent", "")
    if stdout:
        print(stdout)
    if stderr:
        print(stderr, file=sys.stderr)


def cmd_url(args):
    validate_pr_number(args.pr)
    if is_local_mode(args):
        host_suffix = args.host_suffix or os.getenv("INGRESS_HOST_SUFFIX") or DEFAULT_LOCAL_HOST
    else:
        region = args.region or DEFAULT_REGION
        if args.host_suffix or os.getenv("INGRESS_HOST_SUFFIX"):
            host_suffix = args.host_suffix or os.getenv("INGRESS_HOST_SUFFIX")
        else:
            instance_id = resolve_instance_id(args, region)
            host_suffix = resolve_cloud_host_suffix(args, instance_id, region)
    print(f"http://pr-{args.pr}.{host_suffix}")


def cmd_cleanup(args):
    max_hours = args.max_hours or 24
    if is_local_mode(args):
        print(f"Scanning local cluster for preview namespaces older than {max_hours}h...")
        proc = subprocess.run(
            ["kubectl", "get", "namespaces", "-o", "jsonpath={.items[*].metadata.name}"],
            capture_output=True, text=True,
        )
        namespaces = [ns for ns in proc.stdout.split() if re.match(r"^pr-[0-9]+$", ns)]
        for ns in namespaces:
            print(f"Cleaning up {ns}...")
            subprocess.run(["helm", "uninstall", ns, "-n", ns], stderr=subprocess.DEVNULL)
            subprocess.run(["kubectl", "delete", "namespace", ns, "--wait=false"], stderr=subprocess.DEVNULL)
        print("Local cleanup complete.")
        return

    region = args.region or DEFAULT_REGION
    instance_id = resolve_instance_id(args, region)

    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    cleanup_script = os.path.join(repo_root, "scripts", "cleanup-stale-previews.sh")

    print(f"Running stale preview cleanup for environments older than {max_hours} hours...")
    subprocess.run([cleanup_script, str(max_hours), instance_id, region], check=True)


def main():
    parser = argparse.ArgumentParser(
        prog="platformctl",
        description="Paved Road Platform CLI - Developer self-service for ephemeral environments",
    )
    parser.add_argument("--local", "--floci", dest="local", action="store_true",
                        help="Target local Floci / k3d environment ($0 spend)")
    parser.add_argument("--instance", help="EC2 Instance ID running K3s (Cloud mode; auto-discovered if omitted)", default=None)
    parser.add_argument("--role-tag", help="EC2 Role tag for dynamic host discovery", default=None)
    parser.add_argument("--region", help="AWS Region", default=None)
    parser.add_argument("--host-suffix", help="Host suffix for nip.io or custom domain routing", default=None)

    subparsers = parser.add_subparsers(dest="command", help="Available subcommands")

    p_status = subparsers.add_parser("status", help="Check status of a preview environment or list all")
    p_status.add_argument("pr", nargs="?", help="Pull Request number (optional)")

    p_deploy = subparsers.add_parser("deploy", help="Deploy or update a preview environment")
    p_deploy.add_argument("pr", help="Pull Request number")
    p_deploy.add_argument("--image-tag", help="Image tag to deploy", default="latest")

    p_destroy = subparsers.add_parser("destroy", help="Tear down a preview environment")
    p_destroy.add_argument("pr", help="Pull Request number")

    p_logs = subparsers.add_parser("logs", help="Fetch container logs for a preview environment")
    p_logs.add_argument("pr", help="Pull Request number")
    p_logs.add_argument("--tail", type=int, default=50, help="Lines of logs to fetch (default: 50)")

    p_url = subparsers.add_parser("url", help="Print preview URL for a given PR")
    p_url.add_argument("pr", help="Pull Request number")

    p_cleanup = subparsers.add_parser("cleanup", help="Prune stale preview namespaces")
    p_cleanup.add_argument("--max-hours", type=int, default=24, help="Max age in hours (default: 24)")

    args = parser.parse_args()
    if not args.command:
        parser.print_help()
        sys.exit(0)

    dispatch = {
        "status": cmd_status,
        "deploy": cmd_deploy,
        "destroy": cmd_destroy,
        "logs": cmd_logs,
        "url": cmd_url,
        "cleanup": cmd_cleanup,
    }

    dispatch[args.command](args)


if __name__ == "__main__":
    main()
