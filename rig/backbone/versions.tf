# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
terraform {
  required_version = ">= 1.9"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # aws_vpc_block_public_access_exclusion requires >= 5.81
      version = ">= 5.82"
    }
  }
}

provider "aws" {
  region  = var.region
  profile = var.profile # null on the orchestrator (instance role); "lore-bench" locally

  default_tags {
    tags = {
      lore-bench-experiment = "00-test-rig-backbone"
    }
  }
}
