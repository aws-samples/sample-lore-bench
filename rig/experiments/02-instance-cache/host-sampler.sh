#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Host-level sampler for the lore servers (write tier + pods). The loreserver process can exhaust its
# host's memory under load (docs/results/lore-v0.10.1/reference-configuration.md §3c): with no container
# hard limit and no swap the host thrashes its page cache against the root volume and the SSM/ECS agents
# lose connectivity. Container Insights covers the write tier only, and stops when the host is thrashing —
# so sample on the host itself, every 30 s, into /var/tmp/host-sampler.tsv.
#
#   host-sampler.sh start <instance-id>...    # nohup loop on each host (idempotent: restarts the loop)
#   host-sampler.sh collect <out-dir> <instance-id>...
# Columns: psi_*_full_total_us are the kernel's CUMULATIVE full-stall microseconds (/proc/pressure, `total=`);
# diff consecutive rows for stall per interval. root_reads_cum is the
# cumulative read count of nvme0n1 (the root EBS volume) from /proc/diskstats.
set -euo pipefail
PROFILE=${AWS_PROFILE_OVERRIDE:-lore-bench}; REGION=us-east-2
CMD=${1:?start|collect}; shift
LOOP='pkill -f /var/tmp/host-sampler-loop.sh 2>/dev/null || true
cat > /var/tmp/host-sampler-loop.sh <<"EOF"
F=/var/tmp/host-sampler.tsv
[ -s "$F" ] || echo -e "ts\tfree_mb\tavail_mb\tpsi_mem_full_total_us\tpsi_io_full_total_us\tload1\tlore_rss_mb\tlore_threads\tlore_fds\tlore_est443\troot_reads_cum" > "$F"
for i in $(seq 1 1440); do
  P=$(pgrep -x loreserver | head -1)
  if [ -n "$P" ]; then RSS=$(( $(awk "/VmRSS/{print \$2}" /proc/$P/status) / 1024 )); TH=$(awk "/Threads/{print \$2}" /proc/$P/status); FD=$(ls /proc/$P/fd 2>/dev/null | wc -l); EST=$(nsenter -t $P -n ss -tn state established "( dport = :443 )" 2>/dev/null | tail -n +2 | wc -l); else RSS=-1; TH=-1; FD=-1; EST=-1; fi
  read -r _ FREE AVAIL < <(free -m | awk "/^Mem:/{print \$1, \$4, \$7}")
  PM=$(awk "/^full/{print \$5}" /proc/pressure/memory | cut -d= -f2); PI=$(awk "/^full/{print \$5}" /proc/pressure/io | cut -d= -f2)
  L1=$(cut -d" " -f1 /proc/loadavg); RR=$(awk "\$3==\"nvme0n1\"{print \$4}" /proc/diskstats)
  echo -e "$(date -u +%FT%TZ)\t$FREE\t$AVAIL\t$PM\t$PI\t$L1\t$RSS\t$TH\t$FD\t$EST\t$RR" >> "$F"
  sleep 30
done
EOF
nohup setsid bash /var/tmp/host-sampler-loop.sh >/dev/null 2>&1 < /dev/null &
sleep 1; pgrep -f host-sampler-loop.sh | head -1 >/dev/null && echo "sampler running on $(hostname) ($(wc -l < /var/tmp/host-sampler.tsv) lines so far)"'
PARAMS_FOR() { python3 -c 'import base64,json,sys; b=base64.b64encode(sys.stdin.buffer.read()).decode(); print(json.dumps({"commands":["echo %s | base64 -d > /tmp/.hs.sh && bash /tmp/.hs.sh 2>&1" % b],"executionTimeout":[sys.argv[1]]}))' "$1"; }
run_on() { # instance timeout <<script
  local inst=$1 to=$2 params cmd st
  params=$(PARAMS_FOR "$to")
  cmd=$(aws ssm send-command --profile "$PROFILE" --region "$REGION" --instance-ids "$inst" --document-name AWS-RunShellScript --parameters "$params" --query 'Command.CommandId' --output text)
  for _ in $(seq 1 $(( to / 5 + 6 ))); do st=$(aws ssm get-command-invocation --profile "$PROFILE" --region "$REGION" --command-id "$cmd" --instance-id "$inst" --query Status --output text 2>/dev/null || echo Pending); case "$st" in InProgress|Pending) sleep 5 ;; *) break ;; esac; done
  aws ssm get-command-invocation --profile "$PROFILE" --region "$REGION" --command-id "$cmd" --instance-id "$inst" --query StandardOutputContent --output text
  [[ "$st" == Success ]]
}
case "$CMD" in
  start) for inst in "$@"; do run_on "$inst" 60 <<< "$LOOP" || echo "WARN: sampler start failed on $inst"; done ;;
  collect) OUT=$1; shift; mkdir -p "$OUT"; for inst in "$@"; do run_on "$inst" 60 <<< 'cat /var/tmp/host-sampler.tsv' > "$OUT/host-sampler-$inst.tsv" || echo "WARN: collect failed on $inst"; echo "$inst: $(wc -l < "$OUT/host-sampler-$inst.tsv") lines"; done ;;
  *) echo "usage: host-sampler.sh start|collect ..." >&2; exit 2 ;;
esac
