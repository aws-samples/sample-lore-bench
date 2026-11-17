#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# N-way cold onboarding wave (scenario S2) as a measured phase: N clients clone a seed repository
# at once through one freshly replaced (cold) edge pod, or direct against the write tier.
#
#   onboard-wave.sh [--n 15] [--waves 3] [--src pod1|pod2|direct] [--corpus mer|sob] [--tag w] [--skip-replace]
#   --corpus sob clones 02seed-sob-p (725 MiB, 1,970 files): at 29-way this shape wedged a c8gd.xlarge pod on Lore v0.10.1
#
# Per wave:
#   1. pod1/pod2: replace that pod (terraform -replace -> fresh NVMe, cold cache); refresh fleet
#      trust + stable pod names. direct: no replacement — roll the write tier yourself first
#      (run-cell.sh's roll logic) or pass --skip-replace knowingly; the verdict still stands,
#      the "cold" label does not.
#   2. start the resource samplers on the target pod and the write-tier host.
#   3. fire `node-driver.sh clone mer 02seed-mer-p <src> cold <tag><k>` on N nodes at once.
#   4. per node: save stdout+stderr+exit code; verdict from the JSONL ok flag and the lore
#      clone rc the driver now records: ok=1 -> clean; ok=0 & rc!=0 -> loud; ok=0 & rc==0 ->
#      SILENT (exit 0 with a tree that failed the integrity gates).
#      Silent is the truncation class of docs/results/lore-v0.8.6/instance-cache-sizing.md §5.1.
#   5. pod log signature counts since the wave started: `Address not found` (v0.8.6 symptom),
#      `SlowDown` / `RESOURCE_EXHAUSTED` (v0.10 backpressure), `Failed to regenerate client`
#      (pod replication wedge), `Reconnecting`.
#   6. one probe clone from the driver through the same target: a wedged pod fails it.
#   7. S3 request window + sampler stop.
#
# Requires: backbone at reference shapes, seed series imported (02seed-mer-p exists), a fleet
# of >= N nodes with the harness pushed (`fleet.sh apply <N>`), and the series' AMI pin file
# (`ami-pins-<series>.env`, written by `seed-series.sh`).
# Output: docs/results/data/${LORE_BENCH_SERIES:-02-instance-cache}/onboard-wave/ (set LORE_BENCH_SERIES, as for
# the other scripts in this folder)
set -euo pipefail

N=15; WAVES=3; SRC=pod1; TAG=w; SKIP_REPLACE=0; CORPUS=mer
while [[ $# -gt 0 ]]; do
  case "$1" in
    --n) N=$2; shift 2 ;;
    --waves) WAVES=$2; shift 2 ;;
    --src) SRC=$2; shift 2 ;;
    --tag) TAG=$2; shift 2 ;;
    --corpus) CORPUS=$2; shift 2 ;;
    --skip-replace) SKIP_REPLACE=1; shift ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done
case "$SRC" in pod1|pod2|direct) ;; *) echo "--src must be pod1|pod2|direct" >&2; exit 2 ;; esac
case "$CORPUS" in mer|sob) ;; *) echo "--corpus must be mer|sob" >&2; exit 2 ;; esac
SEEDREPO="02seed-$CORPUS-p"

HERE="$(cd "$(dirname "$0")" && pwd)"
EXP02="$HERE"
REPO_ROOT="$(cd "$HERE/../../.." && pwd)"
SERIES=${LORE_BENCH_SERIES:-02-instance-cache}   # same default as fleet.sh / seed-series.sh / run-cell.sh
OUT="$REPO_ROOT/docs/results/data/$SERIES/onboard-wave"
mkdir -p "$OUT"
RUN_ID="$SERIES"

# shellcheck disable=SC1091
source "$EXP02/lib.sh"
# AMI pins are per series, as in run-cell.sh
if [[ "$SERIES" == "02-instance-cache" ]]; then AMI_PINS_FILE="$HERE/ami-pins.env"; else AMI_PINS_FILE="$HERE/ami-pins-$SERIES.env"; fi
# shellcheck disable=SC1091
source "$AMI_PINS_FILE"
[[ -n "${EDGE_AMI:-}" && -n "${WT_AMI:-}" ]] || { echo "FATAL: $AMI_PINS_FILE missing pins (run seed-series.sh first)" >&2; exit 1; }

