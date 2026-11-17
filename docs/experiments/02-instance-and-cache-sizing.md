# 02 — Instance shape and cache media sizing

> **Results**: [`lore-v0.8.6/instance-cache-sizing.md`](../results/lore-v0.8.6/instance-cache-sizing.md)
> (the full matrix, on Lore v0.8.6) and
> [`lore-v0.10.1/reference-configuration.md`](../results/lore-v0.10.1/reference-configuration.md)
> (the reference configuration under load, on Lore v0.10.1). Harness:
> [`rig/experiments/02-instance-cache/`](../../rig/experiments/02-instance-cache/README.md).

## Question

**What size and shape of infrastructure does a project of a given size need?** This is question 1
of the project ([CLAUDE.md](../../CLAUDE.md)) turned into a measurement, and it covers several
sizing dimensions: instance family and size (including the `.medium`
floor), the single-box ceiling, and read-heavy vs write-heavy workload mixes.

The deliverable is the **most cost-effective instance size for each of
the three tiers** — treat the current rig shapes (`c8gd.xlarge` pods, `c8gd.2xlarge` write tier)
as the **large-tier reference**, and find how cheap small and medium can go without losing much
performance (a stated envelope per tier, e.g. within 10–15% of reference on that tier's
scenarios). **Locked assumption**: the write tier and edge pods always have NVMe instance store —
the EBS-cache question (A below) is de-scoped to a side note.

## Sub-questions

### A. EBS vs NVMe instance store for the edge cache (de-scoped)

**Locked assumption: write tier and edge pods always run NVMe instance store.** Kept below for
reference; run only if a small-tier result makes a compelling case for revisiting.

The whole rig currently assumes NVMe instance store (`require_instance_store`, cache auto-sized to
80% of it). But instance store is ephemeral and ties cache size to instance size, whereas EBS is
resizable, survives stop/start, and can be snapshotted. If gp3 at a decent throughput is "fast
enough" relative to a client's WAN link, EBS unlocks *much* cheaper shapes (a small instance with a
big cache) and makes experiment 08's warm-cache-preservation question mostly moot.

Configs: instance-store NVMe (baseline) · gp3 at 125/250/1000 MB/s · io2 for a high-IOPS point.
Measure cache-hit read latency/throughput at the pod, then the *client-visible* delta — the honest
framing is "does the storage difference survive the network path to the artist?"

### A2. Edge pods vs direct-to-write-tier (the small-tier question)

For each scenario, run the identical workload against the pod path and directly against the write
tier. Deliverables: what the edge hop costs on writes and reads, and the team size / working-set
size where pods start paying for themselves — the crossover that tells a small customer when to add
their first pod. Combined with the `.medium` floor below, this defines the actual minimum viable
Lore deployment.

