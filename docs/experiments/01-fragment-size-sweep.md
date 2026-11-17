# 01 — S3 fragment size sweep

> **Results** (measured on Lore v0.8.6) — curves and the per-workload recommendation:
> [`docs/results/lore-v0.8.6/fragment-size-sweep.md`](../results/lore-v0.8.6/fragment-size-sweep.md).
> Short version: fragment size is a **cost** knob, not a performance knob. Request cost per TiB
> falls 4.2× (game content) to 14.9× (media) from 64 KiB to 1 MiB; stored bytes and clone times are
> flat within 1% and 8% respectively; churn upload cost rises 1.6–6×. The default wins only the
> bytes-per-edit axis, worth single dollars a month in the priced scenarios (results §7); the
> monthly-TCO minimum is 128–256 KiB for game content, ≥512 KiB for media. Harness:
> [`rig/experiments/01-fragment-sweep/`](../../rig/experiments/01-fragment-sweep/README.md).
> The prediction below was **half falsified** — see "The prediction, judged" in the results doc.

## Corpora

Run the sweep against **both** measured shapes — they sit at opposite ends of the file-size axis and
the fragment-size trade-off is a function of exactly that (see
[workload-profiles.md](workload-profiles.md) for the measured breakdowns):

- **Stack O Bot** — ~2,000 files averaging 380 KiB, already-compressed containers; measured 5.2
  fragments/file at the 64 KiB default, so per-file overhead dominates.
- **meridian-finishing** — ~1,850 files averaging 57 MB, raw uncompressed media; a single UHD frame
  is 47.5 MiB, i.e. **~760 fragments per file** at the default. This is where S3 request cost and
  DynamoDB row count per operation get punishing, and where larger fragments should pay off most.

The prediction worth falsifying: fragment size barely matters for the small-file game corpus but
strongly changes cost and throughput for the media corpus — in which case the recommendation is
workload-dependent, not global, and Lore's 64 KiB default is right for the case it was chosen for.

## Question

Lore defaults to small fragments (64 KiB expected size) for performance — finer dedup, finer partial reads, more transfer parallelism. We assume smaller fragments drive up S3 API costs (more PUTs/GETs per byte) and DynamoDB item counts. Sweep fragment size across **64k / 128k / 256k / 512k / 1M** for cost and performance against real game asset sets.

## What the code says (verified)

