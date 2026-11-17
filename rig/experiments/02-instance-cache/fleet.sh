#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Experiment 02 — fleet lifecycle + one-time node prep.
#
#   fleet.sh apply <A|B>        # A = 3 nodes (small tier), B = 30 nodes (medium tier)
#   fleet.sh prep-nodes <A|B>   # corpora, seed/writer working copies, drip repos
#   fleet.sh destroy
#
# Node 1 is always the c7gd.2xlarge driver (8 vCPU — single-client measurements are
# client-CPU-bound below that, exp01 §limitations); the rest are c7gd.large, a
# realistic artist-workstation class. Client binary: the exp01 frag64k build — the
# exact stock-constants client of the baseline series.
set -euo pipefail

CMD=${1:?apply|prep-nodes|destroy}; PROFILE_ARG=${2:-A}

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HERE/../../.." && pwd)"
SERIES=${LORE_BENCH_SERIES:-02-instance-cache}   # LORE_BENCH_SERIES=lore-v0.10.1 for the Lore v0.10.1 series
OUT="$REPO_ROOT/docs/results/data/$SERIES/_fleet"
mkdir -p "$OUT"
RUN_ID="$SERIES"

# shellcheck disable=SC1091
source "$HERE/lib.sh"

case "$PROFILE_ARG" in
  A) NODE_COUNT=3 ;;
  B) NODE_COUNT=30 ;;
  [0-9]*) NODE_COUNT=$PROFILE_ARG ;;   # explicit size (15 for the onboarding wave); prep-nodes treats it like A
  *) echo "fleet profile must be A, B or a node count" >&2; exit 2 ;;
esac
# Client binary. Default = the v0.8.6-series frag64k build. For another series point at the
# client built from THAT series' tree (build-lore-cli.sh <label>), e.g.
# LORE_CLIENT_URI=$DATASETS/clients/v0101-stock/lore. "release" installs the published
# lore_version binary from GitHub instead (rig/fleet/main.tf).
CLIENT_URI="${LORE_CLIENT_URI:-$DATASETS/clients/frag64k/lore}"
CLIENT_VAR="-var lore_cli_s3_uri=$CLIENT_URI"
[[ "$CLIENT_URI" == release ]] && CLIENT_VAR=""

case "$CMD" in
# ---------------------------------------------------------------- apply
apply)
  log "fleet $PROFILE_ARG: applying $NODE_COUNT nodes (driver c7gd.2xlarge + c7gd.large), client ${CLIENT_URI}"
  ssm_run "$ORCH" 1800 <<EOF | tee "$OUT/fleet-apply.log"
set -euo pipefail
export AWS_REGION=$REGION HOME=/home/participant
sudo -u participant -H bash -c '
  set -euo pipefail
  cd /lore-bench/rig/fleet
  terraform init -input=false >/dev/null 2>&1 || true
  terraform apply -auto-approve \
    -var node_count=$NODE_COUNT \
    -var instance_type=c7gd.large \
    -var "instance_type_overrides=[\"c7gd.2xlarge\"]" \
    $CLIENT_VAR \
    -var run_id=$RUN_ID 2>&1 | tail -8
  terraform output -json client_instance_ids
