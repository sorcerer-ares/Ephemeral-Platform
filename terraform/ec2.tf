# ==============================================================================
# EC2 Host, Security Group, IAM Instance Profile & K3s Bootstrap
# ==============================================================================

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109947"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-noble-24.04-amd64-server-*"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

resource "aws_security_group" "k3s_host" {
  name        = "${var.cluster_name}-sg"
  description = "Allow HTTP/HTTPS ingress to Traefik; keep SSH (22) and K8s API (6443) closed"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    description = "HTTP Ingress for Traefik"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "Optional HTTPS Ingress for Traefik"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description = "Allow outbound traffic for SSM, ECR, and OS updates"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "${var.cluster_name}-sg"
  }
}

resource "aws_iam_role" "k3s_ec2_role" {
  name        = "${var.cluster_name}-ec2-role"
  description = "IAM role for K3s preview host to register with SSM and pull from ECR"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Service = "ec2.amazonaws.com"
        }
        Action = "sts:AssumeRole"
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "k3s_ssm_core" {
  role       = aws_iam_role.k3s_ec2_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy_attachment" "k3s_ecr_readonly" {
  role       = aws_iam_role.k3s_ec2_role.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

resource "aws_iam_instance_profile" "k3s_ec2_profile" {
  name = "${var.cluster_name}-ec2-profile"
  role = aws_iam_role.k3s_ec2_role.name
}

resource "aws_instance" "k3s_host" {
  ami                         = data.aws_ami.ubuntu.id
  instance_type               = var.instance_type
  subnet_id                   = data.aws_subnets.default.ids[0]
  vpc_security_group_ids      = [aws_security_group.k3s_host.id]
  iam_instance_profile        = aws_iam_instance_profile.k3s_ec2_profile.name
  associate_public_ip_address = true

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required" # Enforce IMDSv2
    http_put_response_hop_limit = 2
  }

  root_block_device {
    volume_size           = var.root_volume_size_gb
    volume_type           = "gp3"
    encrypted             = true
    delete_on_termination = true
  }

  user_data = <<-EOF
    #!/usr/bin/env bash
    set -euxo pipefail

    apt-get update -y
    apt-get install -y curl unzip jq ca-certificates

    # Ensure AWS CLI v2 is installed for ECR token refreshes
    if ! command -v aws >/dev/null 2>&1; then
      curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o "/tmp/awscliv2.zip"
      unzip -q /tmp/awscliv2.zip -d /tmp
      /tmp/aws/install
      rm -rf /tmp/awscliv2.zip /tmp/aws
    fi

    # Install single-node K3s (includes Traefik Ingress on host port 80)
    if ! command -v k3s >/dev/null 2>&1; then
      curl -sfL https://get.k3s.io | sh -
    fi

    # Install Helm v3
    if ! command -v helm >/dev/null 2>&1; then
      curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
    fi

    # Ensure SSM agent is running
    systemctl enable snap.amazon-ssm-agent.amazon-ssm-agent.service || true
    systemctl start snap.amazon-ssm-agent.amazon-ssm-agent.service || true
  EOF

  tags = {
    Name = "${var.cluster_name}-host"
    Role = var.host_role_tag
  }
}

resource "aws_eip" "k3s_host" {
  count    = var.enable_eip ? 1 : 0
  instance = aws_instance.k3s_host.id
  domain   = "vpc"

  tags = {
    Name = "${var.cluster_name}-eip"
  }
}
