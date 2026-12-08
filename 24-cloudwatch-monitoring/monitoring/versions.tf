# Lesson 24, stack 1 of 2: one EC2 server watched by CloudWatch, alarms
# that e-mail you, anomaly detection, CI/CD metrics.
# Local state on purpose: a short-lived lab, `terraform destroy` at the end.
terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = {
      Project = "ostad-lesson-24"
    }
  }
}