First data point (single in-VPC client, Stack O Bot corpus, Lore v0.8.6 — see
[the baseline results](../results/lore-v0.8.6/stackobot-baseline.md#edge-pod-path-versus-direct-to-the-write-tier)): the edge hop
costs **~8% on commit** (2.47 s vs 2.28 s for 725 MiB) and nothing measurable on warm-source
clones (~1.7–1.8 s on both paths). A single client gives up nothing going direct, so the crossover
is a **concurrency** question — find the client count where the direct path degrades and the pod
path does not — not a per-operation-latency one.

### B. Instance family and size sweep, including the floor

Sweep `c8gd/c9gd` (1:2), `m9gd` (1:4), `r8gd` (1:8) from `.medium` (1 vCPU / 59 GB NVMe — verified
smallest with instance store in us-east-2) up through `2xlarge`, under a fixed scenario.

- Is a 1 vCPU pod viable at all, or does QUIC + TLS + BLAKE3 hashing starve it? The `.medium`
  answer sets the **cost floor** for a small-team recommendation.
- Where does the memory ratio start to matter — does the metadata/lock path want `r8gd`?
- Where is the knee: the size beyond which more instance buys nothing for a given workload.

### B2. The absolute cost floor: Graviton2 (`c6gd` / `m6gd`)

Verified us-east-2 on-demand pricing (AWS Pricing API):

| Type | $/hr | ~$/month | vCPU | Mem | NVMe | Runs stock image? |
|---|---|---|---|---|---|---|
| `c6gd.medium` | 0.0384 | 28 | 1 | 2 GiB | 59 GB | ✗ Graviton2 |
| `c7gd.medium` | 0.0454 | 33 | 1 | 2 GiB | 59 GB | ✓ |
| `c8gd.medium` | 0.0490 | 36 | 1 | 2 GiB | 59 GB | ✓ |
| `c6gd.large` | 0.0768 | 56 | 2 | 4 GiB | 118 GB | ✗ Graviton2 |
| `m6gd.large` | 0.0904 | 66 | 2 | 8 GiB | 118 GB | ✗ Graviton2 |
| `c7gd.large` | 0.0907 | 66 | 2 | 4 GiB | 118 GB | ✓ |

`c6gd.large` is the cheapest **2-vCPU** NVMe instance-store box (and gets 2× the NVMe of any
`.medium`); `c6gd.medium` is the cheapest overall. But **Graviton2 is a blocker as-is**: lore's
`.cargo/config.toml` pins `-C target-cpu=neoverse-512tvb`, so both the published CLI binaries and
our own server image die with SIGILL on Graviton2 (verified on `t4g`). Testing
`c6gd`/`m6gd` for the small-tier write tier requires a **portable image variant**: rebuild with a
`target-cpu=neoverse-n1` override, tag it with a suffix (e.g. `4fa9870b86ef-n1`) per the
patched-image convention, and record that the codegen differs — hashing/chunking throughput is not
1:1 comparable with the standard image.

The honest small-write-tier shootout is therefore: `c6gd.large` and `c6gd.medium` (`-n1` image) vs
`c7gd.medium` and `c8gd.medium` (stock image), same scenario. Two things decide it: whether
small-tier load leaves the write tier CPU-bound at all (a single client's commit is
*client*-CPU-bound at ~300 MB/s, so the server's per-commit CPU cost is the open measurement), and
whether `neoverse-512tvb` codegen on Graviton3+ buys enough server-side throughput to beat
Graviton2's price. If a `.medium` holds the small tier's envelope, the write-tier floor is
**~$28–33/month** — and the baseline's pod-versus-direct result already says a small
customer gives up nothing by skipping pods.

### C. Single-box ceiling ("local mode")

Run one EC2 instance with the server's local stores (no S3/DynamoDB) and drive it directly. This is
not a deployment we'd recommend, it's a **normalizer**: it establishes the per-operation cost with
the network and durable backend removed, so every distributed number can be reported as "x% of
single-box ceiling". Also the cheapest possible answer for a 1–3 person team, which is worth knowing
for the small tier.

### D. Bottleneck attribution (network vs storage vs CPU)

A **deliberate attribution method**: for a fixed scenario, shape one resource at a time (`tc netem` for the
network, cgroup/blkio or a slower volume class for storage, CPU quota for compute) and observe which
one moves the client-visible result. That converts "it was slow" into "it was slow *because*", and
it's how the sizing matrix gets its causal story rather than a table of correlations.

### E. Read-heavy vs write-heavy shapes

Every result is recorded against a workload mix (see workload-profiles.md). A read-heavy/write-light
studio (artists syncing, CI cloning — most of every day) may size very differently from an
import/integrate-heavy one, and the deliverable must say which.

## Scenarios

Primary: **S1** (Monday storm), **S4** (daily drip, with canaries), **S5** (node hydration).
Secondary: **S7** (messy merge) for the metadata-path shapes, **S8** (iterative commits) for
per-operation overhead.

## Metrics

Per config: client-visible p50/p99 for sync/clone/commit/push; pod cache hit rate and hit latency;
CPU/mem/disk/network saturation at the pod (which resource hits 100% first — the attribution signal);
$/hour and $/artist/month; and the canary series throughout.

## Output

The headline artifact for question 1: a **sizing matrix** — for each customer tier and workload mix,
a recommended starting instance type, cache media and size, edge pod count, and monthly cost, with
the measured evidence and the knee points behind each row. Plus a "cheapest thing that works"
row per tier (the `.medium` / single-box answers) and an explicit statement of what each
recommendation gives up.

**Required final step ([CLAUDE.md](../../CLAUDE.md)): the results document is not final until it passes a full
adversarial review by independent reviewers** — they re-derive the headline numbers from the raw
run data, check every claim against its cited evidence, attack the methodology, and audit the
limitations section, with each finding verified before corrections land. Nothing from this experiment gets cited or shared until
that passes.

## Open questions / blockers

- Does the CGDT module's `require_instance_store` validation and `cache_max_size_bytes`
  auto-sizing (80% of instance store) need a wrapper patch to express an EBS-backed cache? Likely
  yes — the cache path is a host directory (`/srv/urc`), so an EBS variant is a userdata/mount
  change plus an explicit `cache_max_size_bytes`.
- Does the server's local store behave differently on EBS (fsync patterns, compaction) in ways that
  make the comparison unfair without tuning `flush_delay_seconds` / compaction settings?
- `.medium` instances may not support enough ENIs/bandwidth for the QUIC listener count the server
  defaults to (`num_listeners: 10`) — check before blaming the instance size.
- Single-box mode needs a decision on which stores are local (`immutable_store.local` +
  `mutable_store.local`) and whether that's a supported configuration for anything beyond demos.

Architecture: [`02-instance-and-cache-sizing.png`](../diagrams/02-instance-and-cache-sizing.png),
which includes the single-box variant (C).
