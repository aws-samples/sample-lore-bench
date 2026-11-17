# Fragment size sweep — Lore v0.8.6

> **Lore** v0.8.6 (`4fa9870b86ef`) + upstream DynamoDB CAS fix · **sample-lore-bench** 1.0.0 · **Status**: reviewed · **Design**: [01 — fragment size sweep](../../experiments/01-fragment-size-sweep.md) · **Harness**: [`rig/experiments/01-fragment-sweep/`](../../../rig/experiments/01-fragment-sweep/README.md)

Five patched client+server builds, expected fragment size **64 KiB → 1 MiB**, measured on two
corpora at opposite ends of the file-size axis, on **both ingest paths** (edge pod and
direct-to-write-tier).

Results on Lore v0.10.1, which include this harness's 105 GB import on both paths:
[`reference-configuration.md`](../lore-v0.10.1/reference-configuration.md), cited below as
"v0.10.1 §n". "The baseline" is [`stackobot-baseline.md`](stackobot-baseline.md).

**Headline**: fragment size changes **request cost by 4–15×** and **churn upload cost by 2–3×** in
opposite directions, while leaving **stored bytes and clone time essentially unchanged**. The optimum
is therefore set by a customer's churn-to-clone ratio, not by their file sizes — which is *not* what
we predicted. Recommendation is workload-dependent: **≥512 KiB for media/VFX, 128–256 KiB for game
projects.** The only axis the 64 KiB default wins is uploaded-bytes-per-edit, and §7 prices that
advantage at pennies-to-dollars per month against request and ingest costs that run 2–4× larger.

At 105 GB scale the default stops being merely expensive: the **64 KiB direct-to-write-tier import of
the full media corpus never completed** — 1.70% of its S3 PUTs were throttled, throughput collapsed
from 1,869 to 203 PUT/s, and we stopped it at 62 minutes and 72% done. The same corpus through an
edge pod took 8m45s. See §6a: the observation is solid; why the pod path completed is not
established.

Architecture: [`01-fragment-size-sweep.png`](../../diagrams/01-fragment-size-sweep.png) (it shows
this series' image tags, and the harness's `clone --view` sparse step; this series measured
another sparse command, see limitation 4)

---

## Conditions

| | |
|---|---|
| Lore | v0.8.6 (`4fa9870b86ef`) + the upstream DynamoDB CAS fix, upstream commit `2f780ca` (see [`rig/patches/README.md`](../../../rig/patches/README.md)) + one variant patch per point ([`rig/patches/variants/`](../../../rig/patches/variants/README.md)) |
| Server images | `loreserver:4fa9870b86ef-cas1` (64k) and `…-cas1-frag{128k,256k,512k,1m}`, linux/arm64, on **both** write tier and edge pods |
| Clients | built from the same tree per point, `s3://lore-bench-datasets-…/clients/<label>/lore`; sha256 in the table below |
| Client node | `c7gd.2xlarge` (8 vCPU), Ubuntu 24.04, data path on NVMe instance store, page cache dropped before every clone |
| Server | 2× `c8gd.xlarge` edge pods + `c8gd.2xlarge` ECS write tier, `auth_mode=none`, us-east-2 |
| Backend | **fresh S3 bucket + 4 fresh DynamoDB tables per point** (`terraform destroy -target=module.lore.module.data`) — bucket name recorded per point below |
| Corpora | Stack O Bot versioned tree (1,970 files / 760,559,191 B); `meridian-subset-200` (200 UHD TIFF frames / 9,956,779,600 B, tar sha256 `398d3642…`) at all 5 points; full `meridian-finishing` (1,857 files / **105,625,533,699 B**) at 2 points |
| Trial isolation | every import ran against a **whole-tree XOR** with a distinct byte, so backend dedup cannot flatter a later trial |
| Raw data | per-op JSONL, CloudWatch windows, fragment inventories, pod cache sizes — the harness writes them to `docs/results/data/01-fragment-sweep/` (gitignored, not part of the repository) |

Per-point provenance:

| point | (MIN, EXPECTED, THRESHOLD) | image tag | client sha256 | fragments bucket |
|---|---|---|---|---|
| frag64k | 32 KiB, 64 KiB, 256 KiB (stock) | `4fa9870b86ef-cas1` | `f9d81f65a535…` | `lore-dev-fragments-f627623aab97…` |
| frag128k | 64 KiB, 128 KiB, 512 KiB | `…-cas1-frag128k` | `50349c279a56…` | not recorded here |
| frag256k | 128 KiB, 256 KiB, 1 MiB | `…-cas1-frag256k` | `db25ac89d4e7…` | not recorded here |
| frag512k | 256 KiB, 512 KiB, 2 MiB | `…-cas1-frag512k` | `61b210680101…` | not recorded here |
| frag1m | 512 KiB, 1 MiB, 4 MiB | `…-cas1-frag1m` | `b463bbffcd1c…` | `lore-dev-fragments-3817b9c900de…` |

**THRESHOLD scales with EXPECTED (stock 1:2:8 geometry)** — rationale, and the knock-on constants,
in [`rig/patches/variants/README.md`](../../../rig/patches/variants/README.md). The short version: FastCDC
requires min < avg ≤ max, so the 512k and 1M points cannot exist with THRESHOLD pinned at 256 KiB;
and the "small files aren't fragmented" cutoff moving with it is a genuine consequence of the choice,
which the results below show dominates the small-file corpus.

---

## 1. Storage is invariant. Fragment size does not change what you store.

| point | SOB fragments | SOB stored | ratio to source | mean fragment | meridian fragments | meridian stored | ratio | mean fragment | fragments/frame |
|---|---|---|---|---|---|---|---|---|---|
| frag64k | 10,205 | 673 MB | **0.885** | 64 KiB | 80,564 | 5.65 GB | **0.568** | 69 KiB | 403 |
| frag128k | 5,831 | 673 MB | 0.885 | 113 KiB | 40,453 | 5.71 GB | 0.574 | 138 KiB | 202 |
| frag256k | 3,868 | 672 MB | 0.884 | 170 KiB | 20,485 | 5.66 GB | 0.569 | 270 KiB | 102 |
| frag512k | 2,907 | 673 MB | 0.884 | 226 KiB | 10,381 | 5.61 GB | 0.563 | 528 KiB | 52 |
| frag1m | 2,421 | 673 MB | **0.885** | 271 KiB | 5,390 | 5.58 GB | **0.561** | 1011 KiB | 27 |

