output "instance_id" {
  value = aws_instance.docker_host.id
}

output "ssm_command" {
  description = "Open a shell on the instance (needs the Session Manager plugin for the AWS CLI)"
  value       = "aws ssm start-session --target ${aws_instance.docker_host.id} --profile ${var.aws_profile} --region ${var.aws_region}"
}

output "ecr_registry" {
  value = split("/", aws_ecr_repository.app["backend"].repository_url)[0]
}

output "ecr_repositories" {
  value = { for k, r in aws_ecr_repository.app : k => r.repository_url }
}
