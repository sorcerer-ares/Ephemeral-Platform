variable "aws_region" {
  description = "AWS deployment region"
  type        = string
  default     = "ap-south-1"
}

variable "github_repository" {
  description = "GitHub repository formatted as owner/repo"
  type        = string
  default     = "sorcerer-ares/Dev-x-Platform"
}

variable "ecr_repository_name" {
  description = "Name of the ECR repository for preview images"
  type        = string
  default     = "ephemeral-platform"
}

variable "existing_instance_id" {
  description = "Existing EC2 instance ID running K3s and SSM agent"
  type        = string
  default     = "i-005c9b6a5f6851ad9"
}
