#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Experiment 02 — series initialization. Run ONCE before the first cell (after
# `fleet.sh apply A`):
#
#   1. Recycle the durable backend (fresh S3 bucket + DynamoDB tables) at the
#      REFERENCE shapes and stock image, and replace both pods (content-addressed
#      caches can't serve stale-wrong data, but stale entries would pollute
#      cache-size accounting for the whole series).
#   2. Enable S3 request metrics on the new bucket (needed BEFORE any import).
#   3. Import the four seed repos from the driver node:
#        02seed-sob-d / 02seed-sob-p   (Stack O Bot, direct / via pod1)
#        02seed-mer-d / 02seed-mer-p   (meridian-subset-200, direct / via pod1)
#      XOR bytes 251-254 — outside the per-cell allocation (idx*4+1..4).
#   4. Run fleet.sh prep-nodes A (seed/writer working copies + drip repos).
#
# The backend then persists for the WHOLE series: the instance shape is the only
# variable between cells. Cell 'a-ref' must run first — it re-measures the reference
# under the same suite every other cell gets.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HERE/../../.." && pwd)"
SERIES=${LORE_BENCH_SERIES:-02-instance-cache}   # LORE_BENCH_SERIES=lore-v0.10.1 for the Lore v0.10.1 series
OUT="$REPO_ROOT/docs/results/data/$SERIES/_seed"
mkdir -p "$OUT"
RUN_ID="$SERIES"

# shellcheck disable=SC1091
source "$HERE/lib.sh"

# reference row from cells.tsv keeps this honest
row=$(grep -v '^#' "$HERE/cells.tsv" | awk '$2 == "a-ref"')
read -r IDX CELL _ WT_TYPE EDGE_TYPE EDGE_COUNT IMAGE_SUFFIX WT_MEM WT_CACHE _ <<< "$row"
IMAGE_TAG="$LORE_IMAGE_SHA-$IMAGE_SUFFIX"
IMAGE_URI="$REG/loreserver:$IMAGE_TAG"

# Series AMI pins: reuse an existing ami-pins.env, else resolve current SSM values and
# freeze them for the series (run-cell.sh requires the file).
# AMI pins are per series: the 02 series keeps ami-pins.env (cited by its results doc); any other
# LORE_BENCH_SERIES gets ami-pins-<series>.env so a new series never reuses or overwrites them.
if [[ "$SERIES" == "02-instance-cache" ]]; then AMI_PINS_FILE="$HERE/ami-pins.env"; else AMI_PINS_FILE="$HERE/ami-pins-$SERIES.env"; fi
if [[ -f "$AMI_PINS_FILE" ]]; then
  # shellcheck disable=SC1091
  source "$AMI_PINS_FILE"
else
  EDGE_AMI=$(aws ssm get-parameter --profile "$PROFILE" --region "$REGION" \
    --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64 --query Parameter.Value --output text)
  WT_AMI=$(aws ssm get-parameter --profile "$PROFILE" --region "$REGION" \
    --name /aws/service/ecs/optimized-ami/amazon-linux-2023/arm64/recommended/image_id --query Parameter.Value --output text)
  printf '# AMI pins frozen by seed-series.sh (series %s)\nEDGE_AMI=%s\nWT_AMI=%s\n' "$SERIES" "$EDGE_AMI" "$WT_AMI" > "$AMI_PINS_FILE"
fi
AMI_FLAGS="-var edge_ami_id=$EDGE_AMI -var write_tier_ami_id=$WT_AMI"

log "recycling backend at reference shapes (wt=$WT_TYPE, ${EDGE_COUNT}x$EDGE_TYPE, $IMAGE_TAG)"
ssm_run "$ORCH" 3600 <<EOF | tee "$OUT/backbone-recycle.log"
set -euo pipefail
export AWS_REGION=$REGION HOME=/home/participant
sudo -u participant -H bash -c '
  set -euo pipefail
  cd /lore-bench/rig/backbone
  terraform init -input=false >/dev/null 2>&1 || true
  terraform destroy -target=module.lore.module.data -auto-approve \
    -var container_image=$IMAGE_URI \
    -var write_tier_instance_type=$WT_TYPE \
    -var edge_instance_type=$EDGE_TYPE \
    -var edge_pod_count=$EDGE_COUNT \
    -var write_tier_memory_reservation=$WT_MEM \
    -var write_tier_cache_max_size_bytes=$WT_CACHE \
    $AMI_FLAGS 2>&1 | tail -5
  terraform apply -auto-approve \
    -replace="module.edge[0].aws_instance.edge" \
    -replace="module.edge[1].aws_instance.edge" \
    -var container_image=$IMAGE_URI \
    -var write_tier_instance_type=$WT_TYPE \
    -var edge_instance_type=$EDGE_TYPE \
    -var edge_pod_count=$EDGE_COUNT \
    -var write_tier_memory_reservation=$WT_MEM \
    -var write_tier_cache_max_size_bytes=$WT_CACHE \
    $AMI_FLAGS 2>&1 | tail -12
