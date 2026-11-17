#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Bring the rig up at the pinned Lore release, v0.10.1 (workstation side; everything runs on the
# orchestration host over SSM). For a host that is already set up (README, "Getting started"): after
# a teardown, or from a parked rig (write-tier Auto Scaling group at 0, pods terminated).
# Steps, each resumable with --from <step>:
#   sync      rig/ tree -> orchestrator (/lore-bench/rig), terraform state untouched
#   image     build-loreserver.sh -> loreserver:95a9a834f184-stock (+ v0.10.1-stock) in ECR
#   client    build-lore-cli.sh v0101-stock -> s3://…/clients/v0101-stock/lore (same tree as the image)
#   auth      terraform apply rig/auth (creates the JWKS bucket/distribution/OAC if missing)
#   backbone  terraform apply rig/backbone at reference shapes with the new image, -replace both pods,
#             ASG back to 1/1 (parked drift is expected), then wait for pod TLS + ECS stable
# Then: fleet.sh apply A, seed-series.sh (recycles the data module) — see
# rig/experiments/02-instance-cache/README.md.
# Always region-explicit: a shell may carry AWS_REGION for another Region.
set -euo pipefail

FROM=sync
while [[ $# -gt 0 ]]; do case "$1" in --from) FROM=$2; shift 2 ;; *) echo "unknown arg $1" >&2; exit 2 ;; esac; done

HERE="$(cd "$(dirname "$0")" && pwd)"
EXP02="$HERE/experiments/02-instance-cache"
REPO_ROOT="$(cd "$HERE/.." && pwd)"
SERIES=${LORE_BENCH_SERIES:-lore-v0.10.1}
OUT="$REPO_ROOT/docs/results/data/$SERIES/_bringup"
mkdir -p "$OUT"
RUN_ID="$SERIES"
export AWS_REGION=us-east-2 AWS_DEFAULT_REGION=us-east-2
# shellcheck disable=SC1091
source "$EXP02/lib.sh"        # PROFILE, REGION, ORCH (LORE_BENCH_ORCH; see lib.sh), ssm_run, log, …

row=$(grep -v '^#' "$EXP02/cells.tsv" | awk '$2 == "a-ref"')
read -r _ _ _ WT_TYPE EDGE_TYPE EDGE_COUNT IMAGE_SUFFIX WT_MEM WT_CACHE _ <<< "$row"
IMAGE_TAG="$LORE_IMAGE_SHA-$IMAGE_SUFFIX"
IMAGE_URI="$REG/loreserver:$IMAGE_TAG"
LORE_COMMIT=95a9a834f18402cbacf43d43518c0ac771e029eb   # v0.10.1 — must equal the lore submodule pin

steps=(sync image client auth backbone)
run=0
for step in "${steps[@]}"; do
  [[ "$step" == "$FROM" ]] && run=1
  [[ "$run" == 1 ]] || { log "skip $step"; continue; }
  case "$step" in
  sync)
    log "sync rig/ to orchestrator $ORCH"
    bash "$REPO_ROOT/rig/sync-to-orchestrator.sh" | tee -a "$OUT/orchestration.log"
    ;;
  image)
    log "build server image $IMAGE_TAG on the orchestrator (~5 min native arm64)"
    ssm_run "$ORCH" 3600 <<EOF | tee "$OUT/build-loreserver.log"
set -euo pipefail
export AWS_REGION=$REGION HOME=/home/participant
sudo -u participant -H bash -c 'cd /lore-bench && bash rig/build-loreserver.sh $LORE_COMMIT $IMAGE_SUFFIX'
EOF
    # Verify against ECR, not the captured output: SSM caps StandardOutputContent at 24 kB and the
    # final PUSHED line is the first thing truncation drops.
    aws ecr describe-images --profile "$PROFILE" --region "$REGION" --repository-name loreserver --image-ids imageTag="$IMAGE_TAG" \
      --query 'imageDetails[0].imagePushedAt' --output text >/dev/null 2>&1 || { log "FATAL: $IMAGE_TAG not in ECR after the build"; exit 1; }
    log "ECR has loreserver:$IMAGE_TAG"
    ;;
  client)
    log "build client v0101-stock from the same tree (~10 min in ubuntu:24.04)"
    ssm_run "$ORCH" 3600 <<EOF | tee "$OUT/build-lore-cli.log"
