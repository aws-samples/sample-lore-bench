#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Experiment 02 (instance & cache sizing) — node-side workload driver.
#
# Runs ON a fleet node (Ubuntu 24.04, /work instance store, env in
# /etc/profile.d/lore-bench.sh), invoked over SSM as root, one subcommand per phase.
# Core helpers (timed/emit/integrity gates) adapted from experiment 01's run-point.sh —
# same hard-won rules: commit and push timed separately; zero *.~loretemp after any
# clone/sync; impossible-timing rejection; one fresh dir per `repository create`;
# page cache dropped before cold reads; capture lore output to variables, never
# `| grep -q` (SIGPIPE under pipefail kills lore).
#
#   node-driver.sh prep        <sob|mer>
#   node-driver.sh import      <corpus> <pod1|pod2|direct> <trial-byte> <repo>
#   node-driver.sh clone       <corpus> <repo> <pod1|pod2|direct> <cold|warm> <tag>
#   node-driver.sh seed-clone  <corpus> <repo> <target> <tag>       # keeps working copy at /work/run/seed-<corpus>
#   node-driver.sh churn-delta <corpus> <repo> <target> <spec> <seed> <tag>  # commit+push a storm delta, publish check json
#   node-driver.sh storm-sync  <corpus> <repo> <target> <t0-epoch> <tag>    # barrier sync of the seed working copy
#   node-driver.sh mkrepo-drip <target>                              # per-node drip repo (deterministic content)
#   node-driver.sh drip        <target> <minutes> <t0-epoch> <tag>   # S4 loop: status/sync/commit/push + canary
#   node-driver.sh s8          <target> <iterations> <tag>           # iterative small commits
#   node-driver.sh cleanup     <run-dir <name> | all-runs>
#
# Required env (set by the SSM caller): CELL, IMAGE_TAG, BACKEND_GEN, WT_TYPE, EDGE_TYPE.
set -euo pipefail

# shellcheck disable=SC1091
source /etc/profile.d/lore-bench.sh
: "${CELL:?CELL env required}"
: "${IMAGE_TAG:?IMAGE_TAG env required}"
: "${BACKEND_GEN:?BACKEND_GEN env required}"
: "${WT_TYPE:?WT_TYPE env required}"
: "${EDGE_TYPE:?EDGE_TYPE env required}"

read -r -a EDGE <<< "$LORE_BENCH_EDGE_IPS"
RESULTS_DIR=/work/results
RESULTS_FILE="$RESULTS_DIR/02-$CELL.jsonl"
mkdir -p "$RESULTS_DIR" /work/run /work/corpus
CLIENT_SHA=$(sha256sum /usr/local/bin/lore | awk '{print $1}')
NODE="${LORE_BENCH_NODE:-node}"
export CLIENT_SHA CELL IMAGE_TAG BACKEND_GEN WT_TYPE EDGE_TYPE RESULTS_FILE

SOB_FILES=1970;  SOB_BYTES=760559191
MER_FILES=200;   MER_BYTES=9956779600
MERFULL_FILES=1857; MERFULL_BYTES=105625533699

# Stable names: pod remotes use edge-N.lore-bench (mapped to the current pod private IP
# in /etc/hosts, re-pointed by the per-cell trust refresh) so working copies survive pod
# replacement. The write tier's Cloud Map DNS is already stable.
target_of() { # pod1|pod2|direct -> host
  case "$1" in
    pod|pod1) echo "edge-1.lore-bench" ;;
    pod2)     echo "edge-2.lore-bench" ;;
    single)   echo "singlebox.lore-bench" ;;
    direct)   echo "$LORE_BENCH_WRITE_TIER" ;;
    *) echo "bad target $1" >&2; return 1 ;;
  esac
}

net_bytes() {
  awk -F'[: ]+' 'NR>2 && $2!="lo" {rx+=$3; tx+=$11} END {printf "%d %d", rx, tx}' /proc/net/dev
}
tree_files() { find "$1" -path '*/.lore' -prune -o -type f -print | wc -l; }
tree_bytes() {
  find "$1" -path '*/.lore' -prune -o -type f -print0 \
    | du -cb --files0-from=- 2>/dev/null | tail -1 | awk '{print $1}'
}

