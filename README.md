# AWS-Native Paved Road Ephemeral Preview Platform

A production-grade, cost-optimized **Internal Developer Platform (IDP) MVP** that automatically provisions isolated, ephemeral Kubernetes preview environments for every Pull Request.

---

## Architecture Overview

The platform uses a single-node **K3s** cluster on an AWS EC2 instance. All deployments are triggered from **GitHub Actions** via **AWS Systems Manager (SSM)** using **GitHub OIDC** for passwordless authentication. Container images are stored in a private **Amazon ECR** repository, and HTTP traffic is dynamically routed to each PR environment using **Traefik Ingress** and wildcard DNS (`nip.io`).

```
                              +---------------------------------------+
                              |         GitHub Cloud Platform         |
                              |                                       |
                              |   Pull Request Event (Open / Sync)    |
                              +-------------------+-------------------+
                                                  |
                                                  v
                              +---------------------------------------+
                              |      GitHub Actions CI/CD Runner      |
                              |                                       |
                              | 1. AssumeRoleWithWebIdentity (OIDC)   |
                              | 2. Build & Push Docker Image to ECR   |
                              | 3. Send SSM Command (deploy-preview)  |
                              +--------+--------------------+---------+
                                       |                    |
        +------------------------------+                    +------------------------------+
        |                                                                                  |
        v                                                                                  v
+-----------------------+                                                      +-----------------------+
|   AWS IAM & OIDC      |                                                      |      Amazon ECR       |
|                       |                                                      |                       |
| OIDC Provider         |                                                      | Private Repository    |
| Deployer Role         |                                                      | Lifecycle Cleanup     |
+-----------------------+                                                      +-----------+-----------+
                                                                                           |
                                        +--------------------------------------------------+
                                        | (ECR login token via EC2 IAM Instance Profile)
                                        v
+--------------------------------------------------------------------------------------------------+
| AWS EC2 Instance (Terraform-managed, tagged Role=ephemeral-preview-host)                         |
| Elastic IP: <EC2_PUBLIC_IP> | Security Group: Port 80/443 Open, Port 6443 Closed, Port 22 Closed |
|                                                                                                  |
|   +------------------------------------------------------------------------------------------+   |
|   | AWS Systems Manager (SSM) Agent                                                          |   |
|   | Receives run-shell-script commands without open SSH ports                                |   |
|   +---------------------------------------------+--------------------------------------------+   |
|                                                 |                                                |
|                                                 v                                                |
|   +------------------------------------------------------------------------------------------+   |
|   | Single-Node K3s Cluster (bootstrapped via cloud-init user_data)                          |   |
|   | Control Plane listening locally (127.0.0.1:6443)                                         |   |
|   |                                                                                          |   |
|   |   +----------------------------------------------------------------------------------+   |   |
|   |   | Traefik Ingress Controller (HostPort 80)                                         |   |   |
|   |   +-------------------+------------------------------------------+-------------------+   |   |
|   |                       |                                          |                       |   |
|   |                       v                                          v                       |   |
|   |         +---------------------------+              +---------------------------+         |   |
|   |         | Namespace: pr-101         |              | Namespace: pr-102         |         |   |
|   |         |                           |              |                           |         |   |
|   |         | * ResourceQuota (500m/1G) |              | * ResourceQuota (500m/1G) |         |   |
|   |         | * LimitRange              |              | * LimitRange              |         |   |
|   |         | * App Pods (Nginx)        |              | * App Pods (Nginx)        |         |   |
|   |         | * Ingress:                |              | * Ingress:                |         |   |
|   |         |   pr-101.<IP>.nip.io      |              |   pr-102.<IP>.nip.io      |         |   |
|   |         +---------------------------+              +---------------------------+         |   |
|   +------------------------------------------------------------------------------------------+   |
+--------------------------------------------------------------------------------------------------+
                                            ^
                                            | (HTTP Port 80)
                                            |
                                  Developer / Reviewer Browser
```

---

## Security Boundaries & Design Principles

1. **Zero Public Kubernetes API**:
   - Port `6443` is **blocked** in the EC2 security group. K3s is only accessible locally on the instance (`127.0.0.1:6443`).
2. **Zero SSH Access**:
   - Port `22` is **not required**. All administration and deployment commands execute through AWS Systems Manager (SSM) Run Command.
3. **Zero Static AWS Credentials**:
   - GitHub Actions authenticates via AWS IAM OpenID Connect (OIDC) using short-lived tokens. No long-lived `AWS_ACCESS_KEY_ID` or `AWS_SECRET_ACCESS_KEY` exist in GitHub Secrets.
4. **Fork Pull Request Protection**:
   - Workflows restrict PRs from fork repositories from triggering AWS OIDC credentials or deployments, protecting against untrusted code execution.
5. **Input Sanitization**:
   - All PR numbers and image tags are validated against strict regex (`^[0-9]+$` and `^[a-zA-Z0-9_.-]+$`) prior to executing any shell scripts or SSM commands to eliminate command injection.
