output "github_actions_role_arn" {
  description = "ARN of the IAM role to configure in GitHub repository variables (AWS_ROLE_ARN)"
  value       = aws_iam_role.github_actions_deployer.arn
}

output "oidc_provider_arn" {
  description = "ARN of the GitHub Actions OIDC identity provider"
  value       = aws_iam_openid_connect_provider.github.arn
}

output "ecr_repository_url" {
  description = "URL of the private ECR repository"
  value       = aws_ecr_repository.platform.repository_url
}

output "ec2_instance_id" {
  description = "ID of the Terraform-managed EC2 instance running K3s"
  value       = aws_instance.k3s_host.id
}

output "ec2_public_ip" {
  description = "Public IPv4 address of the K3s host"
  value       = var.enable_eip ? aws_eip.k3s_host[0].public_ip : aws_instance.k3s_host.public_ip
}

output "preview_host_suffix" {
  description = "Default wildcard nip.io host suffix for preview environments"
  value       = "${var.enable_eip ? aws_eip.k3s_host[0].public_ip : aws_instance.k3s_host.public_ip}.nip.io"
}

output "host_role_tag" {
  description = "EC2 Role tag value used for dynamic host discovery"
  value       = var.host_role_tag
}
