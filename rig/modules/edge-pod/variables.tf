# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# =============================================================================
# Required
# =============================================================================

variable "vpc_id" {
  description = "VPC ID where the edge pod will be deployed"
  type        = string
  nullable    = false
}

# lore-bench patch: pre-allocated public IP (EIP) included in the TLS cert SAN so
# clients outside the VPC can connect without SAN mismatch. Empty = private-only pod.
variable "public_ip" {
  description = "Public IP (EIP) that clients will connect to; added to the self-signed cert SAN"
  type        = string
  default     = ""
}

variable "subnet_id" {
  description = "Subnet ID for the edge pod instance"
  type        = string
  nullable    = false
}

variable "server_security_group_id" {
  description = "Security group ID of the write tier (edge pod is granted ingress)"
  type        = string
  nullable    = false
}

variable "container_image" {
  description = "Docker image URI for the Lore server (must match instance architecture)"
  type        = string
  nullable    = false
}

variable "write_tier_dns" {
  description = "DNS name of the write tier (Cloud Map). Used for both gRPC branch resolution (:41337) and QUIC replication (:41340)."
  type        = string
  nullable    = false
}

variable "ca_certificate_pem" {
  description = "PEM-encoded CA certificate of the write tier (for TLS verification)"
  type        = string
  nullable    = false
  sensitive   = true
}

# =============================================================================
# Optional
# =============================================================================

variable "instance_type" {
  description = "EC2 instance type. c8gd.8xlarge minimum for full bandwidth (32 vCPU exempts internet egress cap)."
  type        = string
  default     = "c8gd.8xlarge"
  nullable    = false
}

variable "name_prefix" {
  description = "Name prefix for all resources created by this module"
  type        = string
  default     = "edge"
  nullable    = false
}

# lore-bench patch (experiment 02): pin the AMI within a series — the SSM parameter
# re-resolves on every plan, so an AWS AMI release mid-series would replace pods on
# otherwise no-op applies (CLAUDE.md benchmark hygiene / review finding).
variable "ami_id" {
  description = "Pinned AMI id; null = resolve latest AL2023 arm64 via SSM parameter"
  type        = string
  default     = null
}

# lore-bench patch (experiment 02): stock hardcoded 800 GB, which overflows every
# shape below 2xlarge. 0 sizes to 80% of the actual instance store at boot.
variable "cache_max_size_bytes" {
  description = "Local cache cap in bytes; 0 = 80% of the mounted instance store, computed at boot"
  type        = number
  default     = 0
}

variable "hmac_key" {
  description = "64-char hex HMAC key for presigned URLs. Generated if null."
  type        = string
  default     = null
  sensitive   = true
}

variable "allowed_ingress_cidrs" {
  description = "CIDRs allowed to reach the edge pod (QUIC:41337, gRPC:41337, HTTP:41339)"
  type        = list(string)
  default     = []
}

variable "tags" {
  description = "Tags to apply to all resources"
  type        = map(string)
  default     = {}
}

# lore-bench addition: stock CGDT never wires auth on edge pods, but with the write tier
# on auth_mode=external the pod must validate client tokens too — otherwise clients get
# "No authentication configured on server" from the pod.
variable "auth_jwk_endpoint" {
  description = "JWKS endpoint URL for validating client JWTs (empty = no auth)"
  type        = string
  default     = ""
}

variable "auth_jwt_issuer" {
  description = "Expected JWT issuer"
  type        = string
  default     = ""
}
