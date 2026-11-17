#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Experiment 02 / A2 — pod-vs-direct concurrency crossover.
#
#   a2-crossover.sh [--resume-from <tag>] [--n-list "1 4 8 16 30"]
#
# Runs against the LIVE reference configuration (write tier c8gd.2xlarge, 2x c8gd.xlarge
# pods, stock image) on the 30-node fleet — asserts all of it and refuses to run
# otherwise. For each N it measures four storms: sync-storm and commit-storm, each via
# the direct path and via pod1. Sync storms use fresh deltas on the sob seed repos with
# deterministic never-reused seeds (900 + position, stable across --resume-from).
#
# Catch-up rule: after a sync-storm at N<30, the non-participating nodes are one delta
# behind; they run the same storm-sync afterwards (same tag — the check file exists) so
# every node starts every storm exactly one delta behind head. Measured vs catch-up
# records are separated by $OUT/participants.tsv (tag<TAB>client-1 client-2 ...);
# analyze.py filters storm stats to participants.
set -euo pipefail

# Completion sentinel: rerunning A2 with its position-derived seeds would produce
# dedup-flattered deltas AND supersede the valid records via run stamps. Remove
# /lore-bench/.a2-done (or the local marker) only for a deliberate fresh series.
for marker in /lore-bench/.a2-done "$(dirname "$0")/.a2-done"; do
  [[ -f "$marker" ]] && { echo "A2 already complete ($marker present) — refusing to rerun"; exit 0; }
done

RESUME_FROM=""
# 29 not 30: measured members come only from the homogeneous c7gd.large pool
# (indexes 1..29) — the 8-vCPU driver would otherwise BE the N=1 point and skew
# every curve (review finding). REPS repeats each point with fresh deltas.
N_LIST="1 4 8 16 29"
REPS=3
while [[ $# -gt 0 ]]; do
  case "$1" in
    --resume-from) RESUME_FROM=$2; shift 2 ;;
    --n-list) N_LIST=$2; shift 2 ;;
    --reps) REPS=$2; shift 2 ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HERE/../../.." && pwd)"
SERIES=${LORE_BENCH_SERIES:-02-instance-cache}   # LORE_BENCH_SERIES=lore-v0.10.1 for the Lore v0.10.1 series
OUT="$REPO_ROOT/docs/results/data/$SERIES/a2"
mkdir -p "$OUT"
RUN_ID="$SERIES"

# shellcheck disable=SC1091
source "$HERE/lib.sh"

WT_TYPE=c8gd.2xlarge
EDGE_TYPE=c8gd.xlarge
IMAGE_TAG="$LORE_IMAGE_SHA-stock"

backbone_outputs
log "A2 crossover on backend $BUCKET, N list: $N_LIST"

# ---------------------------------------------------------------- provenance
wt_instance() {
  aws ec2 describe-instances --profile "$PROFILE" --region "$REGION" \
    --filters "Name=tag:Name,Values=lore-dev-ecs-instance" "Name=instance-state-name,Values=running" \
    --query "Reservations[].Instances[].[InstanceId,InstanceType]" --output text
}
wt_types=$(wt_instance | awk '{print $2}' | sort -u | tr '\n' ' ')
[[ "$wt_types" == "$WT_TYPE " ]] || { log "FATAL: write tier '$wt_types' != $WT_TYPE — A2 must run at reference shapes"; exit 1; }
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

FLEET=$(fleet_ids)
read -r -a NODES <<< "$FLEET"
N1=${NODES[0]}
MAX_N=0
for n in $N_LIST; do [[ $n -gt $MAX_N ]] && MAX_N=$n; done
[[ "${#NODES[@]}" -ge "$((MAX_N + 1))" ]] || { log "FATAL: fleet has ${#NODES[@]} nodes, need $((MAX_N + 1)) (driver + $MAX_N homogeneous members)"; exit 1; }
log "fleet: ${#NODES[@]} nodes (driver $N1 is writer/orchestrator only; members drawn from indexes 1..)"

# provenance: record each node's type so analyze can assert member homogeneity
aws ec2 describe-instances --profile "$PROFILE" --region "$REGION" --instance-ids "${NODES[@]}"   --query "Reservations[].Instances[].[InstanceId,InstanceType]" --output text   | while read -r iid itype; do
      idx=0
      for nn in "${NODES[@]}"; do
        idx=$((idx+1))
        # if-form, not &&: the final non-matching iteration would return 1 and, via
        # pipefail + set -e, silently kill the whole run
        if [[ "$nn" == "$iid" ]]; then echo -e "client-$idx	$iid	$itype"; fi
      done
    done > "$OUT/fleet-types.tsv"

