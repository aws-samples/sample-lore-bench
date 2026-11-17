# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
variable "region" {
  description = "Primary region for the backbone"
  type        = string
  default     = "us-east-2"
}

variable "profile" {
  description = "AWS CLI profile. Leave null on the orchestrator (uses the instance role)."
  type        = string
  default     = null
}

variable "container_image" {
  description = "loreserver image URI (ECR), tagged with the lore git SHA it was built from"
  type        = string
  nullable    = false
}

variable "allowed_ingress_cidrs" {
  description = "CIDRs allowed to reach edge pods (operator workstation, fleet egress IPs). No default on purpose."
  type        = list(string)
  nullable    = false

  validation {
    condition     = !contains(var.allowed_ingress_cidrs, "0.0.0.0/0")
    error_message = "allowed_ingress_cidrs must not contain 0.0.0.0/0. Edge pods have public addresses and authentication is off by default: name your own address ranges."
  }
}

variable "write_tier_instance_type" {
  description = "Write tier EC2 type (Graviton with NVMe instance store)"
  type        = string
  default     = "c8gd.2xlarge"
}

variable "edge_instance_type" {
  description = "Edge pod EC2 type (Graviton with NVMe instance store)"
  type        = string
  default     = "c8gd.xlarge"
}

variable "write_tier_memory_reservation" {
  description = <<-EOT
    Soft ECS memory reservation (MiB) for the loreserver container. REQUIRED for any
    write-tier type outside the module's lookup table (experiment 02 sweep shapes) —
    unknown types default to 28 GiB and the task never schedules on small boxes.
  EOT
  type        = number
  default     = null
}

variable "write_tier_cache_max_size_bytes" {
  description = <<-EOT
    Write-tier NVMe local-tier cap in bytes. REQUIRED for any write-tier type outside
    the module's lookup table — unknown types default to 749 GB, which overflows the
    small shapes' instance store. Convention: 80% of the shape's instance store.
  EOT
  type        = number
  default     = 0
}

variable "edge_cache_max_size_bytes" {
  description = <<-EOT
    Edge pod local cache cap in bytes. 0 = size at boot to 80% of the mounted
    instance store (rig/modules/edge-pod computes it in userdata).
  EOT
  type        = number
  default     = 0
}

variable "write_tier_ami_id" {
  description = "Pinned ECS-optimized AL2023 arm64 AMI for the write tier (null = latest via SSM). Pin per experiment series."
  type        = string
  default     = null
}

variable "edge_ami_id" {
  description = "Pinned AL2023 arm64 AMI for edge pods (null = latest via SSM). Pin per experiment series."
  type        = string
  default     = null
}

variable "edge_pod_count" {
  description = "Number of edge pods (one per public subnet/AZ, max 2 with the module's default VPC)"
  type        = number
  default     = 2
}

variable "project_prefix" {
  description = "Prefix for resource names"
  type        = string
  default     = "lore"
}

variable "enable_external_auth" {
  description = <<-EOT
    Turn on auth_mode=external against the rig/auth JWKS. Default false: as measured at v0.8.6
    (not re-checked at v0.10.1), `lore repository create` registers the repo with an external ReBAC authorization
    service that isn't part of the OSS/CGDT deployment, so repo create/resolve fail
    under external auth. Client access is gated by allowed_ingress_cidrs meanwhile.
    Flip to true for auth/multitenancy work once the ReBAC question is resolved.
  EOT
  type        = bool
  default     = false
}
