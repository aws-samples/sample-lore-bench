#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Experiment 01 — full-corpus (105.6 GB meridian-finishing) confirmation for ONE point.
#
#   run-full-corpus.sh <point>
#
# Purpose: check that the 200-frame subset extrapolates. Only run this for the 2 points
# the subset sweep says matter (stock 64k + the recommended larger point) — full corpus
# x 5 points is ~1 TB of writes.
#
# Reuses the point's existing backend generation and fleet node (run this right after
# run-sweep-point.sh <point>), so the subset and full-corpus numbers share a backend and
# a client. Sequence per path: cleanup -> import -> cold clone; the corpus plus two
# working copies plus a clone exceeds the node's 474 GB instance store, so working copies
# are dropped between paths rather than moving to a bigger (faster-committing) client.
#
# DynamoDB pre-warm decision is measured, not assumed — see the doc. Subset peak was
# ~3,600 writes/s per table at 64k (80,460 writes / 22.3 s), just under the 4,000/s a
# fresh on-demand table serves, with ZERO throttles. Full corpus is 10.6x longer at the
# same rate, so this script CHECKS throttles per phase and tells you to pre-warm if they
# appear, instead of paying an irreversible warm-throughput increase up front.
set -euo pipefail

POINT=${1:?point label}
PROFILE=lore-bench
REGION=us-east-2
# Resolved at runtime, never committed (CLAUDE.md); logs are scrubbed of it on exit.
ACCOUNT=$(aws sts get-caller-identity --profile "$PROFILE" --query Account --output text)
HERE="$(cd "$(dirname "$0")" && pwd)"
# To run it outside a sweep point (any backbone, any fleet node): FULLCORPUS_OUT, BUCKET, NODE and
# RESULTS_PREFIX override the sweep-point plumbing below.
OUT="${FULLCORPUS_OUT:-$HERE/../../../docs/results/data/01-fragment-sweep/$POINT}"
if [[ -n "${FULLCORPUS_OUT:-}" ]]; then mkdir -p "$OUT"; else
  [[ -d "$OUT" ]] || { echo "no results dir for $POINT — run run-sweep-point.sh first (or set FULLCORPUS_OUT/BUCKET/NODE)" >&2; exit 1; }
fi
LOG="$OUT/fullcorpus.log"

LORE_IMAGE_SHA="${LORE_IMAGE_SHA:-95a9a834f184}"   # lore v0.10.1 — the submodule pin
case "$POINT" in
  frag64k) IMAGE_TAG="$LORE_IMAGE_SHA-stock" ;;
  *)       IMAGE_TAG="$LORE_IMAGE_SHA-$POINT" ;;
esac
[[ -n "${BUCKET:-}" ]] || BUCKET=$(grep -o 'BUCKET=[^ ]*' "$OUT/backbone-apply.log" 2>/dev/null | tail -1 | cut -d= -f2 || true)
[[ -n "${NODE:-}" ]] || NODE=$(grep -o 'i-[0-9a-f]\{17\}' "$OUT/fleet-apply.log" 2>/dev/null | tail -1 || true)
RESULTS_PREFIX=${RESULTS_PREFIX:-frag-sweep-$POINT}
[[ -n "$BUCKET" && -n "$NODE" ]] || { echo "cannot resolve bucket/node for $POINT" >&2; exit 1; }

log() { echo "[$(date -u +%FT%TZ)] $*" | tee -a "$LOG"; }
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
log "full-corpus run: point=$POINT node=$NODE bucket=$BUCKET"

ssm_run() {
  local instance=$1 timeout=$2 script params cmd_id status
  script=$(cat)
  params=$(python3 -c '
import base64, json, sys, uuid
b64 = base64.b64encode(sys.stdin.buffer.read()).decode()
f = "/tmp/.ssm-inner-%s.sh" % uuid.uuid4().hex[:8]
cmd = "echo %s | base64 -d > {f} && bash {f}; rc=$?; rm -f {f}; exit $rc".format(f=f) % b64
print(json.dumps({"commands": [cmd], "executionTimeout": [sys.argv[1]]}))' "$timeout" <<< "$script")
  cmd_id=$(aws ssm send-command --profile "$PROFILE" --region "$REGION" \
    --instance-ids "$instance" --document-name AWS-RunShellScript \
    --parameters "$params" --query 'Command.CommandId' --output text) || return 1
  local deadline=$(( $(date +%s) + timeout + 120 ))
  while true; do
    status=$(aws ssm get-command-invocation --profile "$PROFILE" --region "$REGION" \
      --command-id "$cmd_id" --instance-id "$instance" --query Status --output text 2>/dev/null || echo Pending)
    case "$status" in Success|Failed|Cancelled|TimedOut|DeliveryTimedOut) break ;; esac
    [[ $(date +%s) -lt $deadline ]] || { echo "SSM wait timeout ($cmd_id)" >&2; break; }
    sleep 15
  done
  aws ssm get-command-invocation --profile "$PROFILE" --region "$REGION" \
    --command-id "$cmd_id" --instance-id "$instance" \
    --query '{o:StandardOutputContent,e:StandardErrorContent}' --output json \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["o"][-6000:]); e=d["e"] or ""; print(e[-3000:], file=sys.stderr) if e.strip() else None'
  [[ "$status" == Success ]]
}