Two things to take from this table.

**Stored bytes move by less than 1% across a 16× fragment-size range** (SOB 0.885 → 0.885; meridian
0.568 → 0.561). Compression is per-fragment and zstd finds the same redundancy at any of these block
sizes; first-import dedup is near zero either way. So the S3 *storage* line in a cost model is
independent of fragment size — only the *request* lines move.

**Object count does not scale the way EXPECTED does, and the gap between corpora is the finding.**
Meridian's mean fragment tracks EXPECTED almost exactly (69 → 1011 KiB, a 14.9× object reduction for
a 16× size increase) because every file is 47.5 MB of picture and gets chunked. Stack O Bot's mean
fragment only reaches 271 KiB at the 1 MiB point — a 4.2× reduction — because most of its files are
smaller than THRESHOLD and are stored **whole, in one fragment**, no matter how large the setting is.
The distributions show it directly:

| point | SOB p10 | p50 | p90 | p99 | max |
|---|---|---|---|---|---|
| frag64k | 2,324 | 68,887 | 120,493 | 195,598 | 262,144 |
| frag128k | 2,092 | 124,112 | 235,974 | 392,642 | 524,288 |
| frag256k | 2,023 | 134,501 | 427,095 | 699,777 | 1,048,576 |
| frag512k | 1,834 | **5,971** | 737,692 | 1,432,056 | 2,097,152 |
| frag1m | 1,733 | **3,124** | 1,195,243 | 2,483,537 | 4,194,304 |

At 512k and above the SOB **median object collapses to a few KB**: past that point the median object
is no longer a chunk of a big asset, it's an entire small asset stored whole. Anyone modelling cost
from `EXPECTED` alone will be wrong by 4× on a game corpus. Measure the distribution.

## 2. Request cost — the dominant effect, and it favors larger fragments for both corpora

Scaled from measured fragment counts (us-east-2: S3 PUT $0.005/1k, GET $0.0004/1k, DynamoDB
on-demand write $0.625/M with **2 rows per fragment** at v0.8.6):

| point | Stack O Bot per TiB | meridian per TiB |
|---|---|---|
| frag64k | **$98.11** (14.75M frags) | **$59.16** (8.90M frags) |
| frag128k | $56.06 (8.43M) | $29.71 (4.47M) |
| frag256k | $37.19 (5.59M) | $15.04 (2.26M) |
| frag512k | $27.95 (4.20M) | $7.62 (1.15M) |
| frag1m | **$23.27** (3.50M) | **$3.96** (0.60M) |

Breakdown at the endpoints (import PUTs / DynamoDB writes / one full-clone GETs):
SOB 64k = $73.76 / $18.44 / $5.90; SOB 1M = $17.50 / $4.37 / $1.40;
meridian 64k = $44.48 / $11.12 / $3.56; meridian 1M = $2.98 / $0.74 / $0.24.

Going from 64 KiB to 1 MiB is **4.2× cheaper per TiB ingested for the game corpus and 14.9× cheaper
for media**. This is where the money is: for a 50 TB large-tier studio, the difference between 64 KiB
and 256 KiB is roughly **$3,000 vs $750** in one-time ingest requests for game content, repeated on
every full re-ingest and partially on every clone.

**Second-order effect confirmed**: S3 Intelligent-Tiering ignores objects smaller than 128 KB —
they are never monitored, never tiered, and always bill at the Frequent-Access (= Standard) rate.

| point | SOB objects >128 KiB | SOB bytes in them | meridian objects >128 KiB | meridian bytes |
|---|---|---|---|---|
| frag64k | 7.1% | **18.8%** | 4.7% | **12.2%** |
| frag128k | 48.4% | 84.6% | 50.1% | 70.2% |
| frag256k | 50.4% | 97.2% | 93.0% | 98.0% |
| frag512k | 36.7% | 97.9% | 97.9% | ~100% |
| frag1m | 25.2% | 98.0% | 96.2% | ~100% |

At the default, **81–88% of stored bytes are structurally invisible to Intelligent-Tiering**: the
64 KiB FastCDC distribution tops out at the 256 KiB THRESHOLD, so few chunks clear double the
target size. From 256 KiB up, effectively everything is eligible. The full tiering economics —
including the monitoring fee, which eats most of the eligible savings below 512 KiB — are worked
in §7.

## 3. Churn — the counter-pressure, and it is steep

Deterministic span mutations, fixed geometry across all points (SOB: 20 largest files × 5 × 64 KiB
spans = 6.55 MB changed; meridian: 4 frames × 16 × 640 KiB spans = 41.9 MB changed). "Amplification"
is stored-bytes delta ÷ bytes actually changed:

| point | SOB stored delta | amplification | new objects | meridian stored delta | amplification |
|---|---|---|---|---|---|
| frag64k | 20.2 MB | **3.08×** | 265 | 40.7 MB | **0.97×** |
| frag128k | 29.4 MB | 4.49× | 195 | 43.3 MB | 1.03× |
| frag256k | 46.0 MB | 7.02× | 158 | 46.9 MB | 1.12× |
| frag512k | 74.6 MB | 11.38× | 137 | 55.8 MB | 1.33× |
| frag1m | 122.7 MB | **18.72×** | 121 | 65.5 MB | **1.56×** |

(The frag64k point ran two churn commits — a crash-recovery artifact — so its row is measured from
the intermediate inventory that isolates a single commit, which is also why it has no instrumented
commit time in the raw data. Amplification is monotone in fragment size, as chunking theory
predicts.)

This is the real cost of coarse chunking and it is **not symmetric between corpora**. Editing a
64 KiB span dirties ~2 fragments at 64 KiB but a whole 1 MiB fragment (plus its neighbours) at the
1M point, so the game corpus pays **6× more uploaded bytes per byte changed** at 1 MiB than at
64 KiB. Media pays only 1.6× more, because its edit spans (640 KiB, sized to a realistic frame
re-render) are comparable to the fragment size anyway — the 0.97× at 64 KiB is essentially "changed
bytes ≈ uploaded bytes", i.e. dedup is already working perfectly and there is nothing left to win.

