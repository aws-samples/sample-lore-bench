#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Sync the local rig/ tree to the orchestrator's /lore-bench/rig via S3 + SSM.
#
# Terraform state lives ON the orchestrator (never in git, never here) — the tarball
# excludes state, lock files (platform-specific hashes), .terraform dirs, and macOS
# AppleDouble files, and tar extraction only overwrites files present in the tarball,
# so orchestrator-only state always survives a sync.
set -euo pipefail

PROFILE=${AWS_PROFILE_OVERRIDE:-lore-bench}
REGION=us-east-2
# The orchestration host is your own instance: set LORE_BENCH_ORCH to its instance id. Left
# unset, a running instance of a CloudFormation stack named lore-bench-code-editor is used.
ORCH=${LORE_BENCH_ORCH:-$(aws ec2 describe-instances --profile "$PROFILE" --region "$REGION" \
  --filters "Name=tag:aws:cloudformation:stack-name,Values=lore-bench-code-editor" "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[].InstanceId | [0]' --output text 2>/dev/null || true)}
[[ -n "$ORCH" && "$ORCH" != None ]] || { echo "FATAL: no orchestration host — set LORE_BENCH_ORCH to its instance id" >&2; exit 1; }
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HERE/.." && pwd)"
ACCOUNT=$(aws sts get-caller-identity --profile "$PROFILE" --query Account --output text)

TARBALL=/tmp/rig-sync.tgz
COPYFILE_DISABLE=1 tar czf "$TARBALL" -C "$REPO_ROOT" \
  --exclude='.terraform' \
  --exclude='terraform.tfstate*' \
  --exclude='.terraform.lock.hcl' \
  --exclude='._*' \
  --exclude='*.log' \
  rig
aws s3 cp "$TARBALL" "s3://lore-bench-datasets-$ACCOUNT/_sync/rig-sync.tgz" --profile "$PROFILE" --quiet

# SSM runs the block under dash on some AMIs — ship base64 and exec bash.
SCRIPT='set -euo pipefail
aws s3 cp "s3://lore-bench-datasets-'"$ACCOUNT"'/_sync/rig-sync.tgz" /tmp/rig-sync.tgz --quiet
# tar only overwrites; it never deletes. Base patches are applied by glob, so a patch retired
# locally (e.g. the CAS fix once v0.10.1 carried it) must not linger here — prune, then extract
# restores whatever the local tree still has. Variants live in a subdirectory and are untouched.
rm -f /lore-bench/rig/patches/*.patch
tar xzf /tmp/rig-sync.tgz -C /lore-bench
chown -R participant:participant /lore-bench/rig
find /lore-bench/rig -name "._*" -delete
echo "synced: $(find /lore-bench/rig -name "*.tf" | wc -l) tf files, $(find /lore-bench/rig -name "*.sh" | wc -l) scripts"'
PARAMS=$(python3 -c '
import base64, json, sys
b64 = base64.b64encode(sys.stdin.buffer.read()).decode()
cmd = "echo %s | base64 -d > /tmp/.rig-sync.sh && bash /tmp/.rig-sync.sh" % b64
print(json.dumps({"commands": [cmd], "executionTimeout": ["300"]}))' <<< "$SCRIPT")

CMD_ID=$(aws ssm send-command --profile "$PROFILE" --region "$REGION" \
  --instance-ids "$ORCH" --document-name AWS-RunShellScript \
  --parameters "$PARAMS" --query 'Command.CommandId' --output text)
for _ in $(seq 1 30); do
  STATUS=$(aws ssm get-command-invocation --profile "$PROFILE" --region "$REGION" \
    --command-id "$CMD_ID" --instance-id "$ORCH" --query Status --output text 2>/dev/null || echo Pending)
  case "$STATUS" in Success|Failed|Cancelled|TimedOut) break ;; esac
  sleep 5
done
aws ssm get-command-invocation --profile "$PROFILE" --region "$REGION" \
  --command-id "$CMD_ID" --instance-id "$ORCH" \
  --query '{s:Status,o:StandardOutputContent,e:StandardErrorContent}' --output json \
  | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["s"]+":", d["o"].strip()); err=(d["e"] or "").strip(); print(err[-2000:] if err else "", end="")'
[[ "$STATUS" == Success ]]