'
EOF
  FLEET=$(fleet_ids)
  read -r -a NODES <<< "$FLEET"
  [[ "${#NODES[@]}" -eq "$NODE_COUNT" ]] || { log "FATAL: expected $NODE_COUNT nodes, got ${#NODES[@]}"; exit 1; }
  wait_ready() { # attempts ids... -> prints the ids that never became ready
    local attempts=$1; shift; local id i
    for id in "$@"; do
      for i in $(seq 1 "$attempts"); do
        if ssm_run "$id" 60 <<'EOF' >/dev/null 2>&1
test -f /var/log/lore-bench-ready && test ! -f /work/NO_INSTANCE_STORE
EOF
        then break; fi
        [[ $i -lt $attempts ]] || { echo "$id"; break; }
        sleep 15
      done
    done
  }
  log "waiting for ${#NODES[@]} nodes to bootstrap"
  STRAGGLERS=$(wait_ready 40 "${NODES[@]}")
  if [[ -n "$STRAGGLERS" ]]; then
    # A 30-node apply can lose a node (three consecutive applies each lost exactly one): its console showed
    # cloud-init's final stage finishing in 0.07 s on a boot five minutes after launch, i.e. the
    # bootstrap script never ran on that boot. Replace the stragglers in place (same index keeps the
    # node's name and role) and wait once more, instead of failing the whole apply.
    REPLACE=""
    for id in $STRAGGLERS; do
      for idx in "${!NODES[@]}"; do [[ "${NODES[$idx]}" == "$id" ]] && REPLACE="$REPLACE -replace=aws_instance.client[$idx]"; done
    done
    log "nodes never became ready: $STRAGGLERS — replacing:$REPLACE"
    ssm_run "$ORCH" 1800 <<EOF | tee -a "$OUT/fleet-apply.log"
set -euo pipefail
export AWS_REGION=$REGION HOME=/home/participant
sudo -u participant -H bash -c '
  set -euo pipefail
  cd /lore-bench/rig/fleet
  terraform apply -auto-approve $REPLACE \
    -var node_count=$NODE_COUNT \
    -var instance_type=c7gd.large \
    -var "instance_type_overrides=[\"c7gd.2xlarge\"]" \
    $CLIENT_VAR \
    -var run_id=$RUN_ID 2>&1 | tail -8
