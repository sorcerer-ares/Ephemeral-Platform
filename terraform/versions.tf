terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }

  # Uncomment after creating S3 state bucket and DynamoDB lock table
  # backend "s3" {
  #   bucket         = "ephemeral-platform-tfstate-<YOUR_AWS_ACCOUNT_ID>"
  #   key            = "platform/terraform.tfstate"
  #   region         = "ap-south-1"
  #   dynamodb_table = "ephemeral-platform-tflocks"
  #   encrypt        = true
  # }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = "EphemeralPreviewPlatform"
      ManagedBy   = "Terraform"
      Environment = "MVP"
    }
  }
}
