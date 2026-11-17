#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Re-run the fleet bootstrap on a node whose cloud-init final stage never executed it (seen as one
# node per 30-node apply: cloud-init "finished in 0.07 s" on a boot five minutes after launch — no
# ready marker, no instance-store mount, no lore; see the README gotcha on patch associations). Fetches the instance's own
# user data from IMDSv2 and runs it; fleet.sh's readiness poll then sees /var/log/lore-bench-ready.
#   rescue-node.sh <instance-id> [...]
set -euo pipefail
export AWS_REGION=us-east-2 AWS_DEFAULT_REGION=us-east-2
PROFILE=${AWS_PROFILE_OVERRIDE:-lore-bench}
[[ $# -ge 1 ]] || { echo "usage: $0 <instance-id> [...]" >&2; exit 2; }
INNER='set -euo pipefail
T=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 300")
curl -s -H "X-aws-ec2-metadata-token: $T" http://169.254.169.254/latest/user-data > /tmp/ud.sh
# user data captured at launch predates the idempotent mount block: guard mkfs/mount/fstab here so
# a node whose fstab already mounted /work is not reformatted (mkfs refuses a mounted device → exit 1)
sed -i -e "s|^\( *\)mkfs.xfs -f \"\$NVME_DEV\"|\1mountpoint -q /work \|\| blkid -t TYPE=xfs \"\$NVME_DEV\" >/dev/null 2>\&1 \|\| mkfs.xfs -f \"\$NVME_DEV\"|" \
       -e "s|^\( *\)mount -o noatime \"\$NVME_DEV\" /work|\1mountpoint -q /work \|\| mount -o noatime \"\$NVME_DEV\" /work|" \
       -e "s|^\( *\)echo \"\$NVME_DEV /work xfs noatime,nofail 0 2\" >> /etc/fstab|\1grep -q \" /work \" /etc/fstab \|\| echo \"\$NVME_DEV /work xfs noatime,nofail 0 2\" >> /etc/fstab|" /tmp/ud.sh
sed -i -e "s|^\( *\)/tmp/aws/install\$|\1/tmp/aws/install --update|" -e "s|unzip -q /tmp/awscli.zip|unzip -o -q /tmp/awscli.zip|" /tmp/ud.sh
grep -n -E "mkfs.xfs|mount -o noatime|/etc/fstab|aws/install" /tmp/ud.sh | head -5
head -c 200 /tmp/ud.sh | head -3
echo "--- running bootstrap (log: /var/log/lore-bench-rescue.log) ---"
bash /tmp/ud.sh > /var/log/lore-bench-rescue.log 2>&1 && echo RESCUE-OK || { echo RESCUE-FAILED; tail -15 /var/log/lore-bench-rescue.log; exit 1; }
test -f /var/log/lore-bench-ready && test ! -f /work/NO_INSTANCE_STORE && echo READY'
PARAMS=$(python3 -c 'import base64,json,sys; b=base64.b64encode(sys.stdin.buffer.read()).decode(); print(json.dumps({"commands":["echo %s | base64 -d > /tmp/.rescue.sh && bash /tmp/.rescue.sh" % b],"executionTimeout":["1500"]}))' <<< "$INNER")
CMD=$(aws ssm send-command --profile "$PROFILE" --region us-east-2 --instance-ids "$@" --document-name AWS-RunShellScript --parameters "$PARAMS" --query 'Command.CommandId' --output text)
echo "rescue command $CMD on $*"
for i in $(seq 1 100); do
  done_n=0
  for id in "$@"; do
    st=$(aws ssm get-command-invocation --profile "$PROFILE" --region us-east-2 --command-id "$CMD" --instance-id "$id" --query Status --output text 2>/dev/null || echo Pending)
    case "$st" in InProgress|Pending|Delayed) ;; *) done_n=$((done_n+1)) ;; esac
  done
  [[ $done_n -eq $# ]] && break; sleep 15
done
for id in "$@"; do
  echo "=== $id ==="
  aws ssm get-command-invocation --profile "$PROFILE" --region us-east-2 --command-id "$CMD" --instance-id "$id" --query '{s:Status,o:StandardOutputContent,e:StandardErrorContent}' --output json \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["s"]); print(d["o"][-1500:]); print("STDERR:", d["e"][-800:]) if d["e"] else None'
done