emit() { # op corpus path seconds bytes files ok extra_json
  python3 - "$1" "$2" "$3" "$4" "$5" "$6" "$7" "${8:-null}" <<'PY' >> "$RESULTS_FILE"
import json, os, sys, datetime
op, corpus, path, seconds, bytes_, files, ok, extra = sys.argv[1:9]
print(json.dumps({
    "ts": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
    "experiment": "02-instance-cache",
    "cell": os.environ["CELL"],
    "wt_type": os.environ["WT_TYPE"],
    "edge_type": os.environ["EDGE_TYPE"],
    "image_tag": os.environ["IMAGE_TAG"],
    "backend_gen": os.environ["BACKEND_GEN"],
    "client_sha256": os.environ["CLIENT_SHA"],
    "node": os.environ.get("LORE_BENCH_NODE", "?"),
    "run": os.environ.get("RUN_STAMP", ""),
    "op": op, "corpus": corpus, "path": path,
    "seconds": float(seconds), "bytes": int(bytes_), "files": int(files),
    "ok": ok == "1",
    "extra": json.loads(extra) if extra != "null" else None,
}))
PY
  aws s3 cp "$RESULTS_FILE" "$LORE_BENCH_RESULTS/02-$CELL-$NODE-${RUN_STAMP:-unstamped}.jsonl" --quiet || true
}

T_SECONDS=0; T_RX=0; T_TX=0
timed() { # [-C dir] cmd...
  local dir=""
  if [[ "$1" == "-C" ]]; then dir=$2; shift 2; fi
  local rx0 tx0 rx1 tx1 t0 t1 rc=0
  read -r rx0 tx0 <<< "$(net_bytes)"
  t0=$(date +%s.%N)
  if [[ -n "$dir" ]]; then
    ( cd "$dir" && "$@" ) && rc=0 || rc=$?
  else
    "$@" && rc=0 || rc=$?
  fi
  t1=$(date +%s.%N)
  read -r rx1 tx1 <<< "$(net_bytes)"
  T_SECONDS=$(python3 -c "print(f'{$t1-$t0:.3f}')")
  T_RX=$((rx1 - rx0)); T_TX=$((tx1 - tx0))
  return $rc
}

xor_tree() { # dir byte
  find "$1" -path '*/.lore' -prune -o -type f -size +0 -print0 \
    | python3 -c '
import sys, mmap
byte = int(sys.argv[1])
tbl = bytes(i ^ byte for i in range(256))
for p in sys.stdin.buffer.read().split(b"\0"):
    if not p: continue
    with open(p, "r+b") as f:
        mm = mmap.mmap(f.fileno(), 0)
        step = 64 << 20
        for off in range(0, len(mm), step):
            mm[off:off+step] = mm[off:off+step].translate(tbl)
        mm.flush(); mm.close()
' "$2"
}

drop_caches() { sync; echo 3 > /proc/sys/vm/drop_caches; }

assert_clean_tree() { # dir expected_files expected_bytes
  local dir=$1 want_files=$2 want_bytes=$3 tmpcount files bytes
  tmpcount=$(find "$dir" -name '*.~loretemp' | wc -l)
  [[ "$tmpcount" -eq 0 ]] || { echo "INTEGRITY: $tmpcount *.~loretemp in $dir" >&2; return 1; }
  files=$(tree_files "$dir"); bytes=$(tree_bytes "$dir")
  [[ "$files" -eq "$want_files" ]] || { echo "INTEGRITY: files $files != $want_files" >&2; return 1; }
  [[ "$bytes" -eq "$want_bytes" ]] || { echo "INTEGRITY: bytes $bytes != $want_bytes" >&2; return 1; }
}

sane_throughput() { # seconds bytes
  python3 -c "import sys; s,b=float(sys.argv[1]),int(sys.argv[2]); sys.exit(0 if b/max(s,1e-9) < 3e9 else 1)" "$1" "$2"
}

corpus_dims() {
  case "$1" in
    sob) echo "$SOB_FILES $SOB_BYTES" ;;
    mer) echo "$MER_FILES $MER_BYTES" ;;
    merfull) echo "$MERFULL_FILES $MERFULL_BYTES" ;;
    *) return 1 ;;
  esac
}

# v0.8.6 gotcha: `lore stage` can SIGABRT at
# teardown either AFTER the staging landed (tolerate if status confirms) or BEFORE
# it became durable ("Staged repository state" printed, but status still shows
# unstaged changes — observed live during a-ref). One retry covers the second mode.
stage_tolerant() { # dir -> sets STAGE_RC; returns 0 if staging landed
  local dir=$1 status_out="" attempt
  for attempt in 1 2 3 4; do
    STAGE_RC=0
    timed -C "$dir" lore stage . || STAGE_RC=$?
    [[ "$STAGE_RC" == 0 ]] && return 0
    status_out=$( (cd "$dir" && lore repository status 2>/dev/null) || true )
    if grep -q "Changes staged for commit" <<< "$status_out"; then
      echo "stage exited $STAGE_RC but staging landed — tolerating teardown panic" >&2
      return 0
    fi
    [[ "$attempt" == 4 ]] || { echo "stage exited $STAGE_RC and staging did NOT land — retry $attempt" >&2; sleep $((attempt * 5)); }
  done
  return 1
}