# shapes + image from the reference row — the wave is an S2 measurement at reference shapes
row=$(grep -v '^#' "$EXP02/cells.tsv" | awk '$2 == "a-ref"')
read -r _ _ _ WT_TYPE EDGE_TYPE EDGE_COUNT IMAGE_SUFFIX WT_MEM WT_CACHE _ <<< "$row"
IMAGE_TAG="$LORE_IMAGE_SHA-$IMAGE_SUFFIX"
IMAGE_URI="$REG/loreserver:$IMAGE_TAG"
CELL="wave-$SRC-$CORPUS"

backbone_outputs
FLEET=$(fleet_ids)
read -r -a NODES <<< "$FLEET"
[[ "${#NODES[@]}" -ge "$N" ]] || { log "FATAL: fleet has ${#NODES[@]} nodes, need $N (fleet.sh apply $N)"; exit 1; }
N1=${NODES[0]}
WAVE_NODES=("${NODES[@]:0:$N}")
log "onboarding wave: N=$N waves=$WAVES src=$SRC corpus=$CORPUS ($SEEDREPO) image=$IMAGE_TAG backend=$BUCKET"

pod_index() { case "$SRC" in pod1) echo 0 ;; pod2) echo 1 ;; *) echo -1 ;; esac; }
pod_instance() { local i; i=$(pod_index); [[ $i -ge 0 ]] || return 0; echo "${EDGE_IDS//,/ }" | awk -v i="$((i+1))" '{print $i}'; }
wt_instance() {
  aws ec2 describe-instances --profile "$PROFILE" --region "$REGION" \
    --filters "Name=tag:Name,Values=lore-dev-ecs-instance" "Name=instance-state-name,Values=running" \
    --query "Reservations[].Instances[].InstanceId | [0]" --output text
}

replace_pod() { # -> fresh pod, refreshed backbone outputs
  local i; i=$(pod_index)
  log "replacing $SRC (module.edge[$i]) for a cold cache"
  ssm_run "$ORCH" 2400 <<EOF | tee -a "$OUT/backbone-apply.log"
set -euo pipefail
export AWS_REGION=$REGION HOME=/home/participant
sudo -u participant -H bash -c '
  set -euo pipefail
  cd /lore-bench/rig/backbone
  terraform init -input=false >/dev/null 2>&1 || true
  terraform apply -auto-approve -replace="module.edge[$i].aws_instance.edge" \
    -var container_image=$IMAGE_URI \
    -var write_tier_instance_type=$WT_TYPE \
    -var edge_instance_type=$EDGE_TYPE \
    -var edge_pod_count=$EDGE_COUNT \
    -var write_tier_memory_reservation=$WT_MEM \
    -var write_tier_cache_max_size_bytes=$WT_CACHE \
    -var edge_ami_id=$EDGE_AMI \
    -var write_tier_ami_id=$WT_AMI 2>&1 | tail -8
'
EOF
  backbone_outputs
  wait_pods_tls "$(pod_instance)"
}