Bytes-per-edit is therefore the one axis the 64 KiB default genuinely wins. What that is worth in
dollars — a few cents to a couple of dollars a month in realistic scenarios, against request savings
that run 2–4× larger — is quantified in §7.

## 4. Throughput and latency — small gains, mostly on the media corpus

Commit is where fragments upload (push only advances the branch pointer — both timed separately;
push was 0.15–0.5 s everywhere and is not fragment-size sensitive).

| point | SOB pod s (MB/s) | SOB direct s (MB/s) | meridian pod s (MB/s) | meridian direct s (MB/s) |
|---|---|---|---|---|
| frag64k | 2.64 (288) | 2.44 (312) | 25.08 (397) | 22.34 (446) |
| frag128k | 2.37 (321) | 2.17 (351) | 22.64 (440) | 17.40 (**572**) |
| frag256k | 2.33 (327) | 2.17 (350) | 21.80 (457) | 17.43 (571) |
| frag512k | 2.27 (335) | 2.02 (**377**) | 20.85 (477) | 17.22 (**578**) |
| frag1m | 2.28 (334) | 2.03 (375) | 20.40 (**488**) | 17.74 (561) |

Commit throughput improves **16% (SOB) to 23% (meridian, pod path)** from 64 KiB to 1 MiB, with the
knee at 128–256 KiB and nothing after 512 KiB. The direct path is consistently faster than the pod
path (SOB ~9%, meridian ~15–28%), matching the baseline's both-paths result: for a single in-region
client the edge hop costs a little and buys nothing.

Clones barely move (page cache dropped per trial; cache warmth read from pod-side `/srv/urc` size,
not client wall time):

| point | SOB pod cold | SOB pod warm | meridian pod cold | meridian pod warm |
|---|---|---|---|---|
| frag64k | 2.34 | 1.93 / 1.89 | 28.73 | 29.31 / 29.02 |
| frag128k | 2.30 | 1.86 / 1.92 | 28.11 | 26.88 / 27.13 |
| frag256k | 2.13 | 2.05 / 2.11 | 26.42 | 27.41 / 27.64 |
| frag512k | 2.09 | 1.85 / 1.84 | 26.52 | 26.90 / 26.92 |
| frag1m | 2.13 | 1.92 / 1.90 | 27.14 | 26.03 / 25.82 |

Read throughput is **flat within ~8%** across the whole range — a 725 MiB clone is ~2 s and a 9.96 GB
clone ~27 s regardless of fragment size. Whatever the small-fragment default is buying, it is not
full-clone speed at this scale. Sparse sync (10 mid-reel frames = 497.8 MB, or 100 SOB files) is
likewise flat: 1.3 s for meridian at 64k, 0.68–0.76 s for SOB at every point, with received bytes
0.83–0.94× of content — i.e. **no measurable read amplification at any fragment size**, because
selective sync fetches whole files and whole-file fetches don't care how they were chunked.

## 5. S3 503 SlowDown: the one place 64 KiB actively breaks

Recorded, not hidden. Fragment keys are flat uniform hex, so this is S3's per-prefix 3,500 PUT/s
ceiling being hit:

| point | window | S3 PUTs | 5xx (SlowDown) | rate |
|---|---|---|---|---|
| frag64k | meridian direct import | 82,406 | **1,946** | **2.36%** |
| frag64k | meridian pod import | 80,593 | 13 | 0.02% |
| frag128k | meridian direct import | 40,407 | 9 | 0.02% |
| frag256k | meridian direct import | 20,530 | 4 | 0.02% |
| frag512k | meridian direct import | 10,548 | 6 | 0.06% |
| frag1m | meridian pod import | 5,581 | 10 | 0.18% |

The 64 KiB direct-path import ran at 446 MB/s → ~3,690 PUT/s, right at the documented limit, and
**2.36% of PUTs were throttled**. Every larger point stays two orders of magnitude below the ceiling
on the same corpus at higher MB/s. The retries are absorbed by the client (the import still
succeeded, and throughput was still the second-fastest 64k cell), but a customer running a
higher-concurrency ingest at 64 KiB will hit this wall harder, and the fix is either more prefixes
or bigger fragments.

**DynamoDB was never the constraint here**: zero write throttles at every point on every table. Peak
consumption at 64 KiB meridian was 80,460 write units in the commit's 22.3 s ≈ **3,600 writes/s per
table**, just under the 4,000/s a fresh on-demand table serves. Worth stating precisely because it
refines experiment 04's rule of thumb: that rule (writes/s ≈ 15 × ingest MB/s) was calibrated on
66 KiB fragments of `.uasset`; on this corpus the measured ratio is **8.1 writes/s per MB/s** at
64 KiB and falls proportionally with fragment size, because writes scale with *fragments*, not bytes.
Use `2 × MB/s ÷ mean_fragment_MB` instead.

## 6. Full-corpus confirmation: at 105 GB, 64 KiB stops being merely expensive and starts failing

Everything above uses a fixed 200-frame, 9.96 GB subset so all five points could be measured
affordably. Two points — the stock default and the far end — were also run against the **full
105.6 GB meridian corpus** (1,857 files: 1,833 TIFF frames plus two ~6.3 GB Dolby Atmos masters and
mp4/mxf deliverables), on a fresh backend each, same client node type as the subset runs.

| point | path | commit | MB/s | fragments | % of subset ×10.61 | stored | ratio | mean fragment |
|---|---|---|---|---|---|---|---|---|
| frag1m | pod | 454.6 s | 232 | 70,225 | 123% | 73.76 GB | 0.698 | 1026 KiB |
| frag1m | direct | 402.7 s | 262 | 70,962 | 124% | 73.76 GB | 0.698 | 1015 KiB |
| frag64k | pod | 525.4 s | 201 | 1,092,513 | 128% | 75.75 GB | 0.717 | 69 KiB |
| frag64k | direct | **aborted at 3,769 s** | **~30** | — | — | — | — | — |

Clones of the same corpus (n=1 each, and see the caveat below):

