# sample-lore-bench

> To set up, deploy and run the rig, follow [`README-AGENTS.md`](README-AGENTS.md). This file holds the working conventions.

Benchmarking and scaling guidance for [Lore](https://github.com/EpicGames/lore) — Epic Games' open source version control system for large binary game assets — deployed on AWS. This repo holds infrastructure experiments and test harnesses whose results drive sizing recommendations for a variety of customer types (small indie teams through large global studios).

## Questions this project exists to answer

1. **Initial sizing** — What is a good starting deployment (instance type, edge pod count, cache size) for a given team size and asset profile, and what does it cost?
2. **Edge pod scaling** — How does throughput/latency scale as edge pods are added, and what signals should trigger scale-out?
3. **Multi-region** — How and when should a deployment go multi-region to support globally distributed teams?

Every experiment should tie back to one of these questions. Results should be reproducible: record the terraform inputs, instance types, dataset shape, client workload, and region(s) alongside any numbers. A result is identified by the Lore version it measured and the version of this repository ([`VERSION`](VERSION)) that measured it — never by a date.

Concrete experiment designs live in [`docs/experiments/`](docs/experiments/README.md): fragment size sweep, instance/cache sizing, metadata store alternatives, migration shapes, multitenancy, edge pod pre-warming, on-prem (hybrid) edge pods, spot edge pods + FSxN FlexClone, access heatmaps, and CI/CD integration. Shared customer tiers, traffic models, and data sources are defined in [`docs/experiments/workload-profiles.md`](docs/experiments/workload-profiles.md) — all load generation derives from there. Read the relevant design doc before touching an experiment's harness or infra. AWS access is via a named CLI profile (parameterized, never hardcoded).

## Repository layout

- `lore/` — **git submodule**: the Lore source (Rust). Reference only — read it to understand server behavior, protocols, and configuration; never modify it here.
  - `docs/explanation/system-design.md` — the conceptual spine (architecture, chunking, storage protocol, backend scalability).
  - `docs/reference/lore-server-config.md` — server configuration reference.
  - `lore-server/`, `lore-aws/`, `lore-storage/` — crates most relevant to deployment behavior.
- `cloud-game-development-toolkit/` — **git submodule**: AWS Cloud Game Development Toolkit. Our starting point is `modules/unreal/lore/`, a Terraform module for Lore on AWS. Also reference only — copy or wrap it in our own experiment configs rather than editing in place.
- `rig/` — the rig's Terraform stacks, build scripts and the experiment harnesses (`rig/experiments/`). Keep experiments self-contained and destroyable.
- `docs/experiments/` — experiment designs. `docs/results/lore-<version>/` — results documents, one folder per Lore release measured ([index](docs/results/README.md)). `docs/diagrams/` — architecture diagrams.
- `VERSION` — the version of this repository.

Submodules: after cloning, run `git submodule update --init`. When bumping a submodule pin, note why in the commit message — module behavior changes can invalidate benchmark comparability.

## Lore architecture crib sheet

What matters for sizing (see `lore/docs/explanation/system-design.md` for depth):

- Content-addressed immutable store keyed by BLAKE3; large files are chunked (FastCDC or fixed-size), so edits to multi-GB files transfer only changed chunks. Fragment sizes are compile-time constants in `lore-base/src/types/mod.rs` (expected 64 KiB, max 256 KiB) — changing them means patched builds.
- One fragment = one S3 object, keyed by the flat hex hash — a uniformly distributed keyspace (relevant to S3 prefix partitioning).
- Mutable state (branch pointers, name lookups) lives in a separate small key-value store.
- On AWS (per the CGDT module): **S3 holds fragments, DynamoDB holds metadata** — the durable backend. **Edge pods** are ECS-on-EC2 nodes with NVMe instance-store caches; clients connect to edge pods (`lores://<edge_pod_ip>:41337/<repo>`) for clone/push.
- Clients fetch lazily and hold only what they use — client-side workload shape (sparse checkouts, big binary churn) strongly affects edge pod cache behavior.

## The Terraform module (`cloud-game-development-toolkit/modules/unreal/lore/`)

Submodules: `vpc`, `compute`, `storage`, `auth`, `edge-pod`. Examples, in increasing complexity:

| Example | Contents |
|---|---|
| `examples/minimal` | Backend only (S3 + DynamoDB), no edge pods — dev/test |
| `examples/default` | 2 edge pods + durable backend — our baseline starting point |
| `examples/cognito` | + Cognito auth, X-Ray tracing, deletion protection |
| `examples/external-auth` | + external IdP |

Key sizing knobs (see `variables.tf` for the full list):

- `instance_type` — EC2 type for the ECS capacity provider; NVMe instance store is expected (`require_instance_store`).
- `cache_max_size_bytes` — edge pod NVMe cache; `0` auto-sizes to 80% of instance store.
- `container_memory_reservation` — auto-sizes from instance type when null.
- `asg_min_size` / `asg_max_size` / `asg_desired_size` — edge pod fleet; defaults derive from `environment` (dev/staging/prod ternaries in `locals.tf`).
- `intelligent_tiering_*` — S3 fragment lifecycle, relevant to cost modeling.
- Module has `tests/*.tftest.hcl` (including `09_edge_pods.tftest.hcl`) — useful to read for intended behavior.

## Working conventions

- **Cost discipline**: experiments run real infrastructure. Tag everything with the experiment name, prefer `environment = "dev"` defaults, and tear down (`terraform destroy`) when a run completes. Use `enable_force_destroy = true` and `enable_deletion_protection = false` only in throwaway test stacks. Estimate cost before applying anything larger than the default example.
- **Security**: `allowed_ingress_cidrs` has no default on purpose — never open it to `0.0.0.0/0`; use your own IP or a bastion range. Don't commit `*.tfvars` containing account IDs, CIDRs, or secrets; commit `terraform.tfvars.example` files instead. Secrets (TLS certs, HMAC keys) belong in Secrets Manager ARNs, never in code.
- **Both ingest paths, always**: small customers are expected to skip edge pods entirely (cost) and point clients straight at the write tier — so every performance experiment measures **direct-to-write-tier alongside the edge pod path**. A result that only exists for the pod path doesn't cover the small tier.
- **Benchmark hygiene**: one variable per experiment where possible. Warm vs. cold cache is a controlled condition, not noise — record it. Pin AMIs (`ami_id`) and container image tags within an experiment series so runs are comparable.
- **Stable releases only**: server images and clients are built from pinned lore **stable release tags** (the pin is v0.10.1, commit `95a9a834f184`), never nightlies or arbitrary commits — client/server wire compatibility is not guaranteed between pre-1.0 nightlies, and results must be attributable to a version customers can run. Bumping the pin = a new experiment series, with its own results folder. **Exception**: specific upstream commits may be cherry-picked onto the pin when a documented defect blocks benchmarking — keep each as an unmodified `git format-patch` export in [`rig/patches/`](rig/patches/README.md) with its rationale, and tag such images with a suffix (e.g. `v0.8.6-cas1`; unpatched builds are `-stock`) so every run records exactly what it ran.
- **Client workflow**: for a working copy cloned from a remote, **`commit` is where fragments are uploaded** (measured on v0.8.6: 76 MB left in the local store after committing a 1.7 GB tree, all fragments already in S3), and **`push` advances the branch pointer** — without a push the branch never moves and clones come back empty. Time both phases separately and attribute upload throughput to commit.
- **Plain `sync` for every measured sync — never `--reset`**: `lore revision sync --reset` is the repair verb for a working copy believed corrupt — it diffs the whole working tree against the target revision and re-materializes it — so it does not represent a routine "get me the latest" sync. The only sanctioned use is the `.~loretemp` repair recipe in the README. The v0.8.6 results ran their sync storms with `--reset` and say so: cite them for pod delivery under load, never for what a routine sync costs.
- **Adversarial results review, required**: no experiment's results document is final until it has passed a full adversarial multi-agent ("ultracode") review — independent reviewers who (a) re-derive the headline numbers from the raw run data (written to `docs/results/data/`, which is gitignored — raw data is not published in this repository), (b) check every claim in the doc against the evidence actually cited for it, (c) attack the methodology (controls, confounds, n, extrapolations, unit/GB-vs-GiB arithmetic), and (d) audit the limitations section for what's missing — with each finding adversarially verified before a correction lands. Only the reviewed doc gets cited or shared; each results document states its status (`reviewed` or `not reviewed`) in its header line.
- **Results are keyed by version, never by date**: the tests are meant to be repeated, so what identifies a result is *which version of this repository measured which version of Lore*. Results documents live in `docs/results/lore-<version>/`, are named for what they measure, and open with one line giving the Lore version and commit, the sample-lore-bench version (`VERSION`), the review status, and links to the design and the harness. Write conditions and measurements, not a diary: no calendar dates, clock times, run-by-run narrative or correction notices in results docs, design docs, script comments or file names. When a finding turns out wrong, fix the text and delete the wrong claim. Raise `VERSION` when a harness change would alter what a re-run measures.
- **State**: keep Terraform state per-experiment and out of git.
- **Region on every AWS CLI call**: pass `--region us-east-2` (or export `AWS_REGION`) explicitly. AWS CLI v2 prefers `AWS_REGION` over `AWS_DEFAULT_REGION`, so a shell that carries another region reads an empty one. Regional "not found" answers for resources that should exist mean *check the region first*.
- **Diagrams tell the story**: every experiment maintains an architecture diagram in `docs/diagrams/`, created and updated with the `deploy-on-aws:aws-architecture-diagram` skill. Keep both the editable `.drawio` source and a 2× `.png` export (draw.io desktop CLI at `/Applications/draw.io.app/Contents/MacOS/draw.io`), named after the experiment (e.g., `08-spot-flexclone.drawio`). Create or update the diagram when an experiment's infrastructure is designed or changes — before the run, not after — and reference the PNG from the experiment doc. `baseline-default.drawio` shows the shared `examples/default` starting point. Visually verify every export by reading the PNG back.