set -euo pipefail
export AWS_REGION=$REGION HOME=/home/participant
sudo -u participant -H bash -c 'cd /lore-bench && bash rig/build-lore-cli.sh v0101-stock'
EOF
    # Verify the published artifact, not the capped SSM output (see the image step).
    aws s3 cp "$DATASETS/clients/v0101-stock/build-info.txt" "$OUT/client-build-info.txt" --profile "$PROFILE" --quiet \
      || { log "FATAL: no client build-info in $DATASETS/clients/v0101-stock/"; exit 1; }
    grep -q "lore_head=${LORE_COMMIT:0:12}" "$OUT/client-build-info.txt" && grep -q "dirty_files=0" "$OUT/client-build-info.txt" \
      || { log "FATAL: published client is not a clean build of $LORE_COMMIT: $(tr '\n' ' ' < "$OUT/client-build-info.txt")"; exit 1; }
    log "client published: $(grep -E 'sha256|glibc_max' "$OUT/client-build-info.txt" | tr '\n' ' ')"
    ;;
  auth)
    log "terraform apply rig/auth (JWKS resources)"
    ssm_run "$ORCH" 1800 <<EOF | tee "$OUT/auth-apply.log"
set -euo pipefail
export AWS_REGION=$REGION HOME=/home/participant
sudo -u participant -H bash -c '
  set -euo pipefail
  cd /lore-bench/rig/auth
  terraform init -input=false >/dev/null 2>&1 || true
  terraform apply -auto-approve 2>&1 | tail -8
  # --rotate: the script exits early when the signing key exists, which would leave the fresh
  # bucket without jwks.json; rotating costs nothing (no live tokens) and publishes the JWKS.
  bash ./setup-auth.sh --rotate 2>&1 | tail -3
'
EOF
    ;;
  backbone)
    AMI_FLAGS=""
    AMI_PINS_FILE="$EXP02/ami-pins-$SERIES.env"   # never the 02 series' ami-pins.env
    if [[ -f "$AMI_PINS_FILE" ]]; then
      # shellcheck disable=SC1091
      source "$AMI_PINS_FILE"; AMI_FLAGS="-var edge_ami_id=$EDGE_AMI -var write_tier_ami_id=$WT_AMI"
      log "using series AMI pins from $AMI_PINS_FILE"
    else
      log "no $AMI_PINS_FILE yet: the module resolves current AMIs; seed-series.sh freezes them for the series"
    fi
    # Parked pods were TERMINATED: terraform's refresh already plans them as new instances, and
    # -replace on a resource that refresh dropped from state errors out. Only replace pods that
    # are actually running (a re-run against a live backbone).
    REPLACE_FLAGS=""
    live=$(aws ec2 describe-instances --profile "$PROFILE" --region "$REGION" \
      --filters "Name=tag:Name,Values=*edge*" "Name=instance-state-name,Values=running" \
      --query 'length(Reservations[].Instances[])' --output text 2>/dev/null || echo 0)
    if [[ "${live:-0}" -gt 0 ]]; then
      i=0; while [[ $i -lt $EDGE_COUNT ]]; do REPLACE_FLAGS="$REPLACE_FLAGS -replace=module.edge[$i].aws_instance.edge"; i=$((i+1)); done
      log "pods are running — forcing replacement for a cold start"
    else
      log "no running pods — plain apply recreates them"
    fi
    log "backbone apply @ reference ($WT_TYPE, ${EDGE_COUNT}x$EDGE_TYPE, $IMAGE_TAG), ASG back to 1/1"
    ssm_run "$ORCH" 3600 <<EOF | tee "$OUT/backbone-apply.log"
set -euo pipefail
export AWS_REGION=$REGION HOME=/home/participant
sudo -u participant -H bash -c '
  set -euo pipefail
  cd /lore-bench/rig/backbone
  terraform init -input=false >/dev/null 2>&1 || true
  terraform apply -auto-approve $REPLACE_FLAGS \
    -var container_image=$IMAGE_URI \
    -var write_tier_instance_type=$WT_TYPE \
    -var edge_instance_type=$EDGE_TYPE \
    -var edge_pod_count=$EDGE_COUNT \
    -var write_tier_memory_reservation=$WT_MEM \
    -var write_tier_cache_max_size_bytes=$WT_CACHE \
    $AMI_FLAGS 2>&1 | tail -15
'
EOF
    backbone_outputs
    log "backend generation: $BUCKET; pods: $EDGE_IDS"
    wait_pods_tls "${EDGE_IDS//,/ }"
    wait_ecs_stable || { log "FATAL: write tier did not stabilize — check the ECS task logs for the DYNAMODB_FRAGMENT_STATE_TABLE start-up error"; exit 1; }
    log "write tier task RUNNING on $IMAGE_TAG — next: fleet.sh apply A, seed-series.sh (rig/experiments/02-instance-cache/README.md)"
    ;;
  esac
done
log "bring-up done through step '${steps[-1]}'"
