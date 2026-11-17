# Reference configuration under load — Lore v0.10.1

> **Lore** v0.10.1 (`95a9a834f184`, unpatched) · **sample-lore-bench** 1.0.0 · **Status**: reviewed · **Design**: [01 — fragment size sweep](../../experiments/01-fragment-size-sweep.md), [02 — instance and cache sizing](../../experiments/02-instance-and-cache-sizing.md) · **Harness**: [`rig/experiments/01-fragment-sweep/`](../../../rig/experiments/01-fragment-sweep/README.md), [`rig/experiments/02-instance-cache/`](../../../rig/experiments/02-instance-cache/README.md)

Four tests from the experiment 01 and 02 harnesses, run on Lore v0.10.1 at the reference
configuration (c8gd.2xlarge write tier, 2 × c8gd.xlarge edge pods):

| Test | What it is | v0.8.6 result it corresponds to |
|---|---|---|
| Onboarding wave (§2, §2b) | 15 clients clone the 9.96 GB meridian seed repository at once through one cold pod; three waves, then one wave direct | 02 §5.1 (silent clone truncation), 02 §5.2 (pod replication wedge) |
| Full-corpus import (§3) | the 105 GB meridian corpus at 64 KiB fragments, imported and cloned back on both ingest paths | 01 §6, §6a (the direct import never finished) |
| Reference cell (§4) | suite A, cell `a-ref`: hydration, imports, interactive commits, 3-way storms | 02 §2, row "c8gd.2xlarge (ref)" (cell `a-ref`) |
| 29-way storms (§5) | 29 clients sync one delta, then commit 64 MiB each, direct and through one pod | 02 §7 (the crossover at N = 29) |

"01 §n" is the v0.8.6 [fragment size sweep](../lore-v0.8.6/fragment-size-sweep.md); "02 §n" is the
v0.8.6 [instance and cache sizing](../lore-v0.8.6/instance-cache-sizing.md).

**1. The v0.8.6 corruption classes did not reproduce (§2, §6).** The 15-way cold-pod onboarding
wave that corrupted 15 of 15 clients on v0.8.6 (02 §5.1) ran three times at its per-pod shape and
produced **45 of 45 clean clones**, with a clean probe clone after each wave (no replication wedge,
02 §5.2); a 15-way direct wave against a warm write tier was 15 of 15 clean. The cold pods hydrated
entirely from the write tier's local tier, with zero S3 GETs; whether 02's write tier served its
wave from NVMe or from S3 is unrecorded, so the negative bounds this shape (§7 items 3, 16).

**2. The direct 105 GB import completes; the push after it failed 3 times in 4, loudly (§3).** On
v0.8.6 the direct-to-write-tier import of the full meridian corpus at 64 KiB never finished
(01 §6a). On v0.10.1 the client's commit completed in 327 s at 323 MB/s while the write tier wrote
through to S3 at 3,100–3,600 PUT/s — the per-prefix ceiling — with **3.3% of PUTs throttled**. Which
v0.10.x change let the client finish was not isolated (§7 item 13). The failed pushes did not
advance the branch — on the first, the server's DynamoDB metadata read timed out at 5 s on every
client attempt for 838 s — and n = 4 cannot tell task state from chance (§7 item 5). No
direct-import repository was read back, so whether the failed payload writes were recovered is
untested (§7 item 14).

**3. The write tier's memory only goes up, and the host eventually thrashes (§3b, §3c) — the
strongest finding; no v0.8.6 series exists to compare (§7 item 15).** Server memory rose with every
load episode and never came back down idle: on the third server task RSS jumped 1.07 → 9.23 GB in
60 s under 29 direct syncers and, after the fourth direct import, held 14.32–14.36 GB flat for
~59 h. The CGDT module sets a memory *reservation* (13.96 GB) but no hard limit, and the host has no
swap, so at ~14.5 GB RSS (13.8 GiB; the host ~95% used by `free -m`) on a 15.3 GiB c8gd.2xlarge the
kernel thrashed its page cache against the root volume's 3,000 IOPS cap — SSM agent gone, log stream
stopped — and every metadata call inside the server timed out while DynamoDB was healthy. Thrash was
shown twice on the write tier — the second time until a host reboot 64 h later, its onset unsampled
while the local tier filled (§7 item 11) — and by EBS signature on pod1 (RSS unrecorded, §2b); a
third write-tier wedge, at RSS 11.6 GB on an idle host, is different in kind, so memory is the
common precondition and that mechanism is not established (§3b). Clients see loud `Not found` /
timeouts, not corruption; the deployment is down until the task is restarted, which resets memory to
0.7 GB — and the ratchet starts over.

**4. One large regression candidate (§3).** The cold clone of the imported 105 GB repository
through a pod took **2,616 s at 40 MB/s** and **1,493 s at 71 MB/s** against 384 s at 275 MB/s on
v0.8.6 (01 §6): **3.9× and 6.8×** slower, n = 2 against 01's single sample. Both hydrated from the
write tier with zero S3 GETs (as did 01's), and the same repository cloned **warm** through the same
pod in **346 s at 305 MB/s**, so the slow step is write-tier → pod hydration, not pod → client.
Direction robust; magnitude unpinned — the two samples ran under unmatched server state and are
1.75× apart (§7 item 14).

**Reference cell (§4)**: parity with the v0.8.6 `a-ref` row on every comparable metric. A plain sync
moves 0.65–1.01 GB per client (medians 0.91 GB direct / 0.83 GB pod) for a 33 MB delta — a full
clone's worth or more on four of six samples — and the first commit after a clone re-sent
~0.63–0.66 GB for the same 33 MB change.

## 1. Conditions

| | |
|---|---|
| Lore | v0.10.1 (`95a9a834f184`), unpatched; server image `loreserver:95a9a834f184-stock` (digest `d3f8c13d…`), client built from the same tree (`clients/v0101-stock/lore`, sha256 `8df65474…`, GLIBC 2.39, `lore 0.10.1-nightly+local`) |
| sample-lore-bench | 1.0.0 |
| Fragments | stock 32/64/256 KiB |
| Server | c8gd.2xlarge write tier (ECS), 2 × c8gd.xlarge pods (pod1, pod2), `auth_mode = none`, us-east-2 — experiment 02's reference cell |
| Server configuration | `DYNAMODB_FRAGMENT_STATE_TABLE` (required since v0.9.0; v0.8.6 has no such setting) and `…FRAGMENT_METADATA_TABLE` both point at the hash-keyed `lore-dev-fragment-metadata` table |
| Backend | fresh generation `lore-dev-fragments-79b148e2356e…` + 4 fresh DynamoDB tables; request metrics on before any import |
| Fleet | driver c7gd.2xlarge + c7gd.large members, Ubuntu 24.04, instance-store `/work`; 3 nodes for the reference cell and the full-corpus import, 30 for the onboarding waves and the storms |
| AMIs | `ami-08bbae665871c7cfe` (pods), `ami-0e40dfd060731e4b4` (write tier) — [`ami-pins-lore-v0.10.1.env`](../../../rig/experiments/02-instance-cache/ami-pins-lore-v0.10.1.env) |
| Corpora | Stack O Bot (1,970 files / 760,559,191 B); `meridian-subset-200` (9,956,779,600 B); full `meridian-finishing` (1,857 files / 105,625,533,699 B) for the full-corpus import |
| Sync verb | plain `lore revision sync` throughout. The v0.8.6 storms in 02 ran `lore revision sync --reset`, which re-materializes the working tree, so sync figures are not comparable between the two versions |
| Raw data | the harness writes raw output to `docs/results/data/lore-v0.10.1/` (gitignored, not part of the repository) |

**Order of the run, and the names used below.** The samples are not independent: they ran in one
sequence on one backend, across three write-tier server processes.

| Write-tier task | Lived | What ran on it, in order |
|---|---|---|
| **Task A** | 16.6 h | series seed imports; reference cell (§4); **pod import 1**; **cold clone 1**; **direct import 1** (§3); 11 idle hours; **waves 1–3** and the **direct wave** (§2); a fleet prep step, in which pod1 livelocked — **the pod livelock** (§2b); **direct import 2**, after which the task wedged — **the connector wedge** (§3b); operator restart |
| **Task B** | 1 h | **direct import 3**; the **controlled repeat** of the 29-way clone (§2b); a second fleet prep step, under which the host thrashed — **the onboarding thrash** (§3c); operator restart |
| **Task C** | 2.4 h | drip-repo creation; 29-way storms, during which pod1's server was OOM-killed twice (§5); **warm clone**; **pod import 2**; **cold clone 2**; **direct import 4**, after which the host thrashed until it was rebooted — **the long thrash** (§3b, §3c) |

**Provenance.** Request counts in §3–§5 (S3 PUT/GET/HEAD/LIST/5xx, DynamoDB write units) are settled
CloudWatch request metrics at 1-min resolution. The harness's own `window-*.json` files are captured
within a minute of each phase end, before S3 request metrics have arrived, so they undercount
(416,745 vs 1,097,448 PUTs for pod import 1; 387,213 vs 1,112,215 for pod import 2; 0 PUTs for seven
of eight storms); they are cited only where no settled figure exists. Server-log counts are
CloudWatch Logs Insights exports of the write-tier log `/ecs/lore-dev-loreserver` (WARN/ERROR
per-minute histograms and message breakdowns) covering the direct imports, the connector wedge, the
onboarding waves, the pod livelock and the controlled repeat. Host state comes from SSM inspections
of the wedged write-tier task and of its replacement, `dmesg` on pod1, the 30 s `host-sampler.sh`
series (process RSS, free memory, PSI, root-volume reads; on the three server hosts from the last
minutes of task B onward) and the harness's 2 s / 10 s samplers (host memory in use =
MemTotal − MemAvailable, not process RSS).

**Units.** Memory figures from Container Insights, `free -m` and the host sampler are MiB-based
values written as GB = MiB/1,000 (≈1.02 × the GiB value); values read in kB from `/proc`, `dmesg`
and the harness's 2 s / 10 s samplers (VmRSS 11.6 / 14.5 GB; pod host in use 6.57 / 7.94 GB) are
kB/1,000,000, ≈2.4% above the MiB/1,000 figure for the same quantity; the ECS `mem_reservation` and
all byte counts (corpus, rx/tx, S3) are decimal. Clone and commit throughputs are corpus bytes / wall
seconds in decimal MB/s, as in 01/02 (the v0.8.6 comparators share this basis); the fan-out (§2) and
storm (§5) rates are on client rx bytes, which ran 62% of the mer200 tree and 77–80% of the
full-meridian tree, so the two bases are not interconvertible by one factor.

**What rides along with the version.** Builder/runtime images at build time, the fleet AMIs (02's
pins were not reused), the fragment-state table setting, and the DynamoDB tables' state (§7 item 2).

**What changed upstream on these paths, v0.8.6 → v0.10.1** (`lore/docs/release-notes.md`):

- v0.9.0 — a per-item failure on the streaming storage RPCs no longer kills the HTTP/2 stream and
  every request multiplexed onto it; storage streaming reconnects and replays outstanding requests.
- v0.9.0 — the AWS store was reworked: fragment metadata travels on the S3 object, and DynamoDB
  keeps one state row per fragment.
