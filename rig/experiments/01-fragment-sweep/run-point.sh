#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Experiment 01 (fragment size sweep) — node-side workload driver.
#
# Runs ON a fleet node (Ubuntu 24.04, /work instance store, env in
# /etc/profile.d/lore-bench.sh), invoked over SSM as root, one subcommand per phase:
#
#   run-point.sh prep   <sob|mer|merfull>
#   run-point.sh import <corpus> <pod|direct> <trial-byte 1-255> <repo>
#   run-point.sh churn  <corpus> <repo> <seed>
#   run-point.sh clone  <corpus> <repo> <pod1|pod2|direct> <cold|warm> <tag>
#   run-point.sh sparse <corpus> <repo> <pod1|pod2|direct> <tag>
#   run-point.sh probe                      # dump CLI help for harness development
#
# Required env (set by the SSM caller): POINT (e.g. frag256k), IMAGE_TAG, BACKEND_GEN
# (fragments bucket name). Everything else comes from /etc/profile.d/lore-bench.sh.
#
# Every measurement appends one JSON line to /work/results/$POINT.jsonl and mirrors it
# to $LORE_BENCH_RESULTS/. Integrity gates (learned the hard way, see README gotchas):
#   * commit and push timed separately (commit uploads, push moves the branch pointer)
#   * after every clone/sync: assert zero *.~loretemp AND expected file count/bytes
#   * reject impossible timings (a commit can't beat 3 GB/s on this hardware)
#   * one fresh directory per `lore repository create`
#   * page cache dropped before cold reads; XOR-unique corpus per import trial
set -euo pipefail

# shellcheck disable=SC1091
source /etc/profile.d/lore-bench.sh
: "${POINT:?POINT env required (frag64k..frag1m)}"
: "${IMAGE_TAG:?IMAGE_TAG env required}"
: "${BACKEND_GEN:?BACKEND_GEN env required (fragments bucket name)}"

read -r -a EDGE <<< "$LORE_BENCH_EDGE_IPS"
RESULTS_DIR=/work/results
RESULTS_FILE="$RESULTS_DIR/$POINT.jsonl"
mkdir -p "$RESULTS_DIR" /work/run /work/corpus
CLIENT_SHA=$(sha256sum /usr/local/bin/lore | awk '{print $1}')
export CLIENT_SHA POINT IMAGE_TAG BACKEND_GEN RESULTS_FILE

# Known-good corpus shapes (assertions, not documentation)
SOB_FILES=1970;  SOB_BYTES=760559191
MER_FILES=200;   MER_BYTES=9956779600          # 200 x 49,783,898 B frames
# 105,625,533,699 is the sum of manifest.tsv, which hydrate.sh verifies per file and path;
# the manifest and the extracted tree agree with each other.
MERFULL_FILES=1857; MERFULL_BYTES=105625533699

target_of() { # pod1|pod2|direct|pod -> host
  case "$1" in
    pod|pod1) echo "${EDGE[0]}" ;;
    pod2)     echo "${EDGE[1]}" ;;
    direct)   echo "$LORE_BENCH_WRITE_TIER" ;;
    *) echo "bad target $1" >&2; return 1 ;;
  esac
}

net_bytes() { # "rx tx" summed over non-lo interfaces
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
    "experiment": "01-fragment-size-sweep",
    "point": os.environ["POINT"],
    "image_tag": os.environ["IMAGE_TAG"],
    "backend_gen": os.environ["BACKEND_GEN"],
    "client_sha256": os.environ["CLIENT_SHA"],
    "node": os.environ.get("LORE_BENCH_NODE", "?"),
    "op": op, "corpus": corpus, "path": path,
    "seconds": float(seconds), "bytes": int(bytes_), "files": int(files),
    "ok": ok == "1",
    "extra": json.loads(extra) if extra != "null" else None,
}))
PY
  aws s3 cp "$RESULTS_FILE" "$LORE_BENCH_RESULTS/$POINT-${LORE_BENCH_NODE:-node}.jsonl" --quiet || true
}

