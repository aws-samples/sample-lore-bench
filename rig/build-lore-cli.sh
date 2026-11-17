#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Build the arm64 lore CLI from the working tree of the lore submodule and publish it to S3
# for fleet nodes to install. Needed for any experiment that changes compile-time constants
# (fragment sizes — experiment 01), since the CLI does the chunking and the published release
# binaries obviously don't carry our patches.
#
# Run this AFTER build-loreserver.sh has prepared the tree (checkout + patches) so the client
# and server come from byte-identical source. This script does no git operations; it records
# HEAD and the dirty flag alongside the binary so a run can prove what it used.
#
# Why a container, and why specifically ubuntu:24.04:
#   * The host the rig was built on has no C compiler (`cc` not found) — Rust is installed, gcc
#     isn't. A container build needs no compiler on the host.
#   * Fleet nodes are Ubuntu 24.04 (GLIBC 2.39). Building in `rust:slim-trixie` (as the server
#     Dockerfile does) links against a NEWER glibc, and that binary will not run on the fleet.
#     Matching the fleet's distro keeps the max requirement at GLIBC_2.39 — verified.
#
# Usage: build-lore-cli.sh <label>          # e.g. build-lore-cli.sh frag256k
#        build-lore-cli.sh baseline
set -euo pipefail

LABEL="${1:?usage: build-lore-cli.sh <label>}"
REGION=us-east-2
LORE_DIR=/lore-bench/lore
OUT_DIR=/data/cli-build/$LABEL
BUCKET="lore-bench-datasets-$(aws sts get-caller-identity --query Account --output text)"

cd "$LORE_DIR"
HEAD=$(git rev-parse --short=12 HEAD)
DIRTY=$(git status --porcelain | wc -l | tr -d ' ')
echo "building lore CLI: label=$LABEL head=$HEAD dirty_files=$DIRTY"

mkdir -p "$OUT_DIR"
chmod 777 "$OUT_DIR"
cat > "$OUT_DIR/run.sh" <<'INNER'
#!/bin/bash
set -euxo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q build-essential protobuf-compiler curl ca-certificates pkg-config
curl -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain stable --profile minimal
. "$HOME/.cargo/env"
cd /build
export CARGO_TARGET_DIR=/out/target
cargo build --release -p lore-client --bin lore
# The release profile keeps debuginfo (~340 MB); strip for distribution.
cp /out/target/release/lore /out/lore
strip /out/lore
/out/lore --version
# Highest glibc symbol version required — must not exceed the fleet's 2.39.
objdump -T /out/lore | grep -oE 'GLIBC_2\.[0-9]+' | sort -uV | tail -1 > /out/glibc-max.txt
INNER
chmod +x "$OUT_DIR/run.sh"

docker rm -f "cli-build-$LABEL" >/dev/null 2>&1 || true
# Full container log to a file: SSM caps captured output at 24 kB, which once hid the
# actual compile error behind apt chatter. On failure, print the tail that matters.
docker run --rm --name "cli-build-$LABEL" \
  -v "$LORE_DIR:/build:ro" -v "$OUT_DIR:/out" \
  ubuntu:24.04 bash /out/run.sh > "$OUT_DIR/build.log" 2>&1 || {
    echo "FATAL: client build failed — last 60 lines of $OUT_DIR/build.log:" >&2
    grep -v -E '^Get:|^Setting up|^Unpacking|^Preparing|^Selecting|Reading database|^Hit:' "$OUT_DIR/build.log" | tail -60 >&2
    exit 1
  }

GLIBC=$(cat "$OUT_DIR/glibc-max.txt")
[[ "$GLIBC" == "GLIBC_2.39" || "$GLIBC" < "GLIBC_2.39" ]] || {
  echo "FATAL: binary needs $GLIBC but fleet nodes have GLIBC_2.39 — wrong builder base" >&2
  exit 1
}

SHA=$(sha256sum "$OUT_DIR/lore" | awk '{print $1}')
# Patches are applied to the working tree without committing, so lore_head alone cannot
# distinguish fragment-size variants — record the constants actually present in the tree
# and a digest of the full uncommitted diff.
FRAG_CONSTS=$(grep -h "pub const FRAGMENT_SIZE_" \
  "$LORE_DIR/lore-base/src/types/mod.rs" "$LORE_DIR/lore-storage/src/concurrency.rs" \
  | sed 's/pub const //; s/: usize = /=/; s/;.*//; s/ //g' | paste -sd, -)
DIFF_SHA=$(git -C "$LORE_DIR" diff | sha256sum | awk '{print $1}')
cat > "$OUT_DIR/build-info.txt" <<EOF
label=$LABEL
lore_head=$HEAD
dirty_files=$DIRTY
tree_diff_sha256=$DIFF_SHA
fragment_constants=$FRAG_CONSTS
patches=$(ls -1 "$(dirname "$0")"/patches/*.patch 2>/dev/null | xargs -n1 basename 2>/dev/null | paste -sd, -)
glibc_max=$GLIBC
sha256=$SHA
built_on=$(uname -m) $(. /etc/os-release; echo "$PRETTY_NAME")
EOF

aws s3 cp "$OUT_DIR/lore" "s3://$BUCKET/clients/$LABEL/lore" --region "$REGION"
aws s3 cp "$OUT_DIR/build-info.txt" "s3://$BUCKET/clients/$LABEL/build-info.txt" --region "$REGION"

echo "PUBLISHED: s3://$BUCKET/clients/$LABEL/lore"
echo "  sha256=$SHA  glibc_max=$GLIBC  head=$HEAD  dirty=$DIRTY"
echo "Point the fleet at it: terraform apply -var lore_cli_s3_uri=s3://$BUCKET/clients/$LABEL/lore"
