#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Re-pull every CloudWatch window for one or more completed points, from windows.tsv.
# CloudWatch S3 request metrics (and sometimes DynamoDB consumption) publish with a
# 5-15 minute lag, so windows collected immediately after a phase read as zero —
# always re-collect after the sweep, not just during it.
# Usage: recollect-windows.sh <point> [point...]
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
BASE="$HERE/../../../docs/results/data/01-fragment-sweep"

for POINT in "$@"; do
  OUT="$BASE/$POINT"
  [[ -f "$OUT/windows.tsv" ]] || { echo "no windows.tsv for $POINT" >&2; continue; }
  BUCKET=$(grep -o 'BUCKET=[^ ]*' "$OUT/backbone-apply.log" | tail -1 | cut -d= -f2)
  [[ -n "$BUCKET" ]] || { echo "no bucket for $POINT" >&2; continue; }
  echo "== $POINT (bucket $BUCKET)"
  while read -r label start end; do
    case "$label" in
      *-import|*-churn|*-clones) ;;
      *) continue ;;
    esac
    bash "$HERE/collect-metrics.sh" window "$BUCKET" "$start" "$end" "$OUT/window-$label.json"
  done < "$OUT/windows.tsv"
done