| point | clone | s | MB/s | integrity gate |
|---|---|---|---|---|
| frag64k | cold, via pod | 384.3 | 275 | passed (1,857 files, exact bytes, zero `.~loretemp`) |
| frag1m | cold, via pod | 762.9 | 138 | passed |
| frag1m | warm, direct | 361.4 | 292 | passed |

### 6a. The 64 KiB direct-path import did not finish

**This is the most important result in the sweep.** At 64 KiB, importing 105.6 GB straight to
the write tier degenerated into a retry storm and was **still running after 62 minutes** having
completed roughly 72% of its S3 PUTs, at which point we stopped it. The evidence:

| | |
|---|---|
| S3 PUTs completed | 785,781 of ~1.09M needed (72%) |
| S3 5xx SlowDown | **13,358 (1.70% of PUTs)** |
| PUT rate, first 5 min | 560,748 (1,869/s) — with 12,598 SlowDown in that window alone (2.25%) |
| PUT rate, next 5 min | 164,138 (547/s) |
| PUT rate, following 5 min | 60,878 (203/s) |
| Client state at 62 min | 7 MiB/s upload, CPU **97.7% idle**, RSS 12.2 GB of 15.7 GB, 3 established connections |
| DynamoDB throttles in this window | 0 (the tables had already adapted upward) |

The shape is unmistakable: an initial burst saturates S3's per-prefix PUT ceiling, SlowDown responses
trigger client retry backoff, and throughput collapses by an order of magnitude and does not recover.
The client was not CPU-bound and not disk-bound — it was waiting, with a 12 GB resident set of
in-flight work it couldn't drain (the client process's RSS, not the server's).

**The same corpus, same fragment size, through an edge pod: 8 minutes 45 seconds of commit.** That is
a 7× difference at minimum, and in practice the difference between "completes" and "doesn't".

This bounds the small-scale result. The baseline (725 MiB) found that *"for a single in-region
client, direct-to-write-tier concedes nothing — it is slightly faster on writes because the hop
disappears."* That remains true at 10 GB, where the direct path was the **fastest** cell at every
fragment size. At 105 GB with 64 KiB fragments it inverts completely: the pod path completed and the
direct path did not.

**Why the pod path completed is not established.** The store is write-through on both paths —
neither the edge pod nor the write tier buffers an upload and drains it to S3 afterwards
(v0.10.1 §3) — so the pod does not decouple the client from S3's ingest rate limit by buffering.
What this section establishes is the observation, not a mechanism: at 64 KiB the 105 GB import
through an edge pod committed in 8m45s, and the direct import did not complete in 62 minutes under
1.70% SlowDown.

