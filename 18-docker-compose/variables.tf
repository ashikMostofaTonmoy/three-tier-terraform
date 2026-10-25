variable "aws_region" {
  type    = string
  default = "ap-southeast-1"
}

variable "aws_profile" {
  type    = string
  default = "ostad"
}

variable "instance_type" {
  description = "t3.small (2 GB): the app + the monitoring stack use ~350 MB; the rest is headroom"
  type        = string
  default     = "t3.small"
}

variable "http_allowed_cidrs" {
  description = "Who may open the app on port 80. GitHub Actions' smoke test needs to reach it too, so the default is everyone."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "github_repo" {
  description = "owner/name: only workflows in THIS repo may assume the deploy role"
  type        = string
  default     = "ashikMostofaTonmoy/three-tier-terraform"
}

variable "github_branches" {
  description = "Only workflow runs on these branches may assume the deploy role"
  type        = list(string)
  default     = ["main"]
}

variable "github_immutable_sub_prefix" {
  description = <<-EOT
    Newer GitHub repos put owner/repo IDs in the OIDC token's subject:
    "repo:OWNER@OWNER_ID/REPO@REPO_ID". Get yours with
      gh api repos/OWNER/REPO/actions/oidc/customization/sub --jq .sub_claim_prefix
    Empty = classic subject only (see lesson 15 §3).
  EOT
  type        = string
  default     = ""
}

variable "create_github_oidc_provider" {
  description = "false if your AWS account already has the GitHub OIDC provider (only one is allowed per account)"
  type        = bool
  default     = true
}