NODE_ENV="export CELL=a2 IMAGE_TAG=$IMAGE_TAG BACKEND_GEN=$BUCKET WT_TYPE=$WT_TYPE EDGE_TYPE=$EDGE_TYPE"

node_names() { # ids... -> client-N names by fleet index
  local out=() id i
  for id in "$@"; do
    i=0
    for n in "${NODES[@]}"; do
      i=$((i+1))
      [[ "$n" == "$id" ]] && out+=("client-$i")
    done
  done
  echo "${out[*]}"
}

# ---------------------------------------------------------------- drip pre-flight
# In the b-c8m cell one client's pod-path drip working copy was left unrecoverable ("anchor
# branch is missing" after a connection drop mid-commit) and six more clients hit transient
# errors and recovered (results §5.3). A2's commit-storms
# need every member's drip repos valid; repair any broken copy now, while pods are
# fresh and idle (healthy nodes no-op instantly).
log "drip repo pre-flight repair on all nodes"
CMD_ID=$(ssm_send "$(IFS=,; echo "${NODES[*]}")" 900 <<EOF
set -euo pipefail
$NODE_ENV
for src in direct pod1; do
  if [[ -e /work/run/drip-\$src && ! -d /work/run/drip-\$src/w/assets ]]; then
    echo "repairing broken drip-\$src"
    rm -rf /work/run/drip-\$src
  fi
  bash /work/harness/node-driver.sh mkrepo-drip \$src
done
EOF
)
fleet_wait_all "$CMD_ID" 900 "${NODES[@]}" || { log "FATAL: drip pre-flight failed"; exit 1; }

