# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Long-lived bucket for sample project datasets (Stack O Bot, Lyra, generated corpora).
#
# Deliberately its OWN stack: the backbone runs with enable_force_destroy = true and gets
# destroyed between work sessions, so datasets must not live anywhere near it. Nothing here
# is throwaway — force_destroy stays false and the bucket has prevent_destroy.

terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.82"
    }
  }
}

provider "aws" {
  region  = var.region
  profile = var.profile

  default_tags {
    tags = { lore-bench-experiment = "00-test-rig-datasets" }
  }
}

variable "region" {
  type    = string
  default = "us-east-2"
}

variable "profile" {
  description = "AWS CLI profile. Null on the orchestrator (instance role)."
  type        = string
  default     = null
}

variable "source_account_ids" {
  description = <<-EOT
    Account IDs allowed to write sample projects into this bucket (cross-account copy from an
    account that already holds Stack O Bot / Lyra). Empty by default: add the source account,
    apply, copy, then remove it — the grant only needs to exist during the copy.
  EOT
  type        = list(string)
  default     = []
}

data "aws_caller_identity" "current" {}

resource "aws_s3_bucket" "datasets" {
  bucket = "lore-bench-datasets-${data.aws_caller_identity.current.account_id}"

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "datasets" {
  bucket = aws_s3_bucket.datasets.id
  versioning_configuration {
    # Off on purpose: these are large immutable binaries re-uploaded wholesale, and
    # versioning would silently double storage cost on a re-copy.
    status = "Disabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "datasets" {
  bucket = aws_s3_bucket.datasets.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "datasets" {
  bucket                  = aws_s3_bucket.datasets.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Cross-account write grant, active only while source_account_ids is non-empty.
# Requires bucket-owner-enforced ownership (the default) so objects land owned by this
# account — otherwise we could end up unable to read what was copied in.
resource "aws_s3_bucket_policy" "cross_account_copy" {
  count  = length(var.source_account_ids) > 0 ? 1 : 0
  bucket = aws_s3_bucket.datasets.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "AllowSourceAccountUpload"
      Effect    = "Allow"
      Principal = { AWS = [for id in var.source_account_ids : "arn:aws:iam::${id}:root"] }
      Action = [
        "s3:PutObject",
        "s3:AbortMultipartUpload",
        "s3:ListBucket",
        "s3:ListBucketMultipartUploads",
        "s3:ListMultipartUploadParts",
        "s3:GetBucketLocation",
      ]
      Resource = [aws_s3_bucket.datasets.arn, "${aws_s3_bucket.datasets.arn}/*"]
    }]
  })
}

output "datasets_bucket" {
  value = aws_s3_bucket.datasets.id
}

output "suggested_layout" {
  description = "Prefix convention so run manifests can name a dataset unambiguously"
  value = {
    stack_o_bot = "s3://${aws_s3_bucket.datasets.id}/stack-o-bot/"
    lyra        = "s3://${aws_s3_bucket.datasets.id}/lyra/"
    synthetic   = "s3://${aws_s3_bucket.datasets.id}/synthetic/<seed>/"
  }
}
