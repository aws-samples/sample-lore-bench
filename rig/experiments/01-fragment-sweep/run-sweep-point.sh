#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Experiment 01 — drive ONE sweep point end to end from the workstation.
#
#   run-sweep-point.sh <frag64k|frag128k|frag256k|frag512k|frag1m> [--corpora "sob mer"] [--skip-backbone]
#
# Steps: (1) recycle the durable backend (module.lore.module.data — fresh S3 bucket +
# DynamoDB tables, so storage/dedup numbers are clean) and repoint the backbone at the
# variant image; (2) re-apply the fleet (1 node) with the variant client; (3) push the
# harness to the node; (4) run the workload sequence on both ingest paths; (5) collect
# S3/DynamoDB metrics per window plus a full fragment inventory per import/churn.
#
# All terraform runs ON the orchestrator over SSM (state lives there, never here).
# Results land in docs/results/data/01-fragment-sweep/<point>/ and the run's JSONL in
# the results bucket.
set -euo pipefail

POINT=${1:?point label}; shift
CORPORA="sob mer"
SKIP_BACKBONE=0
RESUME_FROM=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --corpora) CORPORA=$2; shift 2 ;;
    --skip-backbone) SKIP_BACKBONE=1; shift ;;
    --resume-from) RESUME_FROM=$2; shift 2 ;;   # skip phases (and their collectors) until this label
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done

PROFILE=lore-bench
REGION=us-east-2
# The orchestration host is your own instance: set LORE_BENCH_ORCH to its instance id. Left
# unset, a running instance of a CloudFormation stack named lore-bench-code-editor is used.
ORCH=${LORE_BENCH_ORCH:-$(aws ec2 describe-instances --profile "$PROFILE" --region "$REGION" \
  --filters "Name=tag:aws:cloudformation:stack-name,Values=lore-bench-code-editor" "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[].InstanceId | [0]' --output text 2>/dev/null || true)}
[[ -n "$ORCH" && "$ORCH" != None ]] || { echo "FATAL: no orchestration host — set LORE_BENCH_ORCH to its instance id" >&2; exit 1; }
# Account ID is resolved at runtime and never committed (CLAUDE.md). Logs written by this
# script are scrubbed of it on the way out — see scrub() below.
ACCOUNT=$(aws sts get-caller-identity --profile "$PROFILE" --query Account --output text)
REG="$ACCOUNT.dkr.ecr.$REGION.amazonaws.com"
DATASETS="s3://lore-bench-datasets-$ACCOUNT"
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HERE/../../.." && pwd)"
OUT="$REPO_ROOT/docs/results/data/01-fragment-sweep/$POINT"
mkdir -p "$OUT"
RUN_ID="frag-sweep-$POINT"

# Image tags are <lore-sha>-<suffix> (rig/build-loreserver.sh). The v0.8.6 series ran
# 4fa9870b86ef-cas1[-<point>]; v0.10.1 carries no base patch, so stock is "-stock".
LORE_IMAGE_SHA="${LORE_IMAGE_SHA:-95a9a834f184}"   # lore v0.10.1 — the submodule pin
case "$POINT" in
  frag64k)  IMAGE_TAG="$LORE_IMAGE_SHA-stock" ;;
  frag128k|frag256k|frag512k|frag1m) IMAGE_TAG="$LORE_IMAGE_SHA-$POINT" ;;
  *) echo "unknown point $POINT" >&2; exit 2 ;;
esac
IMAGE_URI="$REG/loreserver:$IMAGE_TAG"
CLIENT_URI="$DATASETS/clients/$POINT/lore"

log() { echo "[$(date -u +%FT%TZ)] $*" | tee -a "$OUT/orchestration.log"; }

# Results may be shared, so no log may carry the account ID (CLAUDE.md). Terraform and AWS CLI
# output is full of it (bucket names, ECR URIs, ARNs) — scrub every log this point writes.
scrub() {
  python3 - "$OUT" "$ACCOUNT" <<'PY'
import glob, pathlib, sys
out, acct = sys.argv[1], sys.argv[2]
for p in glob.glob(f"{out}/**/*.log", recursive=True):
    t = pathlib.Path(p); s = t.read_text(errors="replace")
    if acct in s:
        t.write_text(s.replace(acct, "<ACCOUNT>"))
PY
}
trap scrub EXIT

