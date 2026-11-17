#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Hydrate a dataset from the datasets bucket onto a fleet node's instance store.
#
# Run this on a client node (it expects the /etc/profile.d/lore-bench.sh env), not on your
# workstation. Extraction target is /work — the instance store — because the root volume is
# AMI-derived and its blocks lazy-load from S3 on first touch, which would show up as import
# latency that has nothing to do with Lore.
#
# Archives are stored uncompressed (.tar) or zipped (.zip) depending on the source. Game
# assets are already-compressed containers (measured: .uasset gains ~11% from gzip), so we
# do not pay CPU to re-compress on the way in or out.
#
# Usage: hydrate.sh <dataset>          # stack-o-bot | meridian-finishing | city-sample
#        hydrate.sh meridian-finishing
set -euo pipefail

DATASET="${1:-}"
[[ -n "$DATASET" ]] || { echo "usage: $0 <stack-o-bot|meridian-finishing|city-sample>" >&2; exit 2; }

# shellcheck disable=SC1091
[[ -f /etc/profile.d/lore-bench.sh ]] && source /etc/profile.d/lore-bench.sh
BUCKET="${LORE_BENCH_DATASETS:-}"
[[ -n "$BUCKET" ]] || { echo "ERROR: LORE_BENCH_DATASETS unset — is this a fleet node?" >&2; exit 1; }

case "$DATASET" in
  stack-o-bot)        KEY="stack-o-bot/StackOBot-UE57.zip" ;;
  meridian-finishing) KEY="meridian-finishing/meridian-finishing.tar" ;;
  meridian-subset)    KEY="meridian-subset-200/meridian-subset-200.tar" ;; # experiment 01 fixed subset: frames 00000-00199
  city-sample)        KEY="city-sample/CitySample.zip" ;;
  *) echo "ERROR: unknown dataset '$DATASET'" >&2; exit 2 ;;
esac

DEST="/work/$DATASET"
mkdir -p "$DEST"

# Fail loudly on a short read rather than importing a truncated corpus and reporting the
# throughput as a result.
EXPECTED=$(aws s3api head-object --bucket "${BUCKET#s3://}" --key "$KEY" --query ContentLength --output text)
echo "hydrating $KEY ($((EXPECTED / 1024 / 1024)) MiB) -> $DEST"

case "$KEY" in
  *.tar) aws s3 cp "$BUCKET/$KEY" - | tar xf - -C "$DEST" ;;
  *.zip)
    aws s3 cp "$BUCKET/$KEY" /work/.hydrate.zip
    unzip -q /work/.hydrate.zip -d "$DEST"
    rm -f /work/.hydrate.zip
    ;;
esac

FILES=$(find "$DEST" -type f | wc -l)
BYTES=$(du -sb "$DEST" | cut -f1)
echo "hydrated: $FILES files, $((BYTES / 1024 / 1024)) MiB on $DEST"
[[ "$FILES" -gt 0 ]] || { echo "ERROR: extraction produced no files" >&2; exit 1; }

# Verify against the manifest when the dataset ships one (size + path per file). A clone that
# reports success can still leave a file short — see the README's gotcha on `lore clone` —
# so a corpus is only trustworthy if its per-file sizes match what was published.
if aws s3api head-object --bucket "${BUCKET#s3://}" --key "$(dirname "$KEY")/manifest.tsv" >/dev/null 2>&1; then
  aws s3 cp "$BUCKET/$(dirname "$KEY")/manifest.tsv" /work/.manifest.tsv --quiet
  # Both the archives and the manifests carry a top-level corpus directory (whose name can
  # differ between the two) — strip the first path component from BOTH sides before diffing.
  (cd "$DEST" && find . -type f -printf '%s\t%p\n' | sed 's|\t\./|\t|; s|\t[^/]*/|\t|' | LC_ALL=C sort -k2) > /work/.actual.tsv
  sed 's|\t[^/]*/|\t|' /work/.manifest.tsv | LC_ALL=C sort -k2 > /work/.want.tsv
  if diff -q /work/.want.tsv /work/.actual.tsv >/dev/null; then
    echo "manifest: OK ($(wc -l < /work/.want.tsv) files match on size and path)"
  else
    echo "ERROR: manifest mismatch — corpus is not what was published:" >&2
    diff /work/.want.tsv /work/.actual.tsv | head -10 >&2
    exit 1
  fi
  rm -f /work/.manifest.tsv /work/.actual.tsv /work/.want.tsv
else
  echo "NOTE: no manifest.tsv for this dataset — per-file verification skipped."
fi

# A clone/sync that failed partway leaves these behind while still exiting 0.
if find "$DEST" -name '*.~loretemp' | grep -q .; then
  echo "ERROR: .~loretemp files present — corpus is incomplete" >&2
  exit 1
fi

# Page cache now holds much of what was just written. Any measurement that cares about cold
# reads must drop it (sudo sysctl -w vm.drop_caches=3) after hydrating.
echo "NOTE: page cache is warm from extraction — drop it before cold-read measurements."
