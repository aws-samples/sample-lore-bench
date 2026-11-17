# README-AGENTS.md — set up, deploy and run sample-lore-bench with an agent

**Status.** This runbook is written from the scripts and documents in this repository, at the
Lore v0.10.1 pin. It has **not been run end to end by an agent**. Where this file and a script
disagree, the script is right: stop and tell the person.

## 1. What this is

A person clones this repository and tells a coding or operations agent: *"Read README-AGENTS.md
and follow it to set up, deploy and run sample-lore-bench."* This file is that agent's runbook:
phases in order, the exact commands, what to check after each, and what to tell the person.
[`README.md`](README.md) explains the rig to people. [`CLAUDE.md`](CLAUDE.md) holds the working
conventions; follow them wherever this file is silent.

## 2. Rules for the agent

Read all of this section before Phase 0.

### Stop and get the person's explicit yes

At each of these points, say what you are about to do, ask, and wait. Do not infer a yes.

1. **The AWS account and Region.** Ask which account, and through which CLI profile. It must be a
   dedicated, non-production account: the orchestration host's role can create and destroy the
   whole rig, and anyone who can run a command on that host acts with that role (`README.md`,
   "What the rig exposes"). The Region is `us-east-2`, because it is written into the scripts
   (`README.md`, "What you must change"). If the person wants another Region, stop: that is a
   code change this file does not cover.