ssm_run() { # instance timeout <<script — returns rc, prints output
  local instance=$1 timeout=$2 script params cmd_id status
  script=$(cat)
  # SSM runs the command block with /bin/sh (dash on Ubuntu) — ship the real script
  # base64-encoded and exec it with bash so bashisms survive on every node type.
  params=$(python3 -c '
import base64, json, sys, uuid
b64 = base64.b64encode(sys.stdin.buffer.read()).decode()
f = "/tmp/.ssm-inner-%s.sh" % uuid.uuid4().hex[:8]   # unique: concurrent commands must not clobber each other
cmd = "echo %s | base64 -d > {f} && bash {f}; rc=$?; rm -f {f}; exit $rc".format(f=f) % b64
print(json.dumps({"commands": [cmd], "executionTimeout": [sys.argv[1]]}))' "$timeout" <<< "$script")
  cmd_id=$(aws ssm send-command --profile "$PROFILE" --region "$REGION" \
    --instance-ids "$instance" --document-name AWS-RunShellScript \
    --parameters "$params" --query 'Command.CommandId' --output text) || return 1
  [[ -n "$cmd_id" ]] || return 1
  local deadline=$(( $(date +%s) + timeout + 90 ))
  while true; do
    status=$(aws ssm get-command-invocation --profile "$PROFILE" --region "$REGION" \
      --command-id "$cmd_id" --instance-id "$instance" --query Status --output text 2>/dev/null || echo Pending)
    case "$status" in Success|Failed|Cancelled|TimedOut|DeliveryTimedOut) break ;; esac
    [[ $(date +%s) -lt $deadline ]] || { echo "SSM wait timeout ($cmd_id)" >&2; break; }
    sleep 10
  done
  aws ssm get-command-invocation --profile "$PROFILE" --region "$REGION" \
    --command-id "$cmd_id" --instance-id "$instance" \
    --query '{o:StandardOutputContent,e:StandardErrorContent}' --output json \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["o"][-8000:]); e=d["e"] or ""; print(e[-4000:], file=sys.stderr) if e.strip() else None'
  [[ "$status" == Success ]]
}

# ---------------------------------------------------------------- 1. backbone
if [[ "$SKIP_BACKBONE" == 0 ]]; then
  log "recycling backend + retargeting backbone to $IMAGE_URI"
  ssm_run "$ORCH" 1800 <<EOF | tee "$OUT/backbone-apply.log"
set -euo pipefail
export AWS_REGION=$REGION HOME=/home/participant
sudo -u participant -H bash -c '
  set -euo pipefail
  cd /lore-bench/rig/backbone
  terraform destroy -target=module.lore.module.data -auto-approve -var container_image=$IMAGE_URI 2>&1 | tail -5
  terraform apply -auto-approve -var container_image=$IMAGE_URI 2>&1 | tail -15
  terraform output -json > /tmp/backbone-outputs.json
  python3 - <<PY
import json
o = json.load(open("/tmp/backbone-outputs.json"))
print("BUCKET=" + o["fragment_bucket_name"]["value"])
print("EDGE_PRIV=" + ",".join(o["edge_pod_private_ips"]["value"]))
print("EDGE_PUB=" + ",".join(o["edge_pod_public_ips"]["value"]))
print("EDGE_IDS=" + ",".join(o["edge_pod_instance_ids"]["value"]))
PY
'
EOF
else
  log "skipping backbone recycle (--skip-backbone)"
  ssm_run "$ORCH" 300 <<'EOF' | tee "$OUT/backbone-apply.log"
sudo -u participant -H bash -c '
  cd /lore-bench/rig/backbone && terraform output -json > /tmp/backbone-outputs.json
  python3 - <<PY
import json
o = json.load(open("/tmp/backbone-outputs.json"))
print("BUCKET=" + o["fragment_bucket_name"]["value"])
print("EDGE_PRIV=" + ",".join(o["edge_pod_private_ips"]["value"]))
print("EDGE_PUB=" + ",".join(o["edge_pod_public_ips"]["value"]))
print("EDGE_IDS=" + ",".join(o["edge_pod_instance_ids"]["value"]))
PY
'
EOF
fi
BUCKET=$(grep -o 'BUCKET=[^ ]*' "$OUT/backbone-apply.log" | tail -1 | cut -d= -f2)
[[ -n "$BUCKET" ]] || { log "FATAL: no bucket name from backbone outputs"; exit 1; }
log "backend generation: $BUCKET"

bash "$HERE/collect-metrics.sh" enable-request-metrics "$BUCKET" | tee -a "$OUT/orchestration.log"

