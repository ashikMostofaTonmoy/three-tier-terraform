variable "aws_region" {
  type    = string
  default = "ap-southeast-1"
}

variable "aws_profile" {
  type    = string
  default = "ostad"
}

variable "instance_type" {
  description = "t3.small (2 GB RAM) — enough to build both images on the instance itself"
  type        = string
  default     = "t3.small"
}
