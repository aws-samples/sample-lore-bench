# 06 — Scheduled edge pod pre-warming

## Question

Big studios have personnel arriving at known times, and the first thing everyone does is sync the latest changelist — a thundering herd against edge pods whose caches may not hold the overnight delta (nightly integrate + late commits). How do we pre-warm edge pod caches on a schedule so the morning rush hits warm NVMe instead of S3?

## What the code says (verified)

- Each edge pod's cache is an independent local NVMe tier (`composite` mode) — warming must happen **per pod, through that pod**; there is no shared cache to fill once.
- The CLI already has everything a warmer client needs (`lore/docs/reference/lore-cli-commands.md`): `lore repository clone` supports `--no-tracking` (memory-only stores — nothing written to keep), `--bare` (revision tree only), and `--prefetch <file>` (explicit file list). A warmer that clones/syncs the latest revision through a pod pulls every needed fragment into that pod's cache as a side effect of the normal read path. **Zero Lore code changes.**
- A notification service exists (`lore-notification`, gRPC `NotificationService`) and the immutable store has a `replicated` mode (internals undocumented — "out of scope" in the config reference). Either could support *continuous* warming rather than scheduled; needs code reading before we count on it.
- Almost-free insight: without pre-warming, the first client to request each fragment through a pod causes the same S3 GET the warmer would. Pre-warming doesn't add backend cost — it **time-shifts it to off-peak** and dedups it away from user-visible latency. The net-new cost is just the warmer's compute and any fragments warmed but never requested.

## Design

**Warming mechanisms to compare:**

| Mechanism | How | Trigger |
|---|---|---|
| W0 (baseline) | none — cold-start morning rush | — |
| W1 scheduled self-warm | warmer container on each pod instance syncs latest head against `localhost` | EventBridge Scheduler (cron, per-studio timezone) |
| W2 event-driven warm | same warmer, fired when the nightly integrate lands | EventBridge event from CI completion, or poll for new head revision |
| W3 targeted prefetch | warmer uses `--prefetch` with the changed-file manifest from the nightly (warm only the delta, not full head walk) | same as W2 |
| W4 continuous (stretch) | subscribe to notifications / investigate `replicated` mode — fragments warm within minutes of every push, no schedule at all | on push |

W1–W3 are wrapper-only. W4 may be an upstream feature or may already exist in `replicated` mode — timebox a code read of `lore-storage`'s replicated store before building anything.

**Scale-up interaction**: morning surge may also need *more* pods (ASG scheduled scaling), and a freshly scaled-out pod is born cold — the worst case is a pod that arrives *during* the rush. Test warming as part of instance launch (userdata/lifecycle: warm before the task registers healthy) vs accepting cold scale-outs.

**Test scenario** (uses the medium/large tier morning rush from [workload-profiles.md](workload-profiles.md)):
1. Evening: apply the day's churn (scripted commits) + nightly integrate commit.
2. Drop/replace pod caches or roll pods (controlled cold state), per mechanism apply warming.
3. Morning rush: 60–70% of simulated team syncs the overnight delta within 60 minutes.
4. Measure.

**Metrics**: per-user sync time p50/p99 during the rush (the headline number); pod cache hit rate over the rush; S3 GET count/cost during rush vs during warm window; warm duration (must complete between nightly and first arrival — this bounds how late the nightly can land); wasted warming (fragments warmed, never requested — expect near-zero for W3, measurable for W1/W2 full-head warms under sparse user views); warmer cost.

**Note**: W1–W3 choose their warm set by human guess (head, or the nightly's changed files). Deriving it from observed access patterns instead is [experiment 09](09-access-heatmaps.md), which uses this experiment's mechanisms as its baselines.

**Output**: recommended mechanism per tier (small teams likely don't need this at all — quantify the team size / delta size where it starts mattering), a terraform/wrapper implementation of the winner, timing guidance (nightly deadline → warm window → arrival time), and if W4 looks real, an upstream conversation with data attached.

## Open questions / blockers

- Does a `--no-tracking` bare-ish sync actually pull fragment *payloads* (vs just tree metadata)? Verify the warmer truly populates the cache — check with cache-size telemetry after a test warm; may need a full materialized sync to `/dev/null`-style scratch or `--prefetch` with an explicit list.
- Where does the changed-file manifest for W3 come from — does the CLI diff two revisions cheaply (`lore` diff/describe equivalent)? Check `lore-cli-commands.md`.
- Eviction pressure: warming a large delta may evict hotter content on small caches (`cache_max_size` = 80% NVMe). The LRU/eviction policy interaction matters at large-tier sizes — watch for warming-induced *degradation*.
- Multi-project pods: warm order/priority when several projects share a pod and arrive-time cohorts differ per project.
- Per-studio timezones (large tier) mean per-region schedules — fold into the multi-region design when that work starts.