phase() { # label timeout subcmd-args...
  local label=$1 timeout=$2; shift 2
  local t0 t1
  t0=$(date -u +%FT%TZ)
  log "PHASE $label: $*"
  if ssm_run "$NODE" "$timeout" <<EOF 2>&1 | tee -a "$LOG"
set -euo pipefail
export POINT=$POINT IMAGE_TAG=$IMAGE_TAG BACKEND_GEN=$BUCKET
bash /work/harness/run-point.sh $*
EOF
  then log "PHASE $label OK"; else log "PHASE $label FAILED"; return 1; fi
  t1=$(date -u +%FT%TZ)
  echo "fullcorpus-$label $t0 $t1" >> "$OUT/windows.tsv"
  bash "$HERE/collect-metrics.sh" window "$BUCKET" "$t0" "$t1" "$OUT/window-fullcorpus-$label.json" | tee -a "$LOG"
  # Throttle gate: if DynamoDB throttled, the run is throughput-invalid and needs a
  # warm-throughput pre-warm (billed, irreversible) before repeating.
  python3 - "$OUT/window-fullcorpus-$label.json" <<'PY' | tee -a "$LOG"
import json, sys
w = json.load(open(sys.argv[1]))
thr = {t: v["write_throttle_events"]["total"] for t, v in w["dynamodb"].items()
       if v["write_throttle_events"]["total"]}
s3 = w["s3"]
puts = s3.get("PutRequests", {}).get("total", 0)
errs = s3.get("5xxErrors", {}).get("total", 0)
print("  DDB write throttles: %s" % (thr or "none"))
print("  S3 PUTs %.0f, 5xx %.0f (%.2f%%)" % (puts, errs, (errs / puts * 100) if puts else 0))
if thr:
    print("  ACTION: pre-warm fragments + fragment-metadata before trusting this throughput")
PY
}

inventory() {
  bash "$HERE/collect-metrics.sh" inventory "$BUCKET" "$OUT/inventory-fullcorpus-$1.json" | tee -a "$LOG"
}

# Knobs: FULLCORPUS_PATHS ("pod direct" default) selects the paths; FULLCORPUS_XOR_POD /
# FULLCORPUS_XOR_DIRECT change the trial bytes (a re-run MUST use fresh bytes or the backend dedups
# the upload away); FULLCORPUS_REPO_SUFFIX avoids a repository-name collision with an earlier run.
PATHS=${FULLCORPUS_PATHS:-pod direct}
XOR_POD=${FULLCORPUS_XOR_POD:-199}; XOR_DIRECT=${FULLCORPUS_XOR_DIRECT:-211}; RS=${FULLCORPUS_REPO_SUFFIX:-}
log "note: hydrating 105.6 GB and importing on: $PATHS (xor pod=$XOR_POD direct=$XOR_DIRECT, repo suffix '$RS'); expect ~45-60 min"
phase prep-merfull 5400 prep merfull
inventory before

if [[ " $PATHS " == *" pod "* ]]; then
  phase merfull-pod-import 7200 import merfull pod $XOR_POD mf-pod$RS
  inventory after-pod-import
  phase merfull-pod-clone-cold 7200 clone merfull mf-pod$RS pod2 cold f1
  phase cleanup-pod 600 cleanup run-dir mf-pod$RS
fi

if [[ " $PATHS " == *" direct "* ]]; then
  phase merfull-direct-import 7200 import merfull direct $XOR_DIRECT mf-direct$RS
  inventory after-direct-import
  phase merfull-direct-clone 7200 clone merfull mf-direct$RS direct warm f2
  phase cleanup-direct 600 cleanup run-dir mf-direct$RS
fi

aws s3 cp "s3://lore-bench-results-$ACCOUNT/$RESULTS_PREFIX/" "$OUT/" --recursive --profile "$PROFILE" --quiet || true
log "FULL CORPUS $POINT COMPLETE"