At 1 MiB the direct path completed fine (402.7 s); it needed 15× fewer PUTs. Two independent
recommendations follow from the observation: larger fragments, and *don't* point a large first-time
import at the write tier directly (relevant to experiment 04's migration shapes and to scenario S3).
On v0.10.1 the direct 105 GB import at 64 KiB completes, with the backend still throttling behind it
(v0.10.1 §3).

### 6b. DynamoDB pre-warm is itself a function of fragment size

Experiment 04's guidance says pre-warm to ~22× planned MB/s before a full-corpus run. Rather than pay
an irreversible warm-throughput increase up front, we measured: the subset's worst case was ~3,600
writes/s per table (64 KiB, 80,460 writes in a 22.3 s commit), just under the 4,000/s a fresh
on-demand table serves, with zero throttles at every one of the five points. The full-corpus runs
therefore ran un-warmed behind a per-phase throttle gate. Result:

| run | DynamoDB write throttle events |
|---|---|
| frag1m, full corpus, both paths | **0** |
| frag64k, full corpus, pod import | **3,563** (fragments) + **3,792** (fragment-metadata) |

**The pre-warm rule is confirmed, and it is fragment-size-dependent.** A 105 GB import at 64 KiB
sustains ~2,080 writes/s per table for 9 minutes and throttles; the same import at 1 MiB needs ~155
writes/s and cannot. Anyone migrating a large repo at the default fragment size must pre-warm both
`fragments` and `fragment-metadata`; at ≥256 KiB it is unnecessary. The 64 KiB pod-import throughput
above (201 MB/s) is therefore a **lower bound** — it was measured while throttled.

### 6c. Three ways the subset misleads

1. **Throughput does not extrapolate.** The subset committed at 488 MB/s (frag1m, pod); the full
   corpus manages 232 MB/s — 47% of it, same client, same image, same fragment size. Contributing
   causes: the two multi-GB audio masters are single files that can't parallelize across files, and
   105 GB far exceeds the node's 15.7 GB RAM so page cache stops flattering reads. **Per-point MB/s
   from a 10 GB corpus overstates 100 GB by roughly 2×.** The fragment-size *ranking* is what the
   sweep establishes; absolute rates are not transferable across corpus scale.
2. **The storage ratio is a property of content mix, not fragment size.** 0.698–0.717 for the full
   corpus vs 0.561–0.574 for the frames-only subset, because the subset is pure uncompressed TIFF
   while the full corpus includes 12.7 GB of already-compressed audio and video. The fragment-size
   conclusion is unaffected (storage was flat across points on *both* corpora, and is flat across
   points at full corpus too: 0.717 at 64 KiB vs 0.698 at 1 MiB). But **"meridian stores at 0.56" is
   a subset artifact** — quote ~0.70 for the real corpus.
3. **Fragment count runs 23–28% above the linear prediction** (frag1m 70,225 vs 57,188 expected;
   frag64k 1,092,513 vs 854,784 expected), same cause. Subset-derived cost estimates are therefore
   ~25% optimistic on request count for mixed media — directionally right, not quotable to two digits.

**Clone caveat**: the two cold clones (frag64k 275 MB/s, frag1m 138 MB/s) are *not* a controlled
comparison — different backend generations, different pod cache histories, n=1 each, and one of them
followed a throttled import. Do not read a fragment-size effect into that pair; the controlled clone
comparison is the subset table in §4, which shows read performance flat within 8%.

## 7. Sharpened pencil: monthly S3 + DynamoDB TCO for realistic workloads

Everything above prices single events. This section prices a **month**, for three concrete customer
shapes, using only measured coefficients: fragments-per-byte and churn objects/bytes-per-changed-byte
from the sweep inventories, DynamoDB row sizes measured off the live 1.9M-row backend (**86 B** per
`fragments` row + **77 B** per `fragment-metadata` row, 2 writes per fragment), and us-east-2 list
prices (S3 Standard $0.023/GB-mo, PUT $0.005/1k, GET $0.0004/1k; DynamoDB on-demand $0.625/M writes,
$0.125/M reads, $0.25/GB-mo). Instance and cache costs for the write tier and edge pods are
deliberately out of scope — this is the durable-backend bill only. Generated by
[`tco.py`](../../../rig/experiments/01-fragment-sweep/tco.py); change the scenario parameters there and
re-run.

**One measured fact reshapes the whole model: clones do not touch S3.** Every clone window in the
sweep — including genuinely cold-pod clones — recorded **zero S3 GetRequests**: reads were served
from the write tier's NVMe tier, which held everything it had ever ingested. S3 GETs happen only when
content is resident *nowhere* (write tier replaced, or history beyond its 474 GB local tier). So
"1 full clone per week" costs approximately nothing on S3; the GET line below is a worst-case bound
for a fully cold read path, not a steady-state cost. DynamoDB reads during clones measured ~15 RCU
(branch lookups) — ignorable.

### A. Small game team (2–5 people)

*Head 20 GB uasset-profile, 3.5% of head changed per workday (the middle of a 2–5% range), 1 full clone
per week. Steady month, after the initial import. Direct path (no pods).*

| monthly line | 64 KiB | 128 KiB | 256 KiB | 512 KiB | 1 MiB |
|---|---|---|---|---|---|
| S3 storage (Standard, head) | $0.41 | $0.41 | $0.41 | $0.41 | $0.41 |
| S3 PUTs (churn) | $3.19 | $2.35 | $1.90 | $1.65 | $1.46 |
| DynamoDB writes (churn) | $0.80 | $0.59 | $0.48 | $0.41 | $0.36 |
| DynamoDB storage | $0.01 | $0.01 | $0.00 | $0.00 | $0.00 |
| history growth (added this month) | $1.04 (+45 GB) | $1.52 (+66 GB) | $2.37 (+103 GB) | $3.85 (+167 GB) | $6.33 (+275 GB) |
| **steady total** | **$5.45** | **$4.87** | **$5.16** | **$6.32** | **$8.56** |
| *worst-case all-cold clone reads* | *$0.66* | *$0.37* | *$0.25* | *$0.19* | *$0.16* |
| *first-month import adds (PUTs + DDB)* | *$1.80* | *$1.03* | *$0.68* | *$0.51* | *$0.43* |

### B. Medium game studio (20–40 people)

*Head 150 GB, 2% per workday, nightly CI full read + ~5 fresh clones (26 full reads/mo).*

| monthly line | 64 KiB | 128 KiB | 256 KiB | 512 KiB | 1 MiB |
|---|---|---|---|---|---|
| S3 storage (Standard, head) | $3.05 | $3.05 | $3.05 | $3.05 | $3.05 |
| S3 PUTs (churn) | $13.68 | $10.06 | $8.15 | $7.07 | $6.24 |
| DynamoDB writes (churn) | $3.42 | $2.52 | $2.04 | $1.77 | $1.56 |
| DynamoDB storage | $0.08 | $0.05 | $0.03 | $0.02 | $0.02 |
| history growth (added this month) | $4.46 (+194 GB) | $6.51 (+283 GB) | $10.17 (+442 GB) | $16.49 (+717 GB) | $27.13 (+1,179 GB) |
| **steady total** | **$24.69** | **$22.19** | **$23.45** | **$28.40** | **$38.00** |
| *worst-case all-cold clone reads* | *$29.50* | *$16.86* | *$11.18* | *$8.40* | *$7.00* |
| *first-month import adds* | *$13.51* | *$7.72* | *$5.12* | *$3.85* | *$3.20* |

### C. Media / post-production team

*5 TB frame/master-profile corpus, 2% re-rendered per week, 2 full cold restores as the read bound.*

| monthly line | 64 KiB | 128 KiB | 256 KiB | 512 KiB | 1 MiB |
|---|---|---|---|---|---|
| S3 storage (Standard, head) | $80.27 | $80.27 | $80.27 | $80.27 | $80.27 |
| S3 PUTs (churn) | $29.04 | $16.57 | $10.20 | $6.98 | $4.66 |
| DynamoDB writes (churn) | $7.26 | $4.14 | $2.55 | $1.75 | $1.16 |
| DynamoDB storage | $2.11 | $1.03 | $0.52 | $0.27 | $0.14 |
| history growth (added this month) | $9.66 (+420 GB) | $10.26 (+446 GB) | $11.15 (+485 GB) | $13.25 (+576 GB) | $15.54 (+675 GB) |
| **steady total** | **$128.34** | **$112.28** | **$104.70** | **$102.51** | **$101.76** |
| *worst-case all-cold clone reads* | *$58.31* | *$28.63* | *$14.50* | *$7.35* | *$3.75* |
| *first-month import adds* | *$347.06* | *$170.41* | *$86.29* | *$43.73* | *$22.31* |

### How to read these

1. **The absolute numbers are small.** A 5-person game team's entire S3+DynamoDB bill is ~$5/month
   at any fragment size; even a 40-person studio is ~$25. The durable backend is a rounding error
   next to the compute (~$21/day for the reference backbone shape). Fragment size decides *which*
   $5–$130 you pay and how the bill trends, not whether the bill matters this quarter.
2. **For game teams the steady-state minimum is 128–256 KiB, not 1 MiB.** Once the import is done,
   the dominant *growing* line is churn history: changed bytes × amplification accumulate forever in
   a content-addressed store with no GC. At 1 MiB, scenario B adds 1.2 TB of history per month
   (7.9× head per year) versus 194 GB at 64 KiB — so the very largest fragments quietly buy a
   storage bill that compounds. The per-TiB request table in §2 favours 1 MiB; the monthly view pulls
   game content back to 128–256 KiB. Media doesn't care (amplification ~1.0–1.6, growth line nearly
   flat) and stays cheapest at 1 MiB on every line.
