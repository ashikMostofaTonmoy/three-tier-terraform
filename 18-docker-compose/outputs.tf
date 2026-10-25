output "app_url" {
  value = "http://${aws_instance.docker_host.public_ip}"
}

output "instance_id" {
  value = aws_instance.docker_host.id
}

output "ssm_command" {
  value = "aws ssm start-session --target ${aws_instance.docker_host.id} --profile ${var.aws_profile} --region ${var.aws_region}"
}

output "grafana_tunnel_command" {
  description = "Forward Grafana (127.0.0.1:3000 on the instance) to http://localhost:3000 on your machine"
  value       = "aws ssm start-session --target ${aws_instance.docker_host.id} --document-name AWS-StartPortForwardingSession --parameters portNumber=3000,localPortNumber=3000 --profile ${var.aws_profile} --region ${var.aws_region}"
}

# Repository variables the docker-deploy workflow reads. Prefixed DOCKER_
# so they don't collide with lessons 15-16's variables in the same repo.
output "github_variables" {
  value = {
    DOCKER_AWS_REGION    = var.aws_region
    DOCKER_AWS_ROLE_ARN  = aws_iam_role.github_deploy.arn
    DOCKER_ECR_PREFIX    = local.image_prefix
    DOCKER_DEPLOY_BUCKET = aws_s3_bucket.deploy.id
    DOCKER_INSTANCE_ID   = aws_instance.docker_host.id
    DOCKER_APP_URL       = "http://${aws_instance.docker_host.public_ip}"
  }
}