- Fragment sizes are **compile-time constants**, not config:
  - `lore/lore-base/src/types/mod.rs:44` — `FRAGMENT_SIZE_EXPECTED = 64 * 1024` (FastCDC target)
  - `lore/lore-base/src/types/mod.rs:47` — `FRAGMENT_SIZE_THRESHOLD = 256 * 1024` (max fragment; files at or below this aren't fragmented)
  - `lore/lore-storage/src/concurrency.rs:12` — `FRAGMENT_SIZE_MINIMUM = 32 * 1024`
  - The chunker window is `2 * FRAGMENT_SIZE_THRESHOLD` (`lore/lore-storage/src/chunker.rs`).
- The fragment invariant `0 < size_payload <= FRAGMENT_SIZE_THRESHOLD` is validated (`lore-base/src/types/mod.rs:316`), so the sweep requires **patched builds of both client and server** with all three constants scaled consistently. Chunk boundaries are set at write time, so each sweep point needs a fresh import — you can't re-chunk in place.
- **One fragment = one S3 object**, keyed by the flat hex BLAKE3 hash (`lore/lore-aws/src/store/immutable_store.rs:1271`).
- **About two DynamoDB write units per fragment, on both measured versions.** On v0.8.6 each fragment wrote **one state row and one metadata row**. From v0.9.0 the fragment metadata travels on the S3 object (`x-amz-meta-lore-fragment`, per the v0.9.0 release notes; see also the `FragmentStateEntry` comment in `immutable_store.rs`), which suggests one write per fragment — but full-corpus imports on v0.10.1 still measured **~2 write units per fragment**: one association row in the fragments table plus one state row in the former metadata table ([v0.10.1 results](../results/lore-v0.10.1/reference-configuration.md), §3). `DDB_ROWS_PER_FRAGMENT = 2` in `rig/experiments/01-fragment-sweep/analyze.py` holds for both. Re-measure when the pin moves — this is a major cost line.

## Why cost should move (motivating estimates, us-east-1)

For a dataset of size D with average fragment size F, object count ≈ D/F. Per 1 TiB imported:

| Avg fragment | Objects | Import PUTs (~$0.005/1k) | Full-clone GETs (~$0.0004/1k) | DDB writes (~$0.625/M) |
|---|---|---|---|---|
| 64 KiB | ~16.8M | ~$84 | ~$6.7 | ~$10.5 |
| 256 KiB | ~4.2M | ~$21 | ~$1.7 | ~$2.6 |
| 1 MiB | ~1.05M | ~$5 | ~$0.4 | ~$0.7 |

Second-order effect: **S3 Intelligent-Tiering ignores objects under 128 KB** (never auto-tiered, no monitoring fee) — at 64 KiB expected size the module's `intelligent_tiering_*` lifecycle is largely a no-op, while at ≥256 KiB monitoring fees (~$0.0025/1k objects/mo) apply but archive tiering starts working. The cost model must capture this interaction, not just request counts.

The performance side is what the default is betting on: dedup ratio on edited binaries, byte-range read amplification for sparse checkouts, and request parallelism. That's what the sweep measures rather than assumes.

## Measured anchors (stock 64 KiB build, Lore v0.8.6)

Clean-backend measurement ([baseline results](../results/lore-v0.8.6/stackobot-baseline.md)):
Stack O Bot's versioned tree (1,970 files / 725 MiB, ~pure `.uasset`) produced **10,173 fragments,
66.2 KiB mean** (on-target for 64 KiB FastCDC), 5.2 fragments/file, stored bytes **88.6% of
source**, and **two DynamoDB rows per fragment** at v0.8.6. Extrapolated to 1 TB: ~16M fragments →
~16M S3 PUTs **plus ~32M DynamoDB writes** — metadata write volume belongs in the cost model
alongside PUTs. Note `.uasset` content is already compressed: Lore's compression finds only ~11%,
so fragment-size effects on *transfer* and *request counts* will dominate this corpus, not
compression interplay.

## Design

**Build matrix**: 5 patched Lore builds (client + server images) with `(MINIMUM, EXPECTED, THRESHOLD)` scaled proportionally from stock ratios — e.g. 64k point = stock `(32k, 64k, 256k)`, 1M point = `(512k, 1M, 4M)`. Grep for other uses of these constants before patching; record the patch as a diff per sweep point. Decide and document whether THRESHOLD scales 4× EXPECTED (stock ratio) or is held at some multiple — it changes the "small files aren't fragmented" cutoff, which matters for game content with many mid-size assets.

**Fixed conditions**: `examples/default` deployment (2 edge pods), same instance type, same region, pinned AMI and base image, cold DynamoDB/S3 per run (fresh bucket/tables per sweep point — also isolates run tagging for CUR).

**Workloads per sweep point** (run in order, each timed):
1. **Initial import** — full check-in of the example game.
2. **Incremental churn** — scripted edits touching a realistic fraction of large binaries (e.g. re-export N textures/meshes), commit. Measures dedup granularity: bytes uploaded / bytes changed.
3. **Cold full clone** — new client, edge pod cache dropped.
4. **Warm full clone** — same, cache hot.
5. **Sparse sync** — partial working copy pull, measures read amplification.

**Metrics**: wall time and client throughput per workload; S3 request counts and 503 rates (S3 request metrics + CUR); DynamoDB consumed WRU/RRU; total bytes stored after import and after churn (dedup efficiency); observed fragment size *distribution* (FastCDC yields a distribution around EXPECTED, not a constant — pull from S3 inventory); cost per workload from tagged CUR.

**Output**: cost/perf curves per workload; a recommendation of fragment size per customer profile (churn-heavy vs clone-heavy), and a quantified upstream note on what 64k costs vs buys.

## Open questions / blockers

- Example game asset set — a shipping studio project would be ideal but none is available. Until then, a synthetic corpus (mix of large textures/audio + many small assets, with scripted binary-preserving edits) can validate the harness.
- Confirm client and server must share the threshold (wire-protocol validation) — if the server rejects oversized payloads independently, mixed-version tests are meaningless.
- Lore is pre-1.0; constants may move or become configurable. Check upstream before building the patch set — a config knob would remove the custom-build requirement entirely (worth an upstream ask).
