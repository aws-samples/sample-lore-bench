# Instance shape and cache sizing — Lore v0.8.6

> **Lore** v0.8.6 (`4fa9870b86ef`) + upstream DynamoDB CAS fix · **sample-lore-bench** 1.0.0 · **Status**: reviewed · **Design**: [02 — instance and cache sizing](../../experiments/02-instance-and-cache-sizing.md) · **Harness**: [`rig/experiments/02-instance-cache/`](../../../rig/experiments/02-instance-cache/README.md)

Twenty-one measured configurations: a write-tier sweep (c8gd.2xlarge → c6gd.medium,
small tier, 3 clients; 9 cells), an edge-pod sweep (medium tier, 30 clients through
2 pods; 8 cells), a single-box ceiling (4 shapes), plus a pod-vs-direct concurrency
crossover (N = 1…29, 3 repetitions per point). One durable backend for the whole
series; the instance shape was the only variable per cell.

The same harness on Lore v0.10.1:
[`reference-configuration.md`](../lore-v0.10.1/reference-configuration.md). In this
document "01 §n" is a section of the v0.8.6
[fragment size sweep](fragment-size-sweep.md) and "v0.10.1 §n" a section of that
v0.10.1 document.

**Headline, part 1 (performance)**: instance sizing splits cleanly into two regimes.
**Interactive work barely notices server size** — median commit/status/small-sync
latency stays sub-second, within ~0.15 s of the $286/mo reference, all the way down to
a $28/mo Graviton2 write tier and half-priced pods (tails are noisier: drip p99 crosses
1 s on three shapes *including the reference*, so not a sizing effect — §2 pt 1).
**Bulk and fan-out work scales almost linearly with server vCPUs** — first imports,
cold hydration, and concurrent sync storms (reset-syncs in this series, §1) degrade
2–10× at the small shapes. Bulk ingest is cleanly attributed (write-tier CPU saturates
65% → 95% → 98% → 100% down the sweep during imports/hydration); the mediums' storm
knee is real but only partially attributed (§4).

**Headline, part 2 (reliability — the more important half)**: below a threshold of
provisioning, lore does not degrade gracefully — it corrupts. We reproduced **four
independent failure classes** under load, three of which silently hand clients bad data
or broken state (§5). At v0.8.6, the small-instance floor is set
by *integrity*, not latency, and mass-onboarding events need deliberate throttling on
any shape.

Architecture: [`02-instance-and-cache-sizing.png`](../../diagrams/02-instance-and-cache-sizing.png).

---

## 1. Conditions

| | |
|---|---|
| Lore | v0.8.6 (`4fa9870b86ef`) + the upstream DynamoDB CAS fix, cherry-picked (image suffix `-cas1`; see [`rig/patches/README.md`](../../../rig/patches/README.md)) — **stock 64 KiB fragments** (what customers run; worst-case per-fragment overhead makes small-shape results conservative) |
| Server images | `loreserver:4fa9870b86ef-cas1` (digest `937e22f1…`); Graviton2 cells: `-cas1-n1` — **that tag has named two digests**: `27aba2fc…` (rust-only retune; SIGILLs on Graviton2 under load via `lore-base/build.rs` C flags; not used by any reported cell) and `6377bfa1…` (rust+cc retune; all `-n1` write tiers ran this one) |
| Client | the experiment 01 `frag64k` build (stock constants), sha in per-cell JSONL; driver c7gd.2xlarge (8 vCPU), members c7gd.large |
| Corpora | Stack O Bot versioned tree (1,970 files / 760,559,191 B); `meridian-subset-200` (200 × 47.5 MB frames / 9,956,779,600 B) |
| Backend | one generation for the series: `lore-dev-fragments-05bfcbf91b0e…` + 4 on-demand DynamoDB tables; request metrics enabled before any import |
| AMI pins | `ami-03d517821fcd27980` (pods, AL2023 arm64), `ami-0a4e17e19b87f7763` (write tier, ECS AL2023) — pinned for the series ([`ami-pins.env`](../../../rig/experiments/02-instance-cache/ami-pins.env)) |
| Trial isolation | whole-tree XOR per import (unique bytes); churn/mutation seeds scoped to (cell, node, op, run-stamp) — reruns can never be dedup-flattered |
| Sync verb | `lore revision sync --reset` for every storm and sync (see below) |
| Region | us-east-2; pricing = on-demand list |
| Raw data | per-op JSONL (`ok` flags + run stamps), CloudWatch windows, pod cache snapshots, 2 s resource-sampler series, per-cell `excluded-tags.tsv` with reasons. The harness writes it to `docs/results/data/02-instance-cache/`, which is gitignored and not part of the repository |

