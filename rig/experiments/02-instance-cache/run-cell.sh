#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Experiment 02 — drive ONE sizing cell end to end from the workstation.
#
#   run-cell.sh <cell> [--resume-from <phase-label>] [--skip-apply]
#
# A cell = one (write-tier shape × edge-pod shape × image) configuration from
# cells.tsv. Steps: (1) retarget the backbone (terraform on the orchestrator over SSM;
# pods are replaced automatically on shape/image change via the module's terraform_data
# trigger — fresh NVMe + fresh cloud-init, deliberately cold caches); (2) roll the
# write-tier ASG instance if its type doesn't match (ASG launch-template changes do NOT
# replace running instances by themselves); (3) provenance asserts — the cell aborts
# rather than measure the wrong shape/image; (4) refresh fleet trust bundles + stable
# pod-name /etc/hosts entries; (5) run the tier's scenario suite; (6) collect CloudWatch
# windows, pod cache sizes, resource-sampler series, and node JSONLs.
#
# The durable backend (S3 + DynamoDB) is NOT recycled between cells — the instance
# shape is the only variable. Seed repos come from seed-series.sh.
set -euo pipefail

CELL_ARG=${1:?cell label (see cells.tsv)}; shift
RESUME_FROM=""
SKIP_APPLY=0
PREPARE_ONLY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --resume-from) RESUME_FROM=$2; shift 2 ;;
    --skip-apply)  SKIP_APPLY=1; shift ;;
    --prepare-only) PREPARE_ONLY=1; shift ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HERE/../../.." && pwd)"
SERIES=${LORE_BENCH_SERIES:-02-instance-cache}   # LORE_BENCH_SERIES=lore-v0.10.1 for the Lore v0.10.1 series
OUT="$REPO_ROOT/docs/results/data/$SERIES/$CELL_ARG"
mkdir -p "$OUT"
RUN_ID="$SERIES"

# shellcheck disable=SC1091
source "$HERE/lib.sh"

# Series AMI pins (CLAUDE.md: pin AMIs within a series; the modules' SSM lookups would
# otherwise re-resolve per apply and replace pods / change roll targets mid-series).
# AMI pins are per series: the 02 series keeps ami-pins.env (cited by its results doc); any other
# LORE_BENCH_SERIES gets ami-pins-<series>.env so a new series never reuses or overwrites them.
if [[ "$SERIES" == "02-instance-cache" ]]; then AMI_PINS_FILE="$HERE/ami-pins.env"; else AMI_PINS_FILE="$HERE/ami-pins-$SERIES.env"; fi
# shellcheck disable=SC1091
source "$AMI_PINS_FILE"
[[ -n "${EDGE_AMI:-}" && -n "${WT_AMI:-}" ]] || { echo "FATAL: $AMI_PINS_FILE missing pins (run seed-series.sh first)" >&2; exit 1; }

# ---------------------------------------------------------------- cell row
row=$(grep -v '^#' "$HERE/cells.tsv" | awk -v c="$CELL_ARG" '$2 == c')
[[ -n "$row" ]] || { echo "unknown cell $CELL_ARG" >&2; exit 2; }
read -r IDX CELL TIER_PHASE WT_TYPE EDGE_TYPE EDGE_COUNT IMAGE_SUFFIX WT_MEM WT_CACHE TIER <<< "$row"
IMAGE_TAG="$LORE_IMAGE_SHA-$IMAGE_SUFFIX"
IMAGE_URI="$REG/loreserver:$IMAGE_TAG"
log "cell $CELL (idx $IDX, phase $TIER_PHASE): wt=$WT_TYPE edge=${EDGE_COUNT}x$EDGE_TYPE image=$IMAGE_TAG"

# ---------------------------------------------------------------- 1. backbone apply
# Phase B measures cold-pod hydration: pods only replace on shape/image change, so
# consecutive same-edge cells (b-wx -> b-wl) would silently run "cold" phases against
# warm pods (review finding). Force fresh pods for every B cell.
REPLACE_FLAGS=""
if [[ "$TIER_PHASE" == "B" ]]; then
  i=0
  while [[ $i -lt $EDGE_COUNT ]]; do
    REPLACE_FLAGS="$REPLACE_FLAGS -replace=module.edge[$i].aws_instance.edge"
    i=$((i+1))
  done
