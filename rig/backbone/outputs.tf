# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
output "edge_pod_public_ips" {
  description = "EIPs clients connect to"
  value       = aws_eip.edge[*].public_ip
}

output "client_urls" {
  description = "Connection URLs for lore clients (append repo name)"
  value       = [for ip in aws_eip.edge[*].public_ip : "lores://${ip}:41337/<repo>"]
}

output "vpc_id" {
  value = module.lore.vpc_id
}

output "fragment_bucket_name" {
  value = module.lore.fragment_bucket_name
}

output "write_tier_discovery_dns" {
  value = module.lore.write_tier_discovery_dns
}

output "edge_pod_instance_ids" {
  value = module.edge[*].instance_id
}

output "bpa_exclusion_id" {
  value = aws_vpc_block_public_access_exclusion.rig.id
}

# Consumed by rig/fleet: in-VPC clients connect to edge pods over private IPs (no NAT/egress
# cost, and the pod certs carry the private IP in their SAN alongside the EIP).
output "private_subnet_ids" {
  value = module.lore.private_subnet_ids
}

output "edge_pod_private_ips" {
  value = module.edge[*].private_ip
}

output "ca_certificate_pem" {
  description = "Write-tier CA — fleet nodes add this to their trust bundle for direct-to-write-tier testing"
  value       = module.lore.ca_certificate_pem
  sensitive   = true
}

output "write_tier_dns" {
  value = module.lore.write_tier_discovery_dns
}
