# Stack O Bot baseline — Lore v0.8.6

> **Lore** v0.8.6 (`4fa9870b86ef`) + upstream DynamoDB CAS fix · **sample-lore-bench** 1.0.0 · **Status**: not reviewed · **Design**: [00 — shared test rig](../../experiments/00-test-rig.md)

Single-client measurements of the Stack O Bot sample project on the reference deployment: what
the dataset contains, what Lore stores for it, import and clone timings, the edge pod path against
direct-to-write-tier, client CPU scaling, and what `commit` and `push` each do. Two trees are
measured: the **full extracted project** (what the zip contains) and the **versioned tree** (what
a studio would actually commit).

The [fragment size sweep](fragment-size-sweep.md) and the
[instance and cache sizing](instance-cache-sizing.md) results measure the same deployment with
more controls; where they overlap with this document, use them. Results on Lore v0.10.1:
[`reference-configuration.md`](../lore-v0.10.1/reference-configuration.md).

## Setup

| | |
|---|---|
| Lore | v0.8.6 (`4fa9870b86ef`) + the upstream DynamoDB CAS fix, upstream commit `2f780ca` (see [`rig/patches/README.md`](../../../rig/patches/README.md)) → image `loreserver:4fa9870b86ef-cas1` |
| Server | 2× `c8gd.xlarge` edge pods, `c8gd.2xlarge` write tier, S3 + DynamoDB, `auth_mode=none` |
| Path | client → edge pod **private IP** (in-VPC), `lores://` QUIC :41337; the path comparison adds client → write tier directly |
| Client, 2 vCPU (full-tree import, cross-repository import) | `lore 0.8.6+373` release build, `c7g.large` (2 vCPU / 4 GB), Ubuntu 24.04, 100 GB gp3 |
| Client, 8 vCPU (every other measurement) | `c7gd.2xlarge`, data path on NVMe instance store, root volume fully pre-read at boot to eliminate AMI snapshot lazy-loading; client page cache dropped (`sync; drop_caches=3`) before every clone trial |
| Dataset | `s3://lore-bench-datasets-…/stack-o-bot/StackOBot-UE57.zip` (UE 5.7, 1.45 GiB zipped) |
| Raw results | in the results bucket (`s3://lore-bench-results-…/smoke-001/sob-baseline-001-client-1.json` for the full-tree import); not part of the repository |

## What is in the dataset

Extracted: **2,160 files / 1,753,786,695 B (1.63 GiB)**. But 55% of that is not project content:

| Path | Bytes | Would a studio version it? |
|---|---|---|
| `DerivedDataCache/Compressed.ddp` | 606,783,572 | **No** — derived cache |
| `Content/FirstGameInUE5_Source.zip` | 282,740,320 | No — an archive inside Content |
| `Intermediate/CachedAssetRegistry_0.bin` | 83,846,401 | **No** — build intermediate |
| `Content/**` (1,930 `.uasset`, 32 `.umap`) | 760,559,191 | **Yes** |

Size distribution (full tree): `<4K` 373 · `4K–64K` 1,366 · `64K–256K` 179 · `256K–1M` 161 ·
`1M–16M` 70 · `>16M` 11. Largest single asset is a 149 MB `.uasset` (rock mesh), so the tail is
long — relevant to fragment-size choices in experiment 01.

The **versioned tree** is `Content` (minus the embedded zip) + `Config` + the `.uproject`:
**1,970 files / 760,559,191 B (725.4 MiB)**.

## Storage

Measured as S3/DynamoDB deltas around each import. The versioned tree was imported into a
**pristine backend** (recycled bucket + tables).

| Metric | Full extracted tree | Versioned tree |
|---|---|---|
| Source | 2,160 files / 1,753,786,695 B | 1,970 files / 760,559,191 B |
| Fragments created | **21,149** (S3 objects 456 → 21,605) | **10,173** |
| Bytes stored | **1,557,043,672** (S3 33,576,116 → 1,590,619,788) | **673,513,972** |
| Storage vs source | **88.8%** (11.2% saved by dedup + compression) | **88.6%** (11.4% saved) |
| Mean fragment size | **73,608 B (71.9 KiB)** | **66,206 B (64.6 KiB)** — right on the 64 KiB FastCDC target |
| Fragments per file | 9.8 | 5.2 |
| DynamoDB rows added | fragment-state **+21,205**, metadata **+21,149** | 10,200 state + 10,173 metadata |

