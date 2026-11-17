# 08 — Spot edge pods + FSxN FlexClone cache recovery

## Question

Can we run edge pods on Spot to cut compute cost, using FSx for NetApp ONTAP FlexClones to snapshot the cache and rapidly recreate a replacement pod's cache when Spot capacity is reclaimed? The bet: accept occasional short downtime/degradation in exchange for the Spot discount, with FlexClone making recovery fast.

## What the code says (verified)

- Edge pods run the Lore server in **`composite` store mode**: a local cache tier over the durable AWS tier (`modules/compute/task_definition.tf:132` sets `LORE__IMMUTABLE_STORE__MODE=composite`; cache size via `LORE__IMMUTABLE_STORE__COMPOSITE__LOCAL__LOCAL__MAX_SIZE`).
- The cache lives on **NVMe instance store** (`modules/edge-pod/main.tf` — "NVMe instance store is the primary storage, not EBS"), auto-sized to 80% of instance store capacity.
- **The edge pod holds no durable state.** All fragments and metadata are in S3/DynamoDB. Losing a pod loses only cache *warmth*.

This reframes the question: FlexClone isn't protecting data (there's nothing to lose), it's preserving **cache warmth**. The costs of getting that are (a) FSxN service cost, and (b) moving the cache from local NVMe to network-attached storage, which taxes **every cache hit in steady state**, not just recovery.

## Hypotheses

1. Spot alone is the big win (60–90% compute discount); recovery cost is a cold-cache window where client reads fall through to S3 (latency + GET surge).
2. FSxN FlexClone shortens that window, but steady-state cache-hit latency/throughput on FSxN (iSCSI over the network) is meaningfully worse than local NVMe — possibly bad enough to negate the recovery benefit.
3. Cheaper warmth-preservation alternatives may beat FlexClone: over-provision the pod fleet by one (N+1 warm spares), or pre-warm a new pod by replaying a hot-fragment list against S3.

## Design

**Configurations** (same instance family, same client workload):

| Config | Compute | Cache | Recovery story |
|---|---|---|---|
| A (baseline) | On-demand | NVMe instance store | n/a |
| B | Spot | NVMe instance store | cold refill from S3 |
| C | Spot | FSxN ONTAP volume (iSCSI), scheduled snapshots | FlexClone latest snapshot, mount on replacement |
| D | Spot, N+1 pods | NVMe | surviving warm pods absorb load |

**Phase 1 — steady-state gate**: benchmark A vs C under identical warm-cache client load (clone/sync latency, p50/p99, throughput per pod). **If C's steady-state penalty exceeds what a cold-cache window costs B a few times a month, stop — FlexClone loses regardless of recovery speed.** This gate is cheap and should run first.

**Phase 2 — interruption drills**: use AWS FIS to inject Spot interruptions (2-minute warning, matches real reclaim). Per config, measure:
- Time from interruption to replacement pod serving at warm-equivalent latency.
- Client-visible degradation window (error rate, p99 during recovery).
- S3 GET surge during refill (count and $ from CUR).
- For C: snapshot cadence vs staleness — a FlexClone of an hour-old cache still misses the hottest recent fragments.

**Phase 3 — cost model**: monthly cost per config at 2/4/8 pods using measured Spot interruption frequency for the chosen instance types (varies by pool — record it), FSxN capacity + throughput pricing, and the refill GET costs. Combine with phase 1/2 into $/month vs availability curves.

**Metrics**: steady-state p50/p99 clone+sync latency, recovery time, degradation window, refill GET cost, monthly $ per config.

**Output**: recommendation per customer tolerance ("if you can absorb X minutes of degraded reads per month, config Y saves Z%"), and a verdict on whether FSxN FlexClone earns its complexity vs N+1 spot pods or plain cold refill.

## Open questions / blockers

- Terraform work: the module has no Spot or FSxN support — needs a wrapper (mixed-instances ASG with capacity-rebalance, ECS task drain on the interruption notice, and for C an FSxN filesystem + iSCSI mount in userdata replacing the instance-store mount).
- `require_instance_store = false` path exists for non-NVMe instances — useful for config C.
- Does the Lore local store handle an unclean shutdown of its cache directory gracefully (a FlexClone is crash-consistent)? Check `lore-storage` recovery behavior before assuming a clone is mountable as-is.
- Spot interruption rates differ wildly by instance pool; pick pools with published low reclaim rates and record the observed rate during the experiment window.