# ---------------------------------------------------------------- prep
cmd_prep() {
  local corpus=$1 dest=/work/corpus/$1 prj want_files want_bytes files bytes
  [[ -e "$dest" ]] && { echo "corpus $corpus already prepared"; return 0; }
  case "$corpus" in
    sob)
      [[ -d /work/stack-o-bot ]] || bash /work/harness/hydrate.sh stack-o-bot
      prj=$(dirname "$(find /work/stack-o-bot -maxdepth 3 -name '*.uproject' | head -1)")
      [[ -n "$prj" && "$prj" != "." ]] || { echo "no .uproject found" >&2; return 1; }
      mkdir -p "$dest"
      cp -a "$prj/Content" "$dest/Content"
      rm -f "$dest/Content/FirstGameInUE5_Source.zip"
      cp -a "$prj/Config" "$dest/Config"
      cp -a "$prj"/*.uproject "$dest/"
      cp -a "$prj"/*.png "$dest/" 2>/dev/null || true
      ;;
    mer)
      [[ -d /work/meridian-subset ]] || bash /work/harness/hydrate.sh meridian-subset
      mv /work/meridian-subset "$dest"
      ;;
    *) echo "unknown corpus $corpus" >&2; return 1 ;;
  esac
  read -r want_files want_bytes <<< "$(corpus_dims "$corpus")"
  files=$(tree_files "$dest"); bytes=$(tree_bytes "$dest")
  [[ "$files" -eq "$want_files" && "$bytes" -eq "$want_bytes" ]] \
    || { echo "PREP MISMATCH: $files files/$bytes B, want $want_files/$want_bytes" >&2; return 1; }
  echo "prep $corpus OK: $files files, $bytes bytes"
}

# ---------------------------------------------------------------- import
cmd_import() {
  local corpus=$1 path=$2 byte=$3 repo=$4
  local target url base want_files want_bytes ok=1
  target=$(target_of "$path")
  url="lores://$target:41337/$repo"
  base=/work/run/$repo
  [[ -e "$base" ]] && { echo "run dir $base exists — one fresh dir per create" >&2; return 1; }
  read -r want_files want_bytes <<< "$(corpus_dims "$corpus")"

  mkdir -p "$base/create"
  timed -C "$base/create" lore repository create "$url"
  emit create "$corpus" "$path" "$T_SECONDS" 0 0 1 "{\"repo\":\"$repo\"}"

  timed -C "$base" lore clone "$url" w
  emit clone_empty "$corpus" "$path" "$T_SECONDS" 0 0 1 "{\"repo\":\"$repo\"}"

  timed cp -a "/work/corpus/$corpus/." "$base/w/"
  timed xor_tree "$base/w" "$byte"
  emit xor "$corpus" "$path" "$T_SECONDS" "$want_bytes" "$want_files" 1 "{\"byte\":$byte}"

  timed -C "$base/w" lore dirty .
  stage_tolerant "$base/w" || { emit stage "$corpus" "$path" "$T_SECONDS" 0 0 0 "{\"stage_rc\":$STAGE_RC}"; return 1; }
  emit stage "$corpus" "$path" "$T_SECONDS" 0 0 1 "{\"stage_rc\":$STAGE_RC}"

  timed -C "$base/w" lore revision commit "import $repo" || ok=0
  sane_throughput "$T_SECONDS" "$want_bytes" || { ok=0; echo "IMPOSSIBLE commit timing ${T_SECONDS}s" >&2; }
  emit commit "$corpus" "$path" "$T_SECONDS" "$want_bytes" "$want_files" "$ok" \
    "{\"repo\":\"$repo\",\"rx\":$T_RX,\"tx\":$T_TX,\"trial_byte\":$byte}"
  [[ "$ok" == 1 ]] || return 1

  timed -C "$base/w" lore push || ok=0
  emit push "$corpus" "$path" "$T_SECONDS" 0 0 "$ok" "{\"repo\":\"$repo\"}"
  [[ "$ok" == 1 ]] || return 1
  echo "import $repo done (push=${T_SECONDS}s; commit time is in the JSONL)"
}

# ---------------------------------------------------------------- clone (throwaway)
cmd_clone() {
  local corpus=$1 repo=$2 src=$3 state=$4 tag=$5
  local target url dest want_files want_bytes ok=1
  target=$(target_of "$src")
  url="lores://$target:41337/$repo"
  dest=/work/run/clone-$repo-$tag
  [[ -e "$dest" ]] && { echo "clone dir $dest exists" >&2; return 1; }
  read -r want_files want_bytes <<< "$(corpus_dims "$corpus")"

  drop_caches
  mkdir -p "$dest"
  # rc recorded separately from ok: ok=0 with rc=0 is the SILENT truncation class (v0.8.6 sizing results §5.1 —
  # lore exited 0 and printed "Clone complete" over a tree that fails the gates); ok=0 with
  # rc!=0 is a loud failure. onboard-wave.sh reads both.
  local clone_rc=0
  timed -C "$dest" lore clone "$url" w || { clone_rc=$?; ok=0; }
  assert_clean_tree "$dest/w" "$want_files" "$want_bytes" || ok=0
  sane_throughput "$T_SECONDS" "$want_bytes" || { ok=0; echo "IMPOSSIBLE clone timing" >&2; }
  emit clone "$corpus" "$src" "$T_SECONDS" "$want_bytes" "$want_files" "$ok" \
    "{\"repo\":\"$repo\",\"cache\":\"$state\",\"tag\":\"$tag\",\"rx\":$T_RX,\"tx\":$T_TX,\"rc\":$clone_rc}"
  rm -rf "$dest"
  [[ "$ok" == 1 ]]
}

# ---------------------------------------------------------------- seed-clone (kept working copy)
# Clone a seed repo INTO a persistent per-path working copy used later by storm-sync.
# role=seed (storm syncer) or role=writer (the integrator that commits storm deltas) —
# separate copies, because the writer is AT head after committing while syncers must be
# behind it for the storm to measure anything.
cmd_seed_clone() {
  local corpus=$1 repo=$2 src=$3 tag=$4 role=${5:-seed}
  local target url dest want_files want_bytes ok=1
  target=$(target_of "$src")
  url="lores://$target:41337/$repo"
  dest=/work/run/$role-$corpus-$src
  [[ -e "$dest" ]] && { echo "working copy $dest already exists"; return 0; }
  read -r want_files want_bytes <<< "$(corpus_dims "$corpus")"

  drop_caches
  mkdir -p "$dest"
  local clone_rc=0
  timed -C "$dest" lore clone "$url" w || { clone_rc=$?; ok=0; }
  assert_clean_tree "$dest/w" "$want_files" "$want_bytes" || ok=0
  sane_throughput "$T_SECONDS" "$want_bytes" || { ok=0; echo "IMPOSSIBLE clone timing" >&2; }
  emit seed_clone "$corpus" "$src" "$T_SECONDS" "$want_bytes" "$want_files" "$ok" \
    "{\"repo\":\"$repo\",\"tag\":\"$tag\",\"role\":\"$role\",\"rx\":$T_RX,\"tx\":$T_TX,\"rc\":$clone_rc}"
  [[ "$ok" == 1 ]] || { rm -rf "$dest"; return 1; }
}

# ---------------------------------------------------------------- churn-delta (storm writer)
# Mutate spans in the seed working copy, commit+push, and publish a check file
# (revision line + sha256 of one churned file) for storm clients to verify against.
cmd_churn_delta() {
  local corpus=$1 repo=$2 src=$3 spec=$4 seed=$5 tag=$6
  local base=/work/run/writer-$corpus-$src changed nfiles ok=1 commit_out=""
  [[ -d "$base/w" ]] || { echo "no writer working copy $base/w" >&2; return 1; }
  # a previously FAILED delta leaves uncommitted churn that would stack into this
  # delta and oversize the storm (bit us twice). Discard any leftovers first.
  local pre_status
  pre_status=$( (cd "$base/w" && lore repository status 2>/dev/null) || true )
  if grep -qE "^M |Changes not staged|Changes staged" <<< "$pre_status"; then
    echo "writer copy has leftover modifications from a failed delta — discarding them" >&2
    # `lore reset <path>` discards local changes in place, at the current revision. Never
    # `sync --reset` here: that is the repair verb for a working copy
    # believed corrupt and re-pulls the whole tree.
    ( cd "$base/w" && lore reset . ) || { echo "reset failed" >&2; return 1; }
    pre_status=$( (cd "$base/w" && lore repository status 2>/dev/null) || true )
    if grep -qE "^M |Changes not staged|Changes staged" <<< "$pre_status"; then
      echo "writer copy still dirty after lore reset — refusing to stack a delta" >&2
      return 1
    fi
  fi

  changed=$(cd "$base/w" && python3 - "$spec" "$seed" 2>/tmp/churn-files.txt <<'PY'
import os, random, sys
spec, seed = sys.argv[1], int(sys.argv[2])
mode, sel, nspans, span = spec.split(":")
nspans, span = int(nspans), int(span)
rng = random.Random(seed)
files = []
for root, dirs, names in os.walk("."):
    if ".lore" in dirs: dirs.remove(".lore")
    for n in names:
        p = os.path.join(root, n)
        files.append((os.path.getsize(p), p))
files.sort(reverse=True)
if mode == "largest":
    targets = [p for _, p in files[:int(sel)]]
elif mode == "index":
    tifs = sorted(p for s, p in files if p.endswith(".tif"))
    idxs = [int(i) for i in sel.split(",")]
    targets = [tifs[i] for i in idxs]
elif mode == "indexrange":   # first:count over sorted tifs
    first, count = (int(x) for x in sel.split("-"))
    tifs = sorted(p for s, p in files if p.endswith(".tif"))
    targets = tifs[first:first+count]
else:
    raise SystemExit(f"bad churn mode {mode}")
total = 0
for p in targets:
    size = os.path.getsize(p)
    with open(p, "r+b") as f:
        for _ in range(nspans):
            length = min(span, size)
            off = rng.randrange(0, max(size - length, 1))
            f.seek(off)
            f.write(rng.randbytes(length))
            total += length
    print(p, file=sys.stderr)
print(total)
PY
  )
  nfiles=$(wc -l < /tmp/churn-files.txt)

  while IFS= read -r f; do (cd "$base/w" && lore dirty "$f"); done < /tmp/churn-files.txt
  stage_tolerant "$base/w" || { emit delta_stage "$corpus" "$src" "$T_SECONDS" 0 "$nfiles" 0 "{\"stage_rc\":$STAGE_RC}"; return 1; }

  # capture commit output fully (never pipe lore into grep -q under pipefail)
  local t0 t1
  t0=$(date +%s.%N)
  commit_out=$( (cd "$base/w" && lore revision commit "storm delta $tag") 2>&1 ) || ok=0
  t1=$(date +%s.%N)
  T_SECONDS=$(python3 -c "print(f'{$t1-$t0:.3f}')")
  emit delta_commit "$corpus" "$src" "$T_SECONDS" "$changed" "$nfiles" "$ok" \
    "{\"repo\":\"$repo\",\"bytes_changed\":$changed,\"seed\":$seed,\"tag\":\"$tag\"}"
  [[ "$ok" == 1 ]] || return 1

  timed -C "$base/w" lore push || ok=0
  emit delta_push "$corpus" "$src" "$T_SECONDS" 0 0 "$ok" "{\"repo\":\"$repo\",\"tag\":\"$tag\"}"
  [[ "$ok" == 1 ]] || return 1

  # publish the verification target: one churned file + its sha256, plus the revision
  # hash parsed from the commit output — syncers retry with an explicit revision if a
  # bare `lore revision sync` turns out not to fetch the remote head.
  local first sha rev
  first=$(sed -n '1p' /tmp/churn-files.txt)
  sha=$( (cd "$base/w" && sha256sum "$first") | awk '{print $1}')
  rev=$(grep -oE '[0-9a-f]{16,64}' <<< "$commit_out" | tail -1 || true)
  python3 - "$first" "$sha" "$tag" "${rev:-}" <<'PY' > /tmp/storm-check.json
import json, sys
print(json.dumps({"file": sys.argv[1], "sha256": sys.argv[2], "tag": sys.argv[3], "rev": sys.argv[4]}))
PY
  aws s3 cp /tmp/storm-check.json "$LORE_BENCH_RESULTS/storm-check-$tag.json" --quiet
  echo "delta $tag published: $nfiles files, $changed bytes changed, rev=${rev:-unknown}"
}

# ---------------------------------------------------------------- storm-sync (barrier)
cmd_storm_sync() {
  local corpus=$1 repo=$2 src=$3 t0=$4 tag=$5
  local base=/work/run/seed-$corpus-$src ok=1 now
  [[ -d "$base/w" ]] || { echo "no seed working copy $base/w" >&2; return 1; }

  aws s3 cp "$LORE_BENCH_RESULTS/storm-check-$tag.json" /tmp/storm-check-$tag.json --quiet \
    || { echo "no storm check file for $tag" >&2; return 1; }

  # cache drop must precede the barrier: flushing inside the timed window added a
  # variable 0.5-5 s to every sync (review finding). Nothing touches the working copy
  # between the drop and the sync.
  drop_caches
  now=$(date +%s)
  local late=$(( now > t0 ? now - t0 : 0 ))
  [[ "$late" -eq 0 ]] || echo "WARN: barrier missed by ${late}s" >&2
  while [[ $(date +%s) -lt "$t0" ]]; do sleep 0.2; done

  # ok is decided by content verification below, not the exit code: lore clone/sync has
  # both failed-but-landed (stage SIGABRT) and exited-0-but-truncated (.~loretemp)
  # precedents. The rc is recorded alongside.
  # Plain sync — the routine "get me the latest" verb. NEVER `--reset`:
  # that diffs the whole working tree against the target and re-materializes it, which is
  # the repair path for a copy believed corrupt, not a representative sync. The v0.8.6
  # series (exp 02 results §6) measured reset-syncs; those numbers are flagged there.
  local sync_rc=0
  timed -C "$base/w" lore revision sync || sync_rc=$?
  local a1_secs=$T_SECONDS a1_rx=$T_RX a1_tx=$T_TX a1_rc=$sync_rc

  # verify: the churned file must match the writer's sha256, zero ~loretemp
  local want_file want_sha want_rev got_sha tmpcount attempt=1
  want_file=$(python3 -c "import json;print(json.load(open('/tmp/storm-check-$tag.json'))['file'])")
  want_sha=$(python3 -c "import json;print(json.load(open('/tmp/storm-check-$tag.json'))['sha256'])")
  want_rev=$(python3 -c "import json;print(json.load(open('/tmp/storm-check-$tag.json')).get('rev',''))")
  verify_tree() {
    got_sha=$( (cd "$base/w" && sha256sum "$want_file" 2>/dev/null) | awk '{print $1}' || echo none)
    tmpcount=$(find "$base/w" -name '*.~loretemp' | wc -l)
    [[ "$got_sha" == "$want_sha" && "$tmpcount" -eq 0 ]]
  }
  if ! verify_tree; then
    # a bare sync may not have fetched the remote head — retry once against the
    # writer's published revision, and record that the fallback was needed
    if [[ -n "$want_rev" ]]; then
      echo "bare sync did not land the delta (sha $got_sha) — retrying with rev $want_rev" >&2
      attempt=2
      sync_rc=0
      timed -C "$base/w" lore revision sync "$want_rev" || sync_rc=$?
    fi
    verify_tree || { ok=0; echo "INTEGRITY: storm sync verify failed (sha $got_sha vs $want_sha, tmp=$tmpcount)" >&2; }
  fi
  # on fallback, report the TOTAL across attempts (attempt 1 already pulled fragments
  # off-barrier); per-attempt values recorded so analyze can exclude attempt==2 records
  # from barrier-storm percentiles (review finding)
  local rep_secs=$a1_secs rep_rx=$a1_rx rep_tx=$a1_tx
  if [[ "$attempt" == 2 ]]; then
    rep_secs=$(python3 -c "print(f'{$a1_secs + $T_SECONDS:.3f}')")
    rep_rx=$((a1_rx + T_RX)); rep_tx=$((a1_tx + T_TX))
  fi
  emit storm_sync "$corpus" "$src" "$rep_secs" "$rep_rx" 0 "$ok" \
    "{\"repo\":\"$repo\",\"tag\":\"$tag\",\"t0\":$t0,\"late\":$late,\"rx\":$rep_rx,\"tx\":$rep_tx,\"a1_rc\":$a1_rc,\"a2_rc\":$sync_rc,\"a1_seconds\":$a1_secs,\"a2_seconds\":$([[ $attempt == 2 ]] && echo $T_SECONDS || echo 0),\"attempt\":$attempt}"
  [[ "$ok" == 1 ]]
}

# ---------------------------------------------------------------- drip repo
cmd_mkrepo_drip() {
  local src=$1 target url base try
  target=$(target_of "$src")
  url="lores://$target:41337/02drip-$src-$NODE"
  base=/work/run/drip-$src
  # only a COMPLETE working copy counts — a failed attempt leaves partial dirs that
  # must never masquerade as done
  if [[ -d "$base/w/assets" ]]; then echo "drip repo $base already exists"; return 0; fi
  rm -rf "$base"
  for try in 1 2 3; do
    if _mkrepo_drip_once "$src" "$url" "$base"; then
      echo "drip repo ready: 02drip-$src-$NODE"
      return 0
    fi
    echo "mkrepo-drip $src attempt $try failed — cleaning and retrying" >&2
    rm -rf "$base"
    sleep $((10 * try))
  done
  return 1
}

_mkrepo_drip_once() { # src url base
  local src=$1 url=$2 base=$3
  mkdir -p "$base/create"
  if ! ( cd "$base/create" && lore repository create "$url" ); then
    echo "create failed — repo exists from a previous generation/attempt; adopting via clone" >&2
  fi
  ( cd "$base" && lore clone "$url" w ) || return 1
  if [[ ! -d "$base/w/assets" ]]; then
    # repo existed but was never seeded (a prior attempt died between create and
    # push) — complete the seeding on the adopted copy
    python3 - "$base/w" "${NODE//[!0-9]/}" <<'PY2'
import os, random, sys
dest, seed = sys.argv[1], int(sys.argv[2] or 0)
rng = random.Random(1000 + seed)
os.makedirs(os.path.join(dest, "assets"), exist_ok=True)
for i in range(10):
    with open(os.path.join(dest, "assets", f"blob{i:02d}.bin"), "wb") as f:
        f.write(rng.randbytes(8 << 20))
PY2
    ( cd "$base/w" && lore dirty . ) || return 1
    stage_tolerant "$base/w" || return 1
    ( cd "$base/w" && lore revision commit "drip seed" && lore push ) || return 1
  fi
  [[ -d "$base/w/assets" ]]
}

# ---------------------------------------------------------------- drip (S4)
cmd_drip() {
  local src=$1 minutes=$2 t0=$3 tag=$4
  local base=/work/run/drip-$src seedbase=/work/run/seed-sob-$src
  [[ -d "$base/w" ]] || { echo "no drip repo" >&2; return 1; }
  local role="${LORE_BENCH_ROLE:-artist}" span
  case "$role" in
    artist)   span=$((4*1024*1024)) ;;
    tech-art) span=$((1024*1024)) ;;
    *)        span=$((256*1024)) ;;
  esac
  local deadline it=0 now last_canary=0
  # canary: fixed tiny op ~every 60 s, checked BETWEEN steps (checking once per
  # iteration made sampling density collapse exactly when ops slowed — review finding).
  # Never call inside a measured op: timed() clobbers T_SECONDS/T_RX.
  maybe_canary() {
    local c_now
    c_now=$(date +%s)
    if (( c_now - last_canary >= 60 )) && [[ -d "$seedbase/w" ]]; then
      last_canary=$c_now
      local c_rc=0
      timed -C "$seedbase/w" lore repository status >/dev/null 2>&1 || c_rc=$?
      emit canary_status sob "$src" "$T_SECONDS" 0 0 "$(( c_rc == 0 ? 1 : 0 ))" "{\"tag\":\"$tag\",\"rc\":$c_rc}"
    fi
  }
  now=$(date +%s)
  while [[ $(date +%s) -lt "$t0" ]]; do sleep 0.2; done
  deadline=$(( t0 + minutes*60 ))
  while [[ $(date +%s) -lt $deadline ]]; do
    it=$((it+1))
    # 1. status (own repo) — record the real rc, not a hardcoded success
    local st_rc=0
    timed -C "$base/w" lore repository status >/dev/null 2>&1 || st_rc=$?
    emit drip_status - "$src" "$T_SECONDS" 0 0 "$(( st_rc == 0 ? 1 : 0 ))" "{\"tag\":\"$tag\",\"it\":$it,\"rc\":$st_rc}"
    maybe_canary
    sleep "$(python3 -c "import random;print(f'{random.expovariate(1/5):.1f}')")"
    # 2. sync the shared seed repo (usually a no-op — measures op overhead under load)
    if [[ -d "$seedbase/w" ]]; then
      local sy_rc=0
      timed -C "$seedbase/w" lore revision sync >/dev/null 2>&1 || sy_rc=$?
      emit drip_sync sob "$src" "$T_SECONDS" "$T_RX" 0 "$(( sy_rc == 0 ? 1 : 0 ))" "{\"tag\":\"$tag\",\"it\":$it,\"rc\":$sy_rc}"
    fi
    maybe_canary
    sleep "$(python3 -c "import random;print(f'{random.expovariate(1/5):.1f}')")"
    # 3. small commit+push on own repo
    python3 - "$base/w" "$span" "$it" <<'PY'
import hashlib, os, random, sys
base, span, it = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
# unique bytes per (cell, node, op, iteration): identical seeds would let the
# content-addressed backend dedupe later cells'/nodes' uploads (review finding)
seedstr = f"{os.environ['CELL']}-{os.environ.get('LORE_BENCH_NODE','node')}-{os.environ.get('RUN_STAMP','')}-drip-{it}"
rng = random.Random(int(hashlib.sha256(seedstr.encode()).hexdigest()[:8], 16))
p = os.path.join(base, "assets", f"blob{rng.randrange(10):02d}.bin")
size = os.path.getsize(p)
with open(p, "r+b") as f:
    off = rng.randrange(0, max(size - span, 1))
    f.seek(off); f.write(rng.randbytes(min(span, size)))
PY
    ( cd "$base/w" && lore dirty . ) >/dev/null 2>&1 || true
    local ok=1
    stage_tolerant "$base/w" || ok=0
    if [[ "$ok" == 1 ]]; then
      timed -C "$base/w" lore revision commit "drip $it" || ok=0
      emit drip_commit - "$src" "$T_SECONDS" "$span" 1 "$ok" "{\"tag\":\"$tag\",\"it\":$it,\"role\":\"$role\"}"
      timed -C "$base/w" lore push || ok=0
      emit drip_push - "$src" "$T_SECONDS" 0 0 "$ok" "{\"tag\":\"$tag\",\"it\":$it}"
    fi
    maybe_canary
    sleep "$(python3 -c "import random;print(f'{random.expovariate(1/8):.1f}')")"
  done
  echo "drip done: $it iterations"
}

# ---------------------------------------------------------------- commit-storm (A2)
# N nodes commit ~<bytes> of unique churn simultaneously: mutate+dirty+stage BEFORE
# the barrier, commit AT the barrier, then push. NOTE: at v0.8.6 chunking/rehashing
# happens INSIDE `lore revision commit`, so cstorm_commit = client chunking + fragment
# upload + commit metadata — only path-vs-path comparisons at equal N (same node mix)
# are valid; do not read it as pure server time (review finding).
cmd_commit_storm() {
  local src=$1 t0=$2 bytes=$3 tag=$4
  local base=/work/run/drip-$src ok=1
  [[ -d "$base/w" ]] || { echo "no drip repo (run mkrepo-drip first)" >&2; return 1; }
  python3 - "$base/w" "$bytes" "$tag$NODE" <<'PY'
import hashlib, os, random, sys
base, total, seedstr = sys.argv[1], int(sys.argv[2]), sys.argv[3]
rng = random.Random(int(hashlib.sha256(seedstr.encode()).hexdigest()[:8], 16))
span = 1 << 20
written = 0
while written < total:
    p = os.path.join(base, "assets", f"blob{rng.randrange(10):02d}.bin")
    size = os.path.getsize(p)
    with open(p, "r+b") as f:
        off = rng.randrange(0, max(size - span, 1))
        f.seek(off); f.write(rng.randbytes(min(span, size)))
    written += span
PY
  ( cd "$base/w" && lore dirty . ) >/dev/null 2>&1 || true
  stage_tolerant "$base/w" || ok=0
  [[ "$ok" == 1 ]] || { emit cstorm_stage - "$src" 0 0 0 0 "{\"tag\":\"$tag\"}"; return 1; }
  local now late
  now=$(date +%s); late=$(( now > t0 ? now - t0 : 0 ))
  [[ "$late" -eq 0 ]] || echo "WARN: barrier missed by ${late}s" >&2
  while [[ $(date +%s) -lt "$t0" ]]; do sleep 0.2; done
  timed -C "$base/w" lore revision commit "cstorm $tag" || ok=0
  emit cstorm_commit - "$src" "$T_SECONDS" "$bytes" 0 "$ok" "{\"tag\":\"$tag\",\"t0\":$t0,\"late\":$late,\"tx\":$T_TX}"
  timed -C "$base/w" lore push || ok=0
  emit cstorm_push - "$src" "$T_SECONDS" 0 0 "$ok" "{\"tag\":\"$tag\"}"
  [[ "$ok" == 1 ]]
}

# ---------------------------------------------------------------- s8 (iterative commits)
cmd_s8() {
  local src=$1 n=$2 tag=$3
  local base=/work/run/drip-$src failures=0
  [[ -d "$base/w" ]] || { echo "no drip repo (run mkrepo-drip first)" >&2; return 1; }
  for i in $(seq 1 "$n"); do
    python3 - "$base/w" "$i" <<'PY'
import hashlib, os, random, sys
base, i = sys.argv[1], int(sys.argv[2])
seedstr = f"{os.environ['CELL']}-{os.environ.get('LORE_BENCH_NODE','node')}-{os.environ.get('RUN_STAMP','')}-s8-{i}"
rng = random.Random(int(hashlib.sha256(seedstr.encode()).hexdigest()[:8], 16))
p = os.path.join(base, "assets", f"blob{rng.randrange(10):02d}.bin")
size = os.path.getsize(p)
span = 256 * 1024
with open(p, "r+b") as f:
    off = rng.randrange(0, max(size - span, 1))
    f.seek(off); f.write(rng.randbytes(span))
PY
    ( cd "$base/w" && lore dirty . ) >/dev/null 2>&1 || true
    local ok=1
    stage_tolerant "$base/w" || ok=0
    timed -C "$base/w" lore revision commit "s8 $i" || ok=0
    emit s8_commit - "$src" "$T_SECONDS" $((256*1024)) 1 "$ok" "{\"tag\":\"$tag\",\"it\":$i}"
    timed -C "$base/w" lore push || ok=0
    emit s8_push - "$src" "$T_SECONDS" 0 0 "$ok" "{\"tag\":\"$tag\",\"it\":$i}"
    if [[ "$ok" != 1 ]]; then
      failures=$((failures+1))
      echo "s8 iteration $i failed (${failures} so far) — continuing" >&2
    fi
  done
  echo "s8 done: $((n - failures))/$n commit+push cycles ok"
  [[ $((failures * 4)) -le "$n" ]]
}

# ---------------------------------------------------------------- cleanup
cmd_cleanup() {
  local what=${1:?what}
  case "$what" in
    run-dir) rm -rf "/work/run/${2:?name}" ;;
    all-runs) rm -rf /work/run/* ;;
    *) echo "unknown cleanup target $what" >&2; return 1 ;;
  esac
  df -h /work | tail -1
}

CMD=${1:?subcommand}; shift
case "$CMD" in
  prep)        cmd_prep "$@" ;;
  import)      cmd_import "$@" ;;
  clone)       cmd_clone "$@" ;;
  seed-clone)  cmd_seed_clone "$@" ;;
  churn-delta) cmd_churn_delta "$@" ;;
  storm-sync)  cmd_storm_sync "$@" ;;
  mkrepo-drip) cmd_mkrepo_drip "$@" ;;
  commit-storm) cmd_commit_storm "$@" ;;
  drip)        cmd_drip "$@" ;;
  s8)          cmd_s8 "$@" ;;
  cleanup)     cmd_cleanup "$@" ;;
  *) echo "unknown subcommand $CMD" >&2; exit 2 ;;
esac
