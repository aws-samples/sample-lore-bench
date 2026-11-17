#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Experiment 02 — server-side resource sampler for bottleneck attribution.
# Runs ON a server node (edge pod host or write-tier ECS host) via SSM.
#
#   sampler.sh start <label>            # begin sampling to /tmp/sampler-<label>.tsv
#   sampler.sh stop  <label> [s3-uri]   # stop; upload raw TSV if a URI is given and
#                                       # the instance role allows it, else print a
#                                       # 10s-downsampled version to stdout
#
# One line per 2s: epoch, cpu jiffies (busy/total, cumulative), mem used kB,
# net rx/tx bytes (cumulative, non-lo), disk read/write sectors (cumulative, all
# real block devices), load1. Cumulative counters — analyze.py takes deltas, so a
# missed sample never corrupts rates.
set -euo pipefail

CMD=${1:?start|stop}; LABEL=${2:?label}
# SAMPLER_DIR=/var/tmp survives a reboot (AL2023 /tmp is tmpfs) — onboard-wave.sh sets it for pods that may wedge
SDIR="${SAMPLER_DIR:-/tmp}"
TSV="$SDIR/sampler-$LABEL.tsv"
PIDFILE="$SDIR/sampler-$LABEL.pid"

case "$CMD" in
start)
  [[ -f "$PIDFILE" ]] && kill "$(cat "$PIDFILE")" 2>/dev/null || true
  rm -f "$TSV"
  nohup bash -c '
    # awsvpc ECS tasks put their ENI in the task netns — host /proc/net/dev shows zero
    # for the write tier. Read the loreserver container netns when one exists (pods and
    # the singlebox run --network host, so they fall through to the host file).
    cid=$(docker ps --format "{{.ID}} {{.Image}}" 2>/dev/null | awk "/loreserver/ {print \$1; exit}")
    while true; do
      read -r _ u n s idle iow irq sirq steal _ < /proc/stat
      total=$((u+n+s+idle+iow+irq+sirq+steal)); busy=$((total-idle-iow))
      mem=$(awk "/MemTotal/{t=\$2} /MemAvailable/{a=\$2} END{print t-a}" /proc/meminfo)
      netsrc=""
      if [ -n "$cid" ]; then netsrc=$(docker exec "$cid" cat /proc/net/dev 2>/dev/null) || netsrc=""; fi
      [ -n "$netsrc" ] || netsrc=$(cat /proc/net/dev)
      read -r rx tx <<< "$(awk -F"[: ]+" "NR>2 && \$2!=\"lo\" {rx+=\$3; tx+=\$11} END {printf \"%d %d\", rx, tx}" <<< "$netsrc")"
      read -r rd wr <<< "$(awk "\$3 ~ /^(nvme[0-9]+n[0-9]+|xvd[a-z]+)$/ {r+=\$6; w+=\$10} END {printf \"%d %d\", r, w}" /proc/diskstats)"
      load=$(cut -d" " -f1 /proc/loadavg)
      echo "$(date +%s) $busy $total $mem $rx $tx $rd $wr $load"
      sleep 2
    done >> '"$TSV"'
  ' >/dev/null 2>&1 &
  echo $! > "$PIDFILE"
  echo "sampler $LABEL started (pid $(cat "$PIDFILE"))"
  ;;
stop)
  S3URI=${3:-}
  if [[ -f "$PIDFILE" ]]; then
    kill "$(cat "$PIDFILE")" 2>/dev/null || true
    rm -f "$PIDFILE"
  fi
  [[ -s "$TSV" ]] || { echo "no samples for $LABEL"; exit 0; }
  if [[ -n "$S3URI" ]] && aws s3 cp "$TSV" "$S3URI" --quiet 2>/dev/null; then
    echo "uploaded $(wc -l < "$TSV") samples to $S3URI"
  else
    # downsample to every 5th line (10s) so it fits SSM's stdout cap
    echo "SAMPLES-INLINE $LABEL"
    awk 'NR % 5 == 1' "$TSV"
    echo "SAMPLES-END"
  fi
  ;;
*) echo "unknown subcommand $CMD" >&2; exit 2 ;;
esac
