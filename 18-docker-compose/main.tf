# Lesson 18: the whole three-tier app as containers on ONE EC2 instance.
#
#   GitHub Actions ──push images──▶ ECR
#                  ──push bundle──▶ S3 (compose.yaml + configs + migrations)
#                  ──SSM command──▶ EC2: /opt/weather/deploy.sh <sha>
#
# Default VPC, public subnet, port 80 open. No SSH: SSM only.

data "aws_caller_identity" "current" {}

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

locals {
  registry     = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${var.aws_region}.amazonaws.com"
  image_prefix = "${local.registry}/three-tier-terraform-18"
}

# --- Registry -----------------------------------------------------------------
resource "aws_ecr_repository" "app" {
  for_each             = toset(["backend", "frontend"])
  name                 = "three-tier-terraform-18/${each.key}"
  image_tag_mutability = "IMMUTABLE" # a SHA tag, once pushed, can never point at different code
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }
}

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

# --- Deploy bundles (compose.yaml + monitoring configs + migrations) ------------
resource "aws_s3_bucket" "deploy" {
  bucket        = "three-tier-terraform-18-deploy-${data.aws_caller_identity.current.account_id}"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "deploy" {
  bucket                  = aws_s3_bucket.deploy.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# --- The Docker host ------------------------------------------------------------
resource "aws_security_group" "docker_host" {
  name        = "three-tier-terraform-18-docker-host"
  description = "Lesson 18 Docker host - HTTP only, SSM for admin"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    description = "the app (frontend container)"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = var.http_allowed_cidrs
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_iam_role" "docker_host" {
  name = "three-tier-terraform-18-docker-host"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.docker_host.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy_attachment" "ecr_read" {
  role       = aws_iam_role.docker_host.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

resource "aws_iam_role_policy" "read_bundles" {
  name = "read-deploy-bundles"
  role = aws_iam_role.docker_host.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["s3:GetObject"]
      Resource = "${aws_s3_bucket.deploy.arn}/releases/*"
    }]
  })
}

resource "aws_iam_instance_profile" "docker_host" {
  name = "three-tier-terraform-18-docker-host"
  role = aws_iam_role.docker_host.name
}

resource "aws_instance" "docker_host" {
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = var.instance_type
  subnet_id              = data.aws_subnets.default.ids[0]
  vpc_security_group_ids = [aws_security_group.docker_host.id]
  iam_instance_profile   = aws_iam_instance_profile.docker_host.name

  user_data = templatefile("${path.module}/user_data.sh.tpl", {
    aws_region   = var.aws_region
    bucket       = aws_s3_bucket.deploy.id
    registry     = local.registry
    image_prefix = local.image_prefix
  })
  user_data_replace_on_change = true

  root_block_device {
    volume_size = 20
    volume_type = "gp3"
    encrypted   = true
  }

  tags = { Name = "three-tier-terraform-18-docker-host" }
}
