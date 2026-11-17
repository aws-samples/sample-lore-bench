# 00 — Shared test rig: baseline deployment + simulated dev fleet

The long-lived harness every experiment runs against. This is infrastructure design, not an experiment — but it embodies decisions that affect every measurement, so they're recorded here.

> **As built — this differs from the design below.** Lore authentication is **off** by default
> (`enable_external_auth = false` in `rig/backbone/variables.tf`); the security groups are the only
> access control. `rig/auth` is still applied because the backbone reads its outputs, but no server
> checks tokens unless you turn external auth on. Not built: the AWS Budgets alarm and the Cost and
> Usage Report export (`rig/observability` holds the results bucket only), canary clients,
> remote-Region fleets, and `rig/ecr` (`rig/build-loreserver.sh` creates the repository). Client
> nodes are c7gd instances on Ubuntu 24.04, not `t3.medium`. The orchestrator is an instance you
> bring yourself (README, "Bring your own orchestration host"). The diagram at the end shows the
> design, including `auth=external`.

## Decisions

| Decision | Choice | Rationale |
|---|---|---|
| AWS access | CLI profile `lore-bench` (dedicated account) | parameterized everywhere; account ID never committed |
| Primary region | `us-east-2` | profile default; all backbone infra lives here |
| Remote fleet regions | `us-west-2` (~50ms), `ap-northeast-1` (~150ms), `ap-southeast-2` (~200ms) | three-step latency ladder for remote-team realism and multi-region groundwork |
| Client ingress | Edge pods in **public subnets with EIPs**, SG-gated by `allowed_ingress_cidrs` | zero extra hops (benchmark fidelity); pods are plain EC2 instances (`aws_instance` + `docker run`), so this is a wrapper-level change only |
| Auth | `auth_mode = "external"` with **self-hosted JWKS + token minter** | exercises the real external-auth path; mints unlimited M2M tokens for the sim fleet; no SaaS dependency or cost |
| Server image | Built from the `lore/` submodule pin — **stable release tags only** (the pin is v0.10.1 = `95a9a834f184`) — **linux/arm64**, pushed to ECR | arm64 across the board: one architecture for the orchestrator, images and pods, so nothing is cross-compiled. Stable releases only: client/server wire compatibility isn't guaranteed between pre-1.0 nightlies, and results must map to versions customers run. Built natively on the Graviton orchestrator |
| Edge pod instances | Graviton with NVMe instance store (`c8gd.xlarge` to start) | matches the arm64 image; dev-sized, not the example's `c8gd.8xlarge` |
| Orchestrator | arm64 EC2 instance you bring yourself, reached over Systems Manager | builds images natively, runs all terraform; holds lore + CGDT clones at the pinned submodule commits |

## Backbone (primary region, long-lived between experiments)

Wrapper config in `rig/backbone/` around the CGDT module (never edit the submodule):

- **Write tier**: CGDT root module, `environment = "dev"`, `instance_type = "c8gd.2xlarge"`, `auth_mode = "external"` pointed at our JWKS.
- **Edge pods ×2**: `modules/edge-pod` instances, but passed **public** subnet IDs with EIPs attached in the wrapper. `allowed_ingress_cidrs` = operator workstation CIDR + the fleet regions' NAT/public egress IPs (tfvars, never committed).
- **Auth rig** (`rig/auth/`): RS256 keypair (private key in Secrets Manager), JWKS JSON served via S3 + CloudFront (default CloudFront domain gives valid HTTPS — that URL is `auth_jwk_endpoint` and `auth_jwt_issuer`; audience `lore-server`). `mint-token` script issues per-sim-dev JWTs with configurable partition grants and expiry — also what experiment 05's multitenancy tests will use.
- **Image pipeline** (`rig/ecr/`): ECR repo `loreserver`; built natively on the arm64 orchestrator from its pinned lore clone, tagged with the lore git SHA (`docker build -f lore-server/Dockerfile`, linux/arm64). Pin the tag per experiment series (benchmark hygiene). Patched builds for experiment 01 get suffixed tags (e.g., `<sha>-frag256k`).
- **Results + cost** (`rig/observability/`): results S3 bucket (per-run prefixes, JSONL from clients), cost allocation tag `lore-bench-experiment` activated, CUR enabled to S3, AWS Budgets alarm on the account (set threshold at deploy time), CloudWatch dashboards per experiment as needed.

## Simulated dev fleet