**Sync verb.** Every storm and sync in this series — the storm columns of §2 and §3,
the sync rows of §7 and the drip `sync` op — ran `lore revision sync --reset`.
`--reset` is the repair verb for a working copy believed corrupt: it diffs the whole
working tree against the target revision and re-materializes it. The storm timings are
therefore upper bounds for a plain sync at the same fan-out, and the per-client volumes
are reset-sync volumes that say nothing about what a routine sync costs (§6). Commit,
push, clone, import, hydration and status figures are unaffected. The harness in this
repository runs a plain `lore revision sync`, so a re-run measures plain-sync storms,
as in v0.10.1 §4 and §5, and does not reproduce these storm timings.

Cells `a-c6m`/`a-c6l`/`a-c7m-n1` inadvertently ran the `-n1` image **on the pods as
well** (single image variable for both tiers); their pod-path records carry that
caveat — their write-tier measurements (the sweep variable) are unaffected. The
codegen-isolation cell `a-c7m-n1b` (§2) does not carry it.

## 2. Write-tier sweep (small tier, 3 clients, both ingest paths)

Absolute measurements (direct path; pod path in the raw tables):

| write tier | $/mo | S5 cold hydrate 10 GB | import 10 GB (MB/s) | storm p50 direct / via pod | s8 commit p50 | drip commit p50/p99 |
|---|---|---|---|---|---|---|
| c8gd.2xlarge (ref) | $286 | 29.5 s | 449 | 5.9 / 5.6 s | 0.36 s | 0.49/1.08 s |
| c8gd.xlarge | $143 | 27.5 s | 323 | 5.8 / 5.6 s | 0.41 s | 0.55/0.66 s |
| c8gd.large | $72 | 49.5 s | 180 | 6.0 / 6.1 s | 0.39 s | 0.50/0.67 s |
| c9gd.medium | $39 | 82.9 s | 116 | 10.9 / 5.3 s | 0.38 s | 0.50/0.70 s |
| c8gd.medium | $36 | 108.8 s | 86 | 14.0 / 5.4 s | 0.39 s | 0.52/0.81 s |
| c7gd.medium | $33 | 164.8 s | 56 | 25.9 / 5.2 s | 0.43 s | 0.52/0.88 s |
| c6gd.medium (G2, custom `-n1` build) | $28 | 196.9 s | 48 | 28.1 / 5.1 s | 0.39 s | 0.55/1.04 s |
| c6gd.large (G2, `-n1`) | $56 | 88.5 s | 106 | 7.6 / 4.9 s | 0.41 s | 0.56/0.86 s |
| c7gd.medium + `-n1` image (a-c7m-n1b, codegen isolation) | $33 | 187.0 s | 55 | 20.9 / 4.9 s | 0.50 s | 0.47/1.47 s |

Every number above is direct-path; the **via-pod storm column is the sleeper finding:
pod-path storms hold ~5–6 s at EVERY write-tier shape** — a single warm reference pod
completely absorbs 3-way read fan-out even in front of the $28/mo Graviton2 write
tier. Pods take the read fan-out off the write tier here; for ingest, 01 §6a records a pod-path
import completing where the direct one did not.

What the table says:

1. **Interactive parity holds to the floor — at the median.** s8 and drip commit p50s
   stay sub-second on every shape including $28/mo Graviton2, worst case +0.14 s
   (s8 p50 on the `-n1` build: 0.36 → 0.50 s, a +38% relative flag far below the
   0.25 s materiality floor; stock shapes stay within ±17%). Tails: drip commit p99
   crosses 1 s on three shapes *including the reference* (1.08 s ref, 1.04 s c6gd,
   1.47 s `-n1`) — at n≈44–73 drips the p99 is the sample max, and the `-n1` +0.39 s
   p99 delta exceeds the materiality floor and is unexplained. A 2–3 person team
   doing routine work cannot feel the median difference.
2. **Bulk scales with vCPUs, almost linearly.** Import throughput: 449 → 323 → 180 →
   86–116 MB/s for 8 → 4 → 2 → 1 vCPUs. A 100 GB studio migration: ~4 min at reference,
   ~10 min at c8gd.large, ~15–35 min at a medium (or route it through a pod — 01 §6a).
3. **Concurrency knees at ≤1 vCPU.** The 3-way storm holds parity through c8gd.large,
   then 1.8×→4.7× at the mediums. The knee is real but its server-side attribution is
   unresolved: in the storm windows the medium write tiers peaked at only ≤60% CPU
   and burst 2–6× *above* their ~0.5 Gbps baseline network allowance (§4).
