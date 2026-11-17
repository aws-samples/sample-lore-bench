#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Experiment 02 — shared workstation-side helpers (sourced by run-cell.sh, fleet.sh,
# seed-series.sh). Assumes the caller set: OUT (log/results dir), and optionally
# RESUME_FROM. SSM mechanics carried over from experiment 01: dash-proof base64
# shipping, account-ID scrubbing of every log that could be shared.
set -euo pipefail

PROFILE=${AWS_PROFILE_OVERRIDE:-lore-bench}
REGION=us-east-2
# The orchestration host is your own instance: set LORE_BENCH_ORCH to its instance id. Left
# unset, a running instance of a CloudFormation stack named lore-bench-code-editor is used.
ORCH=${LORE_BENCH_ORCH:-$(aws ec2 describe-instances --profile "$PROFILE" --region "$REGION" \
  --filters "Name=tag:aws:cloudformation:stack-name,Values=lore-bench-code-editor" "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[].InstanceId | [0]' --output text 2>/dev/null || true)}
[[ -n "$ORCH" && "$ORCH" != None ]] || { echo "FATAL: no orchestration host — set LORE_BENCH_ORCH to its instance id" >&2; exit 1; }
ACCOUNT=$(aws sts get-caller-identity --profile "$PROFILE" --query Account --output text)
REG="$ACCOUNT.dkr.ecr.$REGION.amazonaws.com"
# Server images are tagged <lore-sha>-<suffix> by rig/build-loreserver.sh; the sha is the
# lore submodule pin. The v0.8.6 series ran 4fa9870b86ef-cas1 / -cas1-n1.
LORE_IMAGE_SHA=${LORE_IMAGE_SHA:-95a9a834f184}   # lore v0.10.1
DATASETS="s3://lore-bench-datasets-$ACCOUNT"
RESULTS_BUCKET="lore-bench-results-$ACCOUNT"

log() { echo "[$(date -u +%FT%TZ)] $*" | tee -a "$OUT/orchestration.log"; }

scrub() {
  python3 - "$OUT" "$ACCOUNT" <<'PY'
import glob, pathlib, sys
out, acct = sys.argv[1], sys.argv[2]
for pat in ("*.log", "*.txt", "*.tsv", "*.json"):
    for p in glob.glob(f"{out}/**/{pat}", recursive=True):
        t = pathlib.Path(p); s = t.read_text(errors="replace")
        if acct in s:
            t.write_text(s.replace(acct, "<ACCOUNT>"))
PY
}
trap scrub EXIT

ssm_send() { # instance-ids-csv timeout <<script -> prints command id
  local instances=$1 timeout=$2 script params
  script=$(cat)
  params=$(python3 -c '
import base64, json, sys, uuid
b64 = base64.b64encode(sys.stdin.buffer.read()).decode()
f = "/tmp/.ssm-inner-%s.sh" % uuid.uuid4().hex[:8]
cmd = "echo %s | base64 -d > {f} && bash {f}; rc=$?; rm -f {f}; exit $rc".format(f=f) % b64
print(json.dumps({"commands": [cmd], "executionTimeout": [sys.argv[1]]}))' "$timeout" <<< "$script")
  aws ssm send-command --profile "$PROFILE" --region "$REGION" \
    --instance-ids ${instances//,/ } --document-name AWS-RunShellScript \
    --parameters "$params" --query 'Command.CommandId' --output text
}

ssm_wait() { # cmd-id instance timeout -> prints output; rc = command success
  local cmd_id=$1 instance=$2 timeout=$3 status
  local deadline=$(( $(date +%s) + timeout + 120 ))
  while true; do
    status=$(aws ssm get-command-invocation --profile "$PROFILE" --region "$REGION" \
      --command-id "$cmd_id" --instance-id "$instance" --query Status --output text 2>/dev/null || echo Pending)
    case "$status" in Success|Failed|Cancelled|TimedOut|DeliveryTimedOut) break ;; esac
    [[ $(date +%s) -lt $deadline ]] || { echo "SSM wait timeout ($cmd_id on $instance)" >&2; break; }
    sleep 10
  done
  # rstrip: StandardOutputContent ends with \n and print() adds another — a trailing
  # blank line that turned `ssm_run ... | tail -1` probes into empty strings
  aws ssm get-command-invocation --profile "$PROFILE" --region "$REGION" \
    --command-id "$cmd_id" --instance-id "$instance" \
    --query '{o:StandardOutputContent,e:StandardErrorContent}' --output json \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["o"][-12000:].rstrip("\n")); e=d["e"] or ""; print(e[-4000:], file=sys.stderr) if e.strip() else None'
  [[ "$status" == Success ]]
}

ssm_run() { # instance timeout <<script
  local instance=$1 timeout=$2 cmd_id
  cmd_id=$(ssm_send "$instance" "$timeout") || return 1
  [[ -n "$cmd_id" ]] || return 1
  ssm_wait "$cmd_id" "$instance" "$timeout"
}

fleet_wait_all() { # cmd-id timeout instance-ids... -> rc 0 only if every node succeeded
  local cmd_id=$1 timeout=$2; shift 2
  local failed=0
  for id in "$@"; do
    if ! ssm_wait "$cmd_id" "$id" "$timeout" > "$OUT/fleet-$cmd_id-$id.log" 2>&1; then
      log "  node $id FAILED (log: fleet-$cmd_id-$id.log)"
      failed=1
    fi
  done
  return $failed
}

backbone_outputs() { # refreshes $OUT/backbone-outputs.env from the orchestrator
  ssm_run "$ORCH" 300 <<'EOF' > "$OUT/backbone-outputs.env"
sudo -u participant -H bash -c '
  cd /lore-bench/rig/backbone && terraform output -json > /tmp/backbone-outputs.json
  python3 - <<PY
import base64, json
o = json.load(open("/tmp/backbone-outputs.json"))
print("BUCKET=" + o["fragment_bucket_name"]["value"])
print("EDGE_PRIV=" + ",".join(o["edge_pod_private_ips"]["value"]))
print("EDGE_PUB=" + ",".join(o["edge_pod_public_ips"]["value"]))
print("EDGE_IDS=" + ",".join(o["edge_pod_instance_ids"]["value"]))
print("WT_DNS=" + o["write_tier_dns"]["value"])
print("WT_CA_B64=" + base64.b64encode(o["ca_certificate_pem"]["value"].encode()).decode())
PY
'
EOF
  grep -E '^(BUCKET|EDGE_PRIV|EDGE_PUB|EDGE_IDS|WT_DNS|WT_CA_B64)=' "$OUT/backbone-outputs.env" > "$OUT/backbone-outputs.clean"
  # shellcheck disable=SC1091
  source "$OUT/backbone-outputs.clean"
  [[ -n "${BUCKET:-}" ]] || { log "FATAL: no backbone outputs"; return 1; }
}

wait_pods_tls() { # space-separated pod INSTANCE IDS — each pod probes its own listener
  # via SSM, so this works from wherever the harness runs (a laptop or the orchestration host)
  # regardless of allowed_ingress_cidrs.
  local id i
  for id in $1; do
    for i in $(seq 1 40); do
      if ssm_run "$id" 60 <<'EOF' >/dev/null 2>&1
echo | openssl s_client -connect 127.0.0.1:41337 2>/dev/null | grep -q "BEGIN CERTIFICATE"
EOF
      then log "  pod $id serving TLS"; break; fi
      [[ $i -lt 40 ]] || { log "FATAL: pod $id never served TLS"; return 1; }
      sleep 10
    done
  done
}

wait_ecs_stable() {
  local cluster svc
  cluster=$(aws ecs list-clusters --profile "$PROFILE" --region "$REGION" --query 'clusterArns[?contains(@, `lore`)]|[0]' --output text)
  [[ -n "$cluster" && "$cluster" != None ]] || { log "FATAL: no ECS cluster"; return 1; }
  svc=$(aws ecs list-services --profile "$PROFILE" --region "$REGION" --cluster "$cluster" --query 'serviceArns[0]' --output text)
  # small shapes (1-2 vCPU, sub-Gbps baseline) can take >30 min through a rolling
  # deployment. The waiter also requires deployments==1, and a rollout can wedge
  # IN_PROGRESS in ECS bookkeeping while the task serves fine (observed 90 min on
  # c6gd.large after repeated instance rolls, no health check defined) — so after two
  # rounds fall back to FUNCTIONAL readiness: PRIMARY at desired count plus a real
  # TLS probe of the write-tier DNS from a pod.
  for i in 1 2 3 4 5 6; do
    if aws ecs wait services-stable --profile "$PROFILE" --region "$REGION" --cluster "$cluster" --services "$svc"; then
      log "  ECS service stable"; return 0
    fi
    log "  ECS not stable yet (round $i)"
    if [[ $i -ge 2 && -n "${EDGE_IDS:-}" ]]; then
      prim=$(aws ecs describe-services --profile "$PROFILE" --region "$REGION" --cluster "$cluster" --services "$svc"         --query "services[0].deployments[?status=='PRIMARY'] | [0].[runningCount,desiredCount]" --output text)
      read -r prun pdes <<< "$prim"
      if [[ -n "$prun" && "$prun" == "$pdes" && "$prun" != "0" ]]; then
        if ssm_run "${EDGE_IDS%%,*}" 60 <<'EOF' >/dev/null 2>&1
echo | openssl s_client -connect write-tier.lore-dev.internal:41337 2>/dev/null | grep -q "BEGIN CERTIFICATE"
EOF
        then
          log "  ECS waiter unsatisfied but PRIMARY $prun/$pdes and write tier SERVING — accepting (functional readiness)"
          return 0
        fi
      fi
    fi
  done
  return 1
}

fleet_ids() { # -> space-separated instance ids in index order, from fleet tf state
  ssm_run "$ORCH" 120 <<'EOF' | grep -o 'i-[0-9a-f]\{17\}' | tr '\n' ' '
sudo -u participant -H bash -c 'cd /lore-bench/rig/fleet && terraform output -json client_instance_ids'
EOF
}