Fleet configs in `rig/fleet/` (one stack per region; deployed only during runs, destroyed after):

- **Client machine**: `t3.medium` + gp3 volume sized to the role's working copy; Amazon Linux 2023; userdata installs the lore CLI (`scripts/install.sh` from the pinned submodule commit), fetches its identity JWT from the minter output (via SSM Parameter Store), and registers with SSM. No SSH — all orchestration via SSM Run Command / State Manager.
- **Workload driver**: each client runs a role schedule (artist / engineer / CI from [workload-profiles.md](workload-profiles.md)) as a script that executes lore CLI operations (clone, sync, commit with span-mutation edits) and appends per-operation timings as JSONL to the results bucket. Schedules and seeds come from a run manifest so runs are reproducible.
- **Remote-region networking**: minimal public-subnet VPC per fleet region; clients reach edge pod EIPs over the public internet — which is exactly how a real remote studio reaches a single-region deployment, and the observed data-transfer costs are themselves a deliverable.

**Tier fleet shapes** (from workload-profiles.md; large tier simulates the low end of its range and scales request rates rather than machine count):

| Tier | Clients | Placement |
|---|---|---|
| Small | 5 | us-east-2 only |
| Medium | 30 | 20 us-east-2 + 10 us-west-2 |
| Large | 120 | 60 us-east-2, 20 us-west-2, 20 ap-northeast-1, 20 ap-southeast-2 |

## Direct-to-write-tier path (small-tier emulation)

Fleet nodes carry the write-tier CA in their trust bundle and `LORE_BENCH_WRITE_TIER` in their
environment, so any harness can target `lores://<write-tier-dns>:41337` as well as the pod IPs.
This is the **small-customer shape** (no edge pods — cost) and is measured alongside the pod path
in every performance run per CLAUDE.md. Note the write tier also has a local NVMe tier over the
durable backend, so it has its own warm/cold cache states to record. A dedicated "small-tier
backbone" variant (write tier reachable by clients, zero pods — cheaper than today's rig) is worth
building when small-tier experiments start in earnest.

## Canary clients (continuous per-user measurement)

Aggregate throughput hides the thing customers actually feel: *my* sync was slow. So the rig runs
**canaries** — a small number of always-on clients (one per tier/region/config) that execute a
fixed, tiny operation set on a schedule (status, small sync, small commit+push, metadata read) and
emit per-operation timings to the results bucket like any other client.

- Fixed and cheap by design: the canary's own load must never perturb the measurement.
- Runs *during* every experiment, so each result carries "what a single user experienced while this
  was happening" alongside the aggregate numbers — this is what turns a throughput chart into a
  latency SLO recommendation.
- Also the rig's liveness check between experiments: a canary failing is how we notice the backbone
  broke without waiting for a run to fail.
- Same JSONL schema as workload clients, tagged `role=canary`, so dashboards can overlay them.

## Candidate instance matrix

All server-side instances need NVMe instance store. Available in us-east-2,
smallest-first — `.medium` is the real floor at 1 vCPU / 59 GB NVMe:

| Family | vCPU:mem | Sizes with instance store | Use |
|---|---|---|---|
| `c8gd` / `c9gd` | 1:2 | medium (59 GB) → 2xlarge (474 GB) and up | compute-leaning edge pods; current default `c8gd.xlarge` |
| `m9gd` | 1:4 | medium (59 GB) → up | balanced; write tier candidates |
| `r8gd` | 1:8 | medium (59 GB) → up | memory-heavy metadata/lock paths |

The `.medium` sizes matter beyond curiosity: they set the **cost floor** for a small-team
deployment, and experiment 02 tests whether a 1 vCPU pod is actually viable or whether QUIC/TLS
work starves at that size.

## Fleet node constraints

- **Graviton3 or newer required.** The only published aarch64 lore binary is the `neoverse-512tvb`
  build; on Graviton2 (`t4g`) every invocation dies with `Illegal instruction (core dumped)`. Default
  client type is `c7gd.2xlarge` (`rig/fleet/main.tf`).
- **Ubuntu, not Amazon Linux.** The release binaries need GLIBC 2.39; AL2023 ships 2.34.
- **Client I/O and RAM distort clone measurements at small sizes.** A 725 MiB clone measured
  271 MB/s — above gp3's 125 MB/s baseline — because page cache absorbed the writes, and a warm-pod
  clone came out *slower* than a cold one. For cache experiments: raise EBS throughput or use
  instance-store clients, use corpora well beyond node RAM, and read cache warmth from pod-side
  metrics rather than client wall time.
