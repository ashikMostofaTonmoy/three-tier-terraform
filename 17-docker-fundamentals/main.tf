# Lesson 17: one plain Ubuntu EC2 instance to install Docker on BY HAND
# (§5), and two ECR repositories to push the app's images to (§11).
#
# Deliberately small: the default VPC, a public subnet, NO inbound ports.
# You reach the instance through SSM Session Manager (no SSH key, no port
# 22), exactly like lessons 13-16.

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
}

data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical
  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
}

# No ingress rules at all. Egress open: apt, Docker Hub and ECR are on the
# internet.
resource "aws_security_group" "docker_host" {
  name        = "three-tier-terraform-17-docker-host"
  description = "Lesson 17 Docker host - no inbound, SSM only"
  vpc_id      = data.aws_vpc.default.id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_iam_role" "docker_host" {
  name = "three-tier-terraform-17-docker-host"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# SSM Session Manager, and permission to PULL from ECR (not push — pushing
# happens from your laptop in §11).
resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.docker_host.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy_attachment" "ecr_read" {
  role       = aws_iam_role.docker_host.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

resource "aws_iam_instance_profile" "docker_host" {
  name = "three-tier-terraform-17-docker-host"
  role = aws_iam_role.docker_host.name
}

resource "aws_instance" "docker_host" {
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = var.instance_type
  subnet_id              = data.aws_subnets.default.ids[0]
  vpc_security_group_ids = [aws_security_group.docker_host.id]
  iam_instance_profile   = aws_iam_instance_profile.docker_host.name

  # No user_data: installing Docker is the exercise (§5).

  root_block_device {
    volume_size = 20 # images and build cache add up quickly
    volume_type = "gp3"
    encrypted   = true
  }

  tags = { Name = "three-tier-terraform-17-docker-host" }
}

# One repository per image. force_delete lets `terraform destroy` remove
# repositories that still contain images.
resource "aws_ecr_repository" "app" {
  for_each             = toset(["backend", "frontend"])
  name                 = "three-tier-terraform-17/${each.key}"
  image_tag_mutability = "MUTABLE"
  force_delete         = true

  # ECR scans every pushed image for known vulnerabilities (CVEs) — see
  # the results in the console (§11).
  image_scanning_configuration {
    scan_on_push = true
  }
}

# Keep the newest 10 images per repository; older ones are deleted
# automatically, so the registry doesn't grow (and bill) forever.
resource "aws_ecr_lifecycle_policy" "app" {
  for_each   = aws_ecr_repository.app
  repository = each.value.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "keep last 10 images"
      selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 10 }
      action       = { type = "expire" }
    }]
  })
}
