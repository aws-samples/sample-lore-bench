#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Warm clone of the full-corpus repository `mf-pod` (created by run-full-corpus.sh's pod-path import)
# through a pod that has already served its cold clone, from the fleet driver. Paired with that cold
# clone it separates pod->client delivery from write-tier->pod hydration: a warm clone as slow as the
# cold one means the pod->client path is slow; a fast one means the cold time was hydration.
#   warm-clone-full-corpus.sh [node-instance-id] [tag]
# Runs on the orchestrator (sources lib.sh at top level — OUT must be set before sourcing).
set -euo pipefail
export AWS_REGION=us-east-2 AWS_DEFAULT_REGION=us-east-2
HERE="$(cd "$(dirname "$0")" && pwd)"; EXP02="$(cd "$HERE/../02-instance-cache" && pwd)"; REPO_ROOT="$(cd "$HERE/../../.." && pwd)"
SERIES=${LORE_BENCH_SERIES:-lore-v0.10.1}
OUT="$REPO_ROOT/docs/results/data/$SERIES/fullcorpus-warm-clone"; mkdir -p "$OUT"; RUN_ID="$SERIES"
# shellcheck disable=SC1091
source "$EXP02/lib.sh"
backbone_outputs
NODE=${1:-$(fleet_ids | awk '{print $1}')}
TAG=${2:-f3}
log "warm clone of mf-pod via pod2 from $NODE (backend $BUCKET)"
ssm_run "$NODE" 7200 <<EOF | tee -a "$OUT/warm-clone.log"
set -euo pipefail
test -x /work/harness/run-point.sh || { echo "01 harness missing on the node"; exit 1; }
source /etc/profile.d/lore-bench.sh
export POINT=frag64k IMAGE_TAG=$LORE_IMAGE_SHA-stock BACKEND_GEN=$BUCKET
# A pod can answer "Not found — Failed to resolve repository" for a repository that exists.
# Probe each target and record which resolve.
SRC=""
for t in pod2:edge-2.lore-bench pod1:edge-1.lore-bench direct:\$LORE_BENCH_WRITE_TIER; do
  name=\${t%%:*}; host=\${t#*:}
  # 'lore repository info' is not a remote lookup (answers "Not found" for repos that clone fine); a bare
  # (no backticks here: inside this unquoted heredoc they would run on the orchestrator)
  # clone (revision tree only, no content) is the cheap real resolution test
  rm -rf /tmp/warmclone-probe-\$name
  if timeout 120 lore clone --bare "lores://\$host:41337/mf-pod" /tmp/warmclone-probe-\$name >/tmp/warmclone-resolve-\$name.txt 2>&1; then
    echo "RESOLVE \$name: OK"; [[ -n "\$SRC" ]] || SRC=\$name
  else
    echo "RESOLVE \$name: FAILED — \$(head -2 /tmp/warmclone-resolve-\$name.txt | tr '\n' ' ')"
  fi
done
[[ -n "\$SRC" ]] || { echo "mf-pod resolves nowhere"; exit 1; }
echo "cloning mf-pod via \$SRC (warm for pod2 only)"
bash /work/harness/run-point.sh clone merfull mf-pod "\$SRC" warm $TAG
EOF
aws s3 cp "s3://$RESULTS_BUCKET/$RUN_ID/" "$OUT/" --recursive --profile "$PROFILE" --exclude "*" --include "frag64k-*.jsonl" --quiet || true
log "warm clone done"
