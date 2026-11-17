# Results

A result is identified by two versions, never by a date: the **Lore release** that was measured and
the **version of this repository** ([`VERSION`](../../VERSION)) whose harness measured it. The
tests are meant to be repeated: each document records its conditions (instance shapes, image tag,
client build, corpus, Region, cache state) so that a re-run can be compared with it.

Documents are filed in one folder per Lore release. Each opens with one line that gives the Lore
version and commit, the sample-lore-bench version, the review status, and links to the experiment
design and the harness.

| Lore | sample-lore-bench | Document | What it measures | Status |
|---|---|---|---|---|
| v0.10.1 (`95a9a834f184`, unpatched) | 1.0.0 | [Reference configuration under load](lore-v0.10.1/reference-configuration.md) | The reference configuration (c8gd.2xlarge write tier, 2 × c8gd.xlarge edge pods): the reference cell, the 105 GB import on both ingest paths, onboarding waves, 29-way commit and sync storms | reviewed |
| v0.8.6 (`4fa9870b86ef` + CAS fix) | 1.0.0 | [Fragment size sweep](lore-v0.8.6/fragment-size-sweep.md) | Experiment 01: expected fragment size 64 KiB → 1 MiB on two corpora and both ingest paths — storage, request cost, churn, throughput, monthly cost | reviewed |
| v0.8.6 (`4fa9870b86ef` + CAS fix) | 1.0.0 | [Instance shape and cache sizing](lore-v0.8.6/instance-cache-sizing.md) | Experiment 02: 21 server configurations — write-tier sweep, edge-pod sweep, pod-versus-direct crossover, single-box ceiling, reliability under load | reviewed |
| v0.8.6 (`4fa9870b86ef` + CAS fix) | 1.0.0 | [Stack O Bot baseline](lore-v0.8.6/stackobot-baseline.md) | Single-client measurements: what Lore stores, import and clone timings, pod versus direct, client CPU scaling, commit versus push | not reviewed |

The rig pins Lore v0.10.1 (`rig/build-loreserver.sh`, the `lore` submodule).

## Reading across versions

- **Cross-references.** In these documents "01 §n" is a section of the v0.8.6 fragment size sweep,
  "02 §n" a section of the v0.8.6 instance and cache sizing document, and "v0.10.1 §n" a section of
  the v0.10.1 document.
- **What v0.10.1 covers.** The reference configuration only. The fragment-size sweep and the
  instance matrix have not been run at v0.10.1: the sweep's variant patches apply to v0.8.6 and
  must be re-derived first ([`rig/patches/variants/`](../../rig/patches/variants/README.md)).
- **Sync storms.** The v0.8.6 storms ran `lore revision sync --reset`, the repair verb. They
  measure what the pods and the write tier deliver under load, not what a routine sync costs. The
  harness runs a plain sync, and the v0.10.1 document measures it.

## Adding a result

1. Pin the Lore release you want to measure (top-level README, "What you must change").
2. Run the harness under a series name of your own (`LORE_BENCH_SERIES`, for example
   `lore-v0.11.0`; see the harness READMEs); the raw data lands in
   [`data/<series>/`](data/README.md), which is not committed.
3. Write the document in `lore-<version>/`, named for what it measures, with the header line of
   the documents above. Give conditions and measurements, with no dates and no account of the run.
4. Its status is `not reviewed` until it has passed the adversarial review that
   [`CLAUDE.md`](../../CLAUDE.md) requires. Only reviewed documents are cited.
