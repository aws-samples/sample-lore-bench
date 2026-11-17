# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# =============================================================================
# DynamoDB — Metadata, branches, locks
# =============================================================================

resource "aws_dynamodb_table" "fragments" {
  #checkov:skip=CKV_AWS_119: Encrypted at rest with an AWS owned key, the DynamoDB default, not a customer managed key. A customer managed key adds cost, and the table holds the fragment registrations of a benchmark stack.
  name         = "${var.name_prefix}-fragments"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "hash"
  range_key    = "repository_context"

  attribute {
    name = "hash"
    type = "B"
  }
  attribute {
    name = "repository_context"
    type = "B"
  }

  point_in_time_recovery { enabled = true }
  deletion_protection_enabled = var.enable_deletion_protection

  tags = merge(var.tags, { Name = "${var.name_prefix}-fragments" })
}

resource "aws_dynamodb_table" "fragment_metadata" {
  #checkov:skip=CKV_AWS_119: Encrypted at rest with an AWS owned key, the DynamoDB default, not a customer managed key. A customer managed key adds cost, and the table holds the fragment metadata of a benchmark stack.
  name         = "${var.name_prefix}-fragment-metadata"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "hash"

  attribute {
    name = "hash"
    type = "B"
  }

  point_in_time_recovery { enabled = true }
  deletion_protection_enabled = var.enable_deletion_protection

  tags = merge(var.tags, { Name = "${var.name_prefix}-fragment-metadata" })
}

resource "aws_dynamodb_table" "mutable_store" {
  #checkov:skip=CKV_AWS_119: Encrypted at rest with an AWS owned key, the DynamoDB default, not a customer managed key. A customer managed key adds cost, and the table holds the branch state of a benchmark stack.
  name         = "${var.name_prefix}-mutable-typed-store"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "repository_id"
  range_key    = "key"

  attribute {
    name = "repository_id"
    type = "B"
  }
  attribute {
    name = "key"
    type = "B"
  }

  point_in_time_recovery { enabled = true }
  deletion_protection_enabled = var.enable_deletion_protection

  tags = merge(var.tags, { Name = "${var.name_prefix}-mutable-typed-store" })
}

resource "aws_dynamodb_table" "locks" {
  #checkov:skip=CKV_AWS_119: Encrypted at rest with an AWS owned key, the DynamoDB default, not a customer managed key. A customer managed key adds cost, and the table holds the lock metadata of a benchmark stack.
  name         = "${var.name_prefix}-locks"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "hash"
  range_key    = "repositoryBranch"

  attribute {
    name = "hash"
    type = "B"
  }
  attribute {
    name = "repositoryBranch"
    type = "B"
  }
  attribute {
    name = "ownerId"
    type = "S"
  }
  attribute {
    name = "repository"
    type = "B"
  }
  attribute {
    name = "branch"
    type = "B"
  }
  attribute {
    name = "description"
    type = "S"
  }

  global_secondary_index {
    name            = "owner-repo-branch"
    hash_key        = "ownerId"
    range_key       = "repositoryBranch"
    projection_type = "ALL"
  }

  global_secondary_index {
    name            = "repo-branch"
    hash_key        = "repository"
    range_key       = "branch"
    projection_type = "ALL"
  }

  global_secondary_index {
    name            = "repo-branch-description"
    hash_key        = "repositoryBranch"
    range_key       = "description"
    projection_type = "ALL"
  }

  point_in_time_recovery { enabled = true }
  deletion_protection_enabled = var.enable_deletion_protection

  tags = merge(var.tags, { Name = "${var.name_prefix}-locks" })
}
