# Workload profiles: customer tiers, data patterns, and traffic models

Shared parameterization for all experiments. Every number here is an **assumption with a rationale**, not a measurement — the harness must take these as parameters so we can re-run when Lore's maintainers or studios correct us. "Numbers we can stand behind" means: rationale documented, parameter explicit, sensitivity known.

## Customer tiers

| | Small | Medium | Large |
|---|---|---|---|
| Team | 1–5 people | 20–40 people | 100–1,000+ across multiple studios |
| Projects | 1–2 | 3–5 | many; several active per studio |
| Head size per project | 2–20 GB | 50–200 GB | 200 GB – 1 TB (AAA flagship) |
| Total stored (head + history) | ~5–50 GB | ~200 GB – 1 TB | 5 – 50+ TB |
| Sites | single | mostly single, some remote | global (ties to multi-region question) |
| CI | none or 1 runner | 5–10 agents, nightly builds | 50–500 agents, continuous + nightly |
| Peak concurrency | 2–3 clients | ~30 clients in the morning rush | hundreds per region, staggered by timezone |

**Deployment shape per tier**: the small tier is assumed to run **without edge pods** — clients
connect directly to the write tier (the cost of even one always-on pod is material at that size).
Medium/large run the edge pod topology. Every experiment therefore reports the direct path and the
pod path side by side, and sizing recommendations name which shape they apply to.

