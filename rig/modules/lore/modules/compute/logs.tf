# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
resource "aws_cloudwatch_log_group" "loreserver" {
  #checkov:skip=CKV_AWS_158: KMS encryption optional — user can provide KMS key via module variable in future iteration
  name              = "/ecs/${var.name_prefix}-loreserver"
  retention_in_days = var.log_retention_days
  tags              = var.tags
}
