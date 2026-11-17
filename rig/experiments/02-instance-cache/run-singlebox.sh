#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Experiment 02 variant C — drive one single-box shape end to end.
#
#   run-singlebox.sh <c8gd.medium|c8gd.large|c8gd.xlarge|c8gd.2xlarge>
#   run-singlebox.sh --destroy
#
# Applies the singlebox stack at the given shape (terraform on the orchestrator; the
# instance is replaced per shape via terraform_data), waits until loreserver serves,
# asserts provenance, points the fleet's stable name singlebox.lore-bench at it, then
# runs the ceiling suite from the driver node: import sob+mer, cold/warm clones, S8.
# No CloudWatch collection — there is no S3/DynamoDB backend; that's the point.
set -euo pipefail

SHAPE=${1:?shape or --destroy}

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HERE/../../.." && pwd)"
IMAGE_SUFFIX="stock"

case "$SHAPE" in
  --destroy)      SHORT="_destroy" ;;
  c8gd.medium)    SHORT=c8m;  SHAPE_IDX=0 ;;
  c8gd.large)     SHORT=c8l;  SHAPE_IDX=1 ;;
  c8gd.xlarge)    SHORT=c8x;  SHAPE_IDX=2 ;;
  c8gd.2xlarge)   SHORT=c82x; SHAPE_IDX=3 ;;
  *) echo "unsupported shape $SHAPE" >&2; exit 2 ;;
esac
CELL="c-$SHORT"
# _destroy must not create a c-* dir that analyze.py would treat as a phantom cell
if [[ "$SHAPE" == "--destroy" ]]; then
  OUT="$REPO_ROOT/docs/results/data/02-instance-cache/_singlebox-destroy"
else
  OUT="$REPO_ROOT/docs/results/data/02-instance-cache/$CELL"
fi
mkdir -p "$OUT"
RUN_ID="02-instance-cache"

# shellcheck disable=SC1091
source "$HERE/lib.sh"

IMAGE_TAG="$LORE_IMAGE_SHA-$IMAGE_SUFFIX"
IMAGE_URI="$REG/loreserver:$IMAGE_TAG"

# series AMI pin (same AL2023 arm64 image family as the pods)
# shellcheck disable=SC1091
source "$HERE/ami-pins.env"
[[ -n "${SINGLEBOX_AMI:-}" ]] || { echo "FATAL: SINGLEBOX_AMI missing from ami-pins.env" >&2; exit 1; }

if [[ "$SHAPE" == "--destroy" ]]; then
  log "destroying singlebox stack"
  ssm_run "$ORCH" 900 <<EOF | tee -a "$OUT/orchestration.log"
set -euo pipefail
export AWS_REGION=$REGION HOME=/home/participant
sudo -u participant -H bash -c '
  set -euo pipefail
  cd /lore-bench/rig/experiments/02-instance-cache/singlebox
  terraform destroy -auto-approve -var container_image=$IMAGE_URI 2>&1 | tail -3
'
EOF
  exit 0
fi

# ---------------------------------------------------------------- 1. apply
log "singlebox cell $CELL: applying $SHAPE"
ssm_run "$ORCH" 1800 <<EOF | tee "$OUT/apply.log"
set -euo pipefail
export AWS_REGION=$REGION HOME=/home/participant
sudo -u participant -H bash -c '
  set -euo pipefail
  cd /lore-bench/rig/experiments/02-instance-cache/singlebox
  terraform init -input=false >/dev/null 2>&1 || terraform init -input=false
  terraform apply -auto-approve -var instance_type=$SHAPE -var container_image=$IMAGE_URI \
    -var ami_id=$SINGLEBOX_AMI -var run_nonce=$(date -u +%Y%m%dT%H%M%SZ) 2>&1 | tail -8
  terraform output -json | python3 -c "
