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
  description = "ID of the target EC2 instance running K3s"
  value       = var.existing_instance_id
}
