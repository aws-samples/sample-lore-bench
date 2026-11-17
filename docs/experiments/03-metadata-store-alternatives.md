# 03 — Metadata store alternatives (Aerospike vs DynamoDB)

## Question

Would a different database improve Lore's metadata-path performance — specifically Aerospike in hybrid-memory configuration (indexes in RAM, data on NVMe) instead of DynamoDB?

## What the code says (verified)

- Store backends are **pluggable**: `[immutable_store]`, `[mutable_store]`, and `[lock_store]` each select a backend via `mode`, with `aws` as a plugin (`lore/docs/reference/lore-server-config.md`, "Store settings"). An Aerospike backend would be a new Rust plugin implementing the same store traits (`lore-aws` is the reference implementation; `lore-hashicorp` shows a second plugin exists).
- What DynamoDB actually holds (module `modules/storage/dynamodb.tf`, all PAY_PER_REQUEST):
  - `fragments` — per-fragment **state rows** keyed by hash (small items; bulk data is on the S3 object).
  - `fragment_metadata` — legacy shape, deserialization-only in current code.
  - `mutable_store` — branch pointers / name lookups, keyed by `repository_id`.
  - `locks` — distributed locking, keyed by hash with GSIs (`ownerId`, `repository`).
- So the metadata hot path per large check-in ≈ one small state write per fragment, plus lock churn, plus branch-pointer updates. Fragment *payloads* never touch DynamoDB — the case for a faster KV store rests entirely on small-item latency and throughput under burst.

## Hypothesis and the gate that comes first

Aerospike's pitch is sub-millisecond reads and predictable latency at high throughput. But if the metadata store contributes little to end-to-end check-in/clone latency (plausible: S3 data transfer likely dominates), no metadata store swap will show up for users, and DynamoDB's zero-ops model wins by default.

**Gate 1 (cheap, do first): attribute latency.** The module already wires an ADOT sidecar with X-Ray (`enable_otel_sidecar`, `enable_xray_smoke_test`). Run the standard workloads (import, churn commit, cold/warm clone from experiment 01's harness) with tracing on and break down where time goes: S3 vs DynamoDB vs compute vs client. Also capture DynamoDB latency percentiles and any throttling under the big-check-in burst.

Proceed past gate 1 only if DynamoDB is either (a) a material fraction of user-visible latency, or (b) a material cost line, or (c) a throttling source under realistic bursts (ties into experiment 04).

## Design (if gate 1 passes)

**Gate 2 — isolated microbenchmark**: benchmark the store API surface directly (get/put state rows, lock acquire/release, branch pointer CAS) against DynamoDB vs a small Aerospike cluster (3× i-family instances, hybrid memory, replication factor 2), using the patterns observed in gate 1 traces (item sizes, read/write mix, burst shape). This avoids writing a full plugin before the numbers justify it.

**Gate 3 — end-to-end**: implement a minimal Aerospike store plugin (start with `lock_store` and `mutable_store` — smaller trait surface than the immutable store) and rerun the standard workloads.

**Cost comparison** must be total-cost: DynamoDB on-demand scales to zero and needs no operators; Aerospike is a fixed EC2 cluster (3+ nodes for quorum) plus care and feeding, and multi-region means running XDR yourself vs DynamoDB global tables. Find the request-rate crossover where the fixed cluster becomes cheaper, and state the ops burden explicitly in the recommendation.

**Metrics**: per-store-op p50/p99 latency, throttle/error rates under burst, end-to-end workload deltas, monthly $ at three sustained request-rate tiers, plus a qualitative ops assessment.

**Output**: either "DynamoDB is not the bottleneck — closed with data" (a valuable result) or a quantified case for an alternative backend with the crossover point where it pays.

## Open questions / blockers

- Confirm the store plugin trait surface and registration mechanism in `lore-server` before scoping gate 3 — plugin API stability is not guaranteed pre-1.0.
- Run gate 1 under scenario **S7 (messy merge)** and **S8 (iterative small commits)** as well as the standard workloads: those concentrate branch-pointer CAS and lock traffic, so if DynamoDB is ever the bottleneck it will show there first. (The CAS defect recorded in [`rig/patches/README.md`](../../rig/patches/README.md) was on exactly this path — evidence the metadata path deserves its own stress scenario.)
- Other candidates worth including in gate 2 while the harness exists: DynamoDB provisioned (vs on-demand), ElastiCache/Valkey for the lock store only. Cheap to add, broadens the answer.
- Aerospike licensing: hybrid-memory features and XDR are Enterprise Edition — factor license cost into the comparison or scope to Community Edition capabilities.