4. **Generation matters more than price at the floor**: same-vCPU storms run
   +84% (c9gd) / +135% (c8gd) / +337% (c7gd) / +375% (c6gd-n1) vs reference — the
   newest medium beats the two-generations-old one ~4× for $6/mo more.
5. **The Graviton2 floor is real but not shippable**: it requires a custom build
   (§5.5), and stock binaries SIGILL.
6. **Codegen isolation (a-c7m-n1b)**: the portable `-n1` build on the *same*
   c7gd.medium hardware costs nothing on bulk ingest (55 vs 56 MB/s). Cold hydration
   ran +13% wall-clock (187.0 vs 164.8 s) — but that is n=1, cross-day, and the
   shared seed repo grew by four ~200 MB deltas between the two measurements; the
   n1b clone received ~10% more bytes, so the per-byte codegen penalty may be as
   low as ~3%. s8/storm deltas sit within noise and cross-day drift (s8 +16% at
   sub-second absolute; its direct storm was 19% *faster* than stock a-c7m — treat
   storm codegen deltas as noise). Either way the isolation cell bounds the build
   penalty at ≲13% on the worst axis: c6gd.medium's large storm and import deficits
   (pt 4) are predominantly hardware generation, not the custom build.
7. Sub-second per-op overhead (repository status) inflates ~5× below 4 vCPUs
   (30 ms → ~150 ms) — real, consistent, immaterial for sizing (envelope uses a
   0.25 s materiality floor).

**Small-tier recommendation**: **c8gd.large at $72/mo** — parity on everything
a small team feels daily; pays only on first import (2.5× slower) and cold rebuilds.
c8gd.xlarge ($143) if regular large imports matter. **Do not deploy 1-vCPU write tiers
with v0.8.6** regardless of the attractive $28–39 price — not for speed, but because
that is where integrity failures concentrate (§5.1).

## 3. Edge-pod sweep (medium tier, 30 clients through 2 pods)

The storms here are 15-client-per-pod reset-syncs (§1), and raw storm seconds are not
comparable across cells: the volume each client pulled differed ~3× between cells,
depending on how many deltas the storm repository carried when the cell ran (§6,
§11.3). The comparable quantities are **per-client delivery rate** at the stated rx
per client and, derived from it, each pod class's **aggregate delivery ceiling** —
which the samplers corroborate where coverage exists (§11.6): large-class pods pinned
at 100% CPU with net plateaued at 0.9–1.0 GB/s during storms (b-c8l's storm; an
excluded storm on b-m8l, whose tabled storm has no sampler); c8gd.xlarge pods reached
~1.5 GB/s at 90–94% CPU (an excluded storm on b-wl and b-ref's 30-client drip burst —
b-ref's own storm, the lowest-volume one, peaked at just 607–674 MB/s at ~40% CPU,
consistent with headroom at low volume):

| pods (2×) | $/mo (pods) | cold hydrate 10 GB | storm p50 (rx/client) | delivery MB/s/client | drip commit p99 | canary p99 | verdict |
|---|---|---|---|---|---|---|---|
| c8gd.xlarge (ref) | $286 | 28 s | 10.5 s (0.61 GB) | 58 | 0.86 s | 0.11 s | REF |
| c8gd.large | $143 | 50 s | 13.1 s (0.74 GB) | 57 | 0.73 s | 0.13 s | per-client delivery parity with REF |
| c7gd.large | $132 | 80 s | 33.2 s (1.78 GB)¹ | 54 | 0.70 s⁴ | 0.15 s | at the large-class ceiling |
| m8gd.large | $168 | 46 s | 31.7 s (1.97 GB)¹ | 63 | 0.69 s | 0.17 s | at the large-class ceiling |
| c8gd.medium | $72 | 112 s | 51.8 s (1.01 GB) | 19 | 2.35 s | **7.9 s** | **disqualified — see §5.2/§5.3** |
| c9gd.xlarge | $312 | 30 s | 16.2 s (1.95 GB)¹ | 120 | 0.86 s | 0.17 s | parity incl. hydration; highest ceiling |
| write tier ↓ c8gd.xlarge | — | 26 s | 19.5 s (1.87 GB)¹² | 97 | 0.66 s⁴ | 0.15 s | within 15% |
| write tier ↓ c8gd.large | — | 56 s³ | 21.4 s (1.95 GB)¹² | 91 | 0.70 s⁴ | 0.13 s | hydration only |

