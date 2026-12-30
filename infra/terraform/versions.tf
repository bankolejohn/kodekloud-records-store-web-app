terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0"
    }
  }

  # State is stored locally (terraform.tfstate, gitignored) to keep this lab
  # simple. In a team, use a remote backend (S3 + DynamoDB/S3 lockfile) so
  # state is shared and locked.
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = var.name
      ManagedBy = "terraform"
    }
  }
}