6. **Multi-Tenant Resource Limits**:
   - Each preview namespace automatically enforces a `ResourceQuota` (CPU/Memory requests, limits, and pod count) and a `LimitRange`.
7. **Cost Minimization**:
   - No EKS cluster fees (~$73/mo saved).
   - No NAT Gateway fees (~$32.40/mo saved).
   - No Application Load Balancer fees (~$16/mo saved). Traefik binds directly to the instance on port 80.
   - Dynamic DNS via `nip.io` eliminates Route 53 domain charges.
   - ECR Lifecycle policies automatically delete untagged images and purge preview tags older than 30 revisions.

---

## Repository Structure

```
.
├── .github/
│   └── workflows/
│       ├── preview-environment.yml    # PR lifecycle workflow (deploy on open/sync, teardown on close)
│       └── cleanup-stale.yml          # Scheduled nightly workflow to prune stale PR namespaces
├── bin/
│   └── platformctl                    # Symlink wrapper for developer self-service CLI
├── cli/
│   ├── platformctl.py                 # Developer self-service CLI (status, deploy, destroy, logs, url)
│   ├── requirements.txt               # Optional python dependencies (boto3)
│   └── setup.py                       # CLI package setup
├── html/
│   └── index.html                     # Application preview landing page
├── myapp-chart/                       # Production-hardened Helm chart
│   ├── Chart.yaml
│   ├── values.yaml                    # Parameterized ECR repository, resources, and nip.io host
│   └── templates/
│       ├── deployment.yaml            # Deployment with imagePullSecrets and resource bounds
│       ├── ingress.yaml               # Traefik Ingress rule for pr-<PR_NUM>.<IP>.nip.io
│       ├── limitrange.yaml            # Default container request/limit boundaries
│       ├── resourcequota.yaml         # Namespace resource caps
│       ├── service.yaml
│       └── serviceaccount.yaml
├── scripts/
│   ├── lib-aws.sh                     # Shared AWS account, EC2 tag discovery, and SSM helpers
│   ├── deploy-preview.sh              # Dispatches SSM command to deploy PR via Helm
│   ├── teardown-preview.sh            # Dispatches SSM command to teardown release & namespace
│   └── cleanup-stale-previews.sh      # Scans and deletes abandoned PR namespaces (>24h)
├── terraform/
│   ├── versions.tf                    # AWS Provider & optional S3 backend configuration
│   ├── variables.tf                   # Input variables with sensible defaults
│   ├── ec2.tf                         # EC2 host, Elastic IP, SG, IAM profile, and K3s user_data
│   ├── iam_oidc.tf                    # GitHub OIDC provider, IAM role, and least-privilege policy
│   ├── ecr.tf                         # Private ECR repository with automated lifecycle purge
│   ├── outputs.tf                     # Outputs for role ARN, registry URL, instance ID, and host suffix
│   └── terraform.tfvars.example       # Example variable overrides
├── Dockerfile                         # Container build definition for preview application
└── README.md                          # Platform documentation
```

---

## Architecture Decisions & Trade-Offs

* **K3s on EC2 vs. Amazon EKS**: Chosen deliberately as a cost-optimized IDP MVP—single-node K3s eliminates the ~$73/mo EKS control plane, ~$16/mo ALB, and ~$32/mo NAT Gateway while still running standard Kubernetes + Helm (`myapp-chart/`). Because preview environments are disposable and stateless, a single EC2 host is acceptable here and fully reproducible via `terraform apply` if terminated. Migrating to EKS for Multi-AZ HA only requires pointing the Helm deployment step at an EKS cluster.
* **AWS SSM vs. SSH / Public KubeAPI**: Keeps ports `22` and `6443` closed to the internet and scopes `ssm:SendCommand` in IAM directly to the Terraform-managed EC2 instance.
* **`nip.io` Wildcard DNS vs. Route 53 + TLS**: `nip.io` resolves `pr-<PR>.<EC2_IP>.nip.io` directly to `<EC2_IP>` with zero domain/Route 53 cost for HTTP previews. For production HTTPS with custom domains, swap `INGRESS_HOST_SUFFIX` to a Route 53 wildcard zone (`*.preview.example.com`) + cert-manager.
* **Zero Hardcoded IDs**: Account ID, ECR registry URL, EC2 instance ID, and public IP are dynamically resolved via AWS STS, ECR login outputs, and EC2 tag discovery (`Role=ephemeral-preview-host`).

---

## Setup & Deployment Guide

### 1. Provision Infrastructure via Terraform

Navigate to `terraform/`, optionally copy `terraform.tfvars.example` to `terraform.tfvars`, and apply the configuration to provision the GitHub OIDC provider, IAM role, private ECR repository, Security Group, Elastic IP, and K3s-bootstrapped EC2 host:

```bash
cd terraform
terraform init
terraform apply
```

Key outputs:
* `github_actions_role_arn`: IAM role ARN for GitHub Actions OIDC
* `ecr_repository_url`: Private ECR repository URL
* `ec2_instance_id`: ID of the K3s EC2 host
* `preview_host_suffix`: Wildcard `<EC2_PUBLIC_IP>.nip.io` host suffix

