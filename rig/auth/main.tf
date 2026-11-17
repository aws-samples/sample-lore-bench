# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# lore-bench auth rig: self-hosted JWKS for auth_mode = "external"
# (design: docs/experiments/00-test-rig.md). A private S3 bucket holds jwks.json,
# served via CloudFront + OAC (account blocks all public S3). The RS256 signing key
# lives in Secrets Manager and is written by setup-auth.sh, never by terraform.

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
    tags = { lore-bench-experiment = "00-test-rig-auth" }
  }
}

variable "region" {
  type    = string
  default = "us-east-2"
}

variable "profile" {
  type    = string
  default = null
}

data "aws_caller_identity" "current" {}

resource "aws_s3_bucket" "jwks" {
  bucket        = "lore-bench-jwks-${data.aws_caller_identity.current.account_id}"
  force_destroy = true
}

resource "aws_cloudfront_origin_access_control" "jwks" {
  name                              = "lore-bench-jwks"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

resource "aws_cloudfront_distribution" "jwks" {
  #checkov:skip=CKV_AWS_86: No access logging. The distribution serves one public file, the key set, for a short-lived benchmark stack. Add a logging_config block before any production use.
  #checkov:skip=CKV_AWS_174: The distribution uses the default cloudfront.net certificate. With that certificate CloudFront applies its TLSv1 security policy whatever minimum_protocol_version says. A stricter policy needs a custom domain name and certificate.
  enabled         = true
  comment         = "lore-bench JWKS endpoint"
  price_class     = "PriceClass_100"
  http_version    = "http2"
  is_ipv6_enabled = true

  # The one object in the bucket; setup-auth.sh uploads it under this key.
  default_root_object = "jwks.json"

  origin {
    domain_name              = aws_s3_bucket.jwks.bucket_regional_domain_name
    origin_id                = "jwks-s3"
    origin_access_control_id = aws_cloudfront_origin_access_control.jwks.id
  }

  default_cache_behavior {
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]
    target_origin_id       = "jwks-s3"
    viewer_protocol_policy = "https-only"
    # Managed-CachingOptimized, short TTL comes from S3 object cache-control
    cache_policy_id = "658327ea-f89d-4fab-a63d-7e88639e58f6"
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  # minimum_protocol_version has no effect below: with the default certificate CloudFront
  # uses its TLSv1 security policy (see the CKV_AWS_174 note at the top of this resource).
  viewer_certificate {
    cloudfront_default_certificate = true
    minimum_protocol_version       = "TLSv1.2_2021"
  }
}

resource "aws_s3_bucket_policy" "jwks_oac" {
  bucket = aws_s3_bucket.jwks.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "AllowCloudFrontOAC"
      Effect    = "Allow"
      Principal = { Service = "cloudfront.amazonaws.com" }
      Action    = "s3:GetObject"
      Resource  = "${aws_s3_bucket.jwks.arn}/*"
      Condition = {
        StringEquals = { "AWS:SourceArn" = aws_cloudfront_distribution.jwks.arn }
      }
    }]
  })
}

resource "aws_secretsmanager_secret" "jwt_signing_key" {
  #checkov:skip=CKV_AWS_149: Encrypted at rest with the AWS managed key for Secrets Manager, not a customer managed key. It holds a test signing key for a benchmark rig: setup-auth.sh writes it, and a destroy deletes it at once (recovery window 0).
  name                    = "lore-bench/jwt-signing-key"
  description             = "RS256 private key (PEM) for the lore-bench self-hosted JWKS. Written by setup-auth.sh."
  recovery_window_in_days = 0
}

output "jwk_endpoint" {
  value = "https://${aws_cloudfront_distribution.jwks.domain_name}/jwks.json"
}

output "jwt_issuer" {
  value = "https://${aws_cloudfront_distribution.jwks.domain_name}"
}

output "jwks_bucket" {
  value = aws_s3_bucket.jwks.id
}

output "signing_key_secret_arn" {
  value = aws_secretsmanager_secret.jwt_signing_key.arn
}