'
EOF
    OLD_NODES=("${NODES[@]}")
    FLEET=$(fleet_ids)
    read -r -a NODES <<< "$FLEET"
    NEW=()
    for idx in "${!NODES[@]}"; do [[ "${NODES[$idx]}" != "${OLD_NODES[$idx]}" ]] && NEW+=("${NODES[$idx]}"); done
    log "replaced nodes: ${NEW[*]:-none} — waiting for them"
    STILL=$(wait_ready 80 "${NEW[@]}")
    [[ -z "$STILL" ]] || { log "FATAL: replaced nodes still not ready: $STILL"; exit 1; }
  fi
  log "fleet $PROFILE_ARG ready: $FLEET"

  N1=${NODES[0]}
  log "pushing harness to ${#NODES[@]} nodes"
  tar czf /tmp/harness-02.tgz -C "$HERE" node-driver.sh -C "$REPO_ROOT/rig/datasets" hydrate.sh
  aws s3 cp /tmp/harness-02.tgz "$DATASETS/_sync/harness-02.tgz" --profile "$PROFILE" --quiet
  CMD_ID=$(ssm_send "$(IFS=,; echo "${NODES[*]}")" 300 <<EOF
set -euo pipefail
mkdir -p /work/harness
aws s3 cp "$DATASETS/_sync/harness-02.tgz" /tmp/harness-02.tgz --quiet
tar xzf /tmp/harness-02.tgz -C /work/harness && chmod +x /work/harness/*.sh
EOF
  )
  fleet_wait_all "$CMD_ID" 300 "${NODES[@]}" || { log "FATAL: harness push failed"; exit 1; }

  log "corpus prep on driver (sob + mer hydrate)"
  ssm_run "$N1" 3600 <<'EOF' | tee -a "$OUT/prep.log"
set -euo pipefail
export CELL=setup IMAGE_TAG=setup BACKEND_GEN=setup WT_TYPE=setup EDGE_TYPE=setup
bash /work/harness/node-driver.sh prep sob
bash /work/harness/node-driver.sh prep mer
EOF
  ;;

# ---------------------------------------------------------------- prep-nodes
prep-nodes)
  backbone_outputs
  FLEET=$(fleet_ids)
  read -r -a NODES <<< "$FLEET"
  N1=${NODES[0]}
  WT_LIVE_TYPE=$(aws ec2 describe-instances --profile "$PROFILE" --region "$REGION" \
    --filters "Name=tag:Name,Values=lore-dev-ecs-instance" "Name=instance-state-name,Values=running" \
    --query "Reservations[0].Instances[0].InstanceType" --output text)
  EDGE_LIVE_TYPE=$(aws ec2 describe-instances --profile "$PROFILE" --region "$REGION" \
    --instance-ids "${EDGE_IDS%%,*}" --query "Reservations[0].Instances[0].InstanceType" --output text)
  NODE_ENV="export CELL=setup-$PROFILE_ARG IMAGE_TAG=setup BACKEND_GEN=$BUCKET WT_TYPE=$WT_LIVE_TYPE EDGE_TYPE=$EDGE_LIVE_TYPE"

  # Pre-existing nodes carry boot-time pod IPs that go stale whenever a cell replaces
  # pods (fleet user_data drift is deliberately ignored — see rig/fleet/main.tf). A
  # 3->30 scale-up after any A cell would otherwise fail the pod-path clones below on
  # nodes 1-3 (review finding). Refresh hosts + trust on ALL nodes first.
  log "trust/hosts refresh on all nodes before pod-path clones"
  CMD_ID=$(ssm_send "$(IFS=,; echo "${NODES[*]}")" 600 <<EOF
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
  fleet_wait_all "$CMD_ID" 600 "${NODES[@]}" || { log "FATAL: prep trust refresh failed"; exit 1; }

  log "seed working copies (sob, direct) on all nodes"
  CMD_ID=$(ssm_send "$(IFS=,; echo "${NODES[*]}")" 1800 <<EOF
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh seed-clone sob 02seed-sob-d direct scd
EOF
  )
  fleet_wait_all "$CMD_ID" 1800 "${NODES[@]}" || { log "FATAL: sob direct seed clones failed"; exit 1; }
  # Pod-path sob clones in batches: on Lore v0.10.1, 29 nodes cloning the 1,970-file sob repo
  # through one c8gd.xlarge pod at once wedged the pod (clients exhausted 10 reconnects, pod
  # unreachable until reboot). SEED_POD_BATCH=30 restores the broadside — deliberately, as a
  # measurement, never as prep.
  local_batch=${SEED_POD_BATCH:-5}
  log "seed working copies (sob, via pod1) in batches of $local_batch"
  for (( i=0; i<${#NODES[@]}; i+=local_batch )); do
    batch=("${NODES[@]:$i:$local_batch}")
    CMD_ID=$(ssm_send "$(IFS=,; echo "${batch[*]}")" 1800 <<EOF
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh seed-clone sob 02seed-sob-p pod1 scp
EOF
    )
    fleet_wait_all "$CMD_ID" 1800 "${batch[@]}" || { log "FATAL: sob pod1 seed clones failed (batch $((i/local_batch+1)))"; exit 1; }
  done

  log "writer copies on driver"
  ssm_run "$N1" 3600 <<EOF | tee -a "$OUT/prep.log"
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh seed-clone sob 02seed-sob-d direct wcd writer
bash /work/harness/node-driver.sh seed-clone sob 02seed-sob-p pod1 wcp writer
bash /work/harness/node-driver.sh seed-clone mer 02seed-mer-d direct wmd writer
bash /work/harness/node-driver.sh seed-clone mer 02seed-mer-p pod1 wmp writer
EOF

  log "drip repos (both paths) on all nodes"
  DRIP_OK=0
  for attempt in 1 2; do
    CMD_ID=$(ssm_send "$(IFS=,; echo "${NODES[*]}")" 1800 <<EOF
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh mkrepo-drip direct
bash /work/harness/node-driver.sh mkrepo-drip pod1
EOF
    )
    if fleet_wait_all "$CMD_ID" 1800 "${NODES[@]}"; then DRIP_OK=1; break; fi
    # 30-way concurrent `repository create` is contention-flaky; completed nodes
    # skip (dir exists / repo adopted), so a second pass retries only the losers
    log "drip repos: some nodes failed on attempt $attempt — retrying stragglers"
    sleep 30
  done
  [[ "$DRIP_OK" == 1 ]] || { log "FATAL: drip repos failed after retry"; exit 1; }

  if [[ "$PROFILE_ARG" == B ]]; then
    log "medium-tier seed copies: mer via pods (odd->pod1, even->pod2), then direct — staggered onboarding at reference shapes, timings land in JSONL"
    odd=(); even=(); i=0
    for id in "${NODES[@]}"; do
      if (( i % 2 == 0 )); then odd+=("$id"); else even+=("$id"); fi
      i=$((i+1))
    done
    # 12-way cold-pod onboarding reproducibly corrupts a few clients (Address-not-found
    # under fan-out load; integrity gates catch it and clean up) — a second pass runs
    # against a warm pod and converges. The per-node ok=false records ARE the S2
    # onboarding measurement; keep them.
    onboard_group() { # src tag ids...  — batches of 5: a 15-way cold broadside
      # destabilized the pod<->write-tier replication path (finding; see results doc)
      local src=$1 tag=$2; shift 2
      local ids=("$@") attempt cmd_id
      local i batch
      for (( i=0; i<${#ids[@]}; i+=5 )); do
        batch=("${ids[@]:$i:5}")
        for attempt in 1 2 3; do
          cmd_id=$(ssm_send "$(IFS=,; echo "${batch[*]}")" 7200 <<EOF
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh seed-clone mer 02seed-mer-p $src $tag
EOF
          )
          if fleet_wait_all "$cmd_id" 7200 "${batch[@]}"; then break; fi
          [[ $attempt -lt 3 ]] || return 1
          log "mer onboarding via $src batch $((i/5+1)): failures on attempt $attempt — retrying"
          sleep 20
        done
      done
      return 0
    }
    onboard_group pod1 ob1 "${odd[@]}" &
    P1=$!
    onboard_group pod2 ob2 "${even[@]}" &
    P2=$!
    FAIL=0
    wait $P1 || FAIL=1
    wait $P2 || FAIL=1
    [[ "$FAIL" == 0 ]] || { log "FATAL: mer onboarding failed after retries"; exit 1; }
    DIRECT_OK=1
    for (( i=0; i<${#NODES[@]}; i+=6 )); do
      dbatch=("${NODES[@]:$i:6}")
      DB_OK=0
      for attempt in 1 2 3; do
        CMD_ID=$(ssm_send "$(IFS=,; echo "${dbatch[*]}")" 7200 <<EOF
set -euo pipefail
$NODE_ENV
bash /work/harness/node-driver.sh seed-clone mer 02seed-mer-d direct obd
EOF
        )
        if fleet_wait_all "$CMD_ID" 7200 "${dbatch[@]}"; then DB_OK=1; break; fi
        log "direct mer onboarding batch $((i/6+1)): failures on attempt $attempt — retrying"
        sleep 20
      done
      [[ "$DB_OK" == 1 ]] || { DIRECT_OK=0; break; }
    done
    [[ "$DIRECT_OK" == 1 ]] || { log "FATAL: direct mer onboarding failed after retries"; exit 1; }
  fi
  log "prep-nodes $PROFILE_ARG done"
  ;;

# ---------------------------------------------------------------- destroy
destroy)
  log "destroying fleet"
  ssm_run "$ORCH" 1800 <<'EOF' | tee -a "$OUT/fleet-apply.log"
set -euo pipefail
export AWS_REGION=us-east-2 HOME=/home/participant
sudo -u participant -H bash -c '
  cd /lore-bench/rig/fleet && terraform destroy -auto-approve 2>&1 | tail -3
'
EOF
  ;;
*) echo "unknown subcommand $CMD" >&2; exit 2 ;;
esac
