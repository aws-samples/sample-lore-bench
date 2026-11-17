#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Build the arm64 loreserver image on the orchestrator from the pinned stable release,
# applying every patch in rig/patches/ (see that README for policy — none are carried at
# v0.10.1). Tags the image <commit>-<suffix> and, when the commit is a release tag,
# <tag>-<suffix>, so runs record exactly what they ran.
#
# Suffix conventions:
#   stock     (default) unpatched release build. NOTE: lore's Dockerfile builds arm64
#             Neoverse-V1-tuned (Graviton3+); a stock image SIGILLs on Graviton2.
#   portable  generic aarch64 codegen for Graviton2 (c6gd/m6gd/r6gd): passes
#             TARGETARCH=portable so the Dockerfile's arm64 branch is skipped. Replaces the
#             v0.8.6-era rig/patches/variants/n1.patch.
#   <other>   whatever you pass; use it when base patches are carried (e.g. cas1 at v0.8.6).
#
# An optional VARIANT patch (experiment 01 fragment sizes — rig/patches/variants/) is applied
# AFTER the base patches; its label replaces a "stock" suffix or is appended to any other.
# Variants deliberately live outside the *.patch glob so a default build can never pick one
# up by accident.
#
# Usage: build-loreserver.sh [lore-commit] [tag-suffix] [variant-patch-path]
#   build-loreserver.sh                                   -> loreserver:95a9a834f184-stock (+ v0.10.1-stock)
#   build-loreserver.sh 95a9a834f184... portable          -> loreserver:95a9a834f184-portable
#   build-loreserver.sh 95a9a834f184... stock variants/frag256k.patch
#                                                         -> loreserver:95a9a834f184-frag256k
# After a variant build, run build-lore-cli.sh <label> BEFORE building anything else —
# the client must come from this exact tree (chunking is client-side).
set -euo pipefail

COMMIT="${1:-95a9a834f18402cbacf43d43518c0ac771e029eb}" # v0.10.1
SUFFIX="${2:-stock}"
VARIANT="${3:-}"
REGION=us-east-2
LORE_DIR=/lore-bench/lore
PATCH_DIR="$(cd "$(dirname "$0")" && pwd)/patches"

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
REG="$ACCOUNT.dkr.ecr.$REGION.amazonaws.com"
# The repository is not terraform-managed: create it on first use.
aws ecr describe-repositories --repository-names loreserver --region "$REGION" >/dev/null 2>&1 \
  || aws ecr create-repository --repository-name loreserver --region "$REGION" \
       --image-scanning-configuration scanOnPush=true \
       --tags Key=lore-bench-experiment,Value=rig >/dev/null

cd "$LORE_DIR"
git fetch --tags --quiet origin
git reset --hard --quiet             # drop previously applied patches FIRST — they live uncommitted in the tree and block checkout
git checkout --quiet "$COMMIT"
git reset --hard --quiet "$COMMIT"

for p in "$PATCH_DIR"/*.patch; do
  [[ -e "$p" ]] || continue
  echo "applying $(basename "$p")"
  git apply --check "$p" || { echo "FATAL: $(basename "$p") does not apply to $COMMIT"; exit 1; }
  git apply "$p"
done

if [[ -n "$VARIANT" ]]; then
  # Resolve relative to the patches dir so callers can say "variants/frag256k.patch"
  [[ -e "$VARIANT" ]] || VARIANT="$PATCH_DIR/$VARIANT"
  [[ -e "$VARIANT" ]] || { echo "FATAL: variant patch not found: $3"; exit 1; }
  echo "applying VARIANT $(basename "$VARIANT")"
  git apply --check "$VARIANT" || { echo "FATAL: $(basename "$VARIANT") does not apply"; exit 1; }
  git apply "$VARIANT"
  LABEL=$(basename "$VARIANT" .patch)
  if [[ "$SUFFIX" == "stock" ]]; then SUFFIX="$LABEL"; else SUFFIX="$SUFFIX-$LABEL"; fi
fi

BUILD_ARGS=()
if [[ "$SUFFIX" == portable* ]]; then
  # lore-server/Dockerfile: `if [ "$TARGETARCH" = "arm64" ]` selects the neoverse-512tvb
  # config + feature. Any other value takes the plain `cargo build` branch = generic aarch64.
  BUILD_ARGS+=(--build-arg TARGETARCH=portable)
fi

SHORT=$(git rev-parse --short=12 HEAD)
TAG="$SHORT-$SUFFIX"
# Exact release tag at HEAD, if any — v0.10.1 also gets v0.10.1-<suffix>.
REL=$(git describe --tags --exact-match HEAD 2>/dev/null || true)
NPATCH=$(find "$PATCH_DIR" -maxdepth 1 -name '*.patch' | wc -l | tr -d ' ')   # ls would exit 2 with zero patches and kill the script under pipefail
echo "building loreserver:$TAG (base $SHORT${REL:+ = $REL} + $NPATCH patch(es)${BUILD_ARGS[*]:+, ${BUILD_ARGS[*]}})"

docker build "${BUILD_ARGS[@]}" -f lore-server/Dockerfile -t "loreserver:$TAG" . 2>&1 | tail -3
docker tag "loreserver:$TAG" "$REG/loreserver:$TAG"
if [[ -n "$REL" ]]; then docker tag "loreserver:$TAG" "$REG/loreserver:$REL-$SUFFIX"; fi
# A docker config that sets credsStore=ecr-login (the ECR credential helper) authenticates pushes
# automatically and makes `docker login` fail ("error storing credentials: not implemented").
aws ecr get-login-password --region "$REGION" | docker login --username AWS --password-stdin "$REG" >/dev/null 2>&1 || echo "docker login skipped — using ecr-login credential helper"
docker push "$REG/loreserver:$TAG" 2>&1 | tail -1
if [[ -n "$REL" ]]; then docker push "$REG/loreserver:$REL-$SUFFIX" 2>&1 | tail -1; fi
echo "PUSHED: $REG/loreserver:$TAG"