3. **History growth is the number to watch.** At 2–3.5% daily churn, history
   reaches 10–30× head within a year at the extremes of this sweep. The workload-profiles assumption
   of a 2–5× head history multiplier implies either much lower real churn or a retention policy —
   worth validating with a design partner, and it makes fragment-dependent amplification a
   first-order storage input, not a request-cost footnote. (Caveat: our churn writes novel random
   bytes every day, the worst case for growth; a real repo that re-saves unchanged regions dedups
   them away.)
4. **The one-time lines still favour large fragments strongly** — first import (16× cheaper at 1 MiB
   for media) and any full cold re-read. Those matter at migration time and disaster-recovery time,
   which is exactly when §6's throttling results also bite the default hardest.

### Intelligent-Tiering, sharpened

First, a deployment finding that comes before the tiering math: **as deployed by the CGDT module,
Intelligent-Tiering does nothing at any fragment size.** The module creates an
`aws_s3_bucket_intelligent_tiering_configuration` (which only configures the opt-in Archive tiers
*for objects already stored in the INTELLIGENT_TIERING storage class*) — but its lifecycle
configuration contains no rule transitioning objects into that class, and lore's `put_object` sets
no storage class, so every fragment lands in S3 Standard and stays there. The
`intelligent_tiering_archive_days` / `intelligent_tiering_deep_archive_days` variables configure
tiers no object can ever reach. That's a CGDT issue to file. Two fixes, in order of preference:
lore PUTs with `x-amz-storage-class: INTELLIGENT_TIERING` (free, no transition requests — an
upstream lore ask), or a lifecycle transition rule (costs $0.01 per 1,000 objects, one-time — which
at the default's 14.75M objects/TiB is **$147.50/TiB**, more than the import PUTs themselves; at
1 MiB it's $17.50/TiB).

Assuming that gets fixed, here is what IT is actually worth, **net of its monitoring fee**
($0.0025/1k objects-month, charged only on objects >128 KB — which is also the population that can
tier at all). Model: 30–50% of tier-eligible bytes rest in Archive Instant Access
($0.004/GB, transparent access, no retrieval fee, no restore); the remainder bills as Frequent
(= Standard). Per TiB of source:

| point | game: eligible bytes | monitoring | net @30% cold | net @50% cold | media: eligible | monitoring | net @30% | net @50% |
|---|---|---|---|---|---|---|---|---|
| 64 KiB | 19% (170 GB) | $2.62/mo | **−$1.65** | −$1.00 | 12% (87 GB) | $1.34 | **−$0.84** | −$0.51 |
| 128 KiB | 85% (767 GB) | $10.20 | −$5.83 | −$2.92 | 70% (502 GB) | $6.99 | −$4.13 | −$2.23 |
| 256 KiB | 97% (881 GB) | $7.05 | −$2.02 | +$1.32 | 98% (700 GB) | $6.57 | −$2.58 | +$0.08 |
| 512 KiB | 98% (887 GB) | $3.86 | **+$1.20** | +$4.57 | 100% (715 GB) | $3.51 | **+$0.57** | +$3.28 |
| 1 MiB | 98% (888 GB) | $2.20 | +$2.86 | **+$6.23** | 100% (715 GB) | $1.76 | +$2.32 | **+$5.03** |

(The Standard storage bill these savings act on is ~$21/TiB-mo game, ~$16/TiB-mo media.)

Three questions this raises:

- **What can IT save at larger fragment sizes with 30–50% cold?** Net of monitoring: it *breaks
  even* at 512 KiB for 30% cold and at 256 KiB for 50% cold, and tops out at **+$5–6 per TiB-month
  at 1 MiB with half the data cold** — a 24–30% cut to the storage line. Below 256 KiB it is **net
  negative at any cold fraction in that range**: 128 KiB is the worst case in the whole sweep
  ($10.20/TiB-mo of monitoring on ~half the objects, against savings on bytes that can't cover it).
  Monitoring scales with object *count* while savings scale with cold *bytes*, so IT's value is
  itself an increasing function of fragment size. The opt-in Archive/Deep-Archive tiers (the ones
  the module's variables configure) would multiply the per-GB savings ~2–4×, but they require an
  async `RestoreObject` before access — a lore clone touching one such fragment would fail, so they
  are only usable for history that is provably outside any clone-able revision. Not recommendable.
- **Do 64 KiB fragments ever get tiering savings anywhere?** Via IT: effectively no — 81–88% of
  stored bytes live in objects under 128 KB that IT will never monitor or move, and even if *all*
  eligible bytes went cold the net is ≈+$0.60/TiB-mo. Via lifecycle to cheaper classes directly:
  mostly no, for three independent reasons. **Standard-IA** bills a 128 KB minimum per object, so a
  66 KB mean fragment costs *1.08× more* there than in Standard. **Glacier Instant Retrieval** (also
  128 KB minimum) does price out at 0.34× Standard — but charges $0.03/GB on every retrieval plus
  $0.02/1k transition, and any historical clone can touch any fragment, so it's only safe for
  provably-dead history. **Glacier Flexible/Deep Archive** are cheaper still (0.36×/0.19× even after
  their 40 KB per-object index overhead, which at 64 KiB is a 60% size tax) but need hours-long
  restores — incompatible with on-demand fragment reads. And S3 Lifecycle *by default refuses to
  transition objects under 128 KB* anyway (overridable with an `object_size_greater_than` filter,
  which you would be overriding in order to lose money). So: not strictly impossible, but there is
  no transparent-access path where 64 KiB fragments save money, which is one more structural cost
  of the default.
- **Do lifecycle policy costs apply?** Yes, three kinds, all priced above or here: **transition
  requests** per object moved by a lifecycle rule ($0.01/1k into IT or Standard-IA, $0.02/1k into
  Glacier Instant, $0.03/1k Flexible, $0.05/1k Deep Archive — at 64 KiB object counts these are
  material, $147.50/TiB into IT); **monitoring** once in IT ($0.0025/1k eligible objects-month,
  already netted in the table); and **intra-IT tier movement is free** — once objects are in IT,
  Frequent↔IA↔Archive-Instant transitions cost nothing. There is no per-rule or evaluation charge
  for having lifecycle policies. The clean path remains PUT-directly-into-IT, which costs nothing
  extra at write time.

All figures are list-price arithmetic on measured object counts; validate against tagged CUR before
quoting externally (the ranking is insensitive, the absolute dollars carry list-price and
GB-vs-GiB rounding).

---

## Recommendation per workload shape

The decision variable is **how much of the customer's daily traffic is re-uploading edited large
binaries versus ingesting and cloning new content**. Larger fragments cut request cost by 4–15× and
buy up to ~20% write throughput; they cost 1.6–3× more uploaded bytes per byte edited.

| Workload shape | Recommendation | Why |
|---|---|---|
| **Media / VFX / virtual production** (uncompressed frame sequences, multi-GB masters) | **512 KiB – 1 MiB** | 15× cheaper requests per TiB ($59 → $4), 23% faster commits, churn amplification stays ≤1.6× because edit spans are already fragment-scale, no DynamoDB pre-warm needed for a full migration, and no S3 throttling. Clearest win in the sweep. |
| **Game project, ingest/clone-heavy** (CI fan-out, new-hire clones, first imports; the common case) | **256 KiB** | 2.6× cheaper requests than the default ($98 → $37/TiB), Intelligent-Tiering able to see 97% of bytes vs 19% (net-positive from ~50% cold, §7), and history growth still moderate (2.3× the default's rate vs 6.1× at 1 MiB). |
| **Game project, churn-heavy** (many artists re-exporting large assets all day) | **128 KiB** | Churn amplification 4.49× vs the default's 3.08× — a difference §7 prices at under $2/month for a mid-size studio — while requests stay 1.75× cheaper and history growth 36% slower than at 256 KiB. The steady-state TCO minimum for both game scenarios in §7 lands here. |
| **Bytes-per-edit genuinely binding** (e.g. artists committing over a thin WAN uplink) | keep **64 KiB** | The one measured case for the default: it uploads the fewest bytes per edited byte (3.08×). You pay for it in requests (1.75× vs 128 KiB), ingest wall-time, and unusable Intelligent-Tiering — decide with the uplink, not the AWS bill. |
| **Mixed multi-tenant deployment** | **256 KiB** | Fragment size is a compile-time constant, so a shared deployment gets one value; 256 KiB is within 1.6× of optimal on every workload we measured. |
| **Any first-time import above ~50 GB** | **≥256 KiB, and route it through an edge pod** | Independent of the steady-state choice. At 64 KiB direct-to-write-tier the 105 GB import did not complete (§6a), and the pod path needed DynamoDB pre-warm (§6b). Both problems disappear with larger fragments. |

**The default wins exactly one measured axis — uploaded bytes per edited byte (3.08× vs 4.49× at
128 KiB) — and §7 shows that advantage is worth pennies to low dollars per month in realistic
scenarios.** On every other axis 128 KiB or larger is better: 1.75–4.2× cheaper requests, faster
commits, Intelligent-Tiering that can at least see the data, no DynamoDB pre-warm at migration
scale, and no S3 throttling collapse on large direct ingest.

### Upstream findings

1. **Make these three constants runtime configuration.** They are compile-time
   (`lore-base/src/types/mod.rs`, `lore-storage/src/concurrency.rs`), so every customer who wants a
   different trade-off needs a custom build of *both* client and server — which also means a
   patched client, since chunking is client-side. A config knob (or a per-repository value stamped at
   creation, since chunk boundaries are set at write time anyway) would remove that entirely. This is
   the single highest-value ask.
2. **The 64 KiB default buys exactly one thing — the fewest uploaded bytes per edited byte — and
   pays for it on every other line.** If the default is chosen for "performance", our data doesn't
   support it: clone and sparse-sync times are flat within 8% across 64 KiB–1 MiB, and commits get
   *faster* with larger fragments. If it's chosen for dedup granularity, that's real (3.08× vs 4.49×
   at 128 KiB) but worth single dollars a month in the scenarios we priced, against request costs
   2–4× larger.
3. **Two DynamoDB rows per fragment makes metadata a first-class cost line** (~20% of request cost per
   TiB at every point). The "fragment metadata on the S3 object" change in v0.9.0 does not remove a
   write: v0.10.1 still costs about two write units per fragment (v0.10.1 §3).
4. **Flat uniform hex keys plus 64 KiB fragments walk into S3's per-prefix PUT ceiling, and the
   client does not recover from it.** A single client importing 105 GB direct-to-write-tier stalled at
   1.70% SlowDown: PUT rate fell 1,869 → 203/s and stayed there, with the client at 12 GB resident
   and its CPU idle (§6a). This looks like unbounded retry/in-flight growth rather than backpressure
   — the same import through an edge pod took 8m45s. Worth an upstream issue with the repro:
   either the client needs adaptive concurrency reduction under 503, or the docs need to say
   "don't ingest at scale without a caching pod in front".
5. **A large first import at the default fragment size needs DynamoDB pre-warming** (3,563 + 3,792
   throttle events on a 105 GB pod-path import; zero at 1 MiB). Since warm-throughput increases are
   billed and irreversible, this is a real onboarding cost of the 64 KiB default that larger fragments
   avoid entirely.

---

## The prediction, judged

The experiment doc predicted: *"fragment size barely matters for the small-file game corpus but
strongly changes cost and throughput for the media corpus — in which case the recommendation is
workload-dependent, not global, and Lore's 64 KiB default is right for the case it was chosen for."*

**Half right, and the wrong half matters.**

- ✅ **Workload-dependent, not global** — confirmed, and quantified: the cost gradient is 3.5× steeper
  for media than for game content (14.9× vs 4.2× object reduction).
- ❌ **"Barely matters for the game corpus"** — falsified. Fragment size changes Stack O Bot's request
  cost by **4.2× ($98 → $23 per TiB)** and its churn upload cost by **3×**. Those are both large; they
  just point in opposite directions, which is a different shape of answer than "it doesn't matter".
- ❌ **"Strongly changes throughput"** — falsified for both corpora. Commit gains 16–23%, clone and
  sparse sync are flat within 8%. The effect is almost entirely **cost and request-rate**, not speed.
- ⚠️ **"64 KiB is right for the case it was chosen for"** — only in the narrowest reading. If the
  case is minimizing uploaded bytes per edit, the default does win that axis (3.08× vs 4.49× at
  128 KiB). But the advantage prices out at pennies-to-dollars per month (§7) while costing 1.75×
  on requests, so as a *default* it optimizes the axis that matters least.

The finding for upstream: **fragment size is a cost knob, not a performance knob, and
the trade-off is churn-versus-ingest rather than small-files-versus-large-files** — with the one
exception that at 100 GB+ ingest scale it becomes a *reliability* knob too, because the default's
request rate is high enough to trip S3 throttling that the client doesn't recover from (§6a).

---

## Limitations — read before quoting

1. **n=1 per cell** for imports and churn (clones are n=2–3). The commit and clone numbers are tight
   across adjacent points and agree with the baseline within a few percent, but there is no
   variance data.
2. **One client, in-VPC, 8 vCPU.** Commit throughput is client-CPU-bound on this hardware (the
   baseline measured 170 MB/s at 2 vCPU → 293 at 8), so the *absolute* MB/s are a property of this node, and
   the throughput gains from larger fragments may look different on a real artist workstation or under
   concurrency. The relative ordering across points is what to trust.
3. **Churn geometry is synthetic and fixed.** 5 × 64 KiB spans (SOB) and 16 × 640 KiB spans (meridian)
   were chosen to be plausible re-export shapes, but the churn amplification result is a direct
   function of span size relative to fragment size — a customer whose real edits are 4 KiB or 40 MB
   will land somewhere else on that curve. The mechanism generalizes; the multipliers don't.
4. **Sparse sync measures whole-file selective sync**, which is what `revision sync --root-file`
   does; it is not a byte-range partial read of a single large file. If Lore gains true partial reads,
   read amplification becomes a real fragment-size axis and this result won't cover it.
   The command measured was `clone --bare` then `revision sync --reset --root-file …`. `--reset`
   was load-bearing — a bare clone already stands at the target revision, so a plain sync has
   nothing to realize — but it is the repair verb, not a routine sync. The working tree was empty
   here, so the reset had nothing to discard, and the measured received bytes matched the named
   files; the "flat across fragment sizes" conclusion stands. The harness in this release does the
   sparse step with `clone --view` (a view filter), so the absolute sparse timings of a re-run are
   not comparable to the ones in §4.
5. **The first ~10 meridian frames are black leader** (4 MiB gzips to 18 KB, 229:1) and produce
   meaningless transfer numbers. Sparse sync uses mid-reel frames 00060–00069 for this reason; the
   sparse runs tagged `s1`/`s2` in the raw JSONL are excluded from the tables.
6. **Cost figures are computed from measured fragment counts and public us-east-2 rates**, not from
   CUR. Resources carry a `lore-bench-experiment` cost tag, but no Cost and Usage Report was
   used; the request-count arithmetic dominates and is exact, so the ranking is safe
   while the absolute dollars carry list-price uncertainty.
7. **Meridian fragment counts are inventory deltas**, computed as (after-meridian-import) −
   (after-SOB-direct-import). That prior point excludes the small SOB direct-path churn objects, so
   meridian counts carry an error of order a few hundred objects out of tens of thousands (<0.5%).
8. **Stack O Bot is not a large repository.** Its 725 MiB is extrapolated to per-TiB costs linearly,
   which is right for request counts (they're per-fragment) but says nothing about how the metadata
   path behaves on a genuinely large tree.
9. **The frag64k full-corpus direct import was stopped, not completed** (62 min, 72% of PUTs). Its
   "~30 MB/s" is an average over a stall, not a throughput measurement, and there is no storage or
   clone data for that cell. The claim it supports is "did not complete in an hour under 1.70%
   SlowDown", which the PUT-rate curve and client state document; a clean number would need a
   pre-warmed, prefix-partitioned retry. Its DynamoDB tables had also been throttled minutes earlier
   by the pod-path import on the same backend, so the two paths are sequential, not independent.
10. **Only 2 of 5 points got full-corpus confirmation** (the default and the far end). 128/256/512 KiB
    are subset-only; given §6c's ~25% object-count bias and ~2× throughput bias, treat their
    full-scale numbers as interpolations between two measured anchors.
11. **Full-corpus runs used a second backend generation for frag64k** (its subset numbers came from
    another fresh backend; those logs are in the raw data under `frag64k/subset-provenance/`). Both
    were pristine at the start of their respective runs, so neither measurement is
    dedup-contaminated, but they are not the same bucket.
12. **The §7 TCO model extrapolates single measured events to a month.** Scenario parameters (head
    sizes, churn %, clone cadence) are assumptions per workload-profiles.md, not measurements; prices
    are us-east-2 list, not CUR. The history-growth line assumes every day's churn writes novel
    bytes (our XOR-span churn is exactly that) — an upper bound, since real re-exports that leave
    regions byte-identical dedup those regions away. The clones-don't-touch-S3 fact was measured
    with corpora that fit comfortably in the write tier's 474 GB NVMe; a repo larger than the write
    tier's local tier will page against S3 and resurrect the GET line.

## Reproducing

The four fragment-size patches in `rig/patches/variants/` are written against Lore v0.8.6, the
version this document measures. They do not apply at the v0.10.1 pin: to run the sweep on v0.10.1,
re-derive them first ([`rig/patches/variants/README.md`](../../../rig/patches/variants/README.md)).

```bash
bash rig/experiments/01-fragment-sweep/run-sweep-point.sh frag256k   # one point, end to end
bash rig/experiments/01-fragment-sweep/run-full-corpus.sh frag64k    # §6: the 105 GB corpus, right after that point's sweep run
bash rig/experiments/01-fragment-sweep/recollect-windows.sh frag256k # CloudWatch lags ~15 min
python3 rig/experiments/01-fragment-sweep/analyze.py                 # measurement tables (§1–6)
python3 rig/experiments/01-fragment-sweep/tco.py                     # TCO tables (§7)
```

Harness detail in [`rig/experiments/01-fragment-sweep/README.md`](../../../rig/experiments/01-fragment-sweep/README.md).