# Wait until the backbone is actually serving before building the fleet node (its
# bootstrap snapshots pod certs; a pod that isn't serving TLS yet would be missing
# from the node's trust bundle and every pod-path op would fail later).
EDGE_PUB=$(grep -o 'EDGE_PUB=[^ ]*' "$OUT/backbone-apply.log" | tail -1 | cut -d= -f2 | tr ',' ' ')
log "waiting for edge pods to serve TLS: $EDGE_PUB"
for ip in $EDGE_PUB; do
  for i in $(seq 1 60); do
    # (no `timeout` on macOS; the SG either accepts or refuses fast, so bare openssl is fine)
    if echo | openssl s_client -connect "$ip:41337" >/dev/null 2>&1; then
      log "  $ip up"; break
    fi
    [[ $i -lt 60 ]] || { log "FATAL: pod $ip never served TLS"; exit 1; }
    sleep 10
  done
done
CLUSTER=$(aws ecs list-clusters --profile "$PROFILE" --region "$REGION" --query 'clusterArns[?contains(@, `lore`)]|[0]' --output text)
if [[ -n "$CLUSTER" && "$CLUSTER" != None ]]; then
  SVC=$(aws ecs list-services --profile "$PROFILE" --region "$REGION" --cluster "$CLUSTER" --query 'serviceArns[0]' --output text)
  log "waiting for ECS service stable ($SVC)"
  aws ecs wait services-stable --profile "$PROFILE" --region "$REGION" --cluster "$CLUSTER" --services "$SVC" \
    || { log "FATAL: write tier never stabilized"; exit 1; }
fi

# ---------------------------------------------------------------- 2. fleet
log "re-applying fleet with client $CLIENT_URI"
ssm_run "$ORCH" 1200 <<EOF | tee "$OUT/fleet-apply.log"
set -euo pipefail
export AWS_REGION=$REGION HOME=/home/participant
sudo -u participant -H bash -c '
  set -euo pipefail
  cd /lore-bench/rig/fleet
  terraform init -input=false >/dev/null 2>&1 || true
  terraform apply -auto-approve -var node_count=1 -var lore_cli_s3_uri=$CLIENT_URI -var run_id=$RUN_ID 2>&1 | tail -8
  terraform output -json client_instance_ids
'
EOF
NODE=$(grep -o 'i-[0-9a-f]\{17\}' "$OUT/fleet-apply.log" | tail -1)
[[ -n "$NODE" ]] || { log "FATAL: no fleet node id"; exit 1; }
log "fleet node: $NODE — waiting for bootstrap"

for i in $(seq 1 60); do
  if ssm_run "$NODE" 60 <<'EOF' >/dev/null 2>&1
test -f /var/log/lore-bench-ready
EOF
  then break; fi
  [[ $i -lt 60 ]] || { log "FATAL: node never became ready"; exit 1; }
  sleep 15
done
log "node ready"