import json, sys
o = json.load(sys.stdin)
print(\"BOX_ID=\" + o[\"instance_id\"][\"value\"])
print(\"BOX_IP=\" + o[\"private_ip\"][\"value\"])
"
'
EOF
BOX_ID=$(grep -o 'BOX_ID=i-[0-9a-f]*' "$OUT/apply.log" | tail -1 | cut -d= -f2)
BOX_IP=$(grep -o 'BOX_IP=[0-9.]*' "$OUT/apply.log" | tail -1 | cut -d= -f2)
[[ -n "$BOX_ID" && -n "$BOX_IP" ]] || { log "FATAL: no singlebox outputs"; exit 1; }
log "singlebox: $BOX_ID at $BOX_IP"

# ---------------------------------------------------------------- 2. wait + provenance
log "waiting for loreserver on the box"
READY=0
for i in $(seq 1 50); do
  if ssm_run "$BOX_ID" 60 <<'EOF' >/dev/null 2>&1
docker inspect -f '{{.State.Running}}' singlebox 2>/dev/null | grep -q true && ss -ltn | grep -q ':41337'
EOF
  then READY=1; break; fi
  sleep 10
done
[[ "$READY" == 1 ]] || { log "FATAL: singlebox never served (check cloud-init / SIGILL)"; exit 1; }

live_type=$(aws ec2 describe-instances --profile "$PROFILE" --region "$REGION" \
  --instance-ids "$BOX_ID" --query "Reservations[0].Instances[0].InstanceType" --output text)
[[ "$live_type" == "$SHAPE" ]] || { log "FATAL: live type $live_type != $SHAPE"; exit 1; }
box_image=$(ssm_run "$BOX_ID" 120 <<'EOF' 2>/dev/null | tail -1
docker inspect singlebox --format '{{.Config.Image}}'
EOF
)
[[ "$box_image" == *":$IMAGE_TAG" ]] || { log "FATAL: box image '$box_image' != :$IMAGE_TAG"; exit 1; }
log "provenance OK: $SHAPE / $IMAGE_TAG"

# ---------------------------------------------------------------- 3. fleet trust
backbone_outputs   # for WT_CA_B64 + EDGE_PRIV (bundle rebuild must keep pod certs)
FLEET=$(fleet_ids)
read -r -a NODES <<< "$FLEET"
N1=${NODES[0]}
[[ -n "$N1" ]] || { log "FATAL: no fleet"; exit 1; }

log "pointing singlebox.lore-bench at $BOX_IP on ${#NODES[@]} nodes (full bundle rebuild)"
CMD_ID=$(ssm_send "$(IFS=,; echo "${NODES[*]}")" 600 <<EOF
set -euo pipefail
sed -i '/singlebox.lore-bench\$/d' /etc/hosts
echo "$BOX_IP singlebox.lore-bench" >> /etc/hosts
cat /etc/ssl/certs/ca-certificates.crt > /etc/lore-bench/ca.pem
echo "$WT_CA_B64" | base64 -d >> /etc/lore-bench/ca.pem
for ip in ${EDGE_PRIV//,/ }; do
  echo | openssl s_client -connect "\$ip:41337" 2>/dev/null | openssl x509 -outform PEM >> /etc/lore-bench/ca.pem \
    || echo "WARN: no cert from pod \$ip (variant C does not need the pods)" >&2
done
ok=0
for attempt in \$(seq 1 12); do
  if echo | openssl s_client -connect "$BOX_IP:41337" 2>/dev/null | openssl x509 -outform PEM >> /etc/lore-bench/ca.pem; then ok=1; break; fi
  sleep 10
done
[[ \$ok == 1 ]] || { echo "FATAL: no cert from singlebox $BOX_IP" >&2; exit 1; }
echo trust-ok
EOF
)
fleet_wait_all "$CMD_ID" 600 "${NODES[@]}" || { log "FATAL: trust refresh failed"; exit 1; }

# ---------------------------------------------------------------- 4. sampler + suite
SAMPLER_B64=$(base64 < "$HERE/sampler.sh" | tr -d '\n')
ssm_run "$BOX_ID" 120 <<EOF >/dev/null || log "WARN: sampler start failed"
echo "$SAMPLER_B64" | base64 -d > /tmp/sampler.sh
bash /tmp/sampler.sh start $CELL
EOF

NODE_ENV="export CELL=$CELL IMAGE_TAG=$IMAGE_TAG BACKEND_GEN=singlebox WT_TYPE=$SHAPE EDGE_TYPE=none"
B1=$((200 + SHAPE_IDX * 2)); B2=$((201 + SHAPE_IDX * 2))   # outside cells.tsv (<=76) and seed (251-254) ranges

phase() { # label timeout subcmd args...
  local label=$1 timeout=$2; shift 2
  local t0 t1
  t0=$(date -u +%FT%TZ)
  log "PHASE $label: node-driver $*"
  if ssm_run "$N1" "$timeout" <<EOF 2>&1 | tee -a "$OUT/phases.log"
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh $*
EOF
  then log "PHASE $label OK"; else log "PHASE $label FAILED"; return 1; fi
  t1=$(date -u +%FT%TZ)
  echo "$label $t0 $t1" >> "$OUT/windows.tsv"
}

# The box is replaced (empty) per shape, but the driver's working copies survive —
# stale dirs would make mkrepo-drip no-op against a server that has no such repo
# (review finding). Clear every singlebox-remote dir first.
phase clean-stale 300 cleanup run-dir drip-single
phase clean-t1 120 cleanup run-dir "clone-02$CELL-sob-t1"
phase clean-t2 120 cleanup run-dir "clone-02$CELL-sob-t2"
phase clean-t3 120 cleanup run-dir "clone-02$CELL-mer-t3"
phase clean-t4 120 cleanup run-dir "clone-02$CELL-mer-t4"
phase clean-sob 300 cleanup run-dir "02$CELL-sob"
phase clean-mer 300 cleanup run-dir "02$CELL-mer"

phase import-sob 1800 import sob single "$B1" "02$CELL-sob"
phase import-mer 3600 import mer single "$B2" "02$CELL-mer"
phase clone-sob-cold 900 clone sob "02$CELL-sob" single cold t1
phase clone-sob-warm 900 clone sob "02$CELL-sob" single warm t2
phase clone-mer-cold 3600 clone mer "02$CELL-mer" single cold t3
phase clone-mer-warm 3600 clone mer "02$CELL-mer" single warm t4
phase mkrepo 900 mkrepo-drip single
phase s8 1800 s8 single 20 "${CELL}s8"

# ---------------------------------------------------------------- 5. collect
ssm_run "$BOX_ID" 300 <<EOF > "$OUT/sampler-$CELL-wt-$BOX_ID.txt" 2>&1 || log "WARN: sampler stop failed"
echo "$SAMPLER_B64" | base64 -d > /tmp/sampler.sh
bash /tmp/sampler.sh stop $CELL "s3://$RESULTS_BUCKET/$RUN_ID/sampler-$CELL-wt.tsv"
EOF
aws s3 cp "s3://$RESULTS_BUCKET/$RUN_ID/" "$OUT/" --recursive --profile "$PROFILE" \
  --exclude "*" --include "02-$CELL-*.jsonl" --include "sampler-$CELL-*" --quiet || true
log "CELL $CELL COMPLETE — results in $OUT"