'
EOF

backbone_outputs
log "new backend generation: $BUCKET"
bash "$HERE/../01-fragment-sweep/collect-metrics.sh" enable-request-metrics "$BUCKET" | tee -a "$OUT/orchestration.log"

# the data recycle changes table/bucket names in the task definition -> ECS redeploys;
# give the write tier a roll check too in case a prior cell left the wrong type
while read -r iid itype; do
  [[ -n "$iid" && "$itype" != "$WT_TYPE" ]] || continue
  log "write tier $iid is $itype, want $WT_TYPE — terminating in ASG"
  aws autoscaling terminate-instance-in-auto-scaling-group --profile "$PROFILE" --region "$REGION" \
    --instance-id "$iid" --no-should-decrement-desired-capacity >/dev/null
done <<< "$(aws ec2 describe-instances --profile "$PROFILE" --region "$REGION" \
  --filters "Name=tag:Name,Values=lore-dev-ecs-instance" "Name=instance-state-name,Values=running" \
  --query "Reservations[].Instances[].[InstanceId,InstanceType]" --output text)"

wait_pods_tls "${EDGE_IDS//,/ }"
wait_ecs_stable

FLEET=$(fleet_ids || true)
[[ -n "${FLEET// /}" ]] || { log "FATAL: no fleet (run fleet.sh apply A first)"; exit 1; }
read -r -a NODES <<< "$FLEET"
N1=${NODES[0]}

log "clearing stale working copies on ${#NODES[@]} nodes (old backend is gone)"
CMD_ID=$(ssm_send "$(IFS=,; echo "${NODES[*]}")" 300 <<'EOF'
set -euo pipefail
export CELL=seed IMAGE_TAG=seed BACKEND_GEN=seed WT_TYPE=seed EDGE_TYPE=seed
bash /work/harness/node-driver.sh cleanup all-runs
EOF
)
fleet_wait_all "$CMD_ID" 300 "${NODES[@]}" || { log "FATAL: cleanup failed"; exit 1; }

# trust refresh: pods were replaced above
log "trust refresh after pod replacement"
CMD_ID=$(ssm_send "$(IFS=,; echo "${NODES[*]}")" 600 <<EOF
set -euo pipefail
sed -i '/lore-bench\$/d' /etc/hosts
i=1
for ip in ${EDGE_PRIV//,/ }; do
  echo "\$ip edge-\$i.lore-bench" >> /etc/hosts
  i=\$((i+1))
done
cat /etc/ssl/certs/ca-certificates.crt > /etc/lore-bench/ca.pem
echo "$WT_CA_B64" | base64 -d >> /etc/lore-bench/ca.pem
for ip in ${EDGE_PRIV//,/ }; do
  ok=0
  for attempt in \$(seq 1 12); do
    if echo | openssl s_client -connect "\$ip:41337" 2>/dev/null | openssl x509 -outform PEM >> /etc/lore-bench/ca.pem; then ok=1; break; fi
    sleep 10
  done
  [[ \$ok == 1 ]] || { echo "FATAL: no cert from \$ip" >&2; exit 1; }
done
sed -i "s|^export LORE_BENCH_EDGE_IPS=.*|export LORE_BENCH_EDGE_IPS=\"${EDGE_PRIV//,/ }\"|" /etc/profile.d/lore-bench.sh
echo trust-refresh-ok
EOF
)
fleet_wait_all "$CMD_ID" 600 "${NODES[@]}" || { log "FATAL: trust refresh failed"; exit 1; }

log "importing seed repos from driver (bytes 251-254)"
ssm_run "$N1" 7200 <<EOF | tee "$OUT/seed-imports.log"
set -euo pipefail
export CELL=seed IMAGE_TAG=$IMAGE_TAG BACKEND_GEN=$BUCKET WT_TYPE=$WT_TYPE EDGE_TYPE=$EDGE_TYPE
bash /work/harness/node-driver.sh import sob direct 251 02seed-sob-d
bash /work/harness/node-driver.sh import sob pod1   252 02seed-sob-p
bash /work/harness/node-driver.sh import mer direct 253 02seed-mer-d
bash /work/harness/node-driver.sh import mer pod1   254 02seed-mer-p
EOF

log "running fleet node prep (seed/writer copies + drip repos)"
bash "$HERE/fleet.sh" prep-nodes A

log "SERIES SEEDED — backend $BUCKET. Run cells starting with: run-cell.sh a-ref"
