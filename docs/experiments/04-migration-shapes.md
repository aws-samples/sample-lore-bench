# 04 — Migration shapes: importing a large repo into a fresh account/bucket

## Question

What is the right shape for migrating a studio onto Lore in a new account/bucket? Known constraints going in:

- **S3**: a fresh bucket starts with baseline request capacity (~3,500 PUT / 5,500 GET per second per partitioned prefix) and repartitions reactively under sustained load, throwing `503 SlowDown` in the meantime. For a planned high-rate migration, AWS Support can help prepare the bucket ahead of time.
- **DynamoDB**: on-demand tables start with limited burst headroom, and a big initial check-in can throttle before adaptive capacity catches up — tables need pre-warming. See the measured guidance below for when and how much.

## What the code says (verified)

- S3 keys are the **flat hex BLAKE3 hash** of the fragment (`lore/lore-aws/src/store/immutable_store.rs:1271`) — no directory prefixes. Keys are uniformly distributed across the hex keyspace, so *every* import spreads load evenly across key prefixes — there's no hot prefix to blame; the ceiling is aggregate bucket capacity.
- Per fragment imported: ~1 S3 PUT + ~1 DynamoDB write to `fragments` (state row), plus lock and branch-pointer traffic. At the stock 64 KiB expected fragment size, a 1 TiB import is ~16.8M objects — at even 2,000 PUT/s sustained that's ~2.3 hours of load well above a fresh bucket's baseline. Fragment size (experiment 01) directly changes migration pressure.
- The module's DynamoDB tables are all `PAY_PER_REQUEST` with **no warm-throughput configuration** (`modules/storage/dynamodb.tf`). Terraform's `aws_dynamodb_table` supports `warm_throughput` — a candidate module improvement.

## DynamoDB pre-warming: measured guidance

**Mechanics** (AWS docs, `warm-throughput` developer guide): every new on-demand table starts with
warm throughput of **4,000 write units/s and 12,000 read units/s** — sustained traffic up to those
levels is served instantly, and DynamoDB adjusts upward as usage grows (throttling appears when
instantaneous demand jumps well past what the table has historically seen). Pre-warming = raising
the warm throughput value (`aws dynamodb update-table --warm-throughput ...` or the terraform
`warm_throughput` block). You are charged for the pre-warm requests themselves, the value **cannot
be decreased afterward**, and completion time scales with the target — so it's a deliberate,
sized-per-migration action, not a default.

**Demand model** (measured, Stack O Bot baseline): each committed fragment writes one row to
`fragments` *and* one to `fragment-metadata` — the two tables consume identically (peak minute:
61,381 WCU on each). At the 66 KiB measured mean fragment:

> per-table writes/s ≈ **15 × aggregate ingest MB/s**  (and the same shape for reads on clone)

**Where the line is:** the 4,000 WCU/s fresh-table default absorbs ~**270 MB/s sustained aggregate
ingest**. Everything below that — all of today's runs, including 290 MB/s single-client bursts of
2.5 s (instantaneous ~4.2k writes/s, absorbed by burst) — produced **zero throttle events** on all
four tables. Small- and medium-tier daily traffic needs no pre-warming at all. It becomes a real
problem exactly where this experiment lives: an initial migration with ≥2 fast parallel clients
(2 × 300 MB/s → ~9k writes/s per table) sustained for minutes on a fresh table. Reads: the 12k
RCU/s default absorbs roughly ~800 MB/s of aggregate clone traffic before a fresh table throttles.

**Sizing rule of thumb** (to validate in shape S2): pre-warm writes to ≈ **22 × planned aggregate
ingest MB/s** (1.5× headroom) on *both* `fragments` and `fragment-metadata`; pre-warm reads only
for post-migration clone storms above ~800 MB/s aggregate. Fragment size (experiment 01) moves all
of these lines linearly — 256 KiB fragments push the write line to ~1 GB/s.

**Benchmark-integrity corollary**: our fresh-backend-per-series methodology starts every series at
the 4,000/12,000 default. High-rate experiments must either pre-warm to the series' target at table
creation (record the value in the run manifest) or explicitly record the cold-table condition —
otherwise trial 1 measures DynamoDB's ramp, not Lore. The CGDT module doesn't expose
`warm_throughput` (upstream candidate); a post-create `update-table` works.

## Shapes to test

Simulate studio onboarding: import a large repo (example game, scaled with synthetic data to at least a few TiB) into a **fresh** deployment per run. Matrix:

| Shape | S3 prep | DynamoDB prep | Client behavior |
|---|---|---|---|
| S0 (naive) | none | none | max parallelism, no pacing |
| S1 | bucket prepared with AWS Support ahead of time | none | max parallelism |
| S2 | none | warm throughput / provisioned pre-warm sized for the import, then back to on-demand | max parallelism |
| S3 | both | both | max parallelism |
| S4 (ramped) | none | none | concurrency ramped up over hours to let S3/DynamoDB scale reactively |

S4 matters because preparing a bucket ahead of time has a lead time — if a ramp schedule achieves near-S3 results with zero prep, that's the better default runbook for most customers.

**Metrics per run**: total import wall time; S3 503 rate over time; DynamoDB `ThrottledRequests` / `WriteThrottleEvents` over time; retry amplification (requests sent vs fragments stored — retries cost real money at PUT prices); effective PUT/s and WRU/s curves; cost from tagged CUR.

**Ingest path variant**: the shapes above import against the write tier. Studios will often push through an **edge pod** instead (scenario S3), which adds the pod's local tier and the replication hop to the write path — worth one run to confirm it doesn't change the throttling picture or double-write the bytes.

**Also capture**: how Lore's client/server behave under throttling — backoff correctness, error surfacing, whether an import can be resumed after a failure partway through (content-addressing should make re-push idempotent — verify).

## Output

A migration runbook per customer size:
- When prep is unnecessary (small repos), when a ramp suffices, when to ask AWS Support to prepare the bucket, and the lead time.
- Recommended `warm_throughput` values by import size, and whether to upstream that variable to the CGDT module.
- Recommended import concurrency/ramp schedule and client retry configuration.
- Interaction note with experiment 01: larger fragments reduce migration pressure roughly linearly — a migration-heavy customer profile may weigh fragment size differently.

## Open questions / blockers

- Confirm with AWS Support the current process and lead time for preparing a bucket for a high request rate.
- Does Lore expose import/push concurrency controls client-side, or does pacing require an external wrapper? Check `lore-cli` config (`docs/reference/lore-cli-config.md`).
- Fresh-account service quotas (EC2 vCPU, on-demand/spot limits) can gate the harness itself before S3/DynamoDB do — record and pre-request.
- Cross-check with experiment 03's gate 1 traces: if locks or branch-pointer writes throttle before fragment state writes, pre-warming the wrong table wastes the prep.