Rationale: head sizes bracket real anchors — Stack O Bot (small), Lyra with engine content (medium seed), and a planning ceiling of 1 TB for AAA assets (an assumption, like every number here). History multiplier assumes 2–5× head after dedup/compression for an active project (validate against sample repos early — experiment 01's harness measures exactly this).

## Role behavior model

Per-user daily behavior, the building block for all traffic generation:

| Role | Syncs/day | Commits/day | Commit size | Content |
|---|---|---|---|---|
| Artist | 1–2 | 2–5 | 50 MB – 1 GB | binary (textures, meshes, audio) |
| Engineer | 2–5 | 5–15 | 1–50 MB | mostly small text, occasional binary |
| Tech art / design | 2–3 | 3–8 | 10–200 MB | mixed |
| CI agent | per trigger + nightly full sync | 0 (artifacts go elsewhere) | — | read-heavy |

Team composition defaults: small = 40% artist / 40% engineer / 20% mixed; medium = 45/35/20; large = 50/30/20 (asset-heavy AAA skew). Parameterize.

## Daily traffic shape

1. **Morning rush** — 60–70% of the team syncs latest within 60 minutes of day start; first sync of the day pulls the overnight delta (nightly integrate + late commits). This is the peak read event and the motivation for experiment 06 (pre-warming).
2. **Working day** — commits per the role table, roughly Poisson across 8 hours; interactive syncs spread out.
3. **Nightly** — CI full sync fan-out (the biggest sustained read for medium/large), followed by an integrate commit that concentrates the next morning's delta.
4. **Episodic** — fresh full clones (new hire, rebuilt workstation, new CI agent): ~1/week small, ~1/day medium, ~10s/day large.

**Churn model**: daily modified bytes ≈ 1–2% of head size (sweep 0.5–5% for sensitivity). Edits to binaries mutate *spans* of the file, not the whole file — this is what makes FastCDC dedup work and must be preserved in synthetic data.

## Scenario catalog

Named workloads that experiments compose. Each is a driver
script + run manifest, so any experiment can replay any scenario and results stay comparable.

| ID | Scenario | Shape | Primary experiments |
|---|---|---|---|
| **S1** | **Monday sync storm** | Whole team syncs a *weekend-sized* delta inside one hour — the morning rush's worst case (Friday-evening integrate + weekend CI). Peak concurrent read event. | 06, 08, 02 |
| **S2** | **New site onboards to an existing project** | Repo already in the backend; a brand-new edge pod (or on-prem pod) hydrates from cold while its clients wait. Pure cache-hydration cost. | 07, 06, 08 |
| **S3** | **Existing studio imports a new project** | First-time ingest of an outside project — write-heavy, "drops lots of bits on the wire", stresses S3 PUT/DynamoDB write paths. Includes the *through-an-edge-pod* ingest path, not just direct-to-write-tier. | 04, 01 |
| **S4** | **Daily drip** | Many users × small operations all day (status, small syncs, iterative commits). Low aggregate bytes, high operation count — the p99-latency scenario. Paired with the **canary** harness for per-user experience tracking. | 08, 03, 09 |
| **S5** | **Read/write node hydration** | A write-tier or replica node starts cold and fills its local tier while serving. Distinct from edge hydration: affects the durable path, not just a cache. | 08, 02, 09 |
| **S6** | **Scheduled pre-warm** | Warm caches ahead of shift start from the nightly. | 06, 09, 07 |
| **S7** | **Messy merge** | Long-lived branch with heavy divergence merged back: many revisions, large trees, concurrent branch-pointer CAS and lock traffic. Metadata-path stress rather than byte-path stress — the shape most likely to expose mutable-store limits. | 03, 08 |
| **S8** | **Highly iterative small commits** | One or few users committing/pushing continuously (seconds-to-minutes apart). Exercises per-operation overhead, lock churn, and revision-history growth. | 08, 03, 10 |

**Workload mix as a first-class variable**: separate **read-heavy / write-light** (artists syncing,
CI cloning — most of the day) from **write-heavy** (imports, integrates, S3/S8). Instance shape
recommendations differ per mix, so every sizing result records which mix produced it.

## Data sources

Use both real and synthetic, in that order:

- **Stack O Bot** (UE 5.7 project) — small-tier anchor. In the datasets bucket as
  `stack-o-bot/StackOBot-UE57.zip`, 1.55 GB zipped; unzip before import (the zip is a transport
  container, not the dataset — importing a single compressed blob would defeat chunking and tell us
  nothing about dedup).
- **City Sample** (Unreal Engine project, about 100 GB; its
  [listing on Fab](https://www.fab.com/listings/4898e707-7855-404b-af0e-a505ee690e68)) — the large
  Unreal project: a large real-world corpus for the medium tier. `hydrate.sh` looks for it in the
  datasets bucket as `city-sample/CitySample.zip`. No published result has been measured on it.
- **Lyra** — medium-tier seed.
- **meridian-finishing** (98.4 GiB / 105.6 GB; source:
  [Netflix Open Content](https://opencontent.netflix.com/), Meridian) —
  **media/post-production** corpus,
  stored in the datasets bucket as `meridian-finishing/meridian-finishing.tar`
  (uncompressed tar, `.lore` excluded), alongside `manifest.tsv` (size + path per file) and
  `meridian-finishing.tar.sha256`. Verify after any transfer:
  `tar sha256 = 7031c3e724c259cda6b1e11d364e97b86be6611e194c74fc0abb1bfe5a9c3d46`, object
  105,627,279,360 B, corpus **105,625,533,699 B** across 1,857 files. The authority for the corpus
  size is `manifest.tsv`, whose per-file sizes sum to that figure and match a freshly extracted
  tree exactly — `hydrate.sh` verifies against it per file and path. The checksum exists because the
  first upload of this corpus was byte-identical in *size* to the correct one while containing a
  silently truncated frame — size is not an integrity check.

  **Measured shape — the opposite of Stack O Bot, which is why it's valuable:**

  | Content | Files | Bytes | Share |
  |---|---|---|---|
  | `.tif` — UHD 4K 16-bit uncompressed frames, **all exactly 49,783,898 B** | 1,833 | 91.2 GB | 86.4% |
  | `.wav` + `.audio` — Dolby Atmos ADM / DAMF masters (~6.35 GB each) | 2 | 12.7 GB | 12.0% |
  | `.mp4` review, `.mxf` IMF deliverables | 3 | 1.68 GB | 1.6% |
  | xml/md/stl/svg/txt (sidecars, docs) | ~17 | <2 MB | — |

  Stack O Bot is ~2,000 files averaging 380 KiB of already-compressed containers; this is ~1,850
  files averaging **57 MB** of raw, uncompressed media. Frames are a rigid 3840×2160×3×16-bit grid,
  and gzip -1 on one frame gives 81.4% of original (~19% savings) versus ~11% for `.uasset`. That
  makes it the right corpus for experiment 01 (fragment sizing against very large uniform files,
  where the 64 KiB default means ~760 fragments *per frame*) and a genuine second point in any
  sizing matrix — it is **not** a game project, so don't use it to represent a UE artist working
  copy. It's also the closest thing we have to the virtual-production/media use case.

  Note the two ~6.3 GB audio masters: single files far larger than any Stack O Bot asset, and the
  natural test for "edit a multi-GB file, transfer only changed chunks".

  Never import a corpus with a non-series client.
- **Synthetic generator** — required for large tier (no 1 TB sample exists to hand out) and for controlled sweeps. **Critical caveat: purely random bytes neither compress nor dedup — results from random data will be pessimistic and indefensible.** The generator must be *calibrated against the real samples*: match their file-size distribution (heavy-tailed), per-type compressibility, and measured fragment dedup ratio, then scale volume. Scripted "edits" mutate random spans in place (re-export simulation), never rewrite whole files.

Datasets live in the long-lived `rig/datasets` bucket (`lore-bench-datasets-<account>`), which is a
separate terraform stack from the backbone precisely so `terraform destroy` on the rig can never take
them with it. Prefix convention: `stack-o-bot/`, `lyra/`, `city-sample/`, `synthetic/<seed>/`.

Calibration is itself the first harness task: import Stack O Bot and Lyra, measure fragment size distribution, dedup ratio, and compression via S3 inventory + DynamoDB counts, then tune the generator until its imports produce statistically similar storage behavior.

## Harness shape

- Workload driver replays role-based schedules against a deployment: N client processes (EC2 instances in-VPC for baseline; remote regions later for edge/multi-region work), each running the `lore` CLI per its role's schedule.
- AWS account access comes via a named CLI profile — parameterize `AWS_PROFILE`/region in tfvars and harness config; never hardcode account IDs.
- Every run records: tier profile + parameter overrides, dataset + generator seed, deployment terraform inputs, Lore build, region, warm/cold state.

## Open items

- Validate role rates and churn % with Lore's maintainers and/or a partner studio — these are the least-grounded numbers here.
- Measure Lyra/Stack O Bot actual import sizes and dedup ratios early; update the tier table with measured anchors.
- Decide the large-tier "many projects" mix (e.g., 1 flagship @ 500 GB + 5 mid @ 100 GB + long tail) once multi-project experiments are scheduled.