- v0.9.0 — a new file I/O engine (`lore-io`, io_uring on Linux) sits behind every file access.
- v0.10.0 — the storage layer's `SlowDown` reaches the client as `RESOURCE_EXHAUSTED` instead of
  `NOT_FOUND` or `INTERNAL`, and keeps that classification through to the read and write retry paths.
- v0.10.0 — request admission is per QUIC stream, with a connection-wide in-flight ceiling.
- Unchanged — the client's retry-with-backoff on `SlowDown`, and the absence of adaptive concurrency
  reduction under sustained throttling (01 §6a).

## 2. Onboarding wave — 15-way cold clone (02 §5.1 / §5.2)

15 clients clone `02seed-mer-p` (9.96 GB, 200 files) at once through one freshly replaced pod; three
waves; then one 15-way wave straight at the write tier (run warm, 26 s after wave 3, with
`--skip-replace`: a 14-hour-old write tier, not a just-rolled one, §7 item 16). Each client gets a
verdict from the harness gates (zero `*.~loretemp`, exact file count and bytes — completeness, not
a whole-tree content comparison; §7 item 4) and the clone's exit code: **clean** (gates pass),
**loud** (gates fail, non-zero exit) or **silent** (gates fail, exit 0 — the 02 §5.1 class).

| wave | target | clean | loud | silent | probe clone after | mean clone, 2-vCPU nodes | driver (8 vCPU) |
|---|---|---|---|---|---|---|---|
| 1 | pod1, cold (replaced) | 15 | 0 | 0 | OK | ~132 s | 37 s |
| 2 | pod1, cold (replaced) | 15 | 0 | 0 | OK | ~133 s | 42 s |
| 3 | pod1, cold (replaced) | 15 | 0 | 0 | OK | 131 s | 38 s |
| direct | write tier, warm local tier | 15 | 0 | 0 | OK | 129 s | 31 s |

pod1 host memory in use peaked at 2.7 / 3.6 / 3.4 GB in waves 1–3 from a 0.6 GB idle base, with CPU
~40% busy over the sampler window (~53% over the harness wave window; ~62% during the ~140 s the
clones themselves ran) and ~100 GB sent per wave (2 s sampler, MemTotal − MemAvailable; process RSS
not sampled); the write tier's inline 10 s samples ran 4.8 → 5.4 GB (wave 1), 5.2 → 5.6 (wave 2),
5.5 → 6.1 (wave 3) and 5.7 → 7.46 GB peak → 6.42 GB (direct wave).

Each client received ~6.0–6.4 GB (client rx; the materialised tree is 9.96 GB). Write-tier log
during all four waves: INFO only (116 and 129 events in the two exported windows that cover them;
0 WARN/ERROR), zero S3 GETs, PUTs and 5xx (six HEADs at the three pod start-ups) — the pods hydrated
from the write tier's NVMe tier. Pod-side signature counts, wave 3: 0 of the four signatures counted
(`Address not found` / `SlowDown` / `RESOURCE_EXHAUSTED` / `Failed to regenerate client`) and
0 WARN/ERROR during the wave (46 INFO lines, 15 connections opened and closed), from the pod's
complete docker log. The counts for waves 1–2 were not captured (§7 item 4).

The identical ~130 s per client via pod and direct says the 2-vCPU client, not the server, set the
pace at this fan-out (≈75 MB/s per client on corpus bytes, ≈47 MB/s of client rx; ≈1.1 GB/s
aggregate on corpus bytes).

