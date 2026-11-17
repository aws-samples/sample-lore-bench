# 09 — Access heatmaps and automated pre-warm sets

## Question

Experiment 06 pre-warms edge pods from a *schedule we choose* and a *file set we guess at* (latest
head, or the nightly's changed files). Can we instead **derive both automatically from observed
access patterns** — build a heatmap per node, find the recurring shape, and emit the pre-warm set
and timing as data rather than as a human's guess?

This matters at scale: a large studio with several projects, shifts across timezones, and a mix of
artist/CI access has no single "warm this" answer, and nobody will hand-maintain per-pod file lists.

## Why it's plausible

- Fragments are content-addressed and immutable, so an access log is a clean multiset of hashes —
  no rename/mutation aliasing to unravel.
- Access is heavily skewed in practice (a project's active area is a small fraction of head), and
  skew is exactly what makes caching and pre-warming worth doing.
- The pre-warm mechanism already exists: `lore repository clone --prefetch <file-list>` takes an
  explicit list (verified in the CLI reference), so a computed set is directly consumable.

## Design

**Phase 1 — instrument.** Capture per-node access streams for both node classes:
- **Edge pods**: which fragments/files were requested, by which client identity, at what time, and
  whether each was a cache hit or a miss that went to the durable tier.
- **Read/write nodes**: the same for the write tier's local tier (ties to scenario S5 hydration).

Source options in preference order: server telemetry/metrics already emitted (OTel via the ADOT
sidecar), server logs, or — if neither carries fragment identity — S3 server access logs plus
DynamoDB request patterns as a coarse proxy. Decide by reading what the server actually emits
before building anything; if fragment-level identity isn't observable, that finding is itself a
deliverable (and an upstream ask).

**Phase 2 — build heatmaps.** Aggregate into: hash → (access count, first/last seen, requesting
roles, hit/miss). Roll up to files and directories, since pre-warm lists are file-based. Produce the
per-node artifacts we actually want to look at:
- Top-N working set by bytes and by request count.
- Working-set size over time (how much cache would hold X% of requests — this directly sizes the
  cache in experiment 02).
- Recurrence: does today's hot set predict tomorrow's? A simple day-over-day overlap coefficient is
  the whole feasibility test — if overlap is low, automated pre-warm can't work and we should say so.

**Phase 3 — derive and evaluate pre-warm sets.** Emit a candidate set + schedule per pod, then score
it against a held-out day:
- **Precision**: fraction of warmed bytes actually requested (waste).
- **Recall**: fraction of requested bytes already warm (the benefit).
- Compare three strategies on the same held-out day: *latest head* (06's naive baseline), *nightly
  changed files* (06's targeted variant), and *heatmap-derived*. The comparison is the result.

**Phase 4 — close the loop (stretch).** A scheduled job that recomputes sets from the last N days
and updates each pod's pre-warm configuration, with the schedule itself derived from observed
arrival times per pod rather than configured per timezone.

## Scenarios

**S6** (scheduled pre-warm) as the evaluation target; heatmaps are built from **S1**, **S4**, and
**S5** traffic. Multi-project and multi-timezone variants are where automation should beat guessing.

## Metrics

Day-over-day hot-set overlap; precision/recall per strategy; resulting p99 sync time during the
morning rush versus 06's baselines; bytes warmed but never read (waste, and its egress cost); and
the compute cost of the analysis itself (it must be negligible relative to the savings).

## Output

Either a working automated pre-warm pipeline with measured lift over 06's naive strategies, or a
documented negative result ("access patterns don't recur enough to predict — use the nightly's
changed-file list") that saves customers from building this themselves. Also a reusable
**working-set-size curve** per tier, which feeds the cache sizing in 08 and the on-prem cache sizing
in 07.

## Open questions / blockers

- **Observability first**: does the server emit fragment-level access identity anywhere? Check the
  telemetry config and metrics/trace attributes before designing the pipeline. Without it we're
  inferring from S3 access logs, which lose the cache-hit distinction that makes heatmaps useful.
- Privacy/PII: access logs tie identities to file paths. For a multi-tenant deployment (experiment
  05) that's tenant-sensitive data — the pipeline must aggregate per partition and never mix.
- Where does the analysis run? Keep it off the pods (they're the thing being measured) — batch in
  the orchestrator or a small scheduled job reading from the results bucket.
- Interaction with eviction: a pre-warm set larger than the cache just churns. The derived set must
  be capped by measured cache size, which makes this dependent on 08's results.

Architecture: reuses the rig topology plus a batch analysis job; diagram to be added when the
pipeline's infrastructure is designed (deliberately deferred — phase 1 may show the needed
telemetry doesn't exist yet).