T_SECONDS=0; T_RX=0; T_TX=0
timed() { # [-C dir] cmd...  -> T_SECONDS/T_RX/T_TX; returns cmd's rc (set -e safe)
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

xor_tree() { # dir byte — in-place whole-tree XOR, excluding .lore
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

assert_clean_tree() { # dir expected_files expected_bytes — post-clone integrity gate
  local dir=$1 want_files=$2 want_bytes=$3 tmpcount files bytes
  tmpcount=$(find "$dir" -name '*.~loretemp' | wc -l)
  [[ "$tmpcount" -eq 0 ]] || { echo "INTEGRITY: $tmpcount *.~loretemp in $dir" >&2; return 1; }
  files=$(tree_files "$dir"); bytes=$(tree_bytes "$dir")
  [[ "$files" -eq "$want_files" ]] || { echo "INTEGRITY: files $files != $want_files" >&2; return 1; }
  [[ "$bytes" -eq "$want_bytes" ]] || { echo "INTEGRITY: bytes $bytes != $want_bytes" >&2; return 1; }
}

sane_throughput() { # seconds bytes — reject "impossible" fast phases (>3 GB/s)
  python3 -c "import sys; s,b=float(sys.argv[1]),int(sys.argv[2]); sys.exit(0 if b/max(s,1e-9) < 3e9 else 1)" "$1" "$2"
}

corpus_dims() { # corpus -> "files bytes"
  case "$1" in
    sob) echo "$SOB_FILES $SOB_BYTES" ;;
    mer) echo "$MER_FILES $MER_BYTES" ;;
    merfull) echo "$MERFULL_FILES $MERFULL_BYTES" ;;
    *) return 1 ;;
  esac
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
      cp -a "$prj"/*.png "$dest/" 2>/dev/null || true   # project thumbnail — part of the versioned tree
      ;;
    mer)
      [[ -d /work/meridian-subset ]] || bash /work/harness/hydrate.sh meridian-subset
      mv /work/meridian-subset "$dest"
      ;;
    merfull)
      [[ -d /work/meridian-finishing ]] || bash /work/harness/hydrate.sh meridian-finishing
      mv /work/meridian-finishing "$dest"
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
  emit create "$corpus" "$path" "$T_SECONDS" 0 0 1 "{\"repo\":\"$repo\",\"url\":\"$url\"}"

  timed -C "$base" lore clone "$url" w
  emit clone_empty "$corpus" "$path" "$T_SECONDS" 0 0 1 "{\"repo\":\"$repo\"}"

  timed cp -a "/work/corpus/$corpus/." "$base/w/"
  emit copy_in "$corpus" "$path" "$T_SECONDS" "$want_bytes" "$want_files" 1 null

  timed xor_tree "$base/w" "$byte"
  emit xor "$corpus" "$path" "$T_SECONDS" "$want_bytes" "$want_files" 1 "{\"byte\":$byte}"

  timed -C "$base/w" lore dirty .
  emit dirty "$corpus" "$path" "$T_SECONDS" 0 0 1 null
  timed -C "$base/w" lore stage .
  emit stage "$corpus" "$path" "$T_SECONDS" 0 0 1 null

  timed -C "$base/w" lore revision commit "import $repo" || ok=0
  sane_throughput "$T_SECONDS" "$want_bytes" || { ok=0; echo "IMPOSSIBLE commit timing ${T_SECONDS}s" >&2; }
  emit commit "$corpus" "$path" "$T_SECONDS" "$want_bytes" "$want_files" "$ok" \
    "{\"repo\":\"$repo\",\"rx\":$T_RX,\"tx\":$T_TX,\"trial_byte\":$byte}"
  [[ "$ok" == 1 ]] || return 1

  local push_rc=0
  timed -C "$base/w" lore push || { push_rc=$?; ok=0; }
  emit push "$corpus" "$path" "$T_SECONDS" 0 0 "$ok" "{\"repo\":\"$repo\",\"rc\":$push_rc}"
  if [[ "$ok" != 1 ]]; then
    # On Lore v0.10.1 the push after a 105 GB direct import at 64 KiB can fail loudly ("Failed to load
    # repository metadata": the server's DynamoDB reads time out) while the write tier is still writing
    # the import through to S3 — docs/results/lore-v0.10.1/reference-configuration.md §3. Measure
    # whether a later retry succeeds: wait, push once more, and record it as its own op so analysis
    # can tell the two apart. PUSH_RETRY_DELAY=0 disables.
    local delay=${PUSH_RETRY_DELAY:-180}
    if [[ "$delay" -gt 0 ]]; then
      echo "push failed (rc=$push_rc) — retrying once after ${delay}s" >&2
      sleep "$delay"
      ok=1; push_rc=0
      timed -C "$base/w" lore push || { push_rc=$?; ok=0; }
      emit push_retry "$corpus" "$path" "$T_SECONDS" 0 0 "$ok" "{\"repo\":\"$repo\",\"rc\":$push_rc,\"delay_s\":$delay}"
    fi
  fi
  [[ "$ok" == 1 ]] || return 1
  echo "import $repo done: commit=${T_SECONDS}s"
}

# ---------------------------------------------------------------- churn
cmd_churn() {
  local corpus=$1 repo=$2 seed=$3
  local base=/work/run/$repo spec changed nfiles ok=1
  [[ -d "$base/w" ]] || { echo "no working copy $base/w" >&2; return 1; }

  # Deterministic span mutations; span geometry fixed across sweep points so the only
  # variable is the fragment size. Files chosen deterministically too.
  case "$corpus" in
    sob)     spec="largest:20:5:65536" ;;            # 20 largest files, 5 x 64 KiB spans
    mer)     spec="index:10,50,100,150:16:655360" ;; # 4 frames, 16 x 640 KiB spans
    merfull) spec="index:10,50,100,150:16:655360" ;;
    *) return 1 ;;
  esac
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
else:
    tifs = sorted(p for s, p in files if p.endswith(".tif"))
    targets = [tifs[int(i)] for i in sel.split(",")]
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
  # v0.8.6 gotcha: staging modified files can SIGABRT at teardown ("Repository has strong
  # reference remaining after completion", lore/src/call.rs:290) AFTER the stage has fully
  # landed ("Staged repository state <hash>" printed). Tolerate the panic only if status
  # confirms the changes are staged.
  local stage_rc=0 status_out=""
  timed -C "$base/w" lore stage . || stage_rc=$?
  if [[ "$stage_rc" != 0 ]]; then
    # capture status fully first — `| grep -q` would SIGPIPE lore under pipefail
    status_out=$( (cd "$base/w" && lore repository status 2>/dev/null) || true )
    if grep -q "Changes staged for commit" <<< "$status_out"; then
      echo "stage exited $stage_rc but staging landed — tolerating teardown panic" >&2
    else
      ok=0
    fi
  fi
  emit churn_stage "$corpus" - "$T_SECONDS" 0 "$nfiles" "$ok" "{\"repo\":\"$repo\",\"stage_rc\":$stage_rc}"
  [[ "$ok" == 1 ]] || return 1

  timed -C "$base/w" lore revision commit "churn $seed" || ok=0
  emit churn_commit "$corpus" - "$T_SECONDS" "$changed" "$nfiles" "$ok" \
    "{\"repo\":\"$repo\",\"bytes_changed\":$changed,\"rx\":$T_RX,\"tx\":$T_TX,\"seed\":$seed}"
  timed -C "$base/w" lore push || ok=0
  emit churn_push "$corpus" - "$T_SECONDS" 0 0 "$ok" "{\"repo\":\"$repo\"}"
  [[ "$ok" == 1 ]]
}

# ---------------------------------------------------------------- clone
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
  timed -C "$dest" lore clone "$url" w || ok=0
  assert_clean_tree "$dest/w" "$want_files" "$want_bytes" || ok=0
  sane_throughput "$T_SECONDS" "$want_bytes" || { ok=0; echo "IMPOSSIBLE clone timing" >&2; }
  emit clone "$corpus" "$src" "$T_SECONDS" "$want_bytes" "$want_files" "$ok" \
    "{\"repo\":\"$repo\",\"cache\":\"$state\",\"tag\":\"$tag\",\"rx\":$T_RX,\"tx\":$T_TX}"
  rm -rf "$dest"
  [[ "$ok" == 1 ]]
}

# ---------------------------------------------------------------- sparse
# Sparse sync: materialize only a fixed subset of the tree. The CLI mechanics live in
# sparse-inner.sh (see its header); they were first probed on the frag64k node (cmd_probe).
cmd_sparse() {
  local corpus=$1 repo=$2 src=$3 tag=$4
  local target url dest paths want_files want_bytes got_files got_bytes tmpcount ok=1
  target=$(target_of "$src")
  url="lores://$target:41337/$repo"
  dest=/work/run/sparse-$repo-$tag
  [[ -e "$dest" ]] && { echo "sparse dir $dest exists" >&2; return 1; }
  mkdir -p "$dest"

  case "$corpus" in
    # sed -n '1,Np' instead of head: head's early exit SIGPIPEs sort under pipefail
    sob) paths=$(cd "/work/corpus/$corpus" && find Content -type f | sed 's|^\./||' | LC_ALL=C sort | sed -n '1,100p') ;;
    # frames 00060-00069: the reel's first ~10 frames are black leader (4 MiB gzips to
    # 18 KB — 229:1), which makes transfer bytes meaningless; mid-reel picture content
    # compresses only ~1.4:1. Disjoint from the churn frame set (10,50,100,150).
    mer|merfull) paths=$(cd "/work/corpus/$corpus" && find . -name '*.tif' | sed 's|^\./||' | LC_ALL=C sort | sed -n '61,70p') ;;
    *) return 1 ;;
  esac
  want_files=$(wc -l <<< "$paths")
  want_bytes=$(cd "/work/corpus/$corpus" && tr '\n' '\0' <<< "$paths" | du -cb --files0-from=- | tail -1 | awk '{print $1}')

  drop_caches
  printf '%s\n' "$paths" > /tmp/sparse-paths.txt
  timed bash /work/harness/sparse-inner.sh "$url" "$dest" /tmp/sparse-paths.txt || ok=0
  tmpcount=$(find "$dest/w" -name '*.~loretemp' 2>/dev/null | wc -l)
  [[ "$tmpcount" -eq 0 ]] || ok=0
  got_files=$(tree_files "$dest/w" 2>/dev/null || echo 0)
  got_bytes=$(tree_bytes "$dest/w" 2>/dev/null || echo 0)
  [[ "$got_bytes" -ge "$want_bytes" ]] || ok=0
  # Byte-level check against the import working copy: full-size-but-zeroed files have
  # fooled size/count checks before (see the .~loretemp gotcha). Compare one synced file.
  local first
  first=$(head -1 <<< "$paths")
  if [[ -f "/work/run/$repo/w/$first" ]]; then
    cmp -s "$dest/w/$first" "/work/run/$repo/w/$first" || { echo "INTEGRITY: sparse content mismatch on $first" >&2; ok=0; }
  fi
  emit sparse "$corpus" "$src" "$T_SECONDS" "$got_bytes" "$got_files" "$ok" \
    "{\"repo\":\"$repo\",\"want_files\":$want_files,\"want_bytes\":$want_bytes,\"rx\":$T_RX,\"tx\":$T_TX,\"tag\":\"$tag\"}"
  rm -rf "$dest"
  [[ "$ok" == 1 ]]
}

# ---------------------------------------------------------------- cleanup
# Needed for merfull: the corpus (105 GB) plus two working copies plus a clone does not
# fit on a c7gd.2xlarge's 474 GB instance store, and the client size must stay fixed
# across the series (client CPU sets commit throughput), so we free space instead of
# moving to a bigger node.
cmd_cleanup() {
  local what=${1:?what: run-dir <name> | all-runs}
  case "$what" in
    run-dir) rm -rf "/work/run/${2:?name}" ;;
    all-runs) rm -rf /work/run/* ;;
    *) echo "unknown cleanup target $what" >&2; return 1 ;;
  esac
  df -h /work | tail -1
}

# ---------------------------------------------------------------- probe
cmd_probe() {
  lore --version
  for c in "--help" "clone --help" "revision --help" "revision sync --help" "repository --help"; do
    echo "===== lore $c ====="
    # shellcheck disable=SC2086
    lore $c 2>&1 | head -60
  done
}

CMD=${1:?subcommand}; shift
case "$CMD" in
  prep)   cmd_prep "$@" ;;
  import) cmd_import "$@" ;;
  churn)  cmd_churn "$@" ;;
  clone)  cmd_clone "$@" ;;
  sparse) cmd_sparse "$@" ;;
  cleanup) cmd_cleanup "$@" ;;
  probe)  cmd_probe "$@" ;;
  *) echo "unknown subcommand $CMD" >&2; exit 2 ;;
esac