Three things to take from this table.

**Both trees save about 11%, and the incompressible files are not the reason.** The full tree's
DDC pack and embedded zip are already compressed, but pure `.uasset` content comes out at the same
saving. UE assets are already-compressed containers; Lore's zstd pass finds little. Dedup within a
single fresh import is minimal, as expected.

**Two DynamoDB rows per fragment** at this version, on both trees, so metadata writes are a cost
line beside the S3 PUTs. The fragment size sweep prices it (§2 there).

**Synthetic-corpus calibration targets**: **~64.6 KiB mean fragment, ~5.2 fragments per file,
~0.89 stored-bytes ratio** for uasset-like payloads.

### Cross-repository dedup

The versioned tree was also imported into a *separate repository* on the backend that already
held the full tree. S3 grew by **24 objects / 250,087 bytes**: the content was already stored, so
**cross-repository dedup was essentially total** — only new revision/tree metadata was written.

Content-addressing dedups across repositories, hard: 725 MiB of content for 250 KB of new
objects. This is empirical support for experiment 05's cross-tenant dedup hypothesis: tenants
sharing engine/project content pay for it once. It's also a **benchmark-hygiene trap** — any
storage measurement on a shared backend measures dedup, not storage. Experiment 01's "fresh bucket
and tables per sweep point" is mandatory, not tidiness.

## Import

Phase timings (seconds):

| Import | download | extract | repo+clone | copy in | dirty | stage | **commit** | **push** |
|---|---|---|---|---|---|---|---|---|
| Full tree, 2 vCPU client | 8.77 | 13.01 | 2.14 | 11.09 | 0.28 | 0.16 | **10.38** | **0.39** |
| Versioned tree, 2 vCPU client, content already on the backend | — | — | — | — | 0.40 | 0.12 | 4.24 | 0.24 |
| Versioned tree, 8 vCPU client, pristine backend | — | — | — | — | 0.26 | 0.05 | **2.48 (292.8 MB/s)** | 0.15 |

The zip → extract → `cp -a` path is this harness's import shape, not necessarily a studio's.
Extract and copy-in cost 24 s of the full-tree import's 57 s wall time and have nothing to do with
Lore.

## Clone

Versioned tree, 8 vCPU client, page cache dropped before each trial, wall time to instance store:

| Trial | Seconds |
|---|---|
| pod 2, **pod cache cold** (fetches all 675 MB from S3 during clone) | **2.47** |
| pod 2, pod warm — trial 1 / 2 | 1.94 / 2.03 |
| pod 1, pod warm (warmed by the commit) — trial 1 / 2 | 1.73 / 1.89 |

Warm is ~20–25% faster than cold, and consistent across trials. The modest cold penalty (~0.5 s
on 725 MiB) shows the pod pipelines S3 fetches well. Warm clone ≈ **373 MB/s** client-observed.

**Edge pods cache on the write path.** Pod 1's cache grew 16 KB → **675,746,426 B during the
commit** (pod 2 untouched, then grew to the same size during its first clone). So a committed
project is immediately warm on the pod that received it — relevant to experiments 06/09 (a busy
studio's pod may need little pre-warming for its own recent work) and to 02 (cache loss costs
re-fetch of *recently written* content too). For sizing: pod cache ≈ stored bytes (675 MB for this
project), not source bytes.

## Edge pod path versus direct to the write tier

Small customers are expected to skip edge pods (cost), which is why every performance run measures
both ingest paths (CLAUDE.md). Client and method as for the clone measurements above; **each
import trial used a unique corpus** (whole-tree XOR with a per-trial byte — identical
sizes/structure, all-new content) so backend dedup could not flatter later trials. Trials
alternated between paths.

Imports (725 MiB versioned tree, n=3 per path):

