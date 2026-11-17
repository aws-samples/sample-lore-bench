# sample-lore-bench

[![License: MIT-0](https://img.shields.io/badge/License-MIT--0-yellow.svg)](LICENSE)

> **Using a coding agent?** Start with [`README-AGENTS.md`](README-AGENTS.md).

Benchmarking and sizing guidance for **[Lore](https://github.com/EpicGames/lore)** — Epic Games'
open source version control system for large binary game assets — running on AWS.

This repo holds the infrastructure, harnesses, and experiment designs we use to answer the questions
customers actually ask: *what should I deploy on day one, what does it cost, and how does it scale?*
Everything here runs real infrastructure in a dedicated AWS account, and every result is meant to be
reproducible from what's committed. It is published as a **sample**: clone it, point it at your own
account, and use the same rig and harnesses to stress-test and size your own Lore deployment.

## The questions this project exists to answer

1. **Initial sizing** — what's a good starting deployment (instance type, edge pod count, cache size)
   for a given team size and asset profile, and what does it cost?
2. **Edge pod scaling** — how do throughput and latency scale as edge pods are added, and what
   signals should trigger scale-out?
3. **Multi-region** — how and when should a deployment go multi-region for globally distributed teams?

Every experiment ties back to one of these. If a measurement doesn't help a customer make a decision,
it doesn't belong here.

---

## How the rig fits together

![sample-lore-bench rig overview](docs/diagrams/rig-overview.png)

*The diagram shows the design: canary clients, remote-Region fleets and cost-report collection are not built.*

The pattern that makes this workable: **you don't run anything from your laptop except the Lore
client.** An **orchestration host** in the account does the rest — an arm64 EC2 instance that
you bring yourself and reach through AWS Systems Manager. It holds the pinned `lore` and CGDT
clones, builds the `loreserver` container image natively, runs every `terraform apply`, and owns
the Terraform state.

Why this pattern, concretely:

- **One place, one architecture.** Images are built natively on Graviton, so there's no
  cross-compilation and no "works on my Mac" drift. Everyone's builds are identical.
- **State has a home.** Terraform state and the real `terraform.tfvars` (your IP, image URIs) live on
  the orchestration host, never in git and never on a laptop that might be offline when someone
  else needs to destroy a stack.
- **Contributors need almost nothing.** An AWS profile and the `lore` CLI. No terraform, no
  docker, no Rust toolchain locally.
- **Long operations survive.** Image builds and multi-hour imports run on the instance, driven over
  SSM, so a closed laptop doesn't kill a run.

Around it: **edge pods** (the NVMe-cached nodes clients actually talk to, in public subnets with
Elastic IPs so we can test from outside AWS), a **write tier** (ECS on EC2, private subnets), the
**durable backend** (S3 for fragments, DynamoDB for metadata/branches/locks), and **client test
nodes** — EC2 instances that run the real `lore` CLI under the experiment
harnesses (imports, barrier storms, drips). A small status call inside the drip loop serves as
the canary. Separate always-on canary clients and remote-Region fleets are designed in
`docs/experiments/00-test-rig.md` and not built.

---

## Getting started

### What you need

- An AWS account for the rig, accessed via a named CLI profile. The scripts default to a profile
  called `lore-bench`; account IDs are never committed.
- The `lore` CLI: `curl -fsSL https://raw.githubusercontent.com/EpicGames/lore/main/scripts/install.sh | bash`
- This repo, with submodules: `git clone --recurse-submodules https://github.com/aws-samples/sample-lore-bench.git` (or `git submodule update --init`)

### 1. Bring your own orchestration host

This repository does not create the orchestration host. Bring an EC2 instance of your own that
meets what the scripts require of it:

| Requirement | Where it comes from |
|---|---|
| An EC2 instance that AWS Systems Manager can run commands on | The workstation-side scripts drive the host with `aws ssm send-command` (`rig/sync-to-orchestrator.sh`, `rig/experiments/02-instance-cache/lib.sh`) |
| In `us-east-2`, in the account the rig runs in | The scripts call Systems Manager with `--region us-east-2` (`rig/sync-to-orchestrator.sh`, `rig/experiments/02-instance-cache/lib.sh`), and the host creates the rig with its own role |
| arm64 (Graviton) | `rig/build-loreserver.sh` builds the server image natively with `docker build`, and the edge pods and write tier that run it are Graviton instances |
| Linux, with a user `participant` (home `/home/participant`) and this repository cloned with its submodules at `/lore-bench`, owned by `participant` | The scripts run on the host as `sudo -u participant` and use `/lore-bench/rig` and `/lore-bench/lore` (see [What you must change](#what-you-must-change)); `rig/build-loreserver.sh` checks out the pinned release in `/lore-bench/lore` as that user. The rig was built on Amazon Linux 2023 |
| Docker (usable by `participant` without `sudo`), git, the AWS CLI, python3 and openssl | `rig/build-loreserver.sh` and `rig/build-lore-cli.sh`, which the harness runs as `participant` (`rig/bring-up.sh`); `rig/auth/setup-auth.sh` needs openssl and python3 |
| Outbound internet access | `rig/build-loreserver.sh` fetches from GitHub and pulls container base images; `rig/build-lore-cli.sh` pulls `ubuntu:24.04`, packages and rustup; `terraform init` downloads providers |
| Terraform 1.9 or newer | `rig/backbone/versions.tf` |
| A writable `/data` directory, and disk for image builds. The rig was built with a 200 GB volume | `rig/build-lore-cli.sh` builds the client under `/data/cli-build` |
| An instance role that can create and destroy the whole rig | The host runs Terraform and the build scripts with its instance role and no profile (`rig/backbone/README.md`). That role is broad: it creates VPC, EC2, ECS, S3, DynamoDB, IAM, CloudFront and Secrets Manager resources. Use a dedicated account |

On your workstation, tell the scripts which instance it is:

```bash
export LORE_BENCH_ORCH=<instance-id>
```

If the variable is unset, the scripts look for a running instance of a CloudFormation stack
named `lore-bench-code-editor` and, when they find none, stop with a message to set the
variable.

**Stop the instance when you're not using it.**

For a browser-based editor you can use the aws-samples
[SageMaker Studio Code Editor template](https://github.com/aws-samples/sagemaker-studio-code-editor-template/);
it creates a Studio space, not the orchestration host.

### 2. Build the server image

On the orchestration host (or over SSM):

```bash
bash /lore-bench/rig/build-loreserver.sh          # defaults to the pinned release; no patches are carried at v0.10.1
```

This checks out the pinned lore release, applies everything in [`rig/patches/`](rig/patches/README.md),
builds linux/arm64, and pushes to ECR tagged with the lore commit plus a patch suffix — so every run
records exactly what it ran.

### 3. Deploy the rig

```bash
cd /lore-bench/rig/auth          && terraform init && terraform apply && bash setup-auth.sh
cd /lore-bench/rig/observability && terraform init && terraform apply   # the results bucket
cd /lore-bench/rig/backbone      && cp terraform.tfvars.example terraform.tfvars   # image URI + your IP
terraform init && terraform apply
```

`terraform output client_urls` gives you the `lores://<edge-ip>:41337/<repo>` endpoints. The backbone
is about $21/day while up, not counting your orchestration host — `terraform destroy`
when you're done for the day.

`rig/observability` creates the results bucket (`lore-bench-results-<account>`). The client fleet
stack (`rig/fleet`) reads its state, and the state of `rig/datasets` (see
[Test content](#test-content)), so apply both before the client fleet is first applied. Like the
datasets bucket, the results bucket is a stack of its own and is protected from
`terraform destroy`.

**Bringing the rig back up.** Once these stacks have been applied once, one command from your
workstation repeats steps 2 and 3 after a teardown: `bash rig/bring-up.sh` syncs `rig/` to the
host, builds the server image and the client from the same tree, and applies `rig/auth` and the
backbone at the reference shapes. It applies without asking, and `--from <step>` resumes it.

### 4. Point your local client at it

Edge pods present per-instance self-signed certs, and Lore **replaces** the system trust store with
`SSL_CERT_FILE` (rather than adding to it), so you need a combined bundle:

```bash
bash rig/client-setup.sh <edge-ip-1> <edge-ip-2>          # your edge pod IPs (terraform output)
export SSL_CERT_FILE=$HOME/.lore-bench/ca.pem           # add to your shell profile
```

Re-run that script after any edge pod replacement — Terraform replaces regenerate the certs.

### 5. Do a round trip

```bash
lore repository create lores://<edge-ip>:41337/hello
lore clone            lores://<edge-ip>:41337/hello w && cd w
echo hi > README.md
lore dirty README.md          # Lore doesn't scan for changes — mark them explicitly
lore stage .
lore revision commit "initial"   # this is where fragments upload to the server
lore push                        # advances the branch pointer - without it, clones come back empty
```

---

## Before you run this in your own account

**This is sample code, for non-production use.** You should work with your security and legal teams
to meet your organizational security, regulatory and compliance requirements before deployment.
The rig creates real, billable infrastructure with test-rig settings; do not point it at production
data or run it in an account that holds any.

### What the rig exposes

- **Edge pods have public addresses** (Elastic IPs), so that clients outside AWS can reach them. The
  security group admits only the ranges in `allowed_ingress_cidrs`, which has no default. Never use
  `0.0.0.0/0`; the backbone refuses it.
- **Lore authentication is off by default** (`enable_external_auth = false`); the security groups
  are the access control. Anyone inside your allowed ranges can read and write every repository on
  the rig.
- **Edge pods and the write tier use self-signed certificates.** Clients trust them through the
  bundle that `rig/client-setup.sh` builds.
- **The orchestration host's instance role is broad**, because the host creates and destroys the
  whole rig. Anyone who can open a shell on it, or run a Systems Manager command on it, acts with
  that role. Use a dedicated account, and stop the host when you are not using it.
- **`rig/auth` creates a signing key in AWS Secrets Manager and a public CloudFront
  endpoint** that serves `jwks.json`, the public half of that key; the signing key itself is not
  served. By default `rig/auth/mint-token.sh` signs 12-hour tokens for every repository, with
  seven permissions that include admin, owner and obliterate; anyone who can read that secret can
  mint them. With authentication off, no server checks these tokens.
- **The backbone adds a VPC Block Public Access exclusion** (`allow-bidirectional`) for the rig
  VPC, so that the edge pods can use the internet gateway.
- **Each edge pod's HMAC key is passed in instance user data.** The backbone's Terraform state
  file on the orchestration host holds those keys too, and the TLS private keys that Terraform
  generates. Treat user data as readable by anyone who can read instance attributes in the
  account, and the state file by anyone who can open a shell on the orchestration host.
- **The experiment scripts apply and destroy without asking.** Seven of them call
  `terraform apply -auto-approve`, so Terraform shows no plan to confirm: `fleet.sh`,
  `seed-series.sh`, `run-cell.sh`, `run-singlebox.sh` and `onboard-wave.sh` in
  `rig/experiments/02-instance-cache/`, `run-sweep-point.sh` in
  `rig/experiments/01-fragment-sweep/`, and `rig/bring-up.sh`. Other scripts in the two
  experiment folders call some of these. `fleet.sh destroy` and
  `run-singlebox.sh --destroy` destroy their stacks the same way.
- **Two scripts delete every repository on the rig.** `seed-series.sh`, and `run-sweep-point.sh`
  unless it is given `--skip-backbone`, destroy the backbone's storage module — the fragment
  bucket and the four DynamoDB tables — and create it again empty, so that the measurements
  start on a clean backend. `seed-series.sh` also replaces both edge pods. The datasets and
  results buckets are separate stacks and are not destroyed.
- **The stacks keep test-rig security defaults.** They are built to be created, measured and
  destroyed, and several settings suit that and not production. The secrets the rig creates (the
  write tier's TLS certificate, CA certificate and private key, its HMAC key, and the token
  signing key of `rig/auth`) are encrypted with the AWS managed key for Secrets Manager, and the
  four DynamoDB tables with an AWS owned key; none uses a customer managed KMS key. The
  `rig/auth` CloudFront distribution uses the default `cloudfront.net` certificate, so CloudFront
  applies its TLSv1 security policy whatever `minimum_protocol_version` says in the file, and it
  writes no access logs. Before any production use, move the secrets and the tables to customer
  managed keys, give the distribution a custom domain name with its own certificate and a
  current security policy, and turn on its access logging.
- **There is no budget alarm.** Set one in AWS Budgets before the first apply.

### What you must change

The rig was built in one account and one Region, and some of that is still written into the files.
Nothing below is a secret; all of it is specific to where the rig was built.

| What | Where it is written | What to do |
|---|---|---|
| **Linux user and home directory**, `HOME=/home/participant` | The experiment drivers: `rig/experiments/01-fragment-sweep/run-sweep-point.sh`, five scripts in `rig/experiments/02-instance-cache/` (`fleet.sh`, `run-cell.sh`, `run-singlebox.sh`, `seed-series.sh`, `onboard-wave.sh`) and `rig/bring-up.sh` | It is the user the scripts expect on the orchestration host. Create that user on your host, or change the name in the scripts |
| **Region**, `us-east-2` | Defaults in the Terraform variables under `rig/` and in the experiment scripts. Most of the scripts set it with no variable (`REGION=us-east-2` or `AWS_REGION=us-east-2` near the top) | Search for `us-east-2` before running elsewhere. Instance availability and prices in the documents are for that Region |
| **Machine image pins** | `rig/experiments/02-instance-cache/ami-pins.env` (the v0.8.6 series) and `ami-pins-lore-v0.10.1.env` (the v0.10.1 series) | AMI ids belong to one Region and are retired over time. Capture your own at the start of a series |
| **Lore release** | The `lore` submodule, the default commit in `rig/build-loreserver.sh`, and the version named in `CLAUDE.md` and `docs/experiments/00-test-rig.md` | Move all four together. A new pin is a new experiment series |
| **The name `lore-bench`** | The AWS CLI profile the scripts default to, the path `/lore-bench` on the orchestration host, the bucket prefixes `lore-bench-datasets-` and `lore-bench-results-`, the cost tag `lore-bench-experiment`, and the trust bundle `~/.lore-bench/ca.pem` | The scripts and the Terraform that use these agree on it. Create a CLI profile with that name, or change the name everywhere at once |

You also supply two values that are never committed: your own address range for
`allowed_ingress_cidrs`, and the container image URI. Both go in `rig/backbone/terraform.tfvars`
(copy `terraform.tfvars.example`).

### Cost and teardown

Everything here bills while it exists. The figures are estimates at on-demand list prices in
us-east-2; the breakdown is in [`docs/experiments/00-test-rig.md`](docs/experiments/00-test-rig.md).

| What | Roughly | How to stop paying |
|---|---|---|
| Orchestration host (your own instance) | Depends on the instance you bring. An m8g.2xlarge, which the rig was built on, is about $8.60 a day while running | Stop the instance when idle. Terminate it **last** (see below) |
| Backbone: two edge pods, the write tier, the NAT gateway | $21 a day while up | `terraform destroy` in `rig/backbone`, at the end of every working session |
| Client fleet | Per run; it exists only during a run. The three-node fleet is about $0.59 an hour | `bash rig/experiments/02-instance-cache/fleet.sh destroy` |
| What is left on purpose | Storage only | The datasets bucket and the results bucket are protected from `terraform destroy`. Empty and delete them by hand when you are finished for good. The `loreserver` images stay in Amazon ECR until you delete them. Also left: Amazon CloudWatch log groups |

Tear down in this order: the fleet, the backbone, `rig/auth`, and your orchestration host last.
**Terraform state lives on the orchestration host**, so terminating it first leaves the other
stacks with no state to destroy them from.

---

## Repository layout

| Path | What's in it |
|---|---|
| [`README-AGENTS.md`](README-AGENTS.md) | The runbook for a coding or operations agent: set up, deploy and run the rig, with the points where it must stop and ask you |
| [`AGENTS.md`](AGENTS.md) | A short pointer for agents that read a file of that name: it sends them to `README-AGENTS.md` and `CLAUDE.md` |
| [`docs/experiments/`](docs/experiments/README.md) | The experiment designs — read the relevant one before touching its harness |
| [`docs/experiments/workload-profiles.md`](docs/experiments/workload-profiles.md) | Customer tiers, role behavior, traffic shapes, scenario catalog (S1–S8), data sources |
| [`docs/diagrams/`](docs/diagrams/) | Architecture diagrams (`.drawio` source + 2× PNG) — one per experiment |
| [`docs/results/`](docs/results/README.md) | Results documents, one folder per Lore version measured (raw run data is not included — see [Results](#results)) |
| [`VERSION`](VERSION) | The version of this repository. Every results document records it beside the Lore version it measured |
| [`infra/`](infra/) | `build-loreserver-params.json`: parameters for a Systems Manager `AWS-RunShellScript` command that builds and pushes the server image on the orchestration host. It builds whatever is checked out in `/lore-bench/lore` and tags it `<lore-sha>-stock`. [`rig/build-loreserver.sh`](rig/build-loreserver.sh) is the build to use: it checks out the pinned release first, applies `rig/patches/` and, at a release tag, also pushes `<tag>-stock` |
| [`rig/backbone/`](rig/backbone/README.md) | Terraform for the Lore deployment under test |
| [`rig/experiments/`](rig/experiments/) | The harnesses: [`01-fragment-sweep/`](rig/experiments/01-fragment-sweep/README.md) and [`02-instance-cache/`](rig/experiments/02-instance-cache/README.md) |
| [`rig/bring-up.sh`](rig/bring-up.sh) | Brings an already-deployed rig back up at the pinned release: builds, `rig/auth`, backbone |
| [`rig/auth/`](rig/auth/) | Self-hosted JWKS + token minter for `auth_mode = external` |
| [`rig/modules/edge-pod/`](rig/modules/edge-pod/) | Patched copy of the CGDT edge-pod module (public IP in the TLS SAN, and more) |
| [`rig/patches/`](rig/patches/README.md) | Upstream commits cherry-picked onto the pinned release, with rationale |
| `lore/`, `cloud-game-development-toolkit/` | Git submodules — **reference only**, never modify in place |

## The experiments

Start with [`docs/experiments/README.md`](docs/experiments/README.md). In short:

| # | Area |
|---|---|
| [00](docs/experiments/00-test-rig.md) | The shared rig itself: locked decisions, fleet shapes, canaries, instance matrix |
| [01](docs/experiments/01-fragment-size-sweep.md) | Fragment size 64k–1M: S3/DynamoDB API cost vs performance (run on v0.8.6; its variant patches do not apply at the v0.10.1 pin, and the four fragment-size patches must be re-derived first, see [`rig/patches/variants/README.md`](rig/patches/variants/README.md)) |
| [02](docs/experiments/02-instance-and-cache-sizing.md) | Instance shape and cache media — the project-size → infra-size matrix |
| [03](docs/experiments/03-metadata-store-alternatives.md) | Is DynamoDB the bottleneck? Aerospike as an alternative |
| [04](docs/experiments/04-migration-shapes.md) | Importing a large repo without throttling (S3 bucket preparation, DynamoDB warm-up) |
| [05](docs/experiments/05-multitenancy.md) | Pooled partitions vs per-tenant stores vs silo |
| [06](docs/experiments/06-edge-pod-prewarming.md) | Scheduled cache pre-warming ahead of the morning rush |
| [07](docs/experiments/07-onprem-edge-pod.md) | On-prem edge pod: WAN egress arbitrage for hybrid studios |
| [08](docs/experiments/08-edge-pod-spot-flexclone.md) | Spot edge pods + FSxN FlexClone for cache recovery |
| [09](docs/experiments/09-access-heatmaps.md) | Deriving pre-warm sets from observed access patterns |
| [10](docs/experiments/10-cicd-integration.md) | How build pipelines should consume Lore |

## Test content

**No dataset is included in this repository.** Obtain each one from its source, under its owner's
terms. Setting up test content takes two steps:

1. **Create the datasets bucket.** The [`rig/datasets`](rig/datasets/) stack creates it
   (`lore-bench-datasets-<account>`): `cd rig/datasets && terraform init && terraform apply`, in
   the same checkout as the other stacks, because the fleet stack reads its state. It is a stack
   of its own, so tearing the rig down never deletes the bucket.
2. **Add the content for your repositories.** Upload each archive (`.zip` or uncompressed `.tar`)
   to the bucket under an object key. [`rig/datasets/hydrate.sh`](rig/datasets/hydrate.sh) loads a
   dataset onto a client node by name: it maps the name to its object key, extracts the archive
   to `/work/<name>` and, when a `manifest.tsv` (size and path per file) sits beside the archive,
   checks every file against it. The names it knows and their object keys are in its `case` block
   (`stack-o-bot`, `city-sample`, `meridian-finishing`, `meridian-subset`); add a line there for a
   dataset of your own.

Large public assets for testing:

- **Stack O Bot**, an Unreal Engine sample project: its
  [listing on Fab](https://www.fab.com/listings/b4dfff49-0e7d-4c4b-a6c5-8a0315831c9c?lang=en).
- **City Sample**, a large Unreal Engine project (about 100 GB): its
  [listing on Fab](https://www.fab.com/listings/4898e707-7855-404b-af0e-a505ee690e68).
- **Netflix Open Content: Meridian** (105 GB):
  [opencontent.netflix.com](https://opencontent.netflix.com/).

The published results used Stack O Bot and Meridian. Experiment 01 uses `stack-o-bot`,
`meridian-subset` (frames 00000–00199 of Meridian) and, for its full-corpus import,
`meridian-finishing`. Experiment 02 builds its seed repositories from `stack-o-bot` and
`meridian-subset`. City Sample results are yet to be published.

The `meridian-finishing` corpus measured here is 1,857 files and 105,625,533,699 bytes; its file
list (`manifest.tsv`) is not published. The harnesses check those two numbers exactly
(`MERFULL_FILES` and `MERFULL_BYTES` in `rig/experiments/01-fragment-sweep/run-point.sh` and
`rig/experiments/02-instance-cache/node-driver.sh`). If your download of Meridian is a different
set of files, change both values to match your own manifest.

The same two files hold exact counts for all three corpora, and the harnesses check each the
same way:

| Corpus | Files | Bytes | Variables |
|---|---|---|---|
| Stack O Bot, as the harness prepares it: the project's `Content` folder without `FirstGameInUE5_Source.zip`, its `Config` folder, its `.uproject` file and any `.png` beside it | 1,970 | 760,559,191 | `SOB_FILES`, `SOB_BYTES` |
| `meridian-subset` | 200 | 9,956,779,600 | `MER_FILES`, `MER_BYTES` |
| `meridian-finishing` | 1,857 | 105,625,533,699 | `MERFULL_FILES`, `MERFULL_BYTES` |

A prepared tree with other counts fails with `PREP MISMATCH`, and a clone with other counts is
recorded as failed (`INTEGRITY: ...`). If your content differs — another version of
Stack O Bot, for example — change the values in both files to those of your own content.

Sizes and shapes come from
[`docs/experiments/workload-profiles.md`](docs/experiments/workload-profiles.md), which describes
each corpus in detail. That document names two more sources that no harness loads yet: Lyra
and a calibrated synthetic generator for the large tier.

## Results

A result is identified by two versions, never by a date: the **Lore release** that was measured,
and the **version of this repository** ([`VERSION`](VERSION)) whose harness measured it. The
results documents are filed by Lore version in [`docs/results/`](docs/results/README.md):

| Lore | Doc | Covers |
|---|---|---|
| v0.10.1 | [`reference-configuration.md`](docs/results/lore-v0.10.1/reference-configuration.md) | The reference configuration under load: the reference cell, the 105 GB import on both ingest paths, onboarding waves and 29-way storms |
| v0.8.6 | [`fragment-size-sweep.md`](docs/results/lore-v0.8.6/fragment-size-sweep.md) | Experiment 01: fragment size 64 KiB – 1 MiB, cost vs performance, both ingest paths |
| v0.8.6 | [`instance-cache-sizing.md`](docs/results/lore-v0.8.6/instance-cache-sizing.md) | Experiment 02: 21 server configurations, a concurrency crossover, reliability under load |
| v0.8.6 | [`stackobot-baseline.md`](docs/results/lore-v0.8.6/stackobot-baseline.md) | Import anatomy, client-CPU scaling, commit-vs-push semantics |

The rig pins Lore v0.10.1. To measure another release, move the pin
([What you must change](#what-you-must-change)), run the harness under a new series name, and
file the results in a folder named for that release.

The v0.8.6 sync storms ran `lore revision sync --reset`, the repair verb, so they measure pod
delivery under load and not what a routine sync costs. The harness runs a plain sync, and the
v0.10.1 document measures it.

The raw per-run data these documents cite (per-operation JSONL, CloudWatch windows, cache snapshots)
is **not included in this repository**. The harnesses under `rig/experiments/` regenerate it into
`docs/results/data/<series>/`, which is gitignored.

## Working conventions

Full detail in [CLAUDE.md](CLAUDE.md) (which also guides AI assistants working in this repo). The
ones that will bite you if ignored:

- **Cost discipline.** Tag everything with the experiment name, prefer `environment = "dev"`, and
  `terraform destroy` when a run completes. Estimate before applying anything large.
- **Never `0.0.0.0/0`.** `allowed_ingress_cidrs` has no default on purpose. Your IP or a bastion range.
- **Don't commit `*.tfvars`** with CIDRs or account IDs — commit `.example` files instead. Secrets go
  in Secrets Manager.
- **Stable releases only.** Server images build from pinned lore **release tags**, never nightlies, so
  results map to versions customers can run. Specific upstream commits may be cherry-picked into
  [`rig/patches/`](rig/patches/README.md) when a defect blocks work — documented, with the image tagged
  accordingly.
- **One variable per experiment.** Warm vs. cold cache is a controlled condition, not noise — record it.
  Pin AMIs and image tags within a series.
- **Every experiment keeps a diagram** in `docs/diagrams/`, created *before* the run, not after.
- **Results are keyed by version.** Every results document names the Lore release it measured and
  the version of this repository that measured it. No dates: a run is meant to be repeated.
- **State stays out of git**, per-experiment, on the orchestration host.

## Gotchas we've already paid for

Things that cost us hours and will cost you the same if you don't know them:

- **`SSL_CERT_FILE` is mandatory** for client connections, and it *replaces* the system trust store.
  Without it: `Disconnected from server`. Use `rig/client-setup.sh`.
- **Don't put anything in `~/.lore`.** Lore treats a `.lore` directory as a working-copy root, so a
  stray file there makes every command under your home directory fail with
  `Repository already exist in path $HOME`.
- **`commit` uploads the fragments; `push` advances the branch pointer.** Both matter: skip the push
  and clones come back empty. Time them separately — see
  [the baseline results](docs/results/lore-v0.8.6/stackobot-baseline.md#commit-versus-push).
- **VPC Block Public Access, if your account enables it** (`block-ingress`), stops instances using
  the internet gateway at all without a per-VPC `allow-bidirectional` exclusion — the wrapper creates
  one for the rig VPC, and each new region/VPC needs its own. Symptom: SSM never registers, status
  checks pass, everything just times out.
- **`environment = "dev"` scales the write tier's ASG to zero**, which makes edge pods crash-loop on
  NXDOMAIN because the Cloud Map name never exists. The wrapper pins `asg_min/desired = 1`.
- **Edge pod userdata changes need instance replacement.** Cloud-init runs user scripts once per
  instance, so in-place updates silently leave pods on stale config. The module sets
  `user_data_replace_on_change = true`.
- **CGDT's `auth_jwt_audience` is joined into a comma-string**, but Lore expects a sequence and refuses
  to boot. Pass `[]`.
- **`lore clone` can exit 0 with an incomplete working copy.** Seen on a ~98 GiB clone over the
  internet (lore v0.8.5): the clone reported success, but one
  file of 1,833 was left as `<name>.~loretemp` — allocated to full size, with its **last 4 MiB all
  zeros**. Size and file count looked plausible; only entropy of the tail and `tiffinfo` exposed it.
  Renaming a `.~loretemp` file does **not** recover it — the content is genuinely short. Repair is
  to run
  `lore revision sync --reset --root-file <path>` — **the one sanctioned use of `--reset`**: it is
  the repair verb for a copy believed corrupt and re-pulls
  against the whole working tree, so it must never be the verb a harness *measures* (see
  CLAUDE.md). **Every harness must assert, after any clone or sync: zero `*.~loretemp` files
  present and the expected file count.** Exit code is not evidence.
- **An `AWS-RunPatchBaseline` State Manager association that targets new instances patches and
  reboots every node minutes after launch**, interrupting fleet bootstraps (in the account this rig
  was built in: one straggler per 30-node fleet, and three of three replaced nodes in one run).
  Setting `ApplyOnlyAtCronInterval = true` on the association confines it to its schedule. The
  fleet bootstrap is idempotent anyway and `rig/experiments/02-instance-cache/rescue-node.sh <id>`
  re-runs it on a node that missed it.
- **A regional "does not exist" for a resource that should exist means check the region first.** AWS CLI
  v2 prefers `AWS_REGION` over `AWS_DEFAULT_REGION`, so a shell that carries another Region reads
  an empty one. Pass `--region us-east-2` on every call.
- **`lore dirty <path>` marks files dirty, it does not report them.** It is a write command that
  forces a rescan; running `lore dirty .` makes `repository status` list the whole tree as `M`. To
  ask what changed, use `repository status` alone.
- **`lore file info`'s `Hash:` is not the file's BLAKE3.** It's over Lore's fragment tree, so
  comparing it to `b3sum <file>` never matches — including for files that are provably intact. Don't
  use it as an integrity check on raw bytes.
- **Lore's release binaries need GLIBC 2.39 — Amazon Linux 2023 can't run them.** On an
  orchestration host that runs Amazon Linux 2023 (GLIBC 2.34), as the one this rig was built on
  did, `lore` dies with ``version `GLIBC_2.39' not found``. Fleet
  nodes are Ubuntu 24.04 for this reason. To run a client on such a host, run it in a container instead of hunting for a
  static build:
  ```
  docker run --rm --network host -v /data:/work ubuntu:24.04 bash -c '...install lore...; lore ...'
  ```
- **Only one aarch64 lore binary is published, under a tuned triple**
  (`aarch64-unknown-linux-gnu-neoverse-512tvb`) — there is no generic `linux-arm64` asset. It needs
  Graviton3 or newer; on Graviton2 (`t4g`, `c6gd`, `m6gd`) every invocation is an instant
  `Illegal instruction`. Tools that map platform to asset name generically won't find it and
  report that no lore build is published for `linux-arm64`. The fix is to install the tuned build
  yourself and point the tool at that binary.
- **`auth_mode = external` could not create repositories on Lore v0.8.6** (not checked at the
  v0.10.1 pin): `repository create`
  registers the repo with an external ReBAC authorization service that isn't part of the OSS
  deployment. Auth is therefore off by default (`enable_external_auth = false`) with security groups
  as the control — see [00-test-rig.md](docs/experiments/00-test-rig.md).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for how to file issues and send pull requests. This project has
adopted the [Amazon Open Source Code of Conduct](CODE_OF_CONDUCT.md).

Read the experiment design before changing its harness — the docs carry the *why*, including verified
facts from the Lore source with file:line references. When you learn something the hard way, add it to
the gotchas above or the relevant design doc; that's the highest-value contribution to this repo.

Anything we discover that's an upstream problem (Lore or the CGD Toolkit) should end up as a filed
issue with a clean repro — we already have several candidates noted in the experiment docs.

## Security

If you think you've found a potential security issue, please do not post it in the Issues. Instead,
please follow the instructions [here](https://aws.amazon.com/security/vulnerability-reporting/) or
[email AWS security directly](mailto:aws-security@amazon.com). See [SECURITY.md](SECURITY.md).

## License

This project is licensed under the MIT-0 License. See the [LICENSE](LICENSE) file.
