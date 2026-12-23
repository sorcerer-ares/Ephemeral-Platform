variable "aws_region" {
  description = "AWS deployment region"
  type        = string
  default     = "ap-south-1"
}

variable "github_repository" {
  description = "GitHub repository formatted as owner/repo"
  type        = string
  default     = "sorcerer-ares/Ephemeral-Platform"
}

variable "ecr_repository_name" {
  description = "Name of the ECR repository for preview images"
  type        = string
  default     = "ephemeral-platform"
}

variable "cluster_name" {
  description = "Name prefix for the ephemeral preview platform resources"
  type        = string
  default     = "ephemeral-preview"
}

variable "instance_type" {
  description = "EC2 instance type for the single-node K3s preview host"
  type        = string
  default     = "t3.small"
}

variable "root_volume_size_gb" {
  description = "Root EBS volume size (GB) for the K3s host"
  type        = number
  default     = 20
}

variable "host_role_tag" {
  description = "Role tag value used by CI/CD and platformctl to dynamically discover the K3s EC2 host"
  type        = string
  default     = "ephemeral-preview-host"
}

variable "enable_eip" {
  description = "Attach an Elastic IP to keep the nip.io preview URL stable across EC2 stop/start cycles"
  type        = bool
  default     = true
}