¹ these cells (b-c7l, b-m8l, b-c9x, b-wx, b-wl) ran their tabled storm against a storm
repository carrying more deltas, so each client pulled ~3× the reference row's
volume; raw seconds are not comparable with the other rows, the delivery rate at
the stated rx/client is.
² possible ≤2× oversized delta (§11.3, caveat C3) — rx suggests minor.
³ asymmetric hydration (56 s pod1 / 30 s pod2): pod1 hydrated against a cold small
write tier (its local tier filled from S3 first), pod2 against the then-warm one —
the write-tier size shows up in *pod* hydration, a real deployment coupling.
⁴ drip ran with 11 of 30 clients (§11.5) — lighter load than the other rows.

What the sweep says: **each pod class has an aggregate delivery ceiling.**

- At ~0.6 GB/client, a 15-client-per-pod storm needs <1 GB/s aggregate. Everything
  from c8gd.large up delivers it: large pods hold per-client throughput parity with
  the reference at half the price (57 vs 58 MB/s/client).
- At ~2 GB/client the same storm needs ~2 GB/s. Large-class pods cap at ~0.8–1.0 GB/s
  aggregate (54–63 MB/s/client), so the storm takes ~2× the wall-clock of
  xlarge-class pods under the same load — the cleanest pair is b-c9x vs b-m8l,
  measured at equal history: 16.2 s vs 31.7 s. Sampler corroboration for the
  ceilings comes from other storms (the tabled ones on those cells have no samplers,
  §11.6): b-m8l's excluded storm pinned both pods at 100% CPU / 989–1028 MB/s at an
  even lower per-client volume, and b-wl's excluded storm drove its c8gd.xlarge
  pods to 1478–1503 MB/s at 90–93% CPU. The tabled storms' ceilings rest on
  client-side rx aggregates alone; c9gd.xlarge's 120 MB/s/client ≈ 1.8 GB/s
  aggregate is likewise inferred from client rx.
- These are reset-sync volumes. Whether a routine sync storm reaches a ceiling
  depends on plain-sync volume, which this series did not measure (§6). The
  c8gd.xlarge ceiling itself is visible, unchanged, under a plain-sync storm on
  v0.10.1 (v0.10.1 §5).
- **vCPU class sets the ceiling; generation and RAM barely move it** (c7gd.large ≈
  m8gd.large within ~15% per client).
- Interactive latencies are flat across every ≥2-vCPU pod shape: drip commit p99
  0.69–0.86 s on the cells whose drips ran with 29–30 clients, canary p99
  0.11–0.17 s (b-c7l/b-wx/b-wl drips ran with only 11 clients — excluded from the
  flatness comparison, §11.5) — pod sizing is invisible outside storms and hydration.
- Medium pods fail on *reliability*, not just throughput (19 MB/s/client): during a
  configured 15-minute light drip, 1 of 30 clients suffered **unrecoverable
  working-copy corruption** (§5.3), 6 more hit transient stage-abort/disconnect
  failures (§5.4 class) and recovered, and interactive tails blew out 60× (canary
  p99 7.9 s).

The write tier barely matters for pod-served storms (the two write-tier-sweep cells
delivered 97/91 MB/s/client through identical reference pods) — but it caps pod
hydration (footnote ³) and the direct-path safety valve.

**Medium-tier recommendation**: start at **2 × c8gd.large pods ($143/mo) +
c8gd.large-or-xlarge write tier** — and plan for the large-class ceiling. The
scale-out signal is pod CPU pinned at 100% with net tx plateaued at ~0.9–1.0 GB/s
during storms. At that point move to c8gd.xlarge pods ($286) — c9gd.xlarge (+$26/mo)
measured full parity with reference including hydration and the highest ceiling — or
add large pods to divide the fan-out (§7: keep per-pod sync fan-out ≤~15 clients).
Never medium pods at this client count with v0.8.6.

## 4. Bottleneck attribution

The per-cell samplers attribute what they can (peaks over 10 s windows), with the
gaps stated:

- **Imports and cold hydration are CPU-walled.** Write-tier CPU peaks 65% (2xl) →
  95% (xl) → 98% (large) → 100% run down the sweep, and the 100% peaks sit in the
  mer-import/hydration windows. (Coverage caveat: the 100%-at-medium evidence is
  from c8gd/c9gd mediums and the `-n1` isolation cell — a-c7m's write-tier sampler
  is empty and a-c6m's covers only an idle gap, §11.6.)
- **The mediums' storm knee is NOT cleanly attributed.** In the storm-direct windows
  the medium write tiers peaked at only ~39–60% CPU, and net peaked at 148–347 MB/s
  — bursting 2–6× *above* the ~0.5 Gbps (62.5 MB/s) baseline allowance, not pinned
  at it. The knee is measured and real (§2 pt 3) but these samplers don't explain
  it; candidates (unverified): burst-allowance dynamics, server-side concurrency or
  allocator limits at 1 vCPU.
- Pods under the A-suite (3 clients + pod-path imports): 686–720 MB/s net peaks —
  burst-window rates, ~3× the c8gd.xlarge 1.9 Gbps baseline; long transfers would
  settle to baseline — a caution for storms larger than the burst bucket. Under the
  B-suite 15-client storms the pods hit the §3 ceilings — large-class 100% CPU at
  0.9–1.0 GB/s, c8gd.xlarge ~1.5 GB/s at 90–94% — with the §3/§11.6 provenance
  caveat that the sampler corroboration at ~2 GB/client comes from excluded storms
  and b-ref's drip burst, not the tabled storms.
- The durable backend was never the *bulk-path* constraint (consistent with
  experiment 01 at far higher request rates), but it was not error-free: **zero
  DynamoDB throttle events anywhere**; S3 request metrics recorded **38 5xx in 5 of
  the 21 sweep cells** (a-c8x 21, a-c7m-n1b 5, a-c8l/a-c7m/a-c6m 4 each), none of
  which surfaced as a failed phase — **plus 651 5xx in the A2 crossover** (46 in the
  a2cp29r1 window, 605 in a2cp29r2), where the 605-burst coincides exactly with the
  29-way pod commit repetition that lost all 28 recorded committers (§7 fn²).
  Correlation, not resolved causation — the collapse may be pod-driven,
  backend-driven, or coupled — but "the backend never mattered" does not survive
  that window. Flag for upstream: a transient S3 5xx is exactly the kind of
  fragment-read failure §5.1 shows lore-server does not retry; whether these events
  trigger §5.1 is unverified, but the no-retry path makes each one a potential
  silent-corruption event.

## 5. Reliability under load — four failure classes (the section to read)

Everything below reproduced on **stock v0.8.6 at recommended shapes**, was caught by
harness integrity gates (never by lore's own exit codes), and is raw-data-backed.

1. **Silent clone truncation** (3 independent reproductions): under hydration/fan-out
   load, a server-side fragment read fails (`Address not found`, `error.rs:29`) with
   **no retry** — the object was verified present in S3 — and the client prints
   `Clone complete`, leaving `*.~loretemp` files. Archived worst case: 15-way
   cold-pod mer onboarding (scenario S2) corrupted **every client in the batch**
   (15 of 15), most reporting `Clone complete` at 38/200 files with `.~loretemp`
   remnants (23 such logs archived). *Any* under-provisioned or briefly-degraded
   tier can hand out corrupt working copies that look successful.
2. **Pod replication wedge**: sustained 15-way cold fan-out through one pod wedges the
   pod↔write-tier replication client (`Failed to regenerate client`, permanent until
   container restart), taking the pod offline for new work. Mass onboarding needs
   batching (≤5-way per pod converged; 15-way broadside did not).
3. **Client working-copy corruption on connection drop**: interrupted commits leave
   `Failed to deserialize revision state: anchor branch is missing` — permanent, needs
   re-clone. Incidence in-series: 1 of 30 clients during the b-c8m drip against
   saturated medium pods (6 more clients hit transient §5.4-class errors there and
   recovered); the same client instance shows the identical corruption in the
   preceding b-c8l cell, so onset may predate the medium-pod drip. A permanent,
   reproduced failure mode, at low incidence.
4. **Stage abort (`call.rs:290` SIGABRT, exit 134)**: stochastic and **common on
   bulk stages**: every A cell logged 3–9 aborts on ~33 MB stages, 5 of 8 B cells
   hit it on 950 MB (20 × 47.5 MB) stages, and the A2 storms alone produced dozens;
   never observed on KiB–MiB interactive stages. Two sub-modes
   (panic-after-durability and panic-before-durability). Compounding
   hazard: a failed stage leaves uncommitted changes that silently *stack into the next
   commit* (two deltas in this series were oversized this way; the harness refuses
   to write a delta onto a writer copy that is still dirty).
5. **Graviton2 portability**: two tuning knobs, not one — `.cargo/config.toml`
   `target-cpu` *and* `lore-base/build.rs` `-mcpu` for the vendored C (rpmalloc).
   Patching only the first yields an image that boots, serves, passes health checks,
   and SIGILLs on the first real request (exit 137→132 observed live).
6. **Concurrent `repository create`** is flaky at ~30-way (races; ~1 in 30 fails).

On v0.10.1 (v0.10.1 §6): classes 1 and 4 did not reproduce; class 2 reproduced at
29-way fan-out, with a host-memory-exhaustion signature, and not at 15-way; classes 3 and 5 were
not exercised; class 6 did not recur against a healthy server.

## 6. Reset-sync volume per client (not a routine-sync cost)

Every sync in this series is a reset-sync (§1), so the bytes each client received are
what `--reset` re-pulled, not what a routine sync of the same delta costs. That cost
was not measured on v0.8.6; plain-sync volume is measured in v0.10.1 §4. The volumes
are recorded here because they are the load behind the storm timings in §2 and §3:

- **sob storm repos, ~33 MB delta** (suite A): 1.3–2.1 GB per client, where a
  full sob clone receives ~0.83 GB. Per-client rx *fell* with the number of deltas
  on the repo (~1.8 GB early → ~1.3 GB by positions 7–8).
- **mer storm repo, 210 MB (200 MiB) delta** (suite B): per-client rx grew with the
  number of deltas on the repo, then plateaued around 1.9–2.0 GB:

  | deltas landed on the storm repo | 1 | 2 | 3 | 4 | 5 | 7 | 9 |
  |---|---|---|---|---|---|---|---|
  | per-client sync rx | 0.61 GB | 0.74 GB | 1.01 GB | 1.51 GB¹ | 1.70 GB¹ | 1.87 GB | 1.95 GB |

  ¹ from the excluded first storms of b-m8l/b-wl — their timing stats are not used
  (§11.3), but the received-bytes-vs-position points stand.

The two corpora moved in opposite directions: under `--reset` the volume is
delta-shape/corpus-specific, not a law of repo age. Its consequence inside this
document is that §3 compares delivery rate at a stated rx per client — even
throughput is not drift-immune (§11.3).

## 7. A2 — when does the first pod pay for itself?

3 repetitions attempted per point (completion in §11.7), homogeneous 2-vCPU clients,
reference shapes, sob repos; syncs are reset-syncs (§1):

| concurrent clients | 1 | 4 | 8 | 16 | 29 |
|---|---|---|---|---|---|
| sync p50, direct | 6.0 s | 5.3 s | 6.8 s | 11.8 s | 21.4 s |
| sync p50, via pod | 5.9 s | 5.4 s | 8.1 s | 15.2 s | DNF¹ |
| commit p50, direct | — | 0.7 s | 1.1 s | 1.4 s | 2.2 s |
| commit p50, via pod | 0.8 s | 0.9 s | 1.2 s | 1.9 s | 3.5 s² |

¹ **DNF — a measured limit**: at 29-way reset-sync fan-out through a single pod, the
pod collapsed: every syncer exhausted its 10 reconnection attempts
(`Reconnecting … attempt 11 / 10`) and timed out — the §5.2 failure mode at its cliff.
The direct write tier survived the identical 29-way load at 21.4 s p50. (On v0.10.1 a
29-way plain sync through one pod completed in both repetitions, but only after the
pod's server was OOM-killed and restarted mid-storm — v0.10.1 §5.)
² one fully-valid repetition: rep 0 completed 24/29 commits (4 stage casualties, 1
commit failure); a second repetition lost **all 28** recorded committers — during
which the backend recorded a 605-event S3 5xx burst (§4), so that collapse's
attribution (pod vs backend vs coupled) is unresolved; the third left no records.
3.5 s is the good-rep number. (On v0.10.1 the 29-way commit storms completed without
a failure on either path — v0.10.1 §5.)

At sob scale, **the reference write tier absorbs 29 concurrent *sync* clients
gracefully** (all 29 direct syncs completed in every rep; p50 scales ~3.6× from
1→29). **Commit storms were not graceful on either path**: each 29-way direct rep
shed 6–8 of 29 clients at terminal stage failures, and in one rep only 4 of 29
clients advanced the branch end-to-end (19 pushes died in a ~50 s
`Request handler timeout exceeded` episode) — the 56–63 s commit tails in the table
trace to that server-side stall, not to §5.4 stage retries. The pod's distinctive
commit failure is *whole-repetition collapse* (fn²) versus the direct path's
per-client casualties; its one clean rep completed at a better rate (24/29) than
any direct rep. The pod's value in-region is a large import that completes through it where the
direct one did not (01 §6a), read
fan-out absorption at moderate concurrency (§2's flat via-pod storms), cache
locality, and WAN placement — but a lone pod is a *narrower* pipe than the write
tier for synchronized sync storms, and medium-tier deployments should size N-pods
to keep per-pod sync fan-out ≤~15 clients. **For a small in-region team, the first
pod is justified by reliability/geography, not concurrency below ~30 clients.**

## 8. Single-box ceiling (variant C)

All three stores (fragments, metadata, cache) local on the box's NVMe — no S3, no
DynamoDB, no pods. Workload driven by the 8-vCPU driver client; no storm/drip phases
(this variant normalizes per-operation costs, it doesn't test concurrency):

| shape | $/mo | import sob/mer (MB/s) | clone sob cold/warm | clone mer cold | s8 commit p50 |
|---|---|---|---|---|---|
| c8gd.medium | $36 | 109 / 91 | 4.9 / 2.3 s | 54.0 s | **DNF — 0/20 (below)** |
| c8gd.large | $72 | 304 / 198 | 2.4 / 1.9 s | 28.9 s | 0.05 s |
| c8gd.xlarge | $143 | 324 / 413 | 2.2 / 2.0 s | 30.1 s | 0.05 s |
| c8gd.2xlarge | $286 | 351 / 496 | 1.8 / 1.8 s | 30.3 s | 0.04 s |

Three results:

1. **Interactive commits are ~8–10× faster without the DynamoDB round-trip**: s8 p50
   0.04–0.05 s vs 0.36–0.50 s on every backend-path shape (§2). Per-operation metadata
   latency, not fragment I/O, dominates small commits — the strongest per-op
   normalizer in the series, and a preview of what experiment 03 (metadata store
   alternatives) has to win.
2. **The S3+DynamoDB backend costs little bulk throughput**: single-box mer import
   peaks at 496 MB/s vs 449 through the backend at the same 8-vCPU shape (~10%); at
   1 vCPU both paths are CPU-walled at parity (91 vs 86 MB/s). The backend buys
   durability nearly for free on throughput.
3. **1-vCPU integrity concentration extends to the single box**: on c8gd.medium every
   one of 20 s8 cycles failed — `Failed to create local store: Failed to recover
   pending level transition for group: failed to fill whole buffer`
   (`lore-storage/src/immutable_store.rs:34`). The *recovery-failure signature
   itself recurred across the series* on client-side local stores (a2 storms,
   b-c9x/b-m8l drip clients, a-c7m-n1b), where it recovered on retry; what is
   unique to c-c8m is the location (the server's repo store) and the outcome — it
   **never recovered** within the cell (0/20). The three larger shapes ran the
   identical sequence clean. (The c-c8m suite aborted at this failure: its JSONL
   comes from the results-bucket mirror and it has no resource-sampler series —
   §11.6.)

A single box is the true minimum for a 1–3 person team — with the hard caveat that
instance-store NVMe is ephemeral: an instance stop or failure loses the repository.
It is a viable deployment only with external backup discipline (or as a disposable
mirror of a repo mastered elsewhere).

## 9. Sizing matrix (question 1 deliverable)

| tier | recommended start | $/mo compute | what you give up | never do (v0.8.6) |
|---|---|---|---|---|
| Solo / hobby (1–3, <10 GB) | single box c8gd.large (§8) — commits ~10× snappier than any backend config | ~$72 | durability: ephemeral NVMe needs external backup | 1-vCPU anything (§5.1, §8.3) |
| Small (2–5, ≤20 GB) | c8gd.large write tier, no pods | $72 (+$5–25 backend) | imports 2.5× slower; cold rebuild ~2× | 1-vCPU write tier |
| Small, import-heavy | c8gd.xlarge write tier | $143 | −28% on biggest imports only | — |
| Medium (20–40, 50–200 GB) | 2 × c8gd.large pods + c8gd.xlarge write tier; step up to 2 × c8gd.xlarge (or c9gd.xlarge) pods ($286–312 for the pods) on the §3 scale-out signal | ~$286 | pod cold-hydration 2× on replacement; storms above the large-class delivery ceiling run ~2× longer than on xlarge-class pods (§3) | medium pods |
| Any tier, mass onboarding | batch ≤5 clients/pod; verify trees post-clone | — | — | uncontrolled S2 fan-out |

## 10. What a full series takes

21 cells plus the A2 crossover took ~48 h wall-clock and ~a dozen recovery
interventions, every one of which traced to a §5 failure class or an infrastructure
edge (ECS drain-hook wedge during image-change rolls; managed-scaling surplus
instances; one hung EC2 node poisoning SSM batches; awsvpc netns-invisible task
traffic). The raw data keeps every `ok=false` record; excluded measurements are
listed per cell in `excluded-tags.tsv` with reasons and selected out by run-stamp,
never edited.

## 11. Limitations — read before quoting

1. n=1 per cell for imports/hydration (storms n=3–15/point, drip n≈700–900/cell).
2. Small-tier absolute MB/s are client-influenced above ~2 vCPUs (driver is 8-vCPU);
   cross-cell *ordering* is the reliable signal.
3. Five of the eight B-cell storms in the §3 table (`b-c7l`, `b-wx`, `b-wl`, `b-c9x`,
   `b-m8l`) ran against ~3× the reference cell's per-client reset-sync volume (§6).
   Cross-cell comparisons are only clean at matched history positions (deltas on the
   storm repo) — §3 therefore reports delivery rate with the rx/client alongside.
   Even per-client *throughput* is not history-immune (delivery rate rises with
   per-client volume on under-utilized pods). `b-m8l` and `b-wl` each also have an
   excluded first storm: its timings are not used, its sampler series and received
   bytes are (§3, §6). Caveat C3: the tabled `b-wx`/`b-wl` storms may carry ≤2×
   oversized deltas (§5.4 stacking); rx suggests minor.
4. `a-c6m`/`a-c6l`/`a-c7m-n1` pod-path records ran `-n1` pods (see §1). `a-c7m-n1b`
   ran after the rest of the A sweep: its storm/drip comparisons against it carry
   cross-day drift (§2 pt 6).
5. Drip coverage per B cell (clients with ok commits): 30 (b-ref),
   29 (b-c8l/b-c8m/b-m8l/b-c9x), and **11** (b-c7l/b-wx/b-wl — their drips used a
   fixed 11-client subset, ~1/3 the load of the cells they sit beside; §3
   marks those rows and excludes them from the flatness comparison).
6. Sampler coverage gaps: the tabled storms of `b-c7l`/`b-c9x`/`b-wx`/`b-m8l`/`b-wl`
   have no sampler series (they ran through a mid-cell resume, which skips the
   sampler-start phase) — the §3 ceiling corroboration therefore comes from b-c8l's
   storm, the excluded first storms of b-m8l and b-wl, and b-ref's 30-client drip
   burst (b-ref's own storm ran far below ceiling); the tabled storms' ceilings on
   those five cells rest on client-side rx aggregates. `b-c8m` lacks its pod1
   series; a-c7m's write-tier sampler is empty and a-c6m's covers only an idle gap.
   Variant C: the `c-c8m` suite aborted at the §8.3 s8 failure — no s8/drip data at
   that shape; its JSONL comes from the results-bucket mirror and it has no sampler
   series.
7. A2 29-way pod commit stats rest on one fully-valid repetition (§7 footnote ²);
   the sync-direct N=4/16/29 points completed 2 of 3 repetitions (third rep aborted
   at delta prep).
8. Corpora are 0.7–10 GB; 100 GB+ behavior extrapolates via experiment 01's
   full-corpus data (01 §6).
9. All prices list, us-east-2 on-demand; no RI/SP math.
10. S7 (messy merge) not run; metadata-path shapes remain untested (experiment 03).
11. **Every measured sync used `lore revision sync --reset`** (§1). Storm and §7 sync
    timings are reset-sync timings; the drip `sync` op timed a forced working-tree
    re-diff rather than a no-op sync; what a routine sync costs was not measured (§6).

## 12. Upstream findings (ordered)

1. §5.1 — no-retry fragment reads + clients reporting success with temp files
   remaining: silent corruption on recommended hardware (reproduced 3×). Note
   §4's S3 5xx clusters as a candidate trigger for the no-retry path — including
   the 605-event burst coincident with the A2 29-way commit collapse.
2. §5.3 — connection drop during commit permanently corrupts the working copy.
3. §5.4 — stage SIGABRT scales with staged bytes; failed stages silently stack.
4. §5.2 — pod replication client wedges permanently under fan-out.
5. §8.3 — store recovery failure (`failed to fill whole buffer`) recurs across the
   series on client local stores (recovers on retry) and permanently wedged a
   1-vCPU box's repo store (0/20 commits; `immutable_store.rs:34`).
6. §5.5 — Graviton2 needs both codegen knobs; ship portable (or dual) builds.

## Reproducing

```bash
rig/experiments/02-instance-cache/seed-series.sh        # once per series
rig/experiments/02-instance-cache/run-cell.sh a-ref     # then each cell
rig/experiments/02-instance-cache/a2-crossover.sh
rig/experiments/02-instance-cache/run-singlebox.sh c8gd.large
python3 rig/experiments/02-instance-cache/analyze.py    # all tables
```

Harness detail and invariants: [`rig/experiments/02-instance-cache/README.md`](../../../rig/experiments/02-instance-cache/README.md).
The series ran the v0.8.6 images named in §1; `rig/build-loreserver.sh` builds the Lore
release this repository pins unless given another commit. Storms in a re-run are plain
syncs (§1).