- **Client CPU caps write throughput**: commit sustained ~170 MB/s on 2 vCPUs (BLAKE3 + FastCDC +
  QUIC). Sweep client size in experiment 02 before treating that as a server number.
- **DNS caching is mandatory on every node**: high connection counts
  can push DNS traffic past the VPC resolver's hard cap of **1024 packets/sec per ENI** (Route 53
  Resolver limit), which surfaces as mysterious timeouts, not as a nameable error. Fleet nodes pin
  systemd-resolved caching explicitly (Ubuntu caches by default; the config makes it verifiable —
  `resolvectl statistics`). Edge pod hosts are AL2023, which does **not** cache by default —
  userdata installs systemd-resolved (the pod container shares it via `--network host`). The write tier's ECS tasks (`awsvpc` mode) bypass host caching and talk
  straight to the VPC resolver — unresolved; watch for it under fleet load. Detection on any
  instance: `ethtool -S <eni> | grep linklocal_allowance_exceeded` counts packets dropped at the
  cap — worth adding to the canary checks. Not yet a problem at Stack O Bot scale (single node:
  145 total lookups); expect it to matter with large repos × many parallel connections.

## Terraform layout & state

```
rig/            # long-lived shared stacks: backbone, auth, ecr, observability, fleet/<region>
experiments/    # per-experiment throwaway stacks, one dir per experiment
```

Each stack: local state (gitignored), `terraform.tfvars.example` committed, real tfvars never committed (CIDRs, account-specifics). Every resource tagged `lore-bench-experiment = <name>`.

## Rough steady-state cost (us-east-2, estimates)

2× c8gd.xlarge edge (~$0.39/h) + c8gd.2xlarge write tier (~$0.39/h) + NAT (~$0.05/h) + m8g.2xlarge orchestrator (~$0.36/h, stop when idle; the size the rig was built on, yours may differ) + EIPs/CloudFront/S3 noise ≈ **~$21/day** (about $0.85/h) for the backbone and **~$29/day** with the orchestrator running. Fleet costs are per-run: the three-node fleet the reference cell uses (one c7gd.2xlarge + two c7gd.large) is about $0.59/h; the designed 120-client fleet (120 × t3.medium) would be ≈ $5/h, spot less, plus cross-region/internet egress. Destroy the backbone between work sessions until pre-warming/cache experiments need continuity.

## Account constraint: VPC Block Public Access

The AWS account used for this rig has **VPC Block Public Access enabled account-wide in us-east-2** (`block-ingress` mode, `ManagedBy: account`). In this mode instances cannot use the IGW directly in either direction (egress only via NAT/EO-IGW), which breaks both an orchestrator in the default VPC (its Systems Manager egress) and the rig's public edge pod design. Resolution: keep the guardrail, add **per-VPC `allow-bidirectional` exclusions** — the default VPC has one; **the rig VPC needs its own exclusion when the backbone deploys** (a terraform `aws_vpc_block_public_access_exclusion` resource in the wrapper). Check the other fleet regions for the same setting before deploying there. Security groups remain the actual exposure control (`allowed_ingress_cidrs`).

## Pre-deploy checklist / open items

1. **Operator CIDR** — needed for `allowed_ingress_cidrs` at first apply (provided at runtime, not committed).
2. **TLS SAN check** — edge pod userdata regenerates the self-signed cert with an IP SAN from instance metadata; verify it includes the **public** IP (it likely uses the private one) or clients outside will fail TLS. May need a small userdata patch in our wrapper. First-deploy validation item.
3. **JWKS reachability** — server fetches the JWK endpoint at startup via NAT egress; validate before pointing the module at it.
4. **Image build** — first `docker build` of loreserver from the submodule; confirm the pinned commit builds clean for linux/arm64.
5. **Budgets** — create the AWS Budgets alarm before the first apply.
6. Fleet-region egress IPs aren't known until fleet VPCs exist — either apply fleet VPCs first and feed their IPs into `allowed_ingress_cidrs`, or gate initial testing on the operator CIDR only.

Architecture: [`../diagrams/00-test-rig.png`](../diagrams/00-test-rig.png). The diagram shows the
design, not the tree as built: it has external authentication on, `t3.medium` clients and
cost-report collection (see the note at the top of this page).
