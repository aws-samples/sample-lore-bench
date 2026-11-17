# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Experiment 02 variant C — single-box Lore server ("local mode").
#
# One EC2 instance running loreserver with ALL THREE stores local on NVMe (no S3, no
# DynamoDB): the per-operation ceiling normalizer, and the cheapest possible answer for
# a 1-3 person team. Not a recommended production deployment (single in-memory lock
# store, no durability beyond the instance) — the results doc must say so.
#
# Lives in the rig VPC's private subnets; fleet clients reach it via the stable name
# singlebox.lore-bench (/etc/hosts on the nodes, DNS SAN in the cert). State lives on
# the orchestrator at /lore-bench/rig/experiments/02-instance-cache/singlebox.

terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.82"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "aws" {
  region  = var.region
  profile = var.profile

  default_tags {
    tags = {
      lore-bench-experiment = "02-instance-cache"
    }
  }
}

variable "region" {
  type    = string
  default = "us-east-2"
}

variable "profile" {
  description = "AWS CLI profile. Leave null on the orchestrator (instance role)."
  type        = string
  default     = null
}

variable "instance_type" {
  description = "Single-box shape (Graviton3+ with NVMe instance store)"
  type        = string
  default     = "c8gd.xlarge"
}

variable "container_image" {
  description = "loreserver image URI (must match the series pin)"
  type        = string
  nullable    = false
}

variable "ami_id" {
  description = "Pinned AL2023 arm64 AMI (null = latest via SSM). Pin per series."
  type        = string
  default     = null
}

variable "run_nonce" {
  description = "Change to force a fresh instance even at an unchanged shape — every measured run must start from an empty box."
  type        = string
  default     = "initial"
}

# Backbone state on the orchestrator: /lore-bench/rig/backbone/terraform.tfstate,
# this stack lives at /lore-bench/rig/experiments/02-instance-cache/singlebox.
data "terraform_remote_state" "backbone" {
  backend = "local"
  config  = { path = "../../../backbone/terraform.tfstate" }
}

data "aws_vpc" "rig" {
  id = data.terraform_remote_state.backbone.outputs.vpc_id
}

data "aws_ssm_parameter" "al2023_ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
}

data "aws_partition" "current" {}

data "aws_caller_identity" "current" {}

locals {
  ecr_registry   = split("/", var.container_image)[0]
  ecr_repository = trimprefix(split(":", split("@", var.container_image)[0])[0], "${local.ecr_registry}/")
}

resource "random_id" "hmac" {
  byte_length = 32
}