2. **The cost, before any `terraform apply` and before any script that applies.** Give the
   figures the repository gives: the backbone is about $21 a day while up; the orchestration host
   depends on the instance the person brought (an m8g.2xlarge is about $8.60 a day); the client
   fleet bills per run, about $0.59 an hour for the three-node fleet (`README.md`, "Cost and
   teardown"; `docs/experiments/00-test-rig.md`, "Rough steady-state cost"). There is no budget
   alarm.
3. **The address range for `allowed_ingress_cidrs`.** The person names it. Never `0.0.0.0/0`;
   the backbone refuses it. Never guess a range, and never use your own reading of the person's
   public address unless they confirm it.
4. **Before anything that destroys.** That is a Terraform destroy, `fleet.sh destroy`, and
   `seed-series.sh`, which destroys and recreates the fragment bucket and the DynamoDB tables
   (`rig/experiments/02-instance-cache/seed-series.sh:64`).
5. **When anything is left after teardown** (Phase 8).

Seven scripts apply without Terraform's own prompt, because they call
`terraform apply -auto-approve`; `README.md`, "What the rig exposes", names them. Three are on
this runbook's path: `fleet.sh`, `seed-series.sh` and `run-cell.sh`. The person's yes comes
before you start any of the seven.

### Always

- Pass `--region us-east-2` on every AWS CLI call (`CLAUDE.md`, "Region on every AWS CLI call").
- Never commit `*.tfvars`, Terraform state or secrets (`CLAUDE.md`, "Security" and "State";
  `.gitignore`).
- Never edit the two submodules, `lore/` and `cloud-game-development-toolkit/` (`README.md`,
  "Repository layout").
- Use the stable release pin only: Lore v0.10.1, commit `95a9a834f184`. Do not move the pin
  (`CLAUDE.md`, "Stable releases only").
- Use a plain `lore revision sync` for any measured sync, never `--reset` (`CLAUDE.md`).
- When a step fails, give the person the exact command and the exact error, and stop. Do not
  work around it, retry with other flags, or skip ahead.
- Never weaken a security setting to make a step pass: no wider ingress range, no check turned
  off, no broader role, no certificate verification disabled.

### Where commands run

- **Workstation**: where the clone and the AWS CLI profile are. The harness readmes mark these
  scripts "workstation"; they reach the host through AWS Systems Manager.
- **Orchestration host**: where Terraform and the builds run, as the user `participant`, in
  `/lore-bench` (`README.md`, step 1).

On the workstation, every block of commands below starts with a `cd` from `<repository root>`,
the folder that the clone of Phase 2 made. The scripts read three variables from the shell:
`LORE_BENCH_ORCH` (Phase 1), and `LORE_BENCH_SERIES` and `LORE_CLIENT_URI` (Phase 5 step 3). A
new shell has lost them. Without `LORE_BENCH_ORCH` the scripts stop with a message. Without
`LORE_BENCH_SERIES` they do not stop: they fall back to the series `02-instance-cache` and its
committed machine image pins (`rig/experiments/02-instance-cache/seed-series.sh:25`,
`run-cell.sh:37`). So the blocks that need it set it again.

The scripts use a CLI profile named `lore-bench`. `AWS_PROFILE_OVERRIDE` changes it in most of
them, but not in `rig/experiments/01-fragment-sweep/collect-metrics.sh` (`:42`, `:102`), which
the cell runner calls. So have the person create a profile with that name (`README.md`, "What
you must change").

To run a host command from the workstation, use the mechanism the scripts use
(`rig/sync-to-orchestrator.sh:45`–`63`): put the commands in `$SCRIPT`, ship them as base64, and
poll for the result.

```bash
PARAMS=$(python3 -c '
import base64, json, sys
b64 = base64.b64encode(sys.stdin.buffer.read()).decode()
cmd = "echo %s | base64 -d > /tmp/.agent-step.sh && bash /tmp/.agent-step.sh" % b64
print(json.dumps({"commands": [cmd], "executionTimeout": ["3600"]}))' <<< "$SCRIPT")
CMD_ID=$(aws ssm send-command --profile lore-bench --region us-east-2 \
  --instance-ids "$LORE_BENCH_ORCH" --document-name AWS-RunShellScript \
  --parameters "$PARAMS" --query 'Command.CommandId' --output text)
aws ssm get-command-invocation --profile lore-bench --region us-east-2 \
  --command-id "$CMD_ID" --instance-id "$LORE_BENCH_ORCH" \
  --query '{s:Status,o:StandardOutputContent,e:StandardErrorContent}' --output json
```

Three facts from the scripts about this mechanism. Systems Manager runs the block as root, so the
scripts wrap host work in `sudo -u participant -H bash -c '...'` with `HOME=/home/participant`
(`rig/experiments/02-instance-cache/fleet.sh:48`–`50`). Repeat the last command until the status
is `Success`, `Failed`, `Cancelled` or `TimedOut`. The captured output is capped at 24 kB, so
confirm a result from AWS and not from the output
(`rig/bring-up.sh:56`–`59`).

Terraform's yes/no prompt cannot be answered through this mechanism: a command that Systems
Manager runs has no terminal. So on the host, never run a bare `terraform apply` or
`terraform destroy`. Plan to a file, show the person the plan's summary, get their yes, then
apply the file. Each of the two is one host script:

```bash
set -euo pipefail                # first line of every host script, as in the scripts
cd <the stack's folder>
terraform plan -no-color -input=false -out step.tfplan >/dev/null    # for a teardown: add -destroy
terraform show -no-color step.tfplan | grep -E "^ +# |^Plan:|^No changes|^Changes to Outputs"   # the summary to show the person
```

```bash
set -euo pipefail
cd <the stack's folder>
terraform apply -no-color step.tfplan 2>&1 | tail -n 40
```

Applying a saved plan asks nothing, so the person's yes between the two scripts is the
approval. Systems Manager returns only the first 24 kB of a command's output, and a plan's
totals are its last line. So the plan's own output is discarded and the summary is taken from
the saved file: one line per resource, then the totals. The `terraform show` line is standard
Terraform; it is not taken from the scripts and has not been run. Only the end of an apply's
output is kept, for the same reason and as the scripts do
(`rig/experiments/02-instance-cache/fleet.sh:53`–`58`). `pipefail` matters: without it a failed
apply behind `| tail` reports success. Every plan and apply in the phases below is written out
in this form. The plan file stays on the host; git ignores it (`.gitignore`).

## Phase 0 — prerequisites

The tree states a minimum version for Terraform only. Run each check and report what you find.
The version checks here and in Phase 1 are ordinary read-only commands, not taken from the
scripts.

| Where | What | Check | Source |
|---|---|---|---|
| Workstation | AWS CLI v2 with a profile `lore-bench` for the chosen account | `aws --version`, then `aws sts get-caller-identity --profile lore-bench --region us-east-2 --query Account --output text` | `README.md`, "What you need"; `rig/experiments/02-instance-cache/lib.sh:18` |
| Workstation | bash, python3 and tar | `bash --version`, `python3 --version`, `tar --version` | `rig/sync-to-orchestrator.sh`, `rig/experiments/02-instance-cache/lib.sh` |
| Workstation | git | `git --version` | Phase 2 |
| Workstation | openssl | `openssl version` | `rig/client-setup.sh` |
| Workstation | The `lore` CLI, for the round trip in Phase 6 only | `lore --version` | `README.md`, "What you need". Its install command pipes a remote script to a shell: ask the person before you run it |
| Host | Terraform 1.9 or newer, Docker, git, the AWS CLI, python3 and openssl | Phase 1 | `README.md`, step 1; `rig/backbone/versions.tf`; `rig/auth/setup-auth.sh:6` |

Tell the person the account number the first check printed, and get the yes of stop point 1.

## Phase 1 — the orchestration host

This repository does not create the host. The person brings an EC2 instance that meets the table
in `README.md`, step 1 ("Bring your own orchestration host"). If they have none, stop and point
them at that table.

1. Ask for the instance id and set it (`README.md`, step 1):
   ```bash
   export LORE_BENCH_ORCH=<instance-id>
   ```
2. Check that Systems Manager reaches it (a read-only command that is not from the scripts).
   The answer must be `Online`:
   ```bash
   aws ssm describe-instance-information --profile lore-bench --region us-east-2 \
     --filters Key=InstanceIds,Values="$LORE_BENCH_ORCH" \
     --query 'InstanceInformationList[0].PingStatus' --output text
   ```
   The host must be in `us-east-2`, in the account of the `lore-bench` profile (`README.md`,
   step 1). An answer of `None` means that Systems Manager knows no such instance in that
   account and Region.
3. Check the host against the README's table. Run this on the host:
   ```bash
   uname -m                                   # aarch64
   id participant                             # the user exists
   sudo -u participant -H bash -c 'test -w /data && echo data-ok'
   sudo -u participant -H bash -c 'docker info >/dev/null && echo docker-ok'   # the builds run as participant
   sudo -u participant -H bash -c 'terraform version'                          # 1.9 or newer
   git --version
   python3 --version                          # rig/auth/setup-auth.sh needs python3 and openssl
   openssl version
   aws --version
   aws sts get-caller-identity --region us-east-2 --query Account --output text   # the account of stop point 1
   sudo -u participant -H bash -c 'git ls-remote --tags https://github.com/EpicGames/lore >/dev/null && echo github-ok'   # outbound access
   ```
   Docker and Terraform are checked as `participant`, in the form the scripts use
   (`rig/experiments/02-instance-cache/fleet.sh:49`), because that is how the builds and every
   apply run. The last line is a read-only command that is not from the scripts: it reads from
   the address of the `lore` submodule (`.gitmodules`), which the server build fetches from
   (`rig/build-loreserver.sh:47`), and shows outbound access to GitHub only. The builds also pull container images, packages and a Rust toolchain, and
   `terraform init` downloads providers (`README.md`, step 1). The clone at `/lore-bench` and
   its owner are checked in Phase 2.

If a check fails, tell the person which requirement is not met and stop. Do not install
software, create users or change the host's role yourself.

## Phase 2 — the clone and the submodules

1. Workstation (`README.md`, "What you need"):
   ```bash
   git clone --recurse-submodules https://github.com/aws-samples/sample-lore-bench.git
   ```
   In an existing clone: `git submodule update --init`.
2. Check the pins. `git submodule status` must show `lore` at
   `95a9a834f18402cbacf43d43518c0ac771e029eb` and `cloud-game-development-toolkit` at
   `29122f66dd6a938ffcf7387405148fbd8fa0b7c9`.
3. Host: the same repository, with its submodules, at `/lore-bench`, owned by `participant`
   (`README.md`, step 1). Check on the host:
   ```bash
   sudo -u participant git -C /lore-bench/lore rev-parse HEAD   # 95a9a834f184...
   sudo -u participant -H bash -c 'test -w /lore-bench/lore && test -w /lore-bench/rig && echo owner-ok'
   ```
   The server build checks out the pinned release in `/lore-bench/lore` as `participant`
   (`rig/build-loreserver.sh:46`–`50`), and `rig/sync-to-orchestrator.sh` sets the owner of
   `/lore-bench/rig` only (`:42`), so the rest of the clone must already belong to that user.

`rig/sync-to-orchestrator.sh` copies the workstation's `rig/` tree to `/lore-bench/rig` on the
host. It stages the copy in the datasets bucket, so it works only after Phase 3. It never copies
Terraform state. Run it from the workstation whenever the two trees may differ.

## Phase 3 — the datasets bucket, the results bucket and the content

**No dataset is included in this repository** (`README.md`, "Test content").

1. Stop point 2 first. Then on the host, as `participant`, create the datasets bucket
   (`README.md`, "Test content", step 1):
   ```bash
   set -euo pipefail
   cd /lore-bench/rig/datasets
   terraform init -input=false >/dev/null
   terraform plan -no-color -input=false -out step.tfplan >/dev/null
   terraform show -no-color step.tfplan | grep -E "^ +# |^Plan:|^No changes|^Changes to Outputs"
   ```
   After the person's yes:
   ```bash
   set -euo pipefail
   cd /lore-bench/rig/datasets
   terraform apply -no-color step.tfplan 2>&1 | tail -n 40
   terraform output -raw datasets_bucket        # lore-bench-datasets-<account>
   ```
2. Create the results bucket the same way. The fleet stack reads the state of both stacks
   (`rig/fleet/main.tf:109`–`122`; `README.md`, step 3):
   ```bash
   set -euo pipefail
   cd /lore-bench/rig/observability
   terraform init -input=false >/dev/null
   terraform plan -no-color -input=false -out step.tfplan >/dev/null
   terraform show -no-color step.tfplan | grep -E "^ +# |^Plan:|^No changes|^Changes to Outputs"
   ```
   After the person's yes:
   ```bash
   set -euo pipefail
   cd /lore-bench/rig/observability
   terraform apply -no-color step.tfplan 2>&1 | tail -n 40
   terraform output -raw results_bucket
   ```
3. Ask the person which content they want to test with, and ask them to supply the archives.
   Obtaining a dataset means accepting its owner's terms, so that is theirs to do. Three large
   public assets are named in `README.md`, "Test content": Stack O Bot and City Sample (their
   listings on Fab) and Netflix Open Content: Meridian.
4. Upload each archive under the object key that `rig/datasets/hydrate.sh` expects (`:28`–`31`):

   | Dataset name | Object key in the datasets bucket |
   |---|---|
   | `stack-o-bot` | `stack-o-bot/StackOBot-UE57.zip` |
   | `city-sample` | `city-sample/CitySample.zip` |
   | `meridian-finishing` | `meridian-finishing/meridian-finishing.tar` |
   | `meridian-subset` | `meridian-subset-200/meridian-subset-200.tar` |

   ```bash
   aws s3 cp <archive> s3://lore-bench-datasets-<account>/<object key> --profile lore-bench --region us-east-2
   ```
   When a `manifest.tsv` (size and path per file) sits beside an archive, `hydrate.sh` checks
   every file against it.

**What the run in Phase 6 needs.** The reference cell loads `stack-o-bot` and `meridian-subset`
(`rig/experiments/02-instance-cache/fleet.sh:128`). The harness then checks each tree against
exact counts (`rig/experiments/02-instance-cache/node-driver.sh:44`–`46`):

| Corpus | Files | Bytes |
|---|---|---|
| Stack O Bot tree | 1,970 | 760,559,191 |
| Meridian subset (frames 00000–00199) | 200 | 9,956,779,600 |
| Meridian, full | 1,857 | 105,625,533,699 |

If the person's content has other counts, the harness stops at its integrity gate. Tell the
person, and change nothing until they say so: `README.md`, "Test content", names the variables
that hold these counts and the two files they are in. This repository does not say
how to build the two archives the reference cell needs from the public sources. If the person
does not have them, do not run Phase 5 step 3 or run B of Phase 6: `fleet.sh apply` ends by
loading both corpora on the driver (`rig/experiments/02-instance-cache/fleet.sh:128`–`134`) and
exits with an error if they are missing, with the three nodes left running. Phase 4 step 1,
Phase 5 steps 1 and 2 and the round trip in Phase 6 do not need them; the client of Phase 4
step 2 is used by the fleet only.

## Phase 4 — build the server image and the client

On the host, as `participant`. The client build publishes to the datasets bucket, so Phase 3
comes first.

1. The server image (`README.md`, step 2; about 5 minutes on arm64 by `rig/bring-up.sh:50`):
   ```bash
   bash /lore-bench/rig/build-loreserver.sh
   ```
   It creates the ECR repository `loreserver` on first use and pushes `95a9a834f184-stock`.
   Check in ECR, from the workstation (`rig/bring-up.sh:58`). A timestamp means the image is there:
   ```bash
   aws ecr describe-images --profile lore-bench --region us-east-2 --repository-name loreserver \
     --image-ids imageTag=95a9a834f184-stock --query 'imageDetails[0].imagePushedAt' --output text
   ```
2. The client, straight after the server build so both come from the same tree
   (`rig/build-lore-cli.sh`, header; about 10 minutes by `rig/bring-up.sh:63`):
   ```bash
   bash /lore-bench/rig/build-lore-cli.sh v0101-stock
   ```
   Check the published record (`rig/bring-up.sh:70`–`72`). It must contain `lore_head=95a9a834f184`
   and `dirty_files=0`:
   ```bash
   aws s3 cp s3://lore-bench-datasets-<account>/clients/v0101-stock/build-info.txt - \
     --profile lore-bench --region us-east-2
   ```

## Phase 5 — apply

Stop point 2 covers this whole phase. The order is the README's (step 3), which also applies
`rig/observability`: you did that in Phase 3. On the host, as `participant`:

1. **`rig/auth`.** Lore authentication is off by default, but the backbone reads this stack's
   state (`rig/backbone/main.tf:10`–`13`). Tell the person what it creates: a signing key in AWS
   Secrets Manager and one public CloudFront endpoint that serves the public key set
   (`README.md`, "What the rig exposes").
   ```bash
   set -euo pipefail
   cd /lore-bench/rig/auth
   terraform init -input=false >/dev/null
   terraform plan -no-color -input=false -out step.tfplan >/dev/null
   terraform show -no-color step.tfplan | grep -E "^ +# |^Plan:|^No changes|^Changes to Outputs"
   ```
   After the person's yes:
   ```bash
   set -euo pipefail
   cd /lore-bench/rig/auth
   terraform apply -no-color step.tfplan 2>&1 | tail -n 40
   bash setup-auth.sh
   ```
2. **The backbone.** Stop point 3 first.
   ```bash
   cd /lore-bench/rig/backbone && cp terraform.tfvars.example terraform.tfvars
   ```
   Set two values in `terraform.tfvars` and leave the `profile` line commented out, as the
   example file says for the host:
   ```
   container_image       = "<account>.dkr.ecr.us-east-2.amazonaws.com/loreserver:95a9a834f184-stock"
   allowed_ingress_cidrs = ["<the range the person gave>"]
   ```
   Then plan, show the person the plan's summary, get their yes, and apply
   (`rig/backbone/README.md`):
   ```bash
   set -euo pipefail
   cd /lore-bench/rig/backbone
   terraform init -input=false >/dev/null
   terraform plan -no-color -input=false -out backbone.tfplan >/dev/null
   terraform show -no-color backbone.tfplan | grep -E "^ +# |^Plan:|^No changes|^Changes to Outputs"
   ```
   This is the long plan: the backbone's modules hold about 130 resource blocks, so its own
   output would pass the 24 kB that Systems Manager returns, and the totals would be lost.
   After the person's yes:
   ```bash
   set -euo pipefail
   cd /lore-bench/rig/backbone
   terraform apply -no-color backbone.tfplan 2>&1 | tail -n 40
   ```
   Then the two outputs you need:
   ```bash
   cd /lore-bench/rig/backbone && terraform output client_urls && terraform output edge_pod_public_ips
   ```
   The defaults are the reference shapes: a `c8gd.2xlarge` write tier and two `c8gd.xlarge` edge
   pods (`rig/backbone/variables.tf`). Tell the person that the edge pods have public addresses
   and that the backbone adds a VPC Block Public Access exclusion for the rig VPC (`README.md`,
   "What the rig exposes").
3. **The client fleet**, from the workstation. Do this step only when both archives of Phase 3,
   `stack-o-bot` and `meridian-subset`, are in the datasets bucket: the step ends by loading
   them, and fails without them after the nodes exist. Agree a series name with the person first, one that
   names the Lore version and their run (for example `lore-v0.10.1-<their tag>`). Do not use
   `02-instance-cache` or `lore-v0.10.1`: those names select the committed machine image pins of
   the published series (`rig/experiments/02-instance-cache/run-cell.sh:47`–`49`; `README.md`,
   "What you must change"). With a new name, `seed-series.sh` captures current images into
   `ami-pins-<series>.env`; only the two published names have been run.
   ```bash
   cd <repository root>
   bash rig/sync-to-orchestrator.sh
   cd rig/experiments/02-instance-cache
   export LORE_BENCH_SERIES=<series name>
   export LORE_CLIENT_URI=s3://lore-bench-datasets-<account>/clients/v0101-stock/lore
   bash fleet.sh apply A
   ```
   `A` is three nodes: one `c7gd.2xlarge` driver and two `c7gd.large`. It ends with a log line
   `fleet A ready: <instance ids>` and then loads the two corpora on the driver. Its logs are in
   `docs/results/data/<series name>/_fleet/`. This is step 2 of "Running a series at the pinned
   release" in `rig/experiments/02-instance-cache/README.md`.

   If `fleet.sh apply` exits with an error, take it that nodes exist: its Terraform apply comes
   first (`rig/experiments/02-instance-cache/fleet.sh:53`), and an apply that fails part-way
   leaves the nodes it made. List them with the command under "Check that nothing is left" in
   Phase 8: the fleet's nodes are the `c7gd` instances in its output (the backbone's are
   `c8gd`), and each one it prints is billing. Stop and tell the person.
   `bash fleet.sh destroy` removes them, with the person's yes (stop point 4); do not run the
   step again on top of them without asking.

## Phase 6 — run

This runbook covers two runs. Offer both and run what the person chooses.

**A. The round trip** (`README.md`, steps 4 and 5). It proves that the deployment answers. It
runs on the workstation, so the workstation's address must be inside the range of stop point 3.
Start in the repository root: Phase 5 step 3 left the shell in
`rig/experiments/02-instance-cache`. The `cd w` below moves the shell into the working copy it
has just cloned, so go back before run B. That working copy, `w`, is not part of this
repository: do not commit it.

```bash
cd <repository root>
bash rig/client-setup.sh <edge-ip-1> <edge-ip-2>     # the addresses from terraform output edge_pod_public_ips
export SSL_CERT_FILE=$HOME/.lore-bench/ca.pem
lore repository create lores://<edge-ip>:41337/hello
lore clone            lores://<edge-ip>:41337/hello w && cd w
echo hi > README.md
lore dirty README.md
lore stage .
lore revision commit "initial"
lore push
```

Every command must exit 0. Report the output of `lore push`. One exit code is not enough:
`rig/client-setup.sh` exits 0 even when a pod does not answer (`:27`–`32`), so check that it
printed `+ <address>` for each pod.

**B. The reference cell.** The series seed, then cell `a-ref` of experiment 02's suite A: the
run behind section 4 of `docs/results/lore-v0.10.1/reference-configuration.md` (see its
"Reproducing"). From the workstation, in
`rig/experiments/02-instance-cache`, with `LORE_BENCH_SERIES` set as in Phase 5 step 3. Unset,
both scripts fall back to the series `02-instance-cache` and its committed machine image pins
(`seed-series.sh:25`, `run-cell.sh:37`), so the block sets it again and prints it. The form is
steps 2 and 3 of "Running a series at the pinned release" in
`rig/experiments/02-instance-cache/README.md`:

```bash
cd <repository root>/rig/experiments/02-instance-cache
export LORE_BENCH_SERIES=<series name>     # the name agreed in Phase 5 step 3
echo "$LORE_BENCH_SERIES"
bash seed-series.sh        # stop point 4 first: it destroys and recreates the fragment bucket and the tables
bash run-cell.sh a-ref
```

- `seed-series.sh` ends with `SERIES SEEDED — backend <bucket>. Run cells starting with: run-cell.sh a-ref`.
- `run-cell.sh a-ref` ends with `CELL a-ref COMPLETE — results in <directory>`.
- Time: on Lore v0.10.1 at the reference shapes the seed imports took about 6 minutes and the
  cell about 21 minutes.
- Cost while it runs: the backbone at about $0.85 an hour and the fleet at about $0.59 an hour
  (`docs/experiments/00-test-rig.md`, "Rough steady-state cost"), plus the host.
- Raw results land in `docs/results/data/<series name>/a-ref/` on the workstation. That folder is
  ignored by git: never commit it.

**Stop and ask the person before anything else.** This repository has no tested path for:

- **Experiment 01** (`rig/experiments/01-fragment-sweep/run-sweep-point.sh`). Its variant patches
  do not apply at the v0.10.1 pin; the four fragment-size patches must be re-derived first
  (`rig/patches/variants/README.md`).
- **The rest of the v0.10.1 series**: the onboarding waves, the 29-way storms and the 105 GB
  import (`rig/experiments/02-instance-cache/README.md`, "Running a series at the pinned
  release"). They need the 30-node fleet, and several of them took a pod or the write tier down
  (`docs/results/lore-v0.10.1/reference-configuration.md`, sections 2b, 3b and 5).
- **Any other cell of experiment 02**, suite B and `run-singlebox.sh`. They ran on Lore v0.8.6
  only.
- **Experiments 03 to 10.** They are designs in `docs/experiments/`; `rig/experiments/` has no
  harness for them.
- **`enable_external_auth = true`.** Repository creation failed under it on Lore v0.8.6
  (`README.md`, "Gotchas we've already paid for").
- **Another Region.**

## Phase 7 — results: what to hand back

1. The path of the raw data and what is in it: `orchestration.log`, `windows.tsv`,
   `window-*.json`, `pod-cache.tsv`, the sampler series and the per-node JSONL files
   (`rig/experiments/02-instance-cache/README.md`).
2. What was run: the image tag, the client's `build-info.txt`, the series name, the file
   `rig/experiments/02-instance-cache/ami-pins-<series name>.env`, and the instance shapes of the
   `a-ref` row in `rig/experiments/02-instance-cache/cells.tsv`.
3. Every failure, with the exact log lines.
4. Two cautions, in these words or close to them. These are raw timings from one run, not
   reviewed results: `CLAUDE.md` requires an adversarial review before a results document is
   final. And `rig/experiments/02-instance-cache/analyze.py` reads the folder
   `docs/results/data/02-instance-cache/` only (`:24`), so it does not read a series of another
   name: do not present its tables as the result of this run.

## Phase 8 — teardown

Stop point 4 first. The order is the README's ("Cost and teardown"), and it matters: Terraform
state lives on the host.

1. Workstation, from the repository root, with `LORE_BENCH_SERIES` set as in Phase 5 step 3:
   ```bash
   cd <repository root>
   export LORE_BENCH_SERIES=<series name>     # the name agreed in Phase 5 step 3
   bash rig/experiments/02-instance-cache/fleet.sh destroy
   ```
2. Host, as `participant`. Show the person each destroy plan's summary before you apply it.
   The backbone first:
   ```bash
   set -euo pipefail
   cd /lore-bench/rig/backbone
   terraform plan -destroy -no-color -input=false -out step.tfplan >/dev/null
   terraform show -no-color step.tfplan | grep -E "^ +# |^Plan:|^No changes|^Changes to Outputs"
   ```
   After the person's yes:
   ```bash
   set -euo pipefail
   cd /lore-bench/rig/backbone
   terraform apply -no-color step.tfplan 2>&1 | tail -n 40
   ```
   The backbone's destroy empties the fragment bucket one object after another
   (`rig/backbone/main.tf:69`) and can take longer than an hour after imports: about 7 hours for
   the bucket of a full series, which holds millions of 64 KiB objects. Give that apply a longer
   `executionTimeout` than the 3,600 seconds above; if it still times out, stop and tell the
   person. Then `rig/auth`, which the backbone reads and which therefore goes second:
   ```bash
   set -euo pipefail
   cd /lore-bench/rig/auth
   terraform plan -destroy -no-color -input=false -out step.tfplan >/dev/null
   terraform show -no-color step.tfplan | grep -E "^ +# |^Plan:|^No changes|^Changes to Outputs"
   ```
   After the person's yes:
   ```bash
   set -euo pipefail
   cd /lore-bench/rig/auth
   terraform apply -no-color step.tfplan 2>&1 | tail -n 40
   ```
3. The host itself comes last, and stopping or terminating it is the person's step.

**Check that nothing is left.** This repository has no script for that check. Two read-only
commands that are not from the tree: on the host, `terraform state list` in `rig/fleet`,
`rig/backbone` and `rig/auth` must print nothing; and from the workstation, list what still
carries the rig's cost tag:

```bash
aws ec2 describe-instances --profile lore-bench --region us-east-2 \
  --filters "Name=tag-key,Values=lore-bench-experiment" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query 'Reservations[].Instances[].[InstanceId,InstanceType,State.Name]' --output text
```

**What is left on purpose** (`README.md`, "Cost and teardown"). Tell the person each one by name,
and remove nothing without their yes (stop point 5):

- The datasets bucket and the results bucket. Both are protected from `terraform destroy`
  (`rig/datasets/main.tf:55`, `rig/observability/main.tf:42`). The datasets bucket also holds the
  client build and the staged copies under `clients/` and `_sync/`.
- The `loreserver` images in Amazon ECR.
- Amazon CloudWatch log groups.
- On the host: the Terraform state files and `rig/backbone/terraform.tfvars`.
- The orchestration host, if it is still running.

## If something goes wrong

Report the exact command and error, and stop. Then read `README.md`, "Gotchas we've already paid
for": it lists the failures this rig has already met, with the symptom of each. Do not apply a
fix from that list without the person's yes.
