# 10 — Lore in CI/CD pipelines

## Question

CI is the heaviest reader in every tier ([workload-profiles.md](workload-profiles.md): 5–10 agents
at medium, 50–500 at large) and the one workload a studio can't hand-tune per user. How should Lore
be consumed from a build pipeline, and what does each pattern cost in time and dollars?

## Why it deserves its own experiment

Build agents differ from artists in every way that matters for sizing: they are **ephemeral** (a
fresh agent has an empty working copy), **bursty** (a merge queue can start 50 clones in a second),
**sparse** (a cook needs a subset, a lint job needs almost nothing), and **latency-tolerant but
throughput-hungry**. Sizing advice tuned to artists will be wrong for them, and CI load is what
turns a comfortable deployment into a saturated one at 9am.

## Consumption patterns to compare

| Pattern | Mechanism | Bet |
|---|---|---|
| **P1 — full clone per job** | fresh `lore clone` each run | simplest, worst case for the pods; the baseline |
| **P2 — persistent agent working copy** | long-lived agent, `sync` between jobs | trades agent disk for enormous read savings |
| **P3 — shared store per host** | multiple instances over one shared store (`--use-shared-store` / `--shared-store-path`, per the CLI reference; system-design §24 describes instances sharing fragment storage) | N parallel jobs on a host pay for unique content once |
| **P4 — sparse / dependency-scoped** | `--view`, `--root-file`, `--dependency-*` flags to fetch only what a job needs | least bytes, most configuration per job type |
| **P5 — cached agent image** | bake a working copy into the AMI/container image, then `sync` the delta | fastest cold start, staleness and image-build cost |

P3 is the most interesting technically: Lore's shared-store model (peer instances over one fragment
store, no privileged main copy) is a natural fit for a build farm, and system-design explicitly calls
out parallel branch builds and per-tool sparse views as intended use cases. If it works as
advertised, a CI host's storage cost grows with unique content rather than with agent count.

## Design

Drive real pipelines rather than synthetic loops where possible: a CodeBuild/EC2 runner fleet that
executes a fixed job graph (lint → cook a subset → package) against the rig, at three fan-out levels
(5 / 25 / 100 concurrent jobs).

Per pattern measure: job wall time and its clone/sync share; bytes fetched per job and per fan-out
wave; edge pod CPU/cache/network saturation during the wave; S3 GET volume and cost; agent disk
required; and — via the canary running throughout — **what an artist experienced while CI was
hammering the pods**. That last one is the point: the deliverable is as much about isolation as
about CI speed.

Also test the interaction that bites real studios: a nightly CI wave finishing *into* the morning
rush (S1 + CI overlap), and whether pre-warming (06/09) helps or hurts when CI is the thing warming
the cache.

## Scenarios

**S4** (daily drip, CI subset) and **S8** (iterative commits triggering per-push builds) for
steady-state; **S1** overlapped with a nightly wave for the contention case; **S2** for the
"new agent fleet hydrates" cost.

## Output

- A recommended CI consumption pattern per tier with measured numbers, including the disk-vs-egress
  trade for P2/P3 and the configuration cost of P4.
- **Isolation guidance**: whether CI should share edge pods with artists or get dedicated pods (a
  concrete, cheap recommendation if the canary shows artist p99 degrading under CI waves) — this also
  feeds experiment 07's hybrid config D, where CI stays in-cloud and artists use the on-prem pod.
- Reference pipeline snippets that a studio can copy, using whichever flags proved best.

## Open questions / blockers

- Verify the shared-store flags' actual semantics and locking behavior with concurrent instances
  before designing P3 — read `lore-storage`'s shared store and the `shared-store` CLI subcommand.
  Concurrency correctness is a prerequisite, not a performance detail.
- Do sparse/dependency-scoped clones (P4) need per-job view files maintained by the studio? If so the
  recommendation must weigh maintenance burden, not just bytes saved.
- Authentication for machine identities: CI agents need tokens. Our minter issues per-identity JWTs
  (rig/auth), but the ReBAC dependency for repository *create* under external auth (see
  [00-test-rig.md](00-test-rig.md)) may also affect what a CI identity can do — resolve that first.
- Does a build agent's write path (artifact publication) belong in Lore at all, or only the read
  path? Worth deciding explicitly rather than assuming — it changes the write-tier sizing.

Architecture: diagram to be added when the runner fleet's infrastructure is designed (the rig
topology plus a CI fleet; deliberately deferred until the pattern set is narrowed).