### 2. Configure GitHub Repository Settings

In your GitHub repository (`Settings` -> `Secrets and variables` -> `Actions` -> `Variables` tab), configure:

| Variable Name | Required | Description |
|---|---|---|
| `AWS_ROLE_ARN` | Yes | Output `github_actions_role_arn` from Terraform |
| `AWS_REGION` | No (default `ap-south-1`) | Target AWS region |
| `AWS_HOST_ROLE_TAG` | No (default `ephemeral-preview-host`) | EC2 `Role` tag used for dynamic instance discovery |
| `AWS_INSTANCE_ID` | No | Optional explicit EC2 instance ID override |
| `INGRESS_HOST_SUFFIX` | No | Optional custom domain override (defaults to `<EC2_PUBLIC_IP>.nip.io`) |

*(No static AWS access keys are needed).*

### 3. Security Group Posture (Managed by `terraform/ec2.tf`)

* **Inbound Rules**:
  * TCP Port `80` from `0.0.0.0/0` (HTTP Ingress for Traefik)
  * TCP Port `443` from `0.0.0.0/0` (Optional HTTPS)
  * TCP Port `6443`: **CLOSED** (Never expose Kubernetes API)
  * TCP Port `22`: **CLOSED** (No SSH required)
* **Outbound Rules**:
  * All traffic to `0.0.0.0/0` (For SSM, ECR, and package downloads)

---

## Developer Self-Service CLI (`platformctl`)

The repository includes a Python-based developer CLI located at `bin/platformctl` (or `cli/platformctl.py`) that operates using AWS SSM:

### Common Commands

```bash
# Print help
./bin/platformctl --help

# Get preview URL for a PR
./bin/platformctl url 42
# Output: http://pr-42.<EC2_PUBLIC_IP>.nip.io

# Inspect status of all active preview environments
./bin/platformctl status

# Inspect status of a specific PR preview
./bin/platformctl status 42

# Deploy or update a preview environment manually
./bin/platformctl deploy 42 --image-tag test

# View recent container logs for a PR preview
./bin/platformctl logs 42 --tail 50

# Tear down a preview environment manually
./bin/platformctl destroy 42

# Prune stale preview environments older than 24 hours
./bin/platformctl cleanup --max-hours 24
```

---

## CI/CD Workflow Lifecycle

### When a Pull Request is Opened or Updated:
1. GitHub Actions detects the event and validates the PR number and commit SHA.
2. Checks if the PR is from a fork. If it is a fork, privileged AWS deployment is safely skipped.
3. Assumes `github-actions-preview-deployer` via GitHub OIDC.
4. Logs into Amazon ECR, builds `Dockerfile`, and pushes `ephemeral-platform:pr-<PR_NUM>-<SHA>`.
5. Executes `./scripts/deploy-preview.sh`:
   - Packages `myapp-chart/` into a base64 payload.
   - Dispatches an SSM command to the EC2 instance.
   - Refreshes a short-lived `ecr-secret` in the PR's namespace.
   - Runs `helm upgrade --install pr-<PR_NUM> ...`.
   - Verifies deployment rollout.
6. Posts an active status comment on the PR containing the live URL (`http://pr-<PR_NUM>.<EC2_PUBLIC_IP>.nip.io`).
7. **Failure Handling**: If any deployment step fails, a failure notification is posted to the PR directing developers to the workflow run logs.

### When a Pull Request is Closed:
1. GitHub Actions detects `action == 'closed'`.
2. Assumes AWS role via OIDC.
3. Executes `./scripts/teardown-preview.sh`:
   - Uninstalls the Helm release `pr-<PR_NUM>`.
   - Deletes the namespace `pr-<PR_NUM>`.
4. Posts confirmation on the PR that all resources have been freed.

---

## Stale Preview Cleanup

1. **Automated Scheduled Cleanup**:
   - The workflow [`.github/workflows/cleanup-stale.yml`](.github/workflows/cleanup-stale.yml) runs every night at 02:00 UTC.
   - It queries all namespaces matching `pr-*`, checks their creation timestamp, and uninstalls releases older than 24 hours.
2. **Manual Cleanup**:
   - Trigger the workflow manually via GitHub Actions **Run workflow** button with a custom `max_hours` threshold.
   - Or run locally:
     ```bash
     ./bin/platformctl cleanup --max-hours 12
     ```

---

## End-to-End Verification Procedure

To test the entire workflow end-to-end:

1. **Create a Test Branch & PR**:
   ```bash
   git checkout -b feature/test-preview-1
   # Make a visible change in html/index.html
   git commit -am "test: update preview landing page"
   git push origin feature/test-preview-1
   ```
2. Open a Pull Request on GitHub against `main`.
3. Verify that the GitHub Actions workflow triggers, builds the image, dispatches the SSM command, and comments the preview URL on the PR.
4. Open the preview URL in your browser:
   ```
   http://pr-<PR_NUMBER>.<EC2_PUBLIC_IP>.nip.io
   ```
5. Close the Pull Request on GitHub and confirm that the teardown job uninstalls the Helm release and deletes the namespace.