resource "aws_security_group" "singlebox" {
  name_prefix = "lore-bench-singlebox-"
  description = "Single-box lore server: QUIC/gRPC from inside the rig VPC only"
  vpc_id      = data.aws_vpc.rig.id

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "quic_tcp" {
  security_group_id = aws_security_group.singlebox.id
  description       = "Client gRPC TCP (rig VPC)"
  cidr_ipv4         = data.aws_vpc.rig.cidr_block
  from_port         = 41337
  to_port           = 41337
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_ingress_rule" "quic_udp" {
  security_group_id = aws_security_group.singlebox.id
  description       = "Client QUIC UDP (rig VPC)"
  cidr_ipv4         = data.aws_vpc.rig.cidr_block
  from_port         = 41337
  to_port           = 41337
  ip_protocol       = "udp"
}

resource "aws_vpc_security_group_ingress_rule" "http" {
  security_group_id = aws_security_group.singlebox.id
  description       = "Client HTTP (rig VPC)"
  cidr_ipv4         = data.aws_vpc.rig.cidr_block
  from_port         = 41339
  to_port           = 41339
  ip_protocol      = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.singlebox.id
  description       = "All outbound (ECR pull, SSM)"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "singlebox" {
  name_prefix        = "lore-bench-singlebox-"
  assume_role_policy = data.aws_iam_policy_document.assume.json
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.singlebox.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# The pull is limited to the repository named in var.container_image, in this account and
# Region. That is where rig/build-loreserver.sh pushes the image, and the login in the user
# data below uses this Region. An image in another account needs that repository's ARN here.
data "aws_iam_policy_document" "ecr" {
  # ecr:GetAuthorizationToken does not support resource-level permissions, so it is granted on "*". The pull actions are scoped to one repository.
  statement {
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    actions = [
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
    ]
    resources = [
      "arn:${data.aws_partition.current.partition}:ecr:${var.region}:${data.aws_caller_identity.current.account_id}:repository/${local.ecr_repository}",
    ]
  }
}

resource "aws_iam_role_policy" "ecr" {
  name   = "ecr-pull"
  role   = aws_iam_role.singlebox.id
  policy = data.aws_iam_policy_document.ecr.json
}

data "aws_iam_policy_document" "results" {
  statement {
    actions   = ["s3:PutObject"]
    resources = ["arn:aws:s3:::lore-bench-results-*/*"]
  }
}

resource "aws_iam_role_policy" "results" {
  name   = "results-upload"
  role   = aws_iam_role.singlebox.id
  policy = data.aws_iam_policy_document.results.json
}

resource "aws_iam_instance_profile" "singlebox" {
  name_prefix = "lore-bench-singlebox-"
  role        = aws_iam_role.singlebox.name
}

# A bare instance_type change would apply in place (stop/start): NVMe instance store
# silently discarded, cloud-init does not re-run. Force a fresh box per shape.
resource "terraform_data" "shape" {
  triggers_replace = [var.instance_type, var.run_nonce]
}

resource "aws_instance" "singlebox" {
  ami                    = var.ami_id != null ? var.ami_id : data.aws_ssm_parameter.al2023_ami.value
  instance_type          = var.instance_type
  subnet_id              = data.terraform_remote_state.backbone.outputs.private_subnet_ids[0]
  iam_instance_profile   = aws_iam_instance_profile.singlebox.name
  vpc_security_group_ids = [aws_security_group.singlebox.id]

  user_data_replace_on_change = true

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 30
    encrypted   = true
  }

  lifecycle {
    replace_triggered_by = [terraform_data.shape]
  }

  user_data_base64 = base64encode(<<USERDATA
#!/bin/bash
set -euo pipefail

# --- NVMe: fail hard rather than land the stores on EBS (benchmark integrity) ---
NVME_DEV=$(lsblk -dpno NAME,MODEL | grep "Instance Storage" | awk '{print $1}' | head -1)
[[ -n "$NVME_DEV" ]] || { echo "FATAL: no NVMe instance store on this instance type"; exit 1; }
mkfs.xfs -f "$NVME_DEV"
mkdir -p /srv/urc
mount "$NVME_DEV" /srv/urc
mkdir -p /srv/urc/immutable /srv/urc/mutable
chown -R 65534:65534 /srv/urc


# --- DNS caching (same rationale as edge pods; AL2023 does not cache by default) ---
dnf install -y systemd-resolved
systemctl enable --now systemd-resolved
ln -sf ../run/systemd/resolve/stub-resolv.conf /etc/resolv.conf

# --- Docker + ECR ---
dnf clean all
dnf install -y docker
systemctl enable --now docker
ECR_OK=0
for i in $(seq 1 60); do
  aws ecr get-login-password --region ${var.region} | docker login --username AWS --password-stdin ${local.ecr_registry} && { ECR_OK=1; break; }
  echo "ECR login attempt $i failed, retrying in 10s..."
  sleep 10
done
[[ $ECR_OK -eq 1 ]] || { echo "FATAL: ECR login failed"; exit 1; }

# --- Self-signed cert: private IP + stable DNS name for the fleet's trust bundle ---
INSTANCE_IP=$(TOKEN=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 60") && \
  curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/local-ipv4)
[[ -n "$INSTANCE_IP" ]] || { echo "FATAL: no instance IP from IMDS"; exit 1; }
mkdir -p /opt/singlebox/certs
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
  -keyout /opt/singlebox/certs/server.key -out /opt/singlebox/certs/server.crt \
  -days 365 -nodes -subj "/CN=singlebox" \
  -addext "subjectAltName=IP:$INSTANCE_IP,DNS:singlebox.lore-bench" \
  -addext "basicConstraints=critical,CA:FALSE"

# --- loreserver, all stores local ---
docker run -d --name singlebox \
  --restart unless-stopped \
  --network host \
  -v /srv/urc:/srv/urc \
  -v /opt/singlebox/certs:/certs:ro \
  -e LORE_ENV=docker \
  -e LORE__SERVER__HTTP__PRESIGNED_URL_HMAC_KEY=${random_id.hmac.hex} \
  -e LORE__SERVER__QUIC__CERTIFICATE__CERT_FILE=/certs/server.crt \
  -e LORE__SERVER__QUIC__CERTIFICATE__PKEY_FILE=/certs/server.key \
  -e LORE__SERVER__GRPC__CERTIFICATE__CERT_FILE=/certs/server.crt \
  -e LORE__SERVER__GRPC__CERTIFICATE__PKEY_FILE=/certs/server.key \
  -e LORE__SERVER__GRPC__VERIFY_CLIENT_CERTS=false \
  -e LORE__IMMUTABLE_STORE__MODE=local \
  -e LORE__IMMUTABLE_STORE__LOCAL__PATH=/srv/urc/immutable \
  -e LORE__MUTABLE_STORE__MODE=local \
  -e LORE__MUTABLE_STORE__LOCAL__PATH=/srv/urc/mutable \
  -e LORE__LOCK_STORE__MODE=local \
  ${var.container_image}
USERDATA
  )

  tags = { Name = "lore-bench-singlebox" }
}

output "instance_id" {
  value = aws_instance.singlebox.id
}

output "private_ip" {
  value = aws_instance.singlebox.private_ip
}

output "instance_type" {
  value = aws_instance.singlebox.instance_type
}
