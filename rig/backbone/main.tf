# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# lore-bench backbone: CGDT Lore module (write tier + durable backend) plus edge pods
# in PUBLIC subnets with pre-allocated EIPs baked into their TLS cert SANs, so clients
# outside AWS connect directly (design: docs/experiments/00-test-rig.md).
#
# Runs auth_mode = "none" by default — exposure is gated solely by allowed_ingress_cidrs.
# Set enable_external_auth = true for the JWKS path (see var.enable_external_auth for why it is off).

data "terraform_remote_state" "auth" {
  backend = "local"
  config  = { path = "../auth/terraform.tfstate" }
}

# The account this rig was built in enables VPC Block Public Access (block-ingress) account-wide.
# Without this exclusion, nothing in this VPC can use the IGW in either direction.
resource "aws_vpc_block_public_access_exclusion" "rig" {
  vpc_id                          = module.lore.vpc_id
  internet_gateway_exclusion_mode = "allow-bidirectional"
}

module "lore" {
  # Patched copy of the CGDT module (see rig/modules/lore/README.md): experiment 02
  # sweeps instance families the stock module's arm64/instance-store lists don't know
  # (c6gd, m8gd, c9gd, ...). Functionally identical for the reference shapes.
  source = "../modules/lore"

  project_prefix        = var.project_prefix
  environment           = "dev"
  container_image       = var.container_image
  allowed_ingress_cidrs = var.allowed_ingress_cidrs
  instance_type         = var.write_tier_instance_type

  # Experiment 02: the module's auto-sizing lookup tables only know a handful of
  # instance types (unknown => 28 GiB reservation + 749 GB cache). Every non-default
  # write-tier shape must pass both explicitly; null/0 keep stock behavior for the
  # reference shape.
  container_memory_reservation = var.write_tier_memory_reservation
  cache_max_size_bytes         = var.write_tier_cache_max_size_bytes

  # AMI pinned within an experiment series (CLAUDE.md): the module's SSM lookup
  # re-resolves per plan, so a mid-series AMI release would make later write-tier
  # rolls boot a different image than earlier cells.
  ami_id = var.write_tier_ami_id

  # External auth via the self-hosted JWKS rig (rig/auth), off by default — see
  # var.enable_external_auth.
  auth_mode         = var.enable_external_auth ? "external" : "none"
  auth_jwk_endpoint = var.enable_external_auth ? data.terraform_remote_state.auth.outputs.jwk_endpoint : null
  auth_jwt_issuer   = var.enable_external_auth ? data.terraform_remote_state.auth.outputs.jwt_issuer : null
  # Deliberately empty: CGDT joins this list into a comma-string, but lore expects a
  # sequence for server.auth.jwt_audience and refuses to start ("invalid type: string").
  # Empty list omits the var entirely; lore then skips audience validation (issuer is
  # still verified, and minted tokens still carry aud=lore-server).
  auth_jwt_audience = []

  # environment=dev defaults the ASG to scale-to-zero; without a write-tier task the
  # Cloud Map DNS name never exists and edge pods crash-loop on NXDOMAIN. Keep one up.
  asg_min_size     = 1
  asg_desired_size = 1

  # One instance can't host two write-tier tasks (memory reservation), so rolling
  # deployments deadlock with TaskFailedToStart: RESOURCE:MEMORY. ECS AZ rebalancing
  # forbids maximumPercent <= 100, so give managed scaling room for a second instance
  # during deploys instead (it scales back to desired afterwards).
  asg_max_size = 2

  # Throwaway test stack (CLAUDE.md cost discipline)
  enable_force_destroy       = true
  enable_deletion_protection = false
}

# EIPs are allocated FIRST so the edge pod's self-signed cert can include the public
# IP in its SAN at boot (the patched module in ../modules/edge-pod threads it through).
resource "aws_eip" "edge" {
  count  = var.edge_pod_count
  domain = "vpc"

  tags = { Name = "${var.project_prefix}-edge-${count.index + 1}" }
}

module "edge" {
  count  = var.edge_pod_count
  source = "../modules/edge-pod"

  vpc_id                   = module.lore.vpc_id
  subnet_id                = module.lore.public_subnet_ids[count.index % length(module.lore.public_subnet_ids)]
  server_security_group_id = module.lore.server_security_group_id
  container_image          = var.container_image
  write_tier_dns           = module.lore.write_tier_discovery_dns
  ca_certificate_pem       = module.lore.ca_certificate_pem
  allowed_ingress_cidrs    = var.allowed_ingress_cidrs
  instance_type            = var.edge_instance_type
  cache_max_size_bytes     = var.edge_cache_max_size_bytes
  ami_id                   = var.edge_ami_id
  name_prefix              = "edge-${count.index + 1}"
  public_ip                = aws_eip.edge[count.index].public_ip
  auth_jwk_endpoint        = var.enable_external_auth ? data.terraform_remote_state.auth.outputs.jwk_endpoint : ""
  auth_jwt_issuer          = var.enable_external_auth ? data.terraform_remote_state.auth.outputs.jwt_issuer : ""

  depends_on = [aws_vpc_block_public_access_exclusion.rig]
}

# In-VPC client path, made explicit: fleet nodes reach pods and the write tier on
# private IPs. Without these rules that reachability silently depended on the
# operator's tfvars including the VPC CIDR in allowed_ingress_cidrs.
data "aws_vpc" "rig" {
  id = module.lore.vpc_id
}

locals {
  lore_ports = { quic_tcp = "tcp", quic_udp = "udp" }
}

resource "aws_vpc_security_group_ingress_rule" "write_tier_vpc" {
  for_each          = local.lore_ports
  security_group_id = module.lore.server_security_group_id
  description       = "In-VPC clients (fleet) ${each.key}"
  cidr_ipv4         = data.aws_vpc.rig.cidr_block
  from_port         = 41337
  to_port           = 41339
  ip_protocol       = each.value
}

resource "aws_vpc_security_group_ingress_rule" "edge_vpc" {
  count             = var.edge_pod_count * 2
  security_group_id = module.edge[floor(count.index / 2)].security_group_id
  description       = "In-VPC clients (fleet) ${count.index % 2 == 0 ? "tcp" : "udp"}"
  cidr_ipv4         = data.aws_vpc.rig.cidr_block
  from_port         = 41337
  to_port           = 41339
  ip_protocol       = count.index % 2 == 0 ? "tcp" : "udp"
}

resource "aws_eip_association" "edge" {
  count         = var.edge_pod_count
  allocation_id = aws_eip.edge[count.index].id
  instance_id   = module.edge[count.index].instance_id
}
