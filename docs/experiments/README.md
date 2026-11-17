# Experiment areas

Design docs for the test areas this project explores. Each doc records the question, what we verified in the Lore source / CGDT Terraform module, the experiment design, and open blockers. Results are in [`../results/`](../results/README.md), filed by the Lore version they were measured on.

Scenario IDs (S1–S8) referenced throughout come from the **scenario catalog** in workload-profiles.md.

**Start with [workload-profiles.md](workload-profiles.md)** — the shared customer tiers (small/medium/large), role behavior model, traffic shapes, and data sources (Stack O Bot / Lyra / calibrated synthetic) that every experiment's load generation builds on.

Architecture diagrams live in [`../diagrams/`](../diagrams/) — [`baseline-default.png`](../diagrams/baseline-default.png) shows the shared `examples/default` deployment. Per CLAUDE.md, each experiment gets its own diagram before its infrastructure is applied.

| # | Area | Question |
|---|------|----------|
| [00](00-test-rig.md) | Shared test rig | The baseline deployment (public edge pods; authentication off by default) + simulated dev fleet all experiments run against. |
| [01](01-fragment-size-sweep.md) | S3 fragment size sweep | How does fragment size (64k–1M) trade S3/DynamoDB API cost against performance? |
| [02](02-instance-and-cache-sizing.md) | Instance & cache sizing | What is the most cost-effective instance size per tier (small/medium/large)? How cheap can a deployment get without losing much performance? |
| [03](03-metadata-store-alternatives.md) | Metadata store alternatives | Does Aerospike (hybrid memory) beat DynamoDB for Lore's metadata workload? |
| [04](04-migration-shapes.md) | Migration shapes | How should a large repo be imported into a fresh account/bucket without throttling? |
| [05](05-multitenancy.md) | Multitenancy | How should multiple tenants share (or not share) a Lore deployment on AWS? |
| [06](06-edge-pod-prewarming.md) | Edge pod pre-warming | How do we schedule cache pre-warms (e.g. from nightlies) ahead of the morning sync rush? |
| [07](07-onprem-edge-pod.md) | On-prem edge pod | Does a studio-hosted edge pod beat all-cloud for LAN artists, and when does it pay for itself? |
| [08](08-edge-pod-spot-flexclone.md) | Spot edge pods + FSxN FlexClone | Can spot + fast cache rehydration cut edge pod cost with acceptable downtime? |
| [09](09-access-heatmaps.md) | Access heatmaps | Can pre-warm sets and schedules be derived automatically from observed access patterns? |
| [10](10-cicd-integration.md) | Lore in CI/CD | How should build pipelines consume Lore, and does CI load degrade what artists feel? |

Conventions: every run records terraform inputs, Lore build (commit + any patches), dataset, region, and warm/cold state. A result is identified by the Lore version it measured and the version of this repository that measured it, never by a date. Cost numbers in the results documents are list-price arithmetic on measured counts; no Cost and Usage Report export is built. Pricing figures in these docs are us-east-1 estimates for motivation only — validate with the AWS pricing tooling before quoting.