# ---------------------------------------------------------------- 3. harness push
log "pushing harness to node"
tar czf /tmp/harness-01.tgz -C "$HERE" run-point.sh sparse-inner.sh -C "$REPO_ROOT/rig/datasets" hydrate.sh
aws s3 cp /tmp/harness-01.tgz "$DATASETS/_sync/harness-01.tgz" --profile "$PROFILE" --quiet
ssm_run "$NODE" 300 <<EOF
set -euo pipefail
mkdir -p /work/harness
aws s3 cp "$DATASETS/_sync/harness-01.tgz" /tmp/harness-01.tgz --quiet
tar xzf /tmp/harness-01.tgz -C /work/harness
chmod +x /work/harness/*.sh
# client provenance check — the node must run the point's client, not a stale one
sha256sum /usr/local/bin/lore
cat /etc/lore-bench/client-build-info.txt 2>/dev/null || echo "NO build-info (stock release client)"
EOF

# ---------------------------------------------------------------- 4+5. phases
node_phase() { # timeout subcmd args... — runs run-point.sh on the node with env
  local timeout=$1; shift
  ssm_run "$NODE" "$timeout" <<EOF
set -euo pipefail
export POINT=$POINT IMAGE_TAG=$IMAGE_TAG BACKEND_GEN=$BUCKET
bash /work/harness/run-point.sh $*
EOF
}

collect_window() { # label start end
  [[ "$PHASE_RAN" == 1 ]] || return 0
  bash "$HERE/collect-metrics.sh" window "$BUCKET" "$2" "$3" "$OUT/window-$1.json" \
    | tee -a "$OUT/orchestration.log"
}

EDGE_IDS=$(grep -o 'EDGE_IDS=[^ ]*' "$OUT/backbone-apply.log" | tail -1 | cut -d= -f2 | tr ',' ' ')
pod_cache() { # label — pod-side cache sizes; cache warmth is read HERE, not from client wall time
  [[ "$PHASE_RAN" == 1 ]] || return 0
  local label=$1 n=0
  for id in $EDGE_IDS; do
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
inventory() { # label
  [[ "$PHASE_RAN" == 1 ]] || return 0
  bash "$HERE/collect-metrics.sh" inventory "$BUCKET" "$OUT/inventory-$1.json" \
    | tee -a "$OUT/orchestration.log"
}

node_phase 300 probe > "$OUT/cli-probe.txt" 2>&1 || true

PHASE_RAN=1   # 0 while skipping under --resume-from; collectors become no-ops then
phase() { # label timeout subcmd-and-args...
  local label=$1 timeout=$2; shift 2
  if [[ -n "$RESUME_FROM" ]]; then
    if [[ "$label" == "$RESUME_FROM" ]]; then
      RESUME_FROM=""
    else
      log "PHASE $label skipped (resuming from $RESUME_FROM)"
      PHASE_RAN=0
      return 0
    fi
  fi
  PHASE_RAN=1
  local t0 t1
  t0=$(date -u +%FT%TZ)
  log "PHASE $label: run-point.sh $*"
  if node_phase "$timeout" "$@" 2>&1 | tee -a "$OUT/phases.log"; then
    log "PHASE $label OK"
  else
    log "PHASE $label FAILED — stopping point"
    return 1
  fi
  t1=$(date -u +%FT%TZ)
  echo "$label $t0 $t1" >> "$OUT/windows.tsv"
}

# corpora prep (hydrate is idempotent per node)
for c in $CORPORA; do
  phase "prep-$c" 3600 prep "$c"
done

TRIAL_BYTE=17
for c in $CORPORA; do
  # ---- pod path ----
  phase "$c-pod-import" 7200 import "$c" pod "$TRIAL_BYTE" "$c-pod"; TRIAL_BYTE=$((TRIAL_BYTE+17))
  read -r _ START END <<< "$(grep "^$c-pod-import " "$OUT/windows.tsv" | tail -1)"
  collect_window "$c-pod-import" "$START" "$END"
  inventory "after-$c-pod-import"
  pod_cache "$c-after-pod-import"

  phase "$c-pod-churn" 3600 churn "$c" "$c-pod" "${CHURN_SEED_POD:-101}"
  read -r _ START END <<< "$(grep "^$c-pod-churn " "$OUT/windows.tsv" | tail -1)"
  collect_window "$c-pod-churn" "$START" "$END"
  inventory "after-$c-pod-churn"

  pod_cache "$c-before-cold-clone"
  phase "$c-pod-clone-cold"  7200 clone "$c" "$c-pod" pod2 cold c1
  pod_cache "$c-after-cold-clone"
  phase "$c-pod-clone-warm1" 7200 clone "$c" "$c-pod" pod2 warm c2
  phase "$c-pod-clone-warm2" 7200 clone "$c" "$c-pod" pod2 warm c3
  read -r _ START _ <<< "$(grep "^$c-pod-clone-cold " "$OUT/windows.tsv" | tail -1)"
  read -r _ _ END  <<< "$(grep "^$c-pod-clone-warm2 " "$OUT/windows.tsv" | tail -1)"
  collect_window "$c-pod-clones" "$START" "$END"
  phase "$c-pod-sparse" 3600 sparse "$c" "$c-pod" pod2 s1 || log "sparse unsupported/failed — continuing"

  # ---- direct path (mandatory per CLAUDE.md: small tier skips pods) ----
  phase "$c-direct-import" 7200 import "$c" direct "$TRIAL_BYTE" "$c-direct"; TRIAL_BYTE=$((TRIAL_BYTE+17))
  read -r _ START END <<< "$(grep "^$c-direct-import " "$OUT/windows.tsv" | tail -1)"
  collect_window "$c-direct-import" "$START" "$END"
  inventory "after-$c-direct-import"

  phase "$c-direct-churn" 3600 churn "$c" "$c-direct" "${CHURN_SEED_DIRECT:-202}"
  read -r _ START END <<< "$(grep "^$c-direct-churn " "$OUT/windows.tsv" | tail -1)"
  collect_window "$c-direct-churn" "$START" "$END"

  phase "$c-direct-clone-warm1" 7200 clone "$c" "$c-direct" direct warm d1
  phase "$c-direct-clone-warm2" 7200 clone "$c" "$c-direct" direct warm d2
  pod_cache "$c-before-podrefill"
  phase "$c-podrefill-clone"    7200 clone "$c" "$c-direct" pod1 cold p1
  pod_cache "$c-after-podrefill"
  phase "$c-direct-sparse" 3600 sparse "$c" "$c-direct" direct s2 || log "sparse unsupported/failed — continuing"
done

# pull the node's JSONL down next to the metrics
aws s3 cp "s3://lore-bench-results-$ACCOUNT/$RUN_ID/" "$OUT/" --recursive --profile "$PROFILE" --quiet || true
log "POINT $POINT COMPLETE — results in $OUT"