Against 02 §5.1 (v0.8.6, 15 of 15 corrupted, most reporting `Clone complete` at 38/200 files):
**class not reproduced in 60 client-clones at 02's per-pod shape (15 clients, one cold pod, the mer
seed repo), under lighter write-tier conditions than 02's event.** 02's event was a fleet prep step
that onboarded both pods at once — 15 clients each, pod2's 15 truncated at 7–21/200 beside pod1's 15
at 38/200 — on pods that were not replaced and had just served the 30-node sob seed clones; here one
freshly replaced pod at a time, with pod2 and the write tier otherwise idle (write-tier CPU ≤16%
during wave 3) and the write tier warm (02's was most likely S3-backed — unrecorded, §7 item 16).
The pod → write-tier path is the one 02's wave used (same module and pod userdata). The only two-pod
onboarding in this run was cut short by the onboarding thrash (§3c, §7 item 3). "Clean" is the
harness gates above — the same gates 02 used; content hashes were not compared — so this bounds
incidence under these conditions; it does not prove zero.

## 2b. Pod livelock at 29-way clone fan-out (02 §5.2 class)

The 30-node fleet prep step (`fleet.sh prep-nodes B`) clones the Stack O Bot seed repo (725 MiB,
1,970 files) from every node at once — first direct, then through pod1. The 02 series ran this
unbatched on v0.8.6 without incident. On v0.10.1, minutes after wave 3:

| | |
|---|---|
| direct path (30 clients, write tier) | 30 of 30 clean |
| pod1 path (30 clients; pod warm from wave 3 for mer — 80,347 fragments resident — and already holding sob, hydrated by the driver's 2.1 s clone that closed 0.2 s before the first of the 29 connected) | **1 clean, 29 loud** (exit 255 after `Reconnecting to lores://edge-1.lore-bench:41337 attempt 11 / 10`), each printing `Clone complete` with a partial tree — **1,116–1,900 of 1,970 files** (one client at 1,116, the other 28 at 1,760–1,900; median 1,794; 53–488 MiB of 725 MiB), 26 of 29 in 277–283 s and three at 299 / 430 / 490 s; 0 silent. lore's own `Cloned N/1970 files` line and the harness integrity gate agree on the partial counts |
| pod1 server | the periodic `local store memory stats` line (local-store index size, not RSS — pod RSS unrecorded, §3c) was last logged as the 29 connected: 90,603 fragments / 200.5 MB, up 10,256 = the whole sob repo, hydrated by the driver's clone seconds earlier; then 34 WARNs at 0–3/min until the log's end: 10 × `internal error handling message` (handler_error_label `SlowDown`, QUIC error 100 — the server's 50 s handler-timeout path on `get` for sob, not S3 backpressure), 8 × `Stream write failed` (timed out), 6 × `StreamReadError(ConnectionLost(TimedOut))`, 5 × `Error handling connection: timed out`, 5 × `Failed to send response after successful message handling`; container never restarted, not OOM-killed |
| pod1 host | NetworkOut 7.8 GB in the 5-min bin in which the clones started, then **0 for 50 min**; **root-volume reads 272–383 k per 5 min (≈1,250/s, ~100× the 1.8–3.7 k of the two preceding bins) until the host was rebooted**; CPU 23–52% busy; EC2 status checks OK; **SSM agent `ConnectionLost`** and journald timestamps slipping by minutes; recovered only by the reboot |
| write tier | within a minute of the 29 connecting: `Error handling connection: timed out` + 8 × `StreamReadError(ConnectionLost(TimedOut))` on the **internal** (replication) QUIC server — pod1 stopped reading its replication stream (the only WARNs in the exported window around the livelock: 9, all in that one minute) |

So the pod's server livelocked under 29 concurrent small-file clones with the §3c host-exhaustion
signature — network ~0, a sustained root-volume read storm, CPU 23–52%, every stream timing out. Pod
RSS was not instrumented (§7 item 8), so memory exhaustion is inferred by signature match with the
write tier, not measured. Clients failed loudly; the misleading part is `Clone complete` with a
partial count printed before the non-zero exit. Fifteen-way clones of the 200-file mer repo through
a cold pod passed three times (§2) minutes earlier; the v0.8.6 crossover saw the same
`attempt 11 / 10` symptom at 29-way *sync* fan-out (02 §7 fn¹).

**Controlled repeat: did not reproduce.** pod1 was replaced for a cold cache, then 29 clients cloned
the same Stack O Bot repo through it from a barrier: **29 of 29 clean** (all 1,970/1,970 files;
clone p50 16.1 s, max 18.2 s on the 2-vCPU nodes), probe clone through pod1 afterwards OK in 2 s,
pod SSM online; pod log over the wave: 65 lines, 0 of the four signatures (§2), 0 WARN/ERROR. The
pod's 2 s host sampler ran to completion (process RSS not sampled): host memory in use rose 0.6 →
**6.57 GB** — 83% of the 7,761 MiB host — within ~19 s while the 29 clones ran (CPU 94–97% busy,
22.2 GB sent), sat at ~6.2 GB after the wave and 5.86 GB when the sampler stopped — about 1.4 GB
short of the 7.94 GB the same sampler read two seconds after the second OOM kill in the storms (§5),
so the clean repeat passed close to the edge; 47 min later the host sampler shows 3.07 GB in use /
loreserver RSS 2.45 GB with no restart recorded, so the pod gave ~2.7 GB back within 47 min, unlike
the write tier.

So the livelock is 1 of 2 at this fan-out. Differences that could matter: the wedged pod had just
streamed the 15-way mer wave (99.6 GB NetworkOut in one 5-min bin) and already held all of sob
(index +10,256) when the 29 connected, whereas the repeat's fresh pod hydrated sob under the 29-way
load without wedging; arrival was a broadside in both — 29 connections over 4.5 s as each node's
direct clone finished (no barrier) versus ~2.3 s from a single dispatch — not a material difference.
The 29-way syncs through pod1 are the next sample (§5).

## 3. Full-corpus import — 105 GB at 64 KiB, both ingest paths (01 §6a)

Same order and trial bytes as 01: pod import (XOR 199) → cold pod clone → direct import (XOR 211)
→ warm direct clone, on the reference shapes, on the series backend (seeds + reference cell present,
~375 k items per table), from the 8-vCPU driver. Then, as individual repeats: a warm clone of the
pod-imported repository, a second pod import and cold clone, and three more direct imports. The warm
direct clone (`run-full-corpus.sh` phase `merfull-direct-clone`) never ran after any of the four
direct imports (§7 item 14). The S3 write stream runs concurrently with the commit on both paths
(write-through store); it is not a post-commit phase.

**Timings.**

| phase | v0.8.6 (01 §6) | v0.10.1 |
|---|---|---|
| pod import, commit | 525.4 s / 201 MB/s | sample 1: **354.7 s / 298 MB/s** (tx 88.8 GB); sample 2: **353.5 s / 299 MB/s** |
| pod import, push | — | 2.6 s and 2.2 s, both OK |
| cold clone via pod2 | 384.3 s / 275 MB/s | sample 1: **2,615.9 s / 40 MB/s** (rx 81.9 GB); sample 2: **1,493.4 s / 70.7 MB/s** (rx 81.7 GB); gates passed on both (zero `.~loretemp`, exact file count and bytes — no whole-tree content comparison, §7 item 4) |
| warm clone via pod2 (the pod had served cold clone 1) | — | **345.7 s / 305 MB/s** (rx 84.4 GB), gates passed |
| direct import, commit | aborted at 3,769 s (~30 MB/s, 72% of PUTs) | sample 1: **326.8 s / 323 MB/s** (tx 95.0 GB); sample 2: untimed (≤ ~350 s); sample 3: **327.0 s / 323 MB/s** (tx 95.0 GB); sample 4: **354.0 s / 298 MB/s** (tx 95.2 GB) — all four completed |
| direct import, push | — | sample 1: **FAILED after 837.6 s**; sample 2: **failed**; sample 3: **OK in 1.6 s**; sample 4: **FAILED after 2,336 s** (rc 28) |
| direct import, clone | — | not run after any of the four |

**S3 write streams (settled CloudWatch).**

| import | PUTs | 5xx | rate |
|---|---|---|---|
| v0.8.6 direct (01 §6a) | — | — | PUT rate collapsed 1,869 → 203/s and stayed |
| pod import 1 | 1,097,448 | 141 (0.013%) | no DynamoDB throttles |
| pod import 2 | 1,112,215 | 773 (0.07%) | ~3.0 k PUT/s (the harness window read 387 k before the metrics settled) |
| direct import 1 | 1,149,863 | **37,926 (3.3%)** | 185–217 k PUT/min (3.1–3.6 k/s) for the length of the commit, 3–4% 5xx per minute, last PUTs ~30 s after the commit returned |
| direct import 2 | 1,186,691 | **40,302 (3.40%)** | 3.1–3.6 k PUT/s |
| direct import 3 | 1,147,173 | **39,199 (3.42%)** | |
| direct import 4 | 1,214,293 | **40,876 (3.37%)** | over the PUT minutes |

Pod-path write streams stay under the SlowDown threshold (0.013% and 0.07%); direct streams run
3.3–3.4%.

**Direct imports: server state and push outcome.** The four are not replicates (§7 item 5).

| direct import | trial byte, repository | task and its age at the push | server memory, start → peak | push |
|---|---|---|---|---|
| 1 | 211 | A, 1.9 h | 3.1 → 7.0 GB (Container Insights, cache-inclusive) | failed after 837.6 s |
| 2 | 212, `mf-direct-r2` | A, 15.8 h | 12.9 → 13.7 GB (Container Insights, cache-inclusive) | failed; the connector wedge followed (§3b) |
| 3 | 213, `mf-direct-r3` | B, 12 min | 0.7 → 4.4 GB (Container Insights, cache-inclusive) | OK in 1.6 s |
| 4 | 214, `mf-direct-r4` | C, 2.3 h | 5.6 → 7.9 GB (RSS) | failed after 2,336 s; the long thrash followed (§3b) |

- **Direct import 1.** The push was issued ~30 s before the stream's last PUT. Client: `Address not
  found … Failed to load repository metadata` (`push.rs:738`). Server: 117 × `Failed to write
  payload for hash`, 81 × `AWS non-ServiceError` (the SDK's non-service errors; the export logs
  three WARN lines per failed metadata attempt — 12/min = 4 attempts/min — so 61 of the 81 belong to
  the metadata reads below and ~20 are stream-time `DispatchFailure(TransientError)`s), and 61 ×
  DynamoDB `TimeoutError 5s` loading the repository metadata hash from the mutable store →
  `RESOURCE_EXHAUSTED` to the client — not a burst: ~4/min from seconds after the push was issued
  until it gave up, 13 min after the stream's last PUT. 61 is consistent with the client's retry
  budget (lore-transport `RETRY_MAX_ATTEMPTS = 60`, 50 ms → 10 s backoff: 61 × 5 s + ~533 s backoff
  ≈ 838 s — a code reading, not a log fact).
- **Direct import 2.** Server: 116 × `Failed to write payload for hash`, 117 × `AWS
  non-ServiceError`, and **61 × DynamoDB `TimeoutError` loading the repository metadata hash** (+1
  on another hash), ~4/min, continuing for ~13 min after the stream's last PUTs — the same 61-count
  as import 1, again consistent with the client's 60-attempt retry budget (payload-write failures
  116 vs 117; SDK non-service errors 117 vs 81). The push was issued ~45 s before the stream's last
  PUTs and failed; the write tier then stayed wedged (§3b), so the retry and the integrity clone
  never ran.
- **Direct import 3.** It was started against the wedged task A: `repository create` retried for
  354 s and succeeded 2 s after the replacement task (B) came up, so the commit and its concurrent
  write stream ran on the fresh task.
  Server: 545 × `Failed to write payload`, 486 × `AWS non-ServiceError` (507 / 463 of them in a
  single minute). The push was issued ~30 s before the stream's last PUTs (~100 k still landing),
  against a 12-minute-old task at 2.7–4.4 GB (Container Insights, cache-inclusive). No clone
  followed.
- **Direct import 4.** `create` 0.3 s. The stream's 3.37% is in line with the other direct streams
  (3.30–3.42%); the padded settled window reads 1,214,296 / 42,664 = 3.51% because 1,788 further 5xx
  fall five minutes after the stream ended. In those two minutes, with 1 PUT and no LIST, the bucket
  received **71,756 HEAD and 1,943 GET requests** — all of the run's GETs and 71,756 of its 71,842
  HEADs — and the 1,788 5xx are necessarily on them; they coincide with the disk-space warnings and
  the server's last log line. Lore issues `HeadObject` only on metadata reads and the write tier is
  the only known S3 client on the bucket, but bucket-wide metrics do not identify the requester —
  cause unknown. From mid-commit the server warned that the volume holding its local tier was
  running out of space (6.27 GB free); inspected after the run, the 442 GB instance store was **100%
  full** after six 105 GB imports in 19 h (§7 item 11). The server's last
  log line came five minutes after the stream ended, then silence. The push was issued ~30 s before
  the stream's last PUTs: six `Reconnecting … attempt 1 / 10` cycles, then `Disconnected from
  server`, rc 28; the scripted retry 180 s later hung until the 2 h phase timeout; no integrity
  clone. **No recovery** followed: 64 h 44 min until an operator reboot (§3b).

**The pod-import rows are a within-version control, not a controlled version delta.** 01's 525.4 s
ran on fresh on-demand tables under 7,355 DynamoDB write throttles (01 §6b calls 201 MB/s a lower
bound); the tables here had ~375 k prior writes each and neither v0.10.1 pod import throttled. But
01's un-throttled 1 MiB full-corpus pod import took 454.6 s, so any throttle penalty on 525.4 s is
≤14% (a different object count — 70,225 vs 1,092,513 fragments — so an upper bound only), within
noise — the 1.48× is not a throttling artifact. The two v0.10.1 pod imports agree to 0.3% (354.7 /
353.5 s); pod import 2 took the write tier from 9.4 to 10.0 GB RSS.

**The cold clone is hydration, not delivery.** Both cold clones show **0 S3 GETs** in their windows
(01's v0.8.6 cold-clone window also shows 0: hydration was write tier → pod in both versions), and
the warm clone through the same pod ran at 305 MB/s. At n = 2 the cold clone is **3.9× and 6.8×
slower** than v0.8.6's single sample; pod2's RSS stayed 1.6–2.2 GB throughout cold clone 2; the two
samples ran under unmatched server state and neither host was saturated in the second (§7 item 14).

**Reading.** The v0.8.6 failure mode (client starved behind S3 throttling, upload never finishing)
is gone — all four direct 105 GB commits completed, against v0.8.6's abort at 3,769 s. Client RSS
and CPU were not sampled during the imports, so nothing is claimed about client memory beyond
completion (§7 item 15). The store did not change: the write tier is write-through at both versions and S3 PUTs
run concurrently with the commit on both paths, ending within ~30 s of it (a ~10% tail, unexplained
at 1-min resolution), so which v0.10.x change let the client finish was not isolated (§7 item 13).
What remains is the S3 write stream itself: at 64 KiB a 105 GB import is 1.1 M objects into one flat
prefix, the stream runs at the per-prefix ceiling with 3.3–3.4% SlowDown (01's 1.70% is not
like-for-like: 71% of its 785,781 PUTs were a five-minute burst averaging 1,869/s with 2.25%
SlowDown before the client collapsed — the fraction tracks the offered rate, not the version), the
server's SDK connector saturates, and an unrelated DynamoDB read — the repository metadata load on
push — times out and keeps timing out: the client retried it ~61 times over 14 min on imports 1 and
2 (server WARN 12/min) while the server kept failing the read for ≥13 min after each stream's last
PUT, so the push fails loudly. Import 4 failed by a different path — the server went dark mid-push
(its last log line came while the local tier was filling; the host was thrashing at the next sampler
row) and the client's reconnects gave up: `Disconnected from server`, rc 28 (§3b). **Loud, not
silent.** The one success (import 3) was the only push against a fresh task on its first import; all
four pushes were issued inside their write streams, so stream timing does not separate it, and
n = 4 cannot separate task state from chance (§7 item 5). Whether the server recovered the direct
streams' failed payload writes (117 / 116 / 545 / 96 per stream) is untested: the pod-path imports
cloned back passing the gates, but no direct-import repository was read back on v0.10.1 through a
pod or the write tier — imports 2 and 4 left the tier unusable until a restart (§3b), import 1's
phase aborted on the push failure, and import 3's repository was never cloned (§7 item 14).

**DynamoDB.** 2,314,194 consumed write units on `fragments` and 2,209,226 on the state table over
pod import 1 and direct import 1 (≈2.19 M fragments: 1.06 + 1.01 per fragment; 1.05 + 1.00 over the
~2.21 M successful PUTs) — **~2 write units per fragment, unchanged from v0.8.6**. The v0.9.0 move
of fragment metadata onto the S3 object replaced the metadata row with a state row 1:1; it did not
remove a write. The 01 request-cost line stands.

## 3b. The write tier does not recover after a direct import's write stream (no v0.8.6 direct import completed to compare)

**The connector wedge.** After direct import 2's write stream (the first metadata timeouts fell in
the stream's tail) the write tier stayed degraded with no load on it, for at least 47 minutes until
an operator restart:

| observation (task A, host CPU ~1%; process and network-namespace rows measured ~44 min after the stream's last PUT) | value |
|---|---|
| every mutable-store read, for the whole 47 min | `AWS non-ServiceError` = SDK `DispatchFailure(ConnectorError TransientError)` → `response failed` (RESOURCE_EXHAUSTED to the caller); 12/min while the import's push retried, then one burst per probe |
| `lore repository create` (direct import 3, retrying until the task was replaced) | **26 × "Repository create failed"** in the exported log — a new import cannot start |
| name resolution from a client | bare clone of any repo: via pod1 / pod2 → `Not found — Failed to resolve repository` in <1 s; via the write tier → 60 s timeout |
| task network namespace (from the host) | DNS for DynamoDB and S3 resolves instantly; `curl` to DynamoDB 200 in 21 ms; no ENA allowance drops; conntrack 56 of 262,144 — **the network is fine** |
| loreserver process | **2,392 established :443 connections** (the six most frequent peers — 586 connections — are S3 addresses in 3.5.0.0/16; the remainder were not enumerated; DynamoDB appears only among the 4,657 TIME-WAIT); 3,253 fds; 19 threads; RSS 11.6 GB (VmRSS 11,633,396 kB); cgroup anon 11.08 + file 2.45 + kernel 0.40 GiB; `docker stats` usage 13.1 GiB (usage less inactive file cache), the same quantity Container Insights reports as 13.4–13.7 GB (§3c); host 15.3 GiB, and the container has no memory limit (`memory.max = max`); in-memory index 3.84 M fragments / 515 MB (operator inspection, transcribed) |
| infrastructure ruled out | VPC has S3 and DynamoDB **gateway endpoints** (module `main.tf`); NAT gateway carried ~0 traffic, 0 port-allocation errors (checked in CloudWatch during the wedge; the query output was not kept) |

The exported log's message prefixes do not distinguish an SDK `DispatchFailure` from a 5 s DynamoDB
`TimeoutError`: the first row transcribes `DispatchFailure` from the live log, while a later extract
of the same wedge reads as 466 consecutive 5 s `TimeoutError`s on one correlation id.

Reading: the server's AWS SDK client is wedged — thousands of :443 connections (S3 by every sampled
peer) held open after the stream (2,392, ~44 min after the last PUT, despite the SDK's 30 s pool
idle timeout), and new DynamoDB dispatches failing with a connector-level transient error while the
OS can reach DynamoDB fine — so every metadata operation fails and pods translate the upstream
failure into `Not found`. This wedge ran on a host that was not exhausted: CPU ~1% (44–50 Container
Insights CPU units), root volume idle (17–1,465 reads per 5-min bin), SSM and the log stream alive,
process RSS 11.6 GB / container 13.4–13.7 GB — the page-cache thrash of §3c is not what is happening
here, and the cause is open. Clients see loud errors, not corruption, but **the deployment is
effectively down for clones, creates and pushes until the task is restarted.** Direct import 1 left
the same server process in the same failing state for at least the 13 min its push kept retrying
(§3); nothing probed the write tier during the idle hours that followed, after which it answered the
onboarding waves normally — so the state either clears on a long timescale or cleared through
something unobserved; the 47-minute floor is what this run measured.

**Recovery by restart.** An `ecs stop-task` (the service replaced the task) restored name
resolution: within two minutes of the new task starting, bare clones of `02seed-mer-p` via pod1,
pod2 and the write tier each returned the branch head in 0.1–0.2 s, and `mf-pod` resolved directly.
Two seconds after the new task came up, direct import 3 got its repository and ran the full 105 GB
commit against the fresh task, with its write stream concurrent (§3). Probes issued during that
stream failed exactly as during the wedge (pods: `Not found`; direct: 120 s timeout; server: 15
metadata-load failures on the probed repository's hash, amid the stream's 545 payload-write
failures). Within about four minutes of the stream's last PUT a probe clone through pod1 passed, and
eight minutes after that every repository resolved in 0.1 s through all three targets. No
pre-existing branch pointer regressed where it was re-read: `02seed-sob-p` resolved at its pre-wedge
head (the controlled repeat's probe), `mf-pod` at the revision pod import 1 pushed (the warm clone),
`02seed-mer-p` resolved again later (hash not recorded); the gated clones that followed the restarts
passed (the controlled repeat's 29/29 plus its probe via the replaced pod1, 1,970/1,970 files; the
84.4 GB warm clone via pod2); and direct import 3's push succeeded — though that repository was
never cloned (§3). The two imports whose pushes had failed by this point (direct imports 1 and 2;
4 followed) left ~2.2–2.3 M fragment PUTs unreferenced by any branch, whose completeness was not
checked.

**The long thrash — unassisted recovery: none in 64 h 44 min** (first failed probe → operator
reboot). The client probes began failing during direct import 4's write stream — first via the pods
(`Not found` in 5 s), a minute later direct (60 s timeout) — as during the other direct-import
streams (the probes during import 3's stream failed the same way and that server recovered within
minutes; pod import 2's stream failed 0 probes), and kept failing after the PUTs ended: 19 + 19
failures in the 2-minute driver loop and 20 of 20 in the hour-long watch that followed (pods `Failed
to resolve repository … cancelled` after 50 s, direct 90 s timeout), which ended three hours after
the first failure — the last client probe of the run. For five minutes after the stream the host was
not exhausted: RSS 7.8 GB, 6.9 GB available, load falling to 0.05, root volume idle. Then the
sampler stalled (no rows for 27 min); the server's last log line falls at the start of that gap; in
the gap the bucket saw the run's only bulk S3 reads (71,756 HEAD + 1,943 GET, §3) while the local
tier was filling (6.27 GB free mid-commit; 100% full when inspected after the run). When sampling
resumed the host was thrashing — RSS 14.3 GB, 510 MB available, load 71, ~2,100 root-volume reads/s —
and stayed so: RSS 14.32–14.36 GB, ≤521 MB available, load 56–88, root volume ≈2,400 reads/s (512 M
reads over the ~59 h the stalled sampler kept running; EC2 hourly 7–10 M reads, 2,000–2,800 IOPS
against the gp3 cap, every hour until the reboot) to the sampler's last row, with EC2 status checks
green throughout. SSM's last health ping came as the stream ended — the loss falls in the six
minutes in which the server log stopped and the sampler stalled — and it never pinged again until
the host was rebooted by hand. Everything after the last client probe is host-state inference, not
client observation. Whether memory growth or the full local tier triggered the 7.8 → 14.3 GB step
cannot be separated in this run (§7 item 11). No memory threshold for the failure was located: task
A at 7.0 GB after direct import 1 served normally 12 h later — an inference, since nothing probed
the write tier in between — at 12.9 GB it sat idle for an hour without incident, and the connector
wedge came at 13.7 GB.

## 3c. Server memory ratchets up and does not release; host exhaustion is the mechanism of the two thrash episodes

**Write-tier server memory, in run order** (MiB-based values written as GB, §1). Two instruments.
Tasks A and B: Container Insights `MemoryUtilized` — the ECS agent's container memory usage: cgroup
usage less inactive file pages (`docker stats` semantics), so active page cache charged to the
container is included — not process RSS; 15-min bin maxima, per-minute values where noted. In the
reference cell it read 7.4–7.7 GB while host memory in use (10 s sampler, MemTotal − MemAvailable)
was 2.7–3.1 GB, so those rows carry up to ~4.5 GB of page cache; it ran ~2 GB above VmRSS in the
connector wedge (cgroup anon 11.08 + file 2.45 + kernel 0.40 GiB vs VmRSS 11.6 GB) and ~0.3 GB above
at the onboarding-thrash inspection (`docker stats` 14,469 MiB vs VmRSS 14,168 MiB). Those rows are
tagged "(CI, cache-inclusive)"; the process-RSS share of them is not recorded. Task C:
`host-sampler.sh` process RSS (VmRSS) at 30 s.

| task | load | memory |
|---|---|---|
| A | series seeding, reference cell, pod import 1 | 1.2 → 7.4 (seed imports + reference cell, while host memory in use was 2.7–3.1 GB) → **7.7 GB** (the pod import itself 7.56 → 7.65 GB) (CI, cache-inclusive) |
| A | cold clone 1 | 3.1–3.5 GB (apparent first release — see below) (CI, cache-inclusive) |
| A | direct import 1 + throttled write stream | 3.1 (pre-import) → 5.7 → **7.0 GB** (+3.9 GB, one client; import 3 on a fresh task 0.7 → 4.4 GB) (CI, cache-inclusive) |
| A | **idle for 11 h** | **6.82–6.87 GB, flat** (6.94 in the first bin, push still failing) (CI, cache-inclusive) |
| A | waves 1–3 (3 × 15-way) + the fleet prep step's 30-way sob clones | 7.7 → 11.0 → **13.0 GB** (CI, cache-inclusive) |
| A | idle | 12.94 GB, flat (12.98 in the first bin) (CI, cache-inclusive) |
| A | direct import 2's write stream | **13.7 GB** (CI, cache-inclusive) → the connector wedge (§3b; process RSS 11.6 GB, root volume idle — no thrash) |
| B | operator restart; direct import 3 then ran on the fresh task | 0.7 GB → **4.4 GB** (CI per-minute, cache-inclusive) |
| B | fleet prep step: 30-way sob seed clones, drip repos, meridian onboarding via both pods (per-minute) | 5.4 → 11.8 → **8.4 (for four minutes)** → 11.4 GB, then the Container Insights stream stops — the onboarding thrash (CI, cache-inclusive) |
| B | idle (fleet commands cancelled) | **14.4 GB** (CI, cache-inclusive; host sampler RSS 14.0 GB) |
| C | operator restart | 0.7 GB |
| C | eight 29-way storms (host sampler) | 1.1 → 9.2 GB in the first storm (+8.2 GB in 60 s); dips of 0.5 / 0.4 GB in the 30 s window ~60 s before each pod-path sync barrier (the writer's catch-up sync and delta commit, see below); peak 9.85 GB; **9.4 GB** after |
| C | pod import 2 via pod1 + write stream (host sampler) | 9.4 → **10.0 GB** (+0.5 GB on a 9.4 GB base) |
| C | cold clone 2 via pod2 (write tier serving replication; host sampler) | **10.0 → 5.6 GB** over the 25-minute clone — the one release path, see below |
| C | direct import 4 + write stream (host sampler, 30 s) | 5.63 → 7.0 → **7.9 GB with 3,101 established :443 connections** (S3 by the peer pattern of the connector-wedge inspection); 7.84 GB and 2,355 connections at the last row before the sampler stalled; SSM's last ping as the stream ended |
| C | the long thrash: failing push + reconnects, then nothing (the stalled sampler: 196 samples, median 5 min apart, 22 gaps of 1–4 h); the step itself unobserved — no samples for 27 min (§3b) | **14.3 GB** at the first sample after the gap, then 14.32–14.36 GB flat for ~59 h (to the last sample; the host was rebooted afterwards) with 450–520 MB available; established :443 connections (S3/DynamoDB — the sampler does not distinguish) mostly 17–100, 15 samples at 119–2,453 (six in the first two hours at 146–258; nine in the last four hours, peaking at 2,453) — **the connections came and went, the memory stayed** |
| pod1 | second OOM kill, then one 29-way commit storm and pod import 2 through this pod, then idle | 5,611–5,616 MB at every 30 s sample over more than two idle hours (the sampler loop was dead from before the first kill until after the import, so nothing was sampled before, during or right after the import) and 5,614 MB at a single check days later — unchanged at the endpoints |

**The host during the onboarding thrash** (inspected when the SSM agent came back after 22 min of
`ConnectionLost`): loreserver RSS 14.5 GB (all anonymous: RssAnon 14,498,780 kB, RssFile 9,640 kB),
19 threads, 2,868 fds, **2,591 established :443 connections** (labelled S3 in the capture; peers not
recorded); host 15,677 MiB (15.3 GiB) total, 312 MB free, 493 MB available, no swap; load average
64 / 75 / 61; `/proc/pressure/io` full avg60 = 79%, memory full avg60 = 24%; root volume (gp3 30 GB,
3,000 IOPS) at **2,400–2,800 read IOPS** from the collapse on (285,359 → 838,514 → 799,232 →
724,945 → 811,051 → 494,301 reads per 5-min bin; peak 2,795/s against the 3,000 cap; queue 2;
2.5 IO-seconds per second) with ~0 writes — page-cache thrash; container `mem_limit=0`,
`mem_reservation=13.96 GB` (decimal; 13.0 GiB); no OOM kill, no kernel message; EC2 status checks
passed throughout. DynamoDB in the same minutes: zero throttles, zero errors, p99 2–18 ms, and only
15,546 read units consumed in the five minutes of the collapse against 229,391 SDK errors logged by
the server in its first minute alone — the requests never left the process.

**One release path exists.** The write tier's memory fell three times and dipped twice more, every
time while a pod or a client was bulk-reading from its local tier, and never otherwise — but only
the events measured in process RSS are demonstrated releases:

- cold clone 1 (Container Insights, cache-inclusive): 7.65 → 3.12 GB during the 105 GB cold pod
  clone — it ends at the ~3 GB host-in-use level the reference cell's sampler measured, so it is
  consistent with page-cache turnover under the clone's reads and is not shown to be process memory;
- the second fleet prep step (Container Insights per-minute, cache-inclusive): 11.8 → 8.45 GB, flat
  for the next minutes, coinciding with the "writer copies on driver" step — `meridian-subset-200`
  cloned direct and via cold pod1, 11.8 GB read from the local tier, 0 S3 GETs; a direct bulk read
  ran concurrently, so it is not attributable to pod replication alone — likewise consistent with
  page-cache turnover under bulk reads, not shown to be process memory;
- the storms (host sampler RSS): −0.5 and −0.4 GB in the 30 s window holding the writer's 0.69 GB
  direct catch-up sync and its pod-path delta commit, ~60 s before each pod-path sync barrier; no
  direct or commit storm dipped;
- cold clone 2 (host sampler RSS): 9.97 → 7.96 → 7.54 GB within four minutes of the clone starting;
  5.62 GB by its end.

The RSS-measured dips and cold clone 2's release (10.0 → 5.6 GB RSS) are the demonstrated path.
Nothing else — not 11 idle hours, not the end of a write stream, not a direct storm — made it
shrink. So "does not release" is precisely: not idle, not after writes; only under sustained bulk
reads from the local tier, and only part-way (10.0 → 5.6 GB over the 25-minute cold clone, then
flat).

**Load episodes, not bytes stored, set the steps; fan-out is the steepest, and the driver of the
growth is not isolated.** pod2 served the warm clone and cold clone 2 of 105 GB at ≤2.3 GB RSS (host
sampler; peak 2,244 MB as cold clone 2 started; no pod RSS exists for cold clone 1 — pod2 was never
OOM-killed and sat at 1.5 GB when its sampler started, which bounds but does not measure it); a
105 GB pod import on a write tier already at 9.4 GB added 0.5 GB (RSS); a single client's direct
import added +3.7–3.9 GB on Container Insights on each low-base task (0.7 → 4.4 GB; 3.1 → 7.0 GB —
cache-inclusive, and those imports wrote 50–75 GB to the local tier) and +2.2 GB of process RSS on
import 4 (5.6 → 7.9 GB); three 15-way waves plus a 30-way prep added +6.2 GB (Container Insights,
cache-inclusive) with zero S3 traffic; 29 concurrent direct syncers added +8.2 GB RSS in 60 s
(1,075 → 9,232 MB — the biggest single jump of the run); and direct import 4's failing push took the
tier from 7.8 GB (the last row before the sampler stalled) to 14.3 GB (the next sample, after the
27-minute gap) with one pushing client plus the probe loop, while ~72 k S3 HEADs went out from a
server whose local tier stood at 6.27 GB free (100% full when inspected after the run, §7 item 11) —
a one-client trigger that was not isolated. The increment also shrinks with the base (+3.9 /
+3.7 GB on 3.1 / 0.7 GB bases and +0.8 GB on a 12.9 GB base — all Container Insights,
cache-inclusive — vs +2.2 / +0.5 GB RSS on 5.6 / 9.4 GB bases: direct import 4, pod import 2) — a
high-water-mark pattern, not additive, with the instrument caveat that the task A and B legs are
container memory, not RSS. pod1's post-restart 5.6 GB followed a 105 GB write-path import with no
sample in between (below), so pod1 does not separate fan-out from bytes; pod2's read-path clones do.
Whatever the server keeps is per load episode — per connection or per request, not per byte stored —
and it is not the S3 connections themselves: after direct import 4 the write tier's established :443
connections fell from 3,101 to mostly 17–100 (brief returns to 466–2,453 late in the series) while
its RSS stayed at 14.32–14.36 GB regardless; what stays is anonymous memory (the onboarding-thrash
inspection, above).

**The pods hit the same wall and get OOM-killed.** During the storms (§5) the kernel's global OOM
killer killed pod1's loreserver in both 29-way sync storms through it (anon RSS 7.55 GB and 7.57 GB
— dmesg kB — on a 7,761 MiB c8gd.xlarge); the edge-pod container has no memory limit either, so the
kernel acted only when nothing was left to reclaim, and Docker restarted the container within two
seconds each time. After the second restart, the last pod commit storm and pod import 2 through this
pod, the server held 5.6 GB and kept it, idle, at every later sample and at the single check days
later. The 30 s host sampler was down over that stretch; the 2 s storm sampler puts host memory in
use at 2.47 GB after the restart and 3.21 GB after the commit storm, so roughly 3 GB of the 5.6 GB
arrived in the unsampled window whose only load was the import. The pod host's memory-in-use series
sits at 99% of MemTotal within 4 s of each storm's barrier and stays there until the kill, then
settles at 2.5–2.7 / 3.1–3.4 GB after the first / second kill under the restarted server — the drop
is the kill, not a release (§5 table).

**The pod livelock has the same signature** (§2b): a ~100× root-volume read storm sustained until
the reboot while network output fell to ~0. The pod process's RSS is not recorded (no Container Insights on the pods; wave 3's pod
sampler had stopped — §7 item 8), so exhaustion there is inferred by signature match, not measured;
a c8gd.xlarge shows the kernel 7,761 MiB.

**Reading.** The server holds on to memory it acquires under load. What is retained is anonymous
memory (RssAnon 14.5 GB, RssFile 9.6 MB at the onboarding-thrash inspection) that outlives the
connections: the :443 connections closed while RSS stayed (above), the +8.2 GB jump in the first
storm came with under a hundred :443 connections open (75 and 83 at the samples bracketing it, 9 at
the 9.2 GB peak), and pod1 was OOM-killed with 2–5 — so per-S3-connection buffers are ruled out as
the main term; per-client-connection or per-request allocation remains the candidate, and the
local-store index is a minority (the server's own `memory stats` line gives ~233 B per fragment —
≤269 MB on the pods, so ~1.6 GB for the write tier's ~6.9 M fragments; 515 MB at the connector-wedge
inspection). The lingering S3 connections are a §3b symptom, not the memory: held open ~44 min and
46–52 min after a write stream on two of three tasks (2,392 on task A; 2,314–3,980 on task B over
the ten minutes before its restart, despite the SDK's 30 s pool idle timeout) and closed on the
third while RSS stayed. Whether the retained memory is live data (a leak) or freed memory the
allocator keeps was not determined — the high-water-mark pattern above (direct import 4 topped out
at 7.9 GB RSS under its task's prior 9.97 GB peak; pod import 1 added only ~0.1 GB on Container
Insights, 7.56 → 7.65 GB) fits either, with the caveat that the Container
Insights legs are not RSS; rpmalloc global statistics (lore's default `#[global_allocator]`), a
`LORE_ALLOCATOR=tracking` dump or a heap profile on a wedged task would decide it, and the upstream
fix differs (§7 item 15). There is no v0.8.6 comparison under load (§7 item 15): 01 §6a's
"12.2 GB RSS, CPU idle" was the import *client*, not the server; 02's write tier was sampled only
under light load (2.0–3.5 GB); and the nearest v0.8.6 server-side precedent is a pod — 02's
crossover pod1 host sampler, memory in use 0.74 → 7.95 GB (kB/1e6, the basis of the 7.94 GB v0.10.1
figure; 100% of 7,761 MiB) on the 8 GiB c8gd.xlarge across the N = 1…29 storms, never coming down,
entering the 29-way pod sync that did not finish. Nothing bounds it: the module sets no container memory limit, so the kernel
never OOM-kills the write-tier task, and with no swap the failure mode is a thrashing host that
still passes status checks. The onboarding thrash and the long thrash are page-fault stalls — the
SDK dispatch failures, 5 s DynamoDB timeouts, `Repository create failed` and pods answering `Not
found` are the server stalling, not AWS; the connector wedge carried the same signature with no
page-fault pressure and remains an SDK/connection wedge with an open cause (§3b). A task restart is
the only recovery observed, and the restarted task is healthy — it took a full 105 GB import within
two seconds of starting and reached 4.4 GB — so the ratchet just begins again; the restart itself
re-uploaded nothing (§7 item 9).

**Sizing consequence (question 1).** The c8gd.2xlarge write tier's first task carried one 105 GB
direct import, 11 idle hours, three 15-way waves, a 30-way prep and a second direct import to
13.7 GB (Container Insights, cache-inclusive) before it wedged — without thrashing; the fresh
replacement task held 4.4 GB (Container Insights) after one 105 GB direct import and thrashed when a
30-node onboarding followed within 15 minutes (4.4 → 11.8 GB on Container Insights → 14.5 GB RSS at
inspection). These are one deployment's trajectories (§7 item 17). Until the growth is bounded
upstream, the module should set a container memory hard limit well under the host's RAM, so the task
is OOM-killed and replaced instead of thrashing for an hour — replacement time is inferred and no
mid-load kill of the write tier was tested in this run (§7 item 9); under the write-through put path
a kill during an import fails the client's in-flight puts loudly rather than leaving acknowledged
data behind. Headroom should be sized to the measured steps
above, not to the local-tier index (515 MB at 11.6 GB RSS): treat +2–4 GB as the per-import range
(+3.7–3.9 GB on Container Insights, cache-inclusive; +2.2 GB process RSS on direct import 4),
+6.2 GB (Container Insights, cache-inclusive) for three 15-way waves plus a 30-way prep, and +8.2 GB
RSS in 60 s for 29 concurrent direct syncers — n = 1 each and not additive (later imports on a
loaded task added +0.5 and +2.2 GB RSS). A 30-way fan-out event cost
7–8 GB on this build, so after one import a 15.7 GB host has room for one such event and sits within
2–3 GB of the thrash point. The local tier's configured `max_size` also needs prompt enforcement —
it was not enforced within the run and the store filled the 442 GB device after six 105 GB imports
(§7 item 11): set `compaction_delay` (default 24 h) to minutes, or size the instance store for the
ingest history.

## 4. Reference cell — performance spot check

`run-cell.sh a-ref`, suite A unchanged, n = 1 per phase as in 02.

| metric | 02 `a-ref` (v0.8.6) | v0.10.1 | delta |
|---|---|---|---|
| S5 cold hydrate, 10 GB mer, direct | 29.5 s | **26.0 s** (383 MB/s) | −12% |
| mer warm clone, direct | 28.9 s | 25.3 s | −12% |
| import 10 GB mer, direct (commit) | 449 MB/s | **455 MB/s** (21.9 s) | +1% |
| import 10 GB mer, via pod (commit) | 400 MB/s (24.9 s) | 381 MB/s (26.1 s) | −5% |
| sob commit, direct / pod | 2.75 / 2.76 s | 2.43 / 2.40 s | −12% / −13% (within the n = 1 bulk floor) |
| s8 commit p50 (n = 20) | 0.36 s | **0.39 s** | +0.03 s |
| drip commit p50 / p99 (n = 86) | 0.49 / 1.08 s | **0.45 / 0.70 s** | parity / better |
| drip status p50 | 0.03 s | 0.03 s | parity |
| storm sync p50, direct / pod (3 syncers) | 5.9 / 5.6 s (`sync --reset`) | 2.40 / 2.62 s (plain sync) | not comparable: different verb |
| storm rx per client | 1.3–2.1 GB (min–max, `sync --reset`) | median **0.91 GB direct / 0.83 GB pod** (per client 0.65–1.01 GB, n = 3 incl. the driver) | not comparable: different verb |

Every comparable interactive and bulk number is within the materiality floors 02 uses (0.25 s
interactive, ~15–20% bulk at n = 1). The v0.8.6 column is derived from 02's `a-ref` raw data; the
[Stack O Bot baseline](../lore-v0.8.6/stackobot-baseline.md)'s sob commits (2.28 s direct / 2.47 s
pod) came from a different client build and backend generation and are not used.

**A plain sync moves nearly a full clone — and so does the first commit after a clone.** The storm
delta changed 50 files × 10 spans × 64 KiB = 32.8 MB. The harness does not record the commit's
upload (`delta_commit` carries no tx), but the server-side samplers did: the write tier received
627 MB during the direct delta commit and pod1 657 MB during the pod one (the first repetition of
the 29-way storms repeated it at 627 / 630 MB) — ~19× the changed bytes and ~82% of the 760.6 MB
repository, i.e. the first commit after a clone re-sent the 50 modified (largest) files; the second
commit on the same working copies (the storms' second repetition) sent 98–111 MB. Server-side each
delta persisted ~1,000–1,080 new fragments (~2 per changed span; 1,018–1,084 WCU per fragment table,
907–1,084 PUTs). On the read path each syncer received 0.65–1.01 GB (medians 0.91 GB direct /
0.83 GB pod; the two 2-vCPU members 0.83–1.01 GB; client-1 — the 8-vCPU driver, which also hosts the
writer copy — 0.65–0.67 GB), where a cold direct clone of the same repository receives 0.79 GB on
the wire (0.76 GB on disk): four of six syncs fetched at least a full clone's worth (up to 1.27×),
only the driver's two samples are small enough for a changed-files-only fetch, and the volume varies
1.5× across clients for the same delta — part of the open question. All of this is one delta on top
of the seed. 02's storms ran `sync --reset`, so their per-client volume is not a plain-sync figure;
the plain-sync volume measured here is still most of a clone. Two open questions for upstream: why a
plain sync of a 33 MB delta fetches a clone's worth, and why a fresh working copy's first commit
re-sends the whole changed files when the design says edits upload only changed chunks (§7 item 6).

## 5. 29-way commit and sync storms (02 §7)

`a2-crossover.sh --n-list 29 --reps 2` on the 30-node fleet (29 homogeneous c7gd.large members; the
8-vCPU driver is the writer and is excluded from the storm statistics). Each rep: the writer commits
a fresh 32.8 MB delta (50 largest files × 10 spans × 64 KiB) on the Stack O Bot seed repo, 29
clients plain-sync it from a barrier (direct, then via pod1); then 29 clients each commit 64 MiB of
new content and push (direct, then via pod1). Write tier: task C, restarted and settled before the
stage; RSS 1.1 GB at the start.

| storm, N = 29 | v0.8.6 (02 §7) | v0.10.1 rep 0 / rep 1 (p50; max in parentheses) |
|---|---|---|
| sync, direct | 21.4 s (`sync --reset`) | **11.10 / 10.70 s** (12.98) |
| sync, via pod1 | **DNF** at `attempt 11 / 10` — pod wedged, clients died (`sync --reset`, ~1.3 GB/client measured on the same repo minutes earlier; 02 attributes the collapse to that load) | **65.08 / 50.96 s** (71.25); **58 of 58 completed — but the pod's server was OOM-killed mid-storm in both reps** (anon RSS 7.55 / 7.57 GB on the 7,761 MiB host; container back in ~2 s; the 29 clients reconnected and finished 12–20 s after the kill; the writer's catch-up syncs 80 / 84 s after the kills took 1.7 / 1.8 s) |
| sync rx per client | 1.27–1.36 GB direct (from 02's crossover storm_sync rx, n = 29 × 2 reps, p50 1.28; `sync --reset`; history position 23–24 vs 3–4 here); via pod: DNF, no records | **0.62–0.68 GB** for a 32.8 MB delta, both paths |
| commit 64 MiB, direct | 2.2 s (survivor median over 18–21 of 29 committers, 02 §7 fn²) | 3.68 / 2.47 s (5.39) |
| commit 64 MiB, via pod1 | 3.5 s (survivor median, one clean rep) | 3.59 / 3.73 s (3.99) |
| push after commit, direct / pod1 | — | 0.95 → 0.07 s / 0.94 → 0.87 s |
| failures | "commit storms were not graceful on either path" | **0 of 232** commit+push (116 + 116), **0 of 120** syncs (116 participant + 4 writer catch-up; all attempt 1, no fallback), 0 late starts |
| S3 5xx in the storm windows (settled CloudWatch) | 651 in the crossover, incl. a 605-event burst coincident with the pod commit rep that lost 28/28 committers (02 §4, §7 fn²) | **93 of 71,593 PUTs (0.13%)**, all in the rep-1 direct commit storm (52 + 41 in two consecutive minutes; 29/29 commits ok — the fastest commit median of the four storms); 0 during the four sync storms and both pod commit storms; no repetition-level collapse in either rep |
| write-tier RSS (host sampler, 30 s) | — | 1.07 / 1.08 → 6.16 → **9.23 GB** across the first storm's four samples; 9.44 GB after all eight (peak 9.85 GB; dips of 0.52 / 0.40 GB in the 30 s window ~60 s before each pod-path sync barrier — the writer's catch-up sync and delta commit, §3c); no lower than 9.44 GB until cold clone 2 |
| pod1 host memory in use (2 s sampler; total − available) | 0.74 → 7.95 GB (kB/1e6, the basis of the 7.94 GB v0.10.1 figure; 100% of 7,761 MiB) across 02's N = 1…29 storms, never came down | 2.9 GB before the second storm (3.25 GB at the start of the stage) → **7.94 GB** two seconds after the second kill (99% of the 7,761 MiB host; the last sample before the kill's teardown) → 1.06 GB two seconds later with the process gone → 3.44 GB six seconds after that as the restarted server served the 29 reconnecting clients (tx 1.2–1.4 GB/s) → 3.20–3.23 GB after the following commit storm, the restarted server accounting for ~2.1 GB of it; same shape after the first kill (1.08 → 2.70 GB in 8 s). pod2 (unused) flat at 2.3 GB |

The harness's storm windows undercount: `collect-metrics.sh` queries CloudWatch the moment a storm
ends, before S3 request metrics arrive, so seven of eight windows read 0 PUTs. One window's 230 5xx
with 0 PUTs is the drip-repo creation just before the stage (26,600 PUTs, 272 5xx = 1.02% over two
minutes) caught by the window pad — not storm traffic.

Reading. The 29-way plain sync through a single pod completed in both reps (n = 2). On v0.8.6 the
same fan-out was a DNF — but that storm was a `--reset` sync moving ~1.3 GB/client (~37 GB; 02's
crossover participants 1.27–1.36 GB) against 0.62–0.68 GB (~18 GB) here, so completion is not
attributable to the version — and it completed **only because the kernel killed the pod's server
and Docker restarted it**. The pod's 2 s sampler shows, in the first ≤4 s after each barrier, the
pod sending 2.9–3.5 GB (≥0.6–0.9 GB/s) while host memory in use went from 40% to 99% of MemTotal;
then 47 s / 32 s of thrash — CPU 80–95% busy, ~90 MB/s averaged (shape unknown: both samplers were
blocked), 6–10 GB of root-volume reads, load1 16–23; in rep 0 the server's 10-s heartbeat stopped
logging as the storm began — until the kernel killed the server at +51 s / +36 s (`dmesg`:
`lore-net-2 invoked oom-killer` / `containerd invoked oom-killer`, `Killed process … (loreserver)
anon-rss:7552672kB` and `7567100kB`); the container came back two seconds later and the restarted
server delivered the remaining 11–12 GB in ~10 s at 1.1–1.4 GB/s and 94–96% CPU — which is 02's
c8gd.xlarge pod ceiling (1,478–1,503 MB/s), visible and unchanged — against ~1.6 GB/s from the
c8gd.2xlarge write tier (18 GB in ≤12 s). That is what the 65 s and 51 s medians contain: ~71–78%
stall and restart, 4.8–5.9× the direct medians in wall-clock; the timing is not a delivery ceiling
(§7 item 10). No client failed, nothing was silent, and the restarted pod answered the catch-up sync
and the following commit storm. It is a reliability finding all the same: a 29-way plain sync of a
33 MB delta kills a c8gd.xlarge pod's server process. 02's pod-delivery-ceiling conclusion stands,
with a different reliability floor underneath it — at this load the pod dies and comes back instead
of wedging; at 29-way clone it did wedge (§2b), the other face of the same exhaustion by signature
(that time the kernel reclaimed instead of killing — inferred from the EBS/network signature, pod
RSS not recorded — and the host thrashed for 50 minutes). An hour after its second restart — having
also taken pod import 2 through it — the pod's server sat at 5.6 GB RSS idle, so the ratchet applies
to pods too (§3c).

Commit storms complete: 116/116 commits and pushes on the same 64 MiB stages, where v0.8.6 completed
18–21 of 29 commits per direct rep and lost one recorded pod rep outright (02 §7 fn²). Via pod the
medians are at parity (3.59 / 3.73 s vs 02's 3.5 s, itself from one clean rep); direct is
inconclusive at n = 2 — 2.47 s (+12%) and 3.68 s (+67% vs 02's 2.2 s), a 1.5× rep-to-rep spread —
and 02's figures are survivor medians over 18–21 concurrent committers, not 29, so this is not a
parity claim. The plain-sync volume at fan-out, 0.62–0.68 GB per client on both paths, is 82–89% of
the 0.76 GB repository (0.79 GB on the wire for a cold clone) — the same direction as the reference
cell (most of a clone) but below its members' 0.83–1.01 GB on the same instance class and in line
with its driver's 0.65–0.67 GB; the storms ran on the same seed repos after the reference cell's
delta had landed — unexplained (§4).

## 6. Status of the six 02 §5 defect classes on v0.10.1

| 02 §5 | class | v0.10.1 status |
|---|---|---|
| 1 | silent clone truncation under cold-pod hydration / read fan-out | **not reproduced**: 60/60 clean (waves 1–3 and the direct wave), 29/29 clean in the controlled 29-way cold-pod repeat, 30/30 direct + 1 pod clean in §2b with the 29 §2b failures all exiting non-zero (loud); all three gated 105 GB clones that ran (cold clone 1, warm clone, cold clone 2 — all via pod2) passed; no direct-path 105 GB clone ran (§3). No client anywhere in the run exited 0 with a failed gate. "Clean" = the 02 harness gates (count, bytes, no `.~loretemp`), not a content comparison |
| 2 | pod replication wedge | **reproduced at 29-way with the host-exhaustion signature** (§2b, §3c, §5): one livelock (29/30 clients failed loudly, pod unreachable until reboot; RSS unrecorded — exhaustion inferred by signature) and two measured OOM kills of the pod's server during the two 29-way sync storms (plain sync, 0.63 GB/client — roughly half the per-client bytes of 02's `sync --reset` DNF storm; clients reconnected, 58/58 finished); the controlled 29-way cold-clone repeat was 29/29 clean with no kill but still drove pod host memory to 6.57 GB of 7,761 MiB; not at 15-way (3 × 15 clones plus a passing probe after each of the four waves) |
| 3 | working-copy corruption on connection drop | **not exercised as 02 defined it** (02's mechanism is a drop *mid-commit*; no commit was interrupted — 0 of 232 commit+push failed), **but drops occurred incidentally**: 58 mid-sync drops in the pod storms (every participant logged `QUIC lost connection` → `Reconnected`; all 58 passed the sha256 + zero-`.~loretemp` gate first try and synced cleanly again in rep 1); one push drop (direct import 4, rc 28, working copy not re-checked); 29 loud clone failures (§2b). `anchor branch is missing` seen nowhere. No controlled drop test |
| 4 | stage SIGABRT on bulk stages | **not reproduced**: 0 aborts on six 105 GB stages (two pod-path, four direct; direct import 2's stage is evidenced only in its harness log), the reference cell's 4 corpus and 2 × 32.8 MB delta stages, and the storms' 4 × 32.8 MB delta + 116 × 64 MiB commit-storm stages (02 §5.4 saw 3–9 aborts per A cell on the ~33 MB stages; no `*_stage` failure records and no `stage exited` lines in the 266 storm node logs); the 950 MB suite-B stages were not run |
| 5 | Graviton2 SIGILL | not exercised (no Graviton2 cell) |
| 6 | concurrent `repository create` flake | 30-way drip-repo creation: failed only as the write tier went into the onboarding thrash (27/min for three minutes, 54 in the fourth); **first-attempt success on all 30 nodes** against a healthy server |
| new | **push fails loudly after a throttled direct import**: the client retries (14 min / ~61 attempts on import 1; 39 min and six reconnect cycles on import 4) but the server's metadata reads keep failing after the S3 write stream ends — ≥13 min (import 1), 47 min until restarted (import 2), until the host thrashed (import 4) | **3 of 4**: import 1 (838 s), import 2 (log only), import 4 (2,336 s, rc 28); the one success (import 3) was issued inside its write stream like the other three, against a 12-minute-old task on its first import — task state vs chance undetermined at n = 4 |
| new | **write-tier memory ratchets up under load and does not release; host exhausts → thrash → every metadata call fails** (§3b, §3c) | write tier failed every metadata call three times: thrash shown twice (the onboarding thrash at 14.5 GB under prep load, ended by a restart; the long thrash at 14.3 GB, **64 h, no unassisted recovery** — onset unsampled and confounded by the full local tier, §7 item 11); the connector wedge (process RSS 11.6 GB / container 13.7 GB, idle host) shares the failure signature, not the thrash — cause open; pod1: one livelock with the EBS signature (RSS unrecorded) and two measured OOM kills (§5); recovery only by restart |
| new | **cold pod clone of a 105 GB repo 3.9–6.8× slower** — hydration write tier → pod, not delivery (warm clone: 305 MB/s) | **direction shown, n = 2** (2,616 s and 1,493 s vs 384 s, n = 1); the two samples are unmatched (1.75× apart) and the baseline uncontrolled (§7 item 14) |

## 7. Limitations — read before quoting

1. Sample sizes. Reference cell: n = 1 per phase (as in 02). Full-corpus import: pod import n = 2
   (354.7 / 353.5 s); direct import n = 4 (326.8 / 327.0 / 354.0 s; import 2's duration was not
   recorded — its log shows only the commit start and a push issued under 350 s later, so ≤ ~350 s);
   cold pod clone n = 2 (2,616 / 1,493 s, a 1.75× spread, so the regression is the range 3.9–6.8×,
   not one factor) against 01's n = 1; warm pod clone n = 1; direct-path 105 GB clone n = 0 (item
   14). Onboarding: 3 × 15-way pod waves + one 15-way direct wave; the 29-way controlled repeat is
   on Stack O Bot (§2b). Storms: 2 reps × 29 per path.
2. Version is the intended variable, but builder/runtime base images, fleet AMIs, the fragment-state
   table setting and the DynamoDB tables' state changed with it (§1): 01's pod import throttled on
   fresh tables while the tables here had ~375 k prior writes, a penalty bounded at ≤14% — within
   noise (§3); the pod-import rows are a within-version control, not a controlled version delta, so
   treat 354 s as the v0.10.1 figure. Direct-import rows are unaffected (01's direct import also ran
   on adapted tables).
3. The 2-vCPU clients paced the wave clones (~130 s both paths), so the waves test the corruption
   class at 02's per-pod fan-out, not the pods' delivery ceiling. 02 §5.1's 15/15 came from a fleet
   prep step that onboarded both pods at once on un-replaced pods (§2); the waves here control pod
   coldness, batch size and seed state, one freshly replaced pod hydrating from the write tier at a
   time, so equivalence to 02's wave is by design, not by log — the negative bounds the designed
   shape, not necessarily 02's exact conditions. The only two-pod onboarding in this run (the second
   fleet prep step, batched 5-way per pod) collapsed the write tier (§3c) before any client verdicts
   were collected; the two-pod condition has no verdict on v0.10.1.
4. Pod-side log signature counts exist for wave 3 (from the pod's complete docker log: 0 of every
   signature, 0 WARN/ERROR) and for the controlled repeat (all 0, §2b); those of waves 1–2 were lost
   to a 12 kB cap on kept SSM output. The verdicts rest on the harness gates (the primary evidence
   in 02 too), which check completeness — zero `.~loretemp`, exact file count and total bytes — not
   content: a same-size file with wrong bytes (the "full-size-but-zeroed" case `run-point.sh`'s
   sparse step guards with a one-file `cmp`) would pass. Byte-correctness of what the client
   received rests on lore's own per-fragment BLAKE3 check on read (on by default), so a corrupted
   fragment from the server fails loudly; no independent hash manifest was compared for any clone
   here (the `manifest: OK` lines in the full-corpus logs are `hydrate.sh` checking the source
   corpus by size and path). The storm syncs did sha256 one churned file.
5. The direct-import push failed 3 of 4 times (n = 4, one backend, one run), and the four imports
   are not replicates: task age at the push and server memory differ (§3 table); the backend held
   1.46 / 2.56 / 3.65 / 5.93 M fragments; import 4 ran on a filling instance store (item 11). Push timing did not vary (every push ~30–45 s before its stream's last PUTs,
   §3; every stream 3.3–3.4% 5xx), so it does not explain the split; the one success (import 3) is
   also the only fresh-task import (12 min old, 2.7–4.4 GB on Container Insights; the failures at
   7.0 and 13.7 GB on Container Insights and 6–7.9 GB RSS), and n = 4 cannot separate task state
   from chance (Fisher exact p = 0.25). Import 4 failed by a different path (the server went dark
   mid-push → disconnect, rc 28, §3; its scripted retry hung to the 2 h timeout), so the
   stream-time mechanism covers at most 3 of 4. Only the two pod imports (354.7 / 353.5 s) are a
   matched pair.
6. §4's per-client sync volume (0.65–1.01 GB; medians 0.91 GB direct / 0.83 GB pod) is from one
   3-syncer storm per path, one delta on top of the seed, with the 8-vCPU driver — which also hosts
   the writer copy — as one of the three; the storms' 29 homogeneous c7gd.large clients give
   0.62–0.68 GB. No history-growth series was run. The delta-commit upload figures in §4 are host
   NIC counters (10 s bins on the write tier, 2 s on pod1), not per-process; n = 4 first commits
   after a clone and 2 second commits. The harness's delta commit records no tx.
7. The onboarding waves ran several hours after the reference cell and the first two full-corpus
   imports, on the same backend and the same write-tier task (§1).
8. Memory instrumentation. Container Insights covers the write tier only, as 15-min maxima with a
   per-minute extract from the end of the connector wedge to the onboarding thrash; the pods are not
   in Container Insights, so pod1's RSS at the pod livelock is inferred from the EBS/network
   signature (the harness's host-level sampler — total − available, 2 s — runs per wave and covers
   waves 1–3 and the controlled repeat; wave 3's run ended seven minutes before the livelock).
   `host-sampler.sh` (30 s: process RSS, free memory, PSI, root-volume reads) runs from the last
   minutes of task B on the write tier and from the start of task C on the pods; the collected pod
   series were capped at 24 kB of SSM output, so they end within about an hour and a half of direct
   import 4 (the on-host loops may have run longer); pod1's loop was dead from before the first OOM
   kill until after pod import 2 — over both kills, the second sync storm, the last pod commit storm
   and the import (the 2 s storm sampler covers the kills, `dmesg` the kill-time RSS); the write
   tier's cadence fell from 30 s to 3–27 min once the long thrash began and to as much as 4.1 h
   later in it. pod2's "≤2.3 GB RSS" holds for the warm clone and cold clone 2 only (peak
   2,244 MB); no pod RSS exists for cold clone 1.
9. Two operator restarts of the write-tier task fall inside the run: one by hand (`ecs stop-task`)
   ending the connector wedge, one after a 90 s name-resolution failure ending the onboarding thrash
   (three later health checks before the remaining stages found the tier healthy and did not restart
   it); the host reboot that ended the long thrash is after the last measurement. Stages after a
   restart ran on a fresh server process (0.7 GB RSS) over the same bind-mounted, persistent
   `/srv/urc` local tier, and the restart re-uploaded nothing (2 PUTs in the five minutes after the
   first restart — a probe — and none in the quarter hour after the second; the 1.15 M PUTs that
   followed the first restart were direct import 3's own write stream, which task B ingested before
   the controlled repeat and the prep load; the ~27 k PUTs after the second restart — 26,600 settled
   — were the drip-repo creation), so "fresh" means process state, not an idle server. The fleet
   prep step that triggered the onboarding thrash was cancelled and its 30-node meridian onboarding
   was not run again. The recommended hard-limit failure mode (OOM kill of the write-tier task, ECS
   replacement) was therefore not exercised: the write tier was never OOM-killed, both restarts were
   operator stop-tasks at idle ≥47 min after the last S3 PUT, and "no data lost" after them was
   checked by branch-pointer resolution plus the gated clones that followed (§3b), not by an
   integrity clone of a failed-push repository; replacement time (inferred — ~2 s for pod1's
   container under Docker, ~80 s for the first ECS replacement), in-flight client failures and index
   reload under a kill mid-import are untested.
10. The storms' pod-path sync medians (65 s, 51 s) are stall times, not delivery: ~71–78% of each is
    the pod host at its memory ceiling (full within 4 s of the barrier) plus the OOM kill and
    container restart; the restarted server delivered the bulk of the 18 GB in ~10 s, so
    280–360 MB/s is not a pod rate (§5). Rep 1 ran on a server restarted 9.5 min earlier and was
    killed sooner (+36 s vs +51 s). The direct-path storms had no such event. The "DNF → completes"
    contrast with 02 §7 fn¹ is not like-for-like: verb (plain vs `--reset`), per-client volume
    (0.62–0.68 GB vs ~1.3 GB measured; 02 fn¹ estimated ~2 GB) and history position (revisions 3–4
    here vs 23–24 in 02's crossover) all differ, at n = 2 — whether v0.10.1 survives 02's load is
    untested.
11. Direct import 4 ran with the write tier's 442 GB local tier filling up: the module configured
    `max_size` = 379.2 GB (80% of the 474 GB instance store), yet the store reached 439 GB — 100% of
    the 442 GB device (`/srv/urc/immutable`, 65,149 files, inspected after the run) — after six
    105 GB imports in 19 h. The bound was not enforced within the run: `compaction_delay` is unset
    (default 24 h) and no healthy task lived that long (16.6 h / 1 h / 2.4 h); the compactor logs at
    debug level, so its activity is not visible in the server logs (no `Store compactor failed` WARN
    appears). The server's low-space warning (free space 6.27 GB, converted from the logged byte
    count; 16 events at 30 s intervals) came mid-commit with ~40 GB of the import still arriving;
    the root volume stood at 88% when inspected after the run (what filled it was not recorded).
    Import 4's push failure and the long thrash therefore have a second candidate cause — the
    7.8 → 14.3 GB step fell in the unsampled 27-minute gap, concurrent with the run's only bulk S3
    reads (71,756 HEAD + 1,943 GET) and a full local tier — and the 64 h figure cannot be attributed
    to memory growth alone. "Ample disk" at the connector wedge, the onboarding thrash and both pod
    OOM kills is inferred (~75.8 GB stored per import → ~250 GB at the connector wedge and ~330 GB
    at the onboarding thrash of 442 GB, both under the 379.2 GB bound; no `df` was taken).
12. §2b's livelock happened in a fleet prep step, not in a designed measurement: the wedged pod was
    warm for the mer repo (wave 3) and already held sob (hydrated by the driver's 2.1 s clone, which
    closed 0.2 s before the first of the 29 connected — the repeat's pod was the cold one), and the
    clients ran two sequential seed clones (direct, then pod1) with no barrier, the 29 connections
    arriving over 4.5 s as the direct clones finished (§2b).
13. Why the v0.8.6 direct-import collapse does not occur on v0.10.1 was not isolated. The write tier
    is write-through at both versions (`composite.rs`: "Write immutable operations will block on
    writing to the write durable store" — the durable S3 put is awaited, then the local-tier cache
    write is detached; the pods' durable tier is the write tier over QUIC, also awaited) and the
    store configuration (composite: NVMe local tier + S3 durable) is byte-identical in the module
    copy the v0.8.6 series used, so the local tier did not buffer the upload; the candidate changes
    (§1: the `SlowDown` classification and `RESOURCE_EXHAUSTED` mapping, per-stream admission, the
    AWS store rework) were not separated. Neither ingest path buffers at either
    version — the pod imports here show the same concurrent PUT pattern as the direct ones — so the
    v0.8.6 pod import's success beside the direct import's collapse (01 §6a) is an observation
    without an established mechanism.
14. The cold-clone regression is pod-path only, and its two samples are unmatched. No direct-path
    clone of a 105 GB repository ran on v0.10.1: three direct pushes failed and left the write tier
    unusable, `mf-direct-r3` (the one direct push that succeeded) was never cloned, and the warm
    direct clone (`run-full-corpus.sh` phase `merfull-direct-clone`) never ran in any of four
    attempts. So whether the direct streams' failed payload writes (117 / 116 / 545 / 96 per stream)
    were recovered is untested, the hydration regression and the clone gates at this scale have no
    direct-path comparison, and the small tier (no pods) has no 105 GB read-path datapoint; neither
    version has a direct 64 KiB 105 GB clone (01's frag64k direct import aborted). CLAUDE.md's
    both-paths rule is unmet for the 105 GB read path. The two cold clones that did run: cold clone
    1 began 3 min after its pod import's write stream on a 56-min-old write-tier task at 7.7 GB
    (Container Insights, cache-inclusive), with the backend holding 1.46 M S3 objects (102 GB) and
    pod2's store empty; cold clone 2 began 12 min after its stream on a task restarted 85 min
    earlier, at 10.0 GB RSS, with 5.93 M objects (413 GB) and pod2 already holding 75.9 GB of
    `mf-pod`. Both tasks were ~1 h old, so task age does not separate the two; the unmatched
    variables are memory (7.7 GB on Container Insights vs 10.0 GB RSS — different instruments),
    backend size (1.46 vs 5.93 M objects) and pod2's store (empty vs 75.9 GB). The baseline is 01's
    n = 1 on the cas1 image (a push-path CAS patch, not reads), ~5 min after an import that logged
    3,563 + 3,792 DynamoDB throttles. Neither host saturated in cold clone 2 after the first minute
    (write tier load1 ≤1.3 on 8 vCPU, available memory rising 4.8 → 9.1 GB, PSI-IO full 8 s in
    25 min; pod2 load1 5.1 in one sample as the clone started — above its 4 vCPUs — then 3.1 → 1.9
    over the next minute and ≤1.4 thereafter, RSS 1.6–2.2 GB; link 0.44 Gbit/s), so which side is
    slow is open; the write tier's RSS fell ~4.4 GB during both clones.
15. The retained memory's nature and precedent are open. Whether the write tier's retained memory is
    live data (a leak) or freed memory the allocator keeps was not determined (§3c): no heap
    profile, rpmalloc statistics or `LORE_ALLOCATOR=tracking` dump was taken on a wedged task, the
    high-water-mark pattern fits either, and the upstream fix differs. No v0.8.6 process RSS or
    Container Insights series exists: the only v0.8.6 server-side memory data are 02's 2 s host
    samplers (MemTotal − MemAvailable), whose write-tier windows are short and flat (1.9–2.0 GiB
    `a-ref`, 2.5–3.2 GiB in the crossover at N ≤ 8) and cannot test a ratchet — the one
    like-for-like pair is the `a-ref` write-tier host sampler, 1.9–2.0 GiB (02) vs 2.6–3.0 GiB
    (v0.10.1) in use under the same 20-minute suite, too light and too short to test a ratchet —
    while 02's crossover pod1 series does show one (0.74 → 7.95 GB, kB/1e6, into the 29-way DNF) —
    so the write-tier ratchet under 105 GB imports and 30-way onboarding is characterized on
    v0.10.1, not shown to be new to it. No client-side series exists on either version: 01 §6a's
    12.2 GB RSS was the import client, and client RSS/CPU during the full-corpus imports was not
    sampled here — the host-sampler series covers only the three server hosts — so no import phase,
    pod or direct, has a client-side memory/CPU trace, 01 §6a's "12.2 GB client RSS" has no v0.10.1
    counterpart, and the statement that the client is no longer starved rests on completion time and
    client tx.
16. The onboarding waves bound the designed shape with a warm write tier only. Zero S3 GETs in all
    four waves (settled metrics): the pods hydrated from the write tier's local tier, and the write
    tier never read S3 under fan-out. 02's wave very likely did — its write tier had been freshly
    rolled to c8gd.2xlarge and nothing read mer through it before the wave (unrecorded; no S3 window
    exists for that wave). The direct wave was run warm (`--skip-replace`), not against a
    just-rolled write tier — the one cell that would have forced 15-way S3 reads. Whether S3 backing
    matters to the 02 §5.1 class is unknown; v0.10.0's release notes attribute the `Address not
    found` symptom to a local-store bug, which the waves did load.
17. §3c is one deployment: one write-tier shape (c8gd.2xlarge, 15.7 GB, no container limit), one pod
    shape (c8gd.xlarge), stock fragment constants (the full-corpus import at 64 KiB expected), one
    corpus mix and one load order. The survive/die threshold in the sizing consequence is one task's
    trajectory (n = 1): the two replacement tasks reached exhaustion by different routes (one import
    plus the 30-way prep; storms plus a pod import and a direct import). The per-request (not
    per-byte) attribution is a contrast across load types on three servers — write tier +8.2 GB in
    60 s under the 29-way direct storm, pod1 OOM-killed at 7.55 / 7.57 GB under the 29-way pod
    storms, pod2 at most 2.24 GB while streaming 105 GB — consistent, but not a controlled test; pod
    RSS before task C is unrecorded (item 8), so pod2's figure is measured for the warm clone and
    cold clone 2 and inferred for cold clone 1. Because growth tracks requests, a different fragment
    size (requests per byte) would move every GB figure here; none was measured, and the hard-limit
    recommendation is the only part of the sizing consequence that does not depend on this cell.

## Reproducing

From the workstation, with `LORE_BENCH_ORCH` set (see the [README](../../../README.md)). The series
name sends raw output to `docs/results/data/lore-v0.10.1/` and selects the series' AMI pins.

```bash
export LORE_BENCH_SERIES=lore-v0.10.1
export LORE_CLIENT_URI=s3://lore-bench-datasets-<account>/clients/v0101-stock/lore

bash rig/bring-up.sh                      # sync, server image, client, rig/auth, backbone at the reference shapes

cd rig/experiments/02-instance-cache
bash fleet.sh apply A                     # 3 nodes
bash seed-series.sh                       # fresh backend, the four seed repositories
bash host-sampler.sh start <write-tier and pod instance ids>     # §3c; later: host-sampler.sh collect <out-dir> <ids>
bash run-cell.sh a-ref                    # §4

cd ../01-fragment-sweep                   # §3; needs the experiment 01 node harness on the driver (/work/harness/)
FULLCORPUS_OUT=../../../docs/results/data/lore-v0.10.1/fullcorpus \
BUCKET=<backend bucket> NODE=<driver instance id> RESULTS_PREFIX=lore-v0.10.1 \
bash run-full-corpus.sh frag64k           # pod import, cold clone via pod, direct import, direct clone
bash warm-clone-full-corpus.sh            # warm clone of the pod-imported repository

cd ../02-instance-cache
bash fleet.sh apply B                     # 30 nodes
bash onboard-wave.sh --n 15 --waves 3 --src pod1                 # §2
bash onboard-wave.sh --n 15 --waves 1 --src direct --tag wd      # measured here with --skip-replace (warm write tier)
bash fleet.sh prep-nodes B                # §2b's 29-way clones are part of this step
bash a2-crossover.sh --n-list 29 --reps 2                        # §5
bash fleet.sh destroy
```

Not everything above is one scripted path. Direct imports 2–4, pod import 2 and cold clone 2 are
individual repeats of `run-full-corpus.sh` phases with new trial bytes and repository names; the
controlled repeat of §2b is `onboard-wave.sh --n 29 --waves 1 --src pod1 --corpus sob`; the task
restarts and the two host reboots were operator actions. The memory series of §3c depends on the
order in §1: a re-run that orders the tests differently will not retrace it.