fi

if [[ "$SKIP_APPLY" == 0 && -z "$RESUME_FROM" ]]; then
  log "retargeting backbone (this replaces pods on shape/image change)"
  ssm_run "$ORCH" 2400 <<EOF | tee "$OUT/backbone-apply.log"
set -euo pipefail
export AWS_REGION=$REGION HOME=/home/participant
sudo -u participant -H bash -c '
  set -euo pipefail
  cd /lore-bench/rig/backbone
  terraform init -input=false -upgrade=false >/dev/null 2>&1 || terraform init -input=false >/dev/null
  terraform apply -auto-approve $REPLACE_FLAGS \
    -var container_image=$IMAGE_URI \
    -var write_tier_instance_type=$WT_TYPE \
    -var edge_instance_type=$EDGE_TYPE \
    -var edge_pod_count=$EDGE_COUNT \
    -var write_tier_memory_reservation=$WT_MEM \
    -var write_tier_cache_max_size_bytes=$WT_CACHE \
    -var edge_ami_id=$EDGE_AMI \
    -var write_tier_ami_id=$WT_AMI 2>&1 | tail -12
'
EOF
fi

backbone_outputs
log "backend generation: $BUCKET"

# ---------------------------------------------------------------- 2. write-tier roll
# An ASG launch-template change does not touch the running instance. If the live
# write-tier instance type differs from the cell's, terminate it in the ASG (capacity
# preserved) and wait for the replacement + ECS task placement.
wt_instance() {
  aws ec2 describe-instances --profile "$PROFILE" --region "$REGION" \
    --filters "Name=tag:Name,Values=lore-dev-ecs-instance" "Name=instance-state-name,Values=running" \
    --query "Reservations[].Instances[].[InstanceId,InstanceType]" --output text
}
if [[ -z "$RESUME_FROM" ]]; then
  NEED_ROLL=0
  while read -r iid itype; do
    [[ -n "$iid" ]] || continue
    if [[ "$itype" != "$WT_TYPE" ]]; then
      NEED_ROLL=1
      log "write tier $iid is $itype, want $WT_TYPE — terminating in ASG"
      aws autoscaling terminate-instance-in-auto-scaling-group --profile "$PROFILE" --region "$REGION" \
        --instance-id "$iid" --no-should-decrement-desired-capacity >/dev/null
    fi
  done <<< "$(wt_instance)"
  if [[ "$NEED_ROLL" == 1 ]]; then
    log "waiting for replacement write-tier instance ($WT_TYPE)"
    for i in $(seq 1 90); do
      cur=$(wt_instance | awk '{print $2}' | sort -u | tr '\n' ',')
      [[ "$cur" == "$WT_TYPE," ]] && { log "  write tier now $WT_TYPE"; break; }
      # ECS managed scaling can launch a surplus instance mid-deployment; any
      # wrong-type straggler must also be rolled or the poll never converges.
      # A straggler stuck in Terminating:Wait is held by the ECS drain lifecycle
      # hook (observed wedged >25 min during an image-change deployment) — complete
      # the hook rather than wait it out.
      while read -r iid itype; do
        [[ -n "$iid" && "$itype" != "$WT_TYPE" ]] || continue
        lstate=$(aws autoscaling describe-auto-scaling-instances --profile "$PROFILE" --region "$REGION" \
          --instance-ids "$iid" --query "AutoScalingInstances[0].LifecycleState" --output text 2>/dev/null || echo "")
        if [[ "$lstate" == "Terminating:Wait" ]]; then
          log "  straggler $iid ($itype) held by drain hook — completing lifecycle action"
          asg=$(aws autoscaling describe-auto-scaling-instances --profile "$PROFILE" --region "$REGION" \
            --instance-ids "$iid" --query "AutoScalingInstances[0].AutoScalingGroupName" --output text)
          hook=$(aws autoscaling describe-lifecycle-hooks --profile "$PROFILE" --region "$REGION" \
            --auto-scaling-group-name "$asg" \
            --query "LifecycleHooks[?LifecycleTransition=='autoscaling:EC2_INSTANCE_TERMINATING'].LifecycleHookName | [0]" --output text)
          aws autoscaling complete-lifecycle-action --profile "$PROFILE" --region "$REGION" \
            --auto-scaling-group-name "$asg" --lifecycle-hook-name "$hook" \
            --instance-id "$iid" --lifecycle-action-result CONTINUE >/dev/null 2>&1 || true
        else
          log "  terminating wrong-type straggler $iid ($itype)"
          aws autoscaling terminate-instance-in-auto-scaling-group --profile "$PROFILE" --region "$REGION" \
            --instance-id "$iid" --no-should-decrement-desired-capacity >/dev/null 2>&1 || true
        fi
      done <<< "$(wt_instance)"
      [[ $i -lt 90 ]] || { log "FATAL: write tier never became $WT_TYPE (is: $cur)"; exit 1; }
      sleep 10
    done
  fi