| Path | commit seconds | mean | MB/s | push mean |
|---|---|---|---|---|
| via edge pod | 2.533 / 2.442 / 2.434 | **2.470** | 294 | 0.171 |
| direct to write tier | 2.304 / 2.266 / 2.266 | **2.279** | 318 | 0.148 |

**Edge hop ≈ 8% on commit, ~15% on push** (23 ms absolute). Variance is tight on both paths.

Clones (client page cache dropped per trial, n=2 per cell):

| Cell | seconds |
|---|---|
| direct from write tier (its local tier warm) | 1.776 / 1.767 |
| from pod, pod warm | 1.786 / 1.704 |
| direct from write tier, of pod-imported content | 1.714 / 1.734 |
| from pod, pod **cold** for this content | **2.034**, then 1.722 |

Warm-source reads are indistinguishable across paths (~1.7–1.8 s). The single cold-pod trial
(2.03 s, refilling from the write tier's local tier) is faster than the S3-cold case in the clone
table above (2.47 s), i.e. pod refill from the write tier is cheaper than from S3.

**Interpretation for the small tier.** For a single in-region client, **direct-to-write-tier
concedes nothing** — it is slightly faster on writes because the hop disappears. Edge pods must
therefore justify themselves via fan-out (N clients amortizing one cache), geographic placement,
and shielding the write tier under concurrent load — which makes experiment 02's A2 crossover a
**concurrency** question, not a per-operation-latency one. This holds at this corpus size; at
105 GB and 64 KiB fragments the direct-path import did not complete (fragment size sweep, §6a).

Caveats: one client, in-VPC (~sub-ms RTT), write tier local tier warm in most cells, one corpus
shape, `c8gd.2xlarge` write tier (larger than a real small-tier box — the .medium sweep in
experiment 02 covers that). WAN clients (the actual small-studio case) add RTT that may change the
picture; remote-Region fleets (designed, not built) would measure that.

## Client CPU scaling

**Client CPU, not the network, set the write rate.** On 2 vCPUs commit sustained ~169 MB/s (full
tree) and ~179 MB/s (versioned tree) — BLAKE3 + FastCDC + QUIC/TLS on the client. On 8 vCPUs the
versioned tree committed in 2.48 s (292.8 MB/s). Commit throughput went 170 → 293 MB/s moving from
2 to 8 vCPUs, confirming client CPU as the write-path ceiling. Where it stops scaling was not
measured; a real artist workstation has far more CPU than a `c7g.large`.

## Commit versus push

**`commit` uploads; `push` only moves the branch pointer.** The working copy's local store held
just 76 MB after committing the 1.7 GB full tree, and push took 0.39 s while all 21,149 fragments
were already in S3. For a working copy cloned from a remote, the fragment transfer happens during
`commit`. Harnesses must time both phases, and "commit" is the phase to attribute upload
throughput to.

## Limitations — read before quoting

1. **Not reviewed, and mostly single trials.** The storage figures, the full-tree import and the
   8 vCPU import are n=1; clone cells are n=1–2; only the path comparison's imports are n=3. These
   are one-shot numbers, not a distribution.
2. **One client, in-VPC, one corpus shape.** See the caveats under the path comparison.
3. **The import shape is the harness's.** Zip → extract → `cp -a` is not necessarily how a studio
   imports; only the dirty, stage, commit and push phases are Lore.

## Harness lessons (encoded in the scripts)

- `lore repository create` writes a `.lore` marker into cwd — a reused create directory makes every
  later create fail with "Repository already exist in path". One directory per trial.
- Validate every phase and every clone (file count) and reject sub-second "commits" of a 725 MiB
  tree: a failed commit returns in about 5 ms and otherwise looks like data.
- Fleet nodes: gate on `/var/log/lore-bench-ready`, not SSM registration — SSM comes online before
  cloud-init finishes.
- Cache warmth cannot be read from client wall time when the client writes to an EBS volume: page
  cache and write-back dominate, and a warm clone can time slower than a cold one. Use
  instance-store clients (or raise client EBS throughput), drop the client page cache before every
  clone, use a corpus well beyond node RAM, and judge warmth from **pod-side** cache metrics.
- Measure storage on a fresh bucket and tables. On a backend that already holds the content, the
  measurement is of dedup.
