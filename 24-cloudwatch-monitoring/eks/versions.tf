# Lesson 24, stack 2 of 2: a small, short-lived EKS cluster with
# CloudWatch Container Insights (the Amazon CloudWatch Observability
# add-on), control-plane logs, and Kubernetes alarms.
# Cost while it runs: ~$0.10/h control plane + 2 x t3.medium ~$0.09/h.
# Create, use, `terraform destroy` the same day.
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
    tags = { Project = "ostad-lesson-24" }
  }
}

variable "region" {
  type    = string
  default = "ap-south-1"
}

variable "cluster_name" {
  type    = string
  default = "ostad-l24-eks"
}

variable "kubernetes_version" {
  description = "Pick one in STANDARD support - an old version costs 6x more (extended support)."
  type        = string
  default     = "1.36"
}