fi

# ---------------------------------------------------------------- 3. wait + provenance
if [[ -z "$RESUME_FROM" ]]; then
  wait_pods_tls "${EDGE_IDS//,/ }"
  wait_ecs_stable

  # provenance asserts — never measure the wrong thing
  wt_types=$(wt_instance | awk '{print $2}' | sort -u | tr '\n' ' ')
  [[ "$wt_types" == "$WT_TYPE " ]] || { log "FATAL: write tier type '$wt_types' != $WT_TYPE"; exit 1; }
  edge_types=$(aws ec2 describe-instances --profile "$PROFILE" --region "$REGION" \
    --instance-ids ${EDGE_IDS//,/ } --query "Reservations[].Instances[].InstanceType" --output text | tr '\t' ' ')
  for t in $edge_types; do
    [[ "$t" == "$EDGE_TYPE" ]] || { log "FATAL: edge pod type $t != $EDGE_TYPE"; exit 1; }
  done
  cluster=$(aws ecs list-clusters --profile "$PROFILE" --region "$REGION" --query 'clusterArns[?contains(@, `lore`)]|[0]' --output text)
  svc=$(aws ecs list-services --profile "$PROFILE" --region "$REGION" --cluster "$cluster" --query 'serviceArns[0]' --output text)
  taskdef=$(aws ecs describe-services --profile "$PROFILE" --region "$REGION" --cluster "$cluster" --services "$svc" --query 'services[0].taskDefinition' --output text)
  wt_image=$(aws ecs describe-task-definition --profile "$PROFILE" --region "$REGION" --task-definition "$taskdef" \
    --query "taskDefinition.containerDefinitions[?name=='loreserver']|[0].image" --output text)
  [[ "$wt_image" == *":$IMAGE_TAG" ]] || { log "FATAL: write tier image $wt_image != :$IMAGE_TAG"; exit 1; }
  for id in ${EDGE_IDS//,/ }; do
    pod_image=$(ssm_run "$id" 360 <<'EOF' 2>/dev/null | tail -1
for i in $(seq 1 30); do
  img=$(docker inspect edge-pod --format '{{.Config.Image}}' 2>/dev/null) && { echo "$img"; exit 0; }
  sleep 10
done
echo NONE
EOF
    ) || pod_image="${pod_image:-NONE}"
    [[ "$pod_image" == *":$IMAGE_TAG" ]] || { log "FATAL: pod $id image '$pod_image' != :$IMAGE_TAG"; exit 1; }
  done
  log "provenance OK: wt=$WT_TYPE image=$IMAGE_TAG pods=${EDGE_COUNT}x$EDGE_TYPE"
fi

# ---------------------------------------------------------------- 4. fleet refresh
FLEET=$(fleet_ids)
[[ -n "$FLEET" ]] || { log "FATAL: no fleet nodes (run fleet.sh first)"; exit 1; }
read -r -a NODES <<< "$FLEET"
N1=${NODES[0]}
log "fleet: ${#NODES[@]} nodes (driver $N1)"

if [[ -z "$RESUME_FROM" ]]; then
  log "refreshing fleet trust bundles + stable pod names"
  CMD_ID=$(ssm_send "$(IFS=,; echo "${NODES[*]}")" 600 <<EOF
set -euo pipefail
# stable pod names -> current private IPs
sed -i '/lore-bench$/d' /etc/hosts
i=1
for ip in ${EDGE_PRIV//,/ }; do
  echo "\$ip edge-\$i.lore-bench" >> /etc/hosts
  i=\$((i+1))
done
# trust bundle: system CAs + write-tier CA + current pod certs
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
# refresh the edge-ip env line
sed -i "s|^export LORE_BENCH_EDGE_IPS=.*|export LORE_BENCH_EDGE_IPS=\"${EDGE_PRIV//,/ }\"|" /etc/profile.d/lore-bench.sh
echo trust-refresh-ok
EOF
  )
  fleet_wait_all "$CMD_ID" 600 "${NODES[@]}" || { log "FATAL: trust refresh failed"; exit 1; }
fi

# always push the harness — resumed runs must execute the CURRENT driver
if true; then
  log "pushing harness"
  tar czf /tmp/harness-02.tgz -C "$HERE" node-driver.sh -C "$REPO_ROOT/rig/datasets" hydrate.sh
  aws s3 cp /tmp/harness-02.tgz "$DATASETS/_sync/harness-02.tgz" --profile "$PROFILE" --quiet
  CMD_ID=$(ssm_send "$(IFS=,; echo "${NODES[*]}")" 300 <<EOF
set -euo pipefail
mkdir -p /work/harness
aws s3 cp "$DATASETS/_sync/harness-02.tgz" /tmp/harness-02.tgz --quiet
tar xzf /tmp/harness-02.tgz -C /work/harness
chmod +x /work/harness/*.sh
sha256sum /usr/local/bin/lore
EOF
  )
  fleet_wait_all "$CMD_ID" 300 "${NODES[@]}" || { log "FATAL: harness push failed"; exit 1; }
fi

# --prepare-only: infrastructure at the cell's shapes, provenance-checked and
# trust-refreshed, but no measurements (used to restore reference shapes before A2)
if [[ "$PREPARE_ONLY" == 1 ]]; then
  log "prepare-only: infrastructure ready at $WT_TYPE / ${EDGE_COUNT}x$EDGE_TYPE — exiting before suite"
  exit 0
fi

# ---------------------------------------------------------------- 5. samplers
wt_task_host() { # the instance actually hosting the write-tier task, not just any ASG member
  local cluster task ci host
  cluster=$(aws ecs list-clusters --profile "$PROFILE" --region "$REGION" --query 'clusterArns[?contains(@, `lore`)]|[0]' --output text)
  task=$(aws ecs list-tasks --profile "$PROFILE" --region "$REGION" --cluster "$cluster" --desired-status RUNNING --query 'taskArns[0]' --output text 2>/dev/null) || task=""
  if [[ -n "$task" && "$task" != None ]]; then
    ci=$(aws ecs describe-tasks --profile "$PROFILE" --region "$REGION" --cluster "$cluster" --tasks "$task" --query 'tasks[0].containerInstanceArn' --output text 2>/dev/null) || ci=""
    if [[ -n "$ci" && "$ci" != None ]]; then
      host=$(aws ecs describe-container-instances --profile "$PROFILE" --region "$REGION" --cluster "$cluster" --container-instances "$ci" --query 'containerInstances[0].ec2InstanceId' --output text 2>/dev/null) || host=""
      [[ -n "$host" && "$host" != None ]] && { echo "$host"; return; }
    fi
  fi
  wt_instance | awk 'NR==1{print $1}'   # fallback
}
WT_HOST=$(wt_task_host)
# role-tagged sampler artifacts so analyze.py can attribute saturation to the right
# spec (hostname-only names were unmappable — review finding)
SAMPLER_IDS=("$WT_HOST"); SAMPLER_ROLES=("wt")
_pn=0
for id in ${EDGE_IDS//,/ }; do
  _pn=$((_pn+1)); SAMPLER_IDS+=("$id"); SAMPLER_ROLES+=("pod$_pn")
done
SAMPLER_HOSTS="${SAMPLER_IDS[*]}"
push_sampler() {
  local b64
  b64=$(base64 < "$HERE/sampler.sh" | tr -d '\n')
  for id in "${SAMPLER_IDS[@]}"; do
    ssm_run "$id" 120 <<EOF >/dev/null || log "WARN: sampler $1 failed on $id"
echo "$b64" | base64 -d > /tmp/sampler.sh
bash /tmp/sampler.sh $1 $CELL ${2:-}
EOF
  done
}
if [[ -z "$RESUME_FROM" ]]; then
  log "starting resource samplers on $SAMPLER_HOSTS (roles: ${SAMPLER_ROLES[*]})"
  push_sampler start
fi

# ---------------------------------------------------------------- 6. phase machinery
RUN_STAMP=$(date -u +%Y%m%dT%H%M%SZ)
echo "$RUN_STAMP" >> "$OUT/run-stamps"
NODE_ENV="export CELL=$CELL IMAGE_TAG=$IMAGE_TAG BACKEND_GEN=$BUCKET WT_TYPE=$WT_TYPE EDGE_TYPE=$EDGE_TYPE RUN_STAMP=$RUN_STAMP"

PHASE_RAN=1
skip_check() { # label -> 0 if should run
  if [[ -n "$RESUME_FROM" ]]; then
    if [[ "$1" == "$RESUME_FROM" ]]; then RESUME_FROM=""; else
      log "PHASE $1 skipped (resuming from $RESUME_FROM)"; PHASE_RAN=0; return 1
    fi
  fi
  PHASE_RAN=1
}

phase1() { # label timeout subcmd args...   (driver node)
  local label=$1 timeout=$2; shift 2
  skip_check "$label" || return 0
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

phaseN() { # label timeout ids... -- subcmd args...  (same command, many nodes)
  local label=$1 timeout=$2; shift 2
  local ids=()
  while [[ "$1" != "--" ]]; do ids+=("$1"); shift; done; shift
  skip_check "$label" || return 0
  local t0 t1
  t0=$(date -u +%FT%TZ)
  log "PHASE $label on ${#ids[@]} nodes: node-driver $*"
  local cmd_id
  cmd_id=$(ssm_send "$(IFS=,; echo "${ids[*]}")" "$timeout" <<EOF
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh $*
EOF
  )
  if fleet_wait_all "$cmd_id" "$timeout" "${ids[@]}"; then
    log "PHASE $label OK (all ${#ids[@]} nodes)"
  else
    log "PHASE $label: some nodes FAILED (continuing; JSONL records per-node ok flags)"
  fi
  t1=$(date -u +%FT%TZ)
  echo "$label $t0 $t1" >> "$OUT/windows.tsv"
}

collect_window() { # label
  [[ "$PHASE_RAN" == 1 ]] || return 0
  local label=$1 START END
  read -r _ START END <<< "$(grep "^$label " "$OUT/windows.tsv" | tail -1)"
  [[ -n "$START" ]] || return 0
  bash "$HERE/../01-fragment-sweep/collect-metrics.sh" window "$BUCKET" "$START" "$END" "$OUT/window-$label.json" \
    | tee -a "$OUT/orchestration.log" || true
}

pod_cache() { # label
  [[ "$PHASE_RAN" == 1 ]] || return 0
  local label=$1 n=0
  for id in ${EDGE_IDS//,/ }; do
    n=$((n+1))
    local size
    size=$(ssm_run "$id" 120 <<'EOF' 2>/dev/null | grep -o '^[0-9]*' | head -1
du -sb /srv/urc 2>/dev/null | cut -f1
EOF
    ) || size="?"
    log "POD_CACHE $label pod$n($id): ${size:-?} bytes"
    echo -e "$label\tpod$n\t$id\t${size:-?}" >> "$OUT/pod-cache.tsv"
  done
}

# storm: writer commits a delta, then N nodes sync at a shared barrier.
storm() { # label corpus src spec seed tag timeout syncer-ids...
  local label=$1 corpus=$2 src=$3 spec=$4 seed=$5 tag=$6 timeout=$7; shift 7
  local syncers=("$@")
  skip_check "$label" || return 0
  PHASE_RAN=1
  local t0 t1 T0
  t0=$(date -u +%FT%TZ)
  log "PHASE $label: delta ($spec, seed $seed) + ${#syncers[@]}-node storm via $src"
  local seedrepo="02seed-$corpus-${src:0:1}"   # 02seed-sob-d / 02seed-sob-p / 02seed-mer-p ...
  if ! ssm_run "$N1" 1800 <<EOF 2>&1 | tee -a "$OUT/phases.log"
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh churn-delta $corpus $seedrepo $src $spec $seed $tag
EOF
  then log "PHASE $label FAILED (writer delta)"; return 1; fi
  T0=$(( $(date +%s) + 30 + ${#syncers[@]} ))
  local cmd_id
  cmd_id=$(ssm_send "$(IFS=,; echo "${syncers[*]}")" "$timeout" <<EOF
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh storm-sync $corpus $seedrepo $src $T0 $tag
EOF
  )
  if fleet_wait_all "$cmd_id" "$timeout" "${syncers[@]}"; then
    log "PHASE $label OK (${#syncers[@]} syncers)"
  else
    log "PHASE $label: some syncers FAILED (JSONL has per-node detail)"
  fi
  t1=$(date -u +%FT%TZ)
  echo "$label $t0 $t1" >> "$OUT/windows.tsv"
}

# ---------------------------------------------------------------- 7. tier suites
B1=$((IDX*4+1)); B2=$((IDX*4+2)); B3=$((IDX*4+3)); B4=$((IDX*4+4))
# SEED_OFFSET: recovery reruns of a cell's storms must never reuse a partially
# consumed churn seed (export SEED_OFFSET=n to shift within the cell's idx*10 range)
S1=$((IDX*10+1+${SEED_OFFSET:-0})); S2=$((IDX*10+2+${SEED_OFFSET:-0})); S3=$((IDX*10+3+${SEED_OFFSET:-0}))
A_NODES=("${NODES[@]:0:3}")   # small-tier client count is part of the treatment

suite_A() {
  # S5 — the write tier's NVMe is factory-fresh after the shape roll: the first direct
  # clone hydrates the local tier from S3 while serving; the second reads it warm.
  phase1 s5-sob-cold  900  clone sob 02seed-sob-d direct cold s5c1;  collect_window s5-sob-cold
  phase1 s5-sob-warm  900  clone sob 02seed-sob-d direct warm s5c2
  phase1 s5-mer-cold  3600 clone mer 02seed-mer-d direct cold s5m1;  collect_window s5-mer-cold
  phase1 s5-mer-warm  3600 clone mer 02seed-mer-d direct warm s5m2
  pod_cache before-pod-clone
  # prime pass makes the following "warm" label true regardless of whether this cell
  # replaced the pods (image flips do; wt-only changes don't) — review finding
  phase1 pod-clone-prime 900 clone sob 02seed-sob-p pod1 prime pc0
  phase1 pod-clone-sob 900 clone sob 02seed-sob-p pod1 warm pc1

  phase1 import-d-sob 1800 import sob direct $B1 02c${IDX}dsob;      collect_window import-d-sob
  phase1 import-d-mer 3600 import mer direct $B2 02c${IDX}dmer;      collect_window import-d-mer
  phase1 import-p-sob 1800 import sob pod1   $B3 02c${IDX}psob
  phase1 import-p-mer 3600 import mer pod1   $B4 02c${IDX}pmer;      collect_window import-p-mer
  pod_cache after-pod-imports

  storm storm-direct sob direct largest:50:10:65536 $S1 ${CELL}sd 900 "${A_NODES[@]}"
  collect_window storm-direct
  storm storm-pod    sob pod1   largest:50:10:65536 $S2 ${CELL}sp 900 "${A_NODES[@]}"
  collect_window storm-pod

  phase1 s8-direct 1800 s8 direct 20 ${CELL}s8 || log "s8 failed — continuing to drip"
  collect_window s8-direct

  local T0=$(( $(date +%s) + 30 ))
  phaseN drip-direct 900 "${A_NODES[@]}" -- drip direct 10 $T0 ${CELL}dr
  collect_window drip-direct
}

suite_B() {
  # pods are fresh (cold) — hydrate each through the write tier's warm local tier
  pod_cache cold-start
  phase1 pod1-hydrate 3600 clone mer 02seed-mer-p pod1 cold bh1;     collect_window pod1-hydrate
  phase1 pod2-hydrate 3600 clone mer 02seed-mer-p pod2 cold bh2
  pod_cache after-hydrate

  # 30-client Monday storm: ~205 MB delta, syncers split across both pods
  local odd=() even=() i=0
  for id in "${NODES[@]}"; do
    if (( i % 2 == 0 )); then odd+=("$id"); else even+=("$id"); fi
    i=$((i+1))
  done
  storm storm-mer-pod1 mer pod1 indexrange:20-20:16:655360 $S1 ${CELL}mp 1800 "${odd[@]}"
  collect_window storm-mer-pod1
  # NOTE: single shared delta, two sync groups would be ideal; sequential per-pod storms
  # keep the barrier mechanics simple and still split load by pod — group 2 syncs the
  # SAME delta through pod2 (pod2-cold for these bytes, pod1 already warm: recorded).
  if skip_check storm-mer-pod2; then
    local T0=$(( $(date +%s) + 60 ))
    local cmd_id t0
    t0=$(date -u +%FT%TZ)
    cmd_id=$(ssm_send "$(IFS=,; echo "${even[*]}")" 1800 <<EOF
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh storm-sync mer 02seed-mer-p pod2 $T0 ${CELL}mp
EOF
    )
    fleet_wait_all "$cmd_id" 1800 "${even[@]}" || log "storm-mer-pod2: some syncers FAILED"
    echo "storm-mer-pod2 $t0 $(date -u +%FT%TZ)" >> "$OUT/windows.tsv"
  fi
  collect_window storm-mer-pod2
  pod_cache after-storm

  # direct-path comparison storm only where the write-tier config is the variable
  case "$CELL" in
    b-ref|b-wx|b-wl)
      storm storm-mer-direct mer direct indexrange:20-20:16:655360 $S2 ${CELL}md 1800 "${NODES[@]}"
      collect_window storm-mer-direct
      ;;
  esac

  local T0=$(( $(date +%s) + 60 ))
  phaseN drip-pod 1200 "${NODES[@]}" -- drip pod1 15 $T0 ${CELL}dp
  collect_window drip-pod
}

case "$TIER_PHASE" in
  A) suite_A ;;
  B) suite_B ;;
  *) log "unknown phase $TIER_PHASE"; exit 2 ;;
esac

# ---------------------------------------------------------------- 8. collect
log "stopping samplers"
_si=0
for id in "${SAMPLER_IDS[@]}"; do
  role="${SAMPLER_ROLES[$_si]}"; _si=$((_si+1))
  ssm_run "$id" 300 <<EOF > "$OUT/sampler-$CELL-$role-$id.txt" 2>&1 || log "WARN: sampler stop failed on $id"
echo "$(base64 < "$HERE/sampler.sh" | tr -d '\n')" | base64 -d > /tmp/sampler.sh
bash /tmp/sampler.sh stop $CELL "s3://$RESULTS_BUCKET/$RUN_ID/sampler-$CELL-$role.tsv"
EOF
done

aws s3 cp "s3://$RESULTS_BUCKET/$RUN_ID/" "$OUT/" --recursive --profile "$PROFILE" \
  --exclude "*" --include "02-$CELL-*.jsonl" --include "sampler-$CELL-*" --include "storm-check-${CELL}*" --quiet || true

log "CELL $CELL COMPLETE — results in $OUT"