# ---------------------------------------------------------------- samplers
WT_HOST=$(wt_instance | awk 'NR==1{print $1}')
SAMPLER_IDS=("$WT_HOST"); SAMPLER_ROLES=("wt")
_pn=0
for id in ${EDGE_IDS//,/ }; do
  _pn=$((_pn+1)); SAMPLER_IDS+=("$id"); SAMPLER_ROLES+=("pod$_pn")
done
SAMPLER_B64=$(base64 < "$HERE/sampler.sh" | tr -d '\n')
if [[ -z "$RESUME_FROM" ]]; then
  log "starting samplers on ${SAMPLER_IDS[*]} (roles: ${SAMPLER_ROLES[*]})"
  for id in "${SAMPLER_IDS[@]}"; do
    ssm_run "$id" 120 <<EOF >/dev/null || log "WARN: sampler start failed on $id"
echo "$SAMPLER_B64" | base64 -d > /tmp/sampler.sh
bash /tmp/sampler.sh start a2
EOF
  done
fi

# ---------------------------------------------------------------- machinery
skip_check() {
  if [[ -n "$RESUME_FROM" ]]; then
    if [[ "$1" == "$RESUME_FROM" ]]; then RESUME_FROM=""; else
      log "MEASUREMENT $1 skipped (resuming from $RESUME_FROM)"; return 1
    fi
  fi
  return 0
}

collect_window() { # tag start end
  bash "$HERE/../01-fragment-sweep/collect-metrics.sh" window "$BUCKET" "$2" "$3" "$OUT/window-$1.json" \
    | tee -a "$OUT/orchestration.log" || true
  echo "$1 $2 $3" >> "$OUT/windows.tsv"
}

pod_cache() { # label
  local label=$1 n=0 size
  for id in ${EDGE_IDS//,/ }; do
    n=$((n+1))
    size=$(ssm_run "$id" 120 <<'EOF' 2>/dev/null | grep -o '^[0-9]*' | head -1
du -sb /srv/urc 2>/dev/null | cut -f1
EOF
    ) || size="?"
    echo -e "$label\tpod$n\t$id\t${size:-?}" >> "$OUT/pod-cache.tsv"
  done
}

sync_storm() { # tag src seedrepo seed n
  local tag=$1 src=$2 seedrepo=$3 seed=$4 n=$5
  local t0 t_start t_end cmd_id
  # members from the homogeneous pool (indexes 1..n); the driver never measures.
  # catch-up must include the driver's seed copy so the one-delta-behind invariant
  # holds for every node.
  local members=("${NODES[@]:1:$n}")
  local rest=("${NODES[0]}" "${NODES[@]:$((n+1))}")
  t_start=$(date -u +%FT%TZ)
  log "SYNC-STORM $tag: delta seed $seed on $seedrepo via $src, $n homogeneous syncers"
  if ! ssm_run "$N1" 1800 <<EOF 2>&1 | tee -a "$OUT/phases.log"
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh churn-delta sob $seedrepo $src largest:50:10:65536 $seed $tag
EOF
  then log "SYNC-STORM $tag FAILED (writer delta)"; return 1; fi
  t0=$(( $(date +%s) + 30 + n ))
  cmd_id=$(ssm_send "$(IFS=,; echo "${members[*]}")" 900 <<EOF
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh storm-sync sob $seedrepo $src $t0 $tag
EOF
  )
  fleet_wait_all "$cmd_id" 900 "${members[@]}" || log "SYNC-STORM $tag: some syncers FAILED (JSONL has detail)"
  t_end=$(date -u +%FT%TZ)
  echo -e "$tag\t$(node_names "${members[@]}")" >> "$OUT/participants.tsv"
  collect_window "$tag" "$t_start" "$t_end"
  # catch-up: everyone else pulls the same delta so the next storm starts uniform
  if [[ "${#rest[@]}" -gt 0 ]]; then
    log "  catch-up: ${#rest[@]} non-participants syncing $tag"
    local t0c
    t0c=$(( $(date +%s) + 15 ))
    cmd_id=$(ssm_send "$(IFS=,; echo "${rest[*]}")" 900 <<EOF
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh storm-sync sob $seedrepo $src $t0c $tag
EOF
    )
    fleet_wait_all "$cmd_id" 900 "${rest[@]}" || log "  catch-up $tag: some nodes FAILED"
  fi
}

commit_storm() { # tag src n
  local tag=$1 src=$2 n=$3
  local t0 t_start t_end cmd_id
  local members=("${NODES[@]:1:$n}")
  t_start=$(date -u +%FT%TZ)
  log "COMMIT-STORM $tag: $n homogeneous committers x 64 MiB via $src"
  t0=$(( $(date +%s) + 30 + n ))
  cmd_id=$(ssm_send "$(IFS=,; echo "${members[*]}")" 900 <<EOF
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh commit-storm $src $t0 67108864 $tag
EOF
  )
  fleet_wait_all "$cmd_id" 900 "${members[@]}" || log "COMMIT-STORM $tag: some committers FAILED"
  t_end=$(date -u +%FT%TZ)
  echo -e "$tag\t$(node_names "${members[@]}")" >> "$OUT/participants.tsv"
  collect_window "$tag" "$t_start" "$t_end"
}

# ---------------------------------------------------------------- measurements
# Seeds are a deterministic function of (position, rep) so --resume-from can never
# reuse one. Tags carry an r<rep> suffix ("r" delimiter: a prefix match on a2sd1
# would also hit a2sd16). Each (kind, path, N) point gets REPS independent samples
# (single-sample crossover points were unquotable — review finding).
pos=0
for n in $N_LIST; do
  rep=0
  while [[ $rep -lt $REPS ]]; do
    seed_d=$((900 + (pos * REPS + rep) * 2))
    seed_p=$((901 + (pos * REPS + rep) * 2))
    sfx="r$rep"

    if skip_check "a2sd$n$sfx"; then
      sync_storm "a2sd$n$sfx" direct 02seed-sob-d "$seed_d" "$n" || log "a2sd$n$sfx failed — continuing"
    fi
    if skip_check "a2sp$n$sfx"; then
      pod_cache "before-a2sp$n$sfx"
      sync_storm "a2sp$n$sfx" pod1 02seed-sob-p "$seed_p" "$n" || log "a2sp$n$sfx failed — continuing"
      pod_cache "after-a2sp$n$sfx"
    fi
    if skip_check "a2cd$n$sfx"; then
      commit_storm "a2cd$n$sfx" direct "$n" || log "a2cd$n$sfx failed — continuing"
    fi
    if skip_check "a2cp$n$sfx"; then
      pod_cache "before-a2cp$n$sfx"
      commit_storm "a2cp$n$sfx" pod1 "$n" || log "a2cp$n$sfx failed — continuing"
      pod_cache "after-a2cp$n$sfx"
    fi
    rep=$((rep + 1))
  done
  pos=$((pos + 1))
done

# ---------------------------------------------------------------- collect
log "stopping samplers"
_si=0
for id in "${SAMPLER_IDS[@]}"; do
  role="${SAMPLER_ROLES[$_si]}"; _si=$((_si+1))
  ssm_run "$id" 300 <<EOF > "$OUT/sampler-a2-$role-$id.txt" 2>&1 || log "WARN: sampler stop failed on $id"
echo "$SAMPLER_B64" | base64 -d > /tmp/sampler.sh
bash /tmp/sampler.sh stop a2 "s3://$RESULTS_BUCKET/$RUN_ID/sampler-a2-$role.tsv"
EOF
done

aws s3 cp "s3://$RESULTS_BUCKET/$RUN_ID/" "$OUT/" --recursive --profile "$PROFILE" \
  --exclude "*" --include "02-a2-*.jsonl" --include "sampler-a2-*" --quiet || true
log "A2 COMPLETE — results in $OUT"