trust_refresh() { # all fleet nodes: stable pod names + trust bundle (same recipe as run-cell.sh)
  local cmd_id
  cmd_id=$(ssm_send "$(IFS=,; echo "${NODES[*]}")" 600 <<EOF
set -euo pipefail
sed -i '/lore-bench\$/d' /etc/hosts
i=1
for ip in ${EDGE_PRIV//,/ }; do
  echo "\$ip edge-\$i.lore-bench" >> /etc/hosts
  i=\$((i+1))
done
cat /etc/ssl/certs/ca-certificates.crt > /etc/lore-bench/ca.pem
echo "$WT_CA_B64" | base64 -d >> /etc/lore-bench/ca.pem
for ip in ${EDGE_PRIV//,/ }; do
  ok=0
  for attempt in \$(seq 1 12); do
    if echo | openssl s_client -connect "\$ip:41337" 2>/dev/null | openssl x509 -outform PEM >> /etc/lore-bench/ca.pem; then ok=1; break; fi
    sleep 10
  done
  [[ \$ok == 1 ]] || { echo "FATAL: no cert from \$ip" >&2; exit 1; }
done
sed -i "s|^export LORE_BENCH_EDGE_IPS=.*|export LORE_BENCH_EDGE_IPS=\"${EDGE_PRIV//,/ }\"|" /etc/profile.d/lore-bench.sh
echo trust-refresh-ok
EOF
  )
  fleet_wait_all "$cmd_id" 600 "${NODES[@]}" || { log "FATAL: trust refresh failed"; exit 1; }
}

SAMPLER_B64=$(base64 < "$EXP02/sampler.sh" | tr -d '\n')
sampler() { # start|stop label host role
  local cmd=$1 label=$2 host=$3 role=$4
  [[ -n "$host" && "$host" != None ]] || return 0
  # Everything lands under /var/tmp (root disk, survives a reboot): a wedged pod can lose its SSM
  # agent, and a reboot is then the only way back in — anything in /tmp (tmpfs) is lost.
  # The snapshot loop adds what the host-level sampler lacks: per-process CPU/RSS and socket counts.
  if [[ "$cmd" == start ]]; then
    ssm_run "$host" 120 <<EOF >/dev/null || log "WARN: sampler start failed on $host"
echo "$SAMPLER_B64" | base64 -d > /var/tmp/sampler.sh
SAMPLER_DIR=/var/tmp bash /var/tmp/sampler.sh start $label
pkill -f "wave-snap-" 2>/dev/null || true
nohup bash -c 'while true; do date -u +%FT%TZ; top -b -n1 -o %CPU 2>/dev/null | head -14; ss -s 2>/dev/null | head -4; echo ---; sleep 20; done' > /var/tmp/wave-snap-$label.log 2>&1 &
EOF
  else
    ssm_run "$host" 300 <<EOF > "$OUT/sampler-$label-$role-$host.txt" 2>&1 || log "WARN: sampler stop failed on $host (wedged? fetch /var/tmp/sampler-$label.tsv and /var/tmp/wave-snap-$label.log after a reboot)"
pkill -f "wave-snap-" 2>/dev/null || true
aws s3 cp /var/tmp/wave-snap-$label.log "s3://$RESULTS_BUCKET/$RUN_ID/wave-snap-$label-$role.log" --quiet 2>/dev/null || echo "snapshot upload failed (kept at /var/tmp/wave-snap-$label.log)"
echo "$SAMPLER_B64" | base64 -d > /var/tmp/sampler.sh
SAMPLER_DIR=/var/tmp bash /var/tmp/sampler.sh stop $label "s3://$RESULTS_BUCKET/$RUN_ID/sampler-$label-$role.tsv"
EOF
  fi
}

pod_log_counts() { # host since-rfc3339 outfile
  local host=$1 since=$2 outfile=$3
  [[ -n "$host" && "$host" != None ]] || return 0
  ssm_run "$host" 300 <<EOF > "$outfile" 2>&1 || log "WARN: pod log fetch failed on $host"
docker logs edge-pod --since "$since" > /tmp/wave-pod.log 2>&1 || true
# tail first, counts LAST: ssm_run keeps only the final 12 kB of output, which would otherwise cut
# the counts off. Also keep the WARN/ERROR lines themselves (bounded) and the full log on the pod.
echo "--- last 60 lines ---"
tail -60 /tmp/wave-pod.log | cut -c1-300
echo "--- WARN/ERROR lines (first 40) ---"
grep -E '"log.level":"(WARN|ERROR)"' /tmp/wave-pod.log | head -40 | cut -c1-300
echo "--- SIGNATURE COUNTS (lines in docker log since \$(echo "$since")) ---"
echo "total_lines\t\$(wc -l < /tmp/wave-pod.log)"
for pat in "Address not found" "SlowDown" "RESOURCE_EXHAUSTED" "Failed to regenerate client" "Reconnecting" "PayloadNotFound" "panicked" '"log.level":"WARN"' '"log.level":"ERROR"'; do
  printf '%s\t%s\n' "\$pat" "\$(grep -c -- "\$pat" /tmp/wave-pod.log || true)"
done
cp /tmp/wave-pod.log "/tmp/wave-pod-\$(date -u +%H%M%S).log"
EOF
}

RUN_STAMP=$(date -u +%Y%m%dT%H%M%SZ)
echo "$RUN_STAMP" >> "$OUT/run-stamps"
NODE_ENV="export CELL=$CELL IMAGE_TAG=$IMAGE_TAG BACKEND_GEN=$BUCKET WT_TYPE=$WT_TYPE EDGE_TYPE=$EDGE_TYPE RUN_STAMP=$RUN_STAMP"

for (( k=1; k<=WAVES; k++ )); do
  label="$TAG$k"
  log "===== wave $k/$WAVES ($label): $N-way cold clone of $SEEDREPO via $SRC ====="
  if [[ "$SRC" != direct && "$SKIP_REPLACE" == 0 ]]; then replace_pod; fi
  trust_refresh
  POD_HOST=$(pod_instance); WT_HOST=$(wt_instance)
  sampler start "$label" "$POD_HOST" "$SRC"
  sampler start "$label" "$WT_HOST" wt

  t0=$(date -u +%FT%TZ)
  cmd_id=$(ssm_send "$(IFS=,; echo "${WAVE_NODES[*]}")" 3600 <<EOF
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh clone $CORPUS $SEEDREPO $SRC cold $label
EOF
  )
  if fleet_wait_all "$cmd_id" 3600 "${WAVE_NODES[@]}"; then log "wave $k: all $N clones returned success"; else log "wave $k: some clones FAILED (informative — see verdicts)"; fi
  t1=$(date -u +%FT%TZ)
  echo "wave-$label $t0 $t1" >> "$OUT/windows.tsv"

  # per-node stdout/stderr/rc
  for id in "${WAVE_NODES[@]}"; do
    aws ssm get-command-invocation --profile "$PROFILE" --region "$REGION" \
      --command-id "$cmd_id" --instance-id "$id" \
      --query '{rc:ResponseCode,status:Status,o:StandardOutputContent,e:StandardErrorContent}' --output json \
      > "$OUT/wave-$label-$id.out" 2>&1 || true
  done

  # pod log signatures + probe clone + S3 window + samplers
  pod_log_counts "$POD_HOST" "$t0" "$OUT/wave-$label-podlog-counts.txt"
  log "wave $k: probe clone through $SRC (a wedged pod fails this)"
  if ssm_run "$N1" 1800 <<EOF > "$OUT/wave-$label-probe.out" 2>&1
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh clone $CORPUS $SEEDREPO $SRC warm ${label}p
EOF
  then log "wave $k: probe clone OK"; else log "wave $k: probe clone FAILED — pod wedge candidate"; fi
  bash "$EXP02/../01-fragment-sweep/collect-metrics.sh" window "$BUCKET" "$t0" "$t1" "$OUT/window-wave-$label.json" | tee -a "$OUT/orchestration.log" || true
  sampler stop "$label" "$POD_HOST" "$SRC"
  sampler stop "$label" "$WT_HOST" wt

  # verdicts from the JSONL the nodes uploaded (ok flag + clone rc)
  aws s3 cp "s3://$RESULTS_BUCKET/$RUN_ID/" "$OUT/" --recursive --profile "$PROFILE" \
    --exclude "*" --include "02-$CELL-*.jsonl" --quiet || true
  python3 - "$OUT" "$label" "$RUN_STAMP" <<'PY' | tee -a "$OUT/orchestration.log"
import glob, json, sys
out, label, stamp = sys.argv[1], sys.argv[2], sys.argv[3]
clean = loud = silent = unknown = 0
rows = []
for path in glob.glob(f"{out}/02-wave-*.jsonl"):
    for line in open(path):
        try: r = json.loads(line)
        except Exception: continue
        ex = r.get("extra") or {}
        if r.get("op") != "clone" or ex.get("tag") != label or r.get("run", stamp) != stamp:
            continue
        ok, rc = r.get("ok"), ex.get("rc")
        if ok is True: v = "clean"; clean += 1
        elif rc is None: v = "unknown"; unknown += 1
        elif int(rc) != 0: v = "loud"; loud += 1
        else: v = "SILENT"; silent += 1
        rows.append((r.get("node", "?"), v, r.get("seconds"), ex.get("rx"), rc))
with open(f"{out}/wave-{label}-verdict.tsv", "w") as f:
    f.write("node\tverdict\tseconds\trx\tclone_rc\n")
    for row in sorted(rows): f.write("\t".join(str(x) for x in row) + "\n")
print(f"WAVE {label}: clean={clean} loud={loud} silent={silent} unknown={unknown} (n={len(rows)})")
PY
done
log "onboarding waves complete — results in $OUT"
