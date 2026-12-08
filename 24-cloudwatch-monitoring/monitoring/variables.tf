variable "region" {
  description = "Mumbai: cheap, close to Bangladesh, has every service this lesson uses."
  type        = string
  default     = "ap-south-1"
}

variable "alert_email" {
  description = "Where alarm e-mails go. AWS first sends a confirmation mail: click the link in it."
  type        = string
}

variable "name" {
  description = "Prefix for every resource name."
  type        = string
  default     = "ostad-l24"
}
