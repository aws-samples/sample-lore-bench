# Experiment 01 harness — fragment size sweep

Design doc: [`docs/experiments/01-fragment-size-sweep.md`](../../../docs/experiments/01-fragment-size-sweep.md).
Variant patches + the THRESHOLD-ratio decision: [`rig/patches/variants/`](../../patches/variants/README.md).
Results: [`docs/results/`](../../../docs/results/README.md), one folder per Lore release.

| Script | Runs on | Does |
|---|---|---|
| `run-sweep-point.sh <point>` | workstation | One sweep point end to end: recycle backend (`module.lore.module.data` — fresh bucket + tables so storage/dedup numbers are clean), repoint backbone at the variant image, re-apply 1-node fleet with the variant client, push harness, drive all phases on both ingest paths, collect metrics. Terraform runs on the orchestrator over SSM. |
| `run-point.sh` | fleet node | Workload phases: `prep`, `import` (create/clone/copy/XOR/dirty/stage/**commit**/**push**, each timed), `churn` (deterministic span mutations), `clone` (cold/warm + integrity gates), `sparse` (`clone --view` through an exclude-all/re-include view file), `probe`. |
| `sparse-inner.sh` | fleet node | The timed sparse-sync unit. |
| `collect-metrics.sh` | workstation | Per-window DynamoDB WCU/RCU + throttles, S3 request counts + 5xx; full fragment inventory (count, stored bytes, size distribution). |
| `recollect-windows.sh <point>…` | workstation | Re-pulls every CloudWatch window of completed points. S3 request metrics publish with a 5–15 minute lag, so windows collected right after a phase undercount: always re-collect after the sweep. |
| `run-full-corpus.sh <point>` | workstation | The full 105.6 GB corpus on both ingest paths for one point: import, cold clone, cleanup, per path. |
| `warm-clone-full-corpus.sh` | orchestration host | Warm clone of the full-corpus repository through a pod that has already served it; with the cold clone it separates pod-to-client delivery from write-tier-to-pod hydration. |
| `analyze.py`, `tco.py` | workstation | Rebuild the measurement tables and the cost tables from `docs/results/data/01-fragment-sweep/`. |

Points: `frag64k` (stock constants, image `<lore-sha>-stock`; client built from the same tree for toolchain comparability) and `frag128k/256k/512k/1m` (image `<lore-sha>-<label>`, client `s3://…/clients/<label>/lore`). The v0.8.6 series ran `4fa9870b86ef-cas1[-<label>]`. **The variant patches were authored against v0.8.6 and do not apply to the v0.10.1 pin** — re-derive them (see [`rig/patches/variants/`](../../patches/variants/README.md)) before starting a new series.

Corpora: `sob` (Stack O Bot versioned tree, 1,970 files / 725 MiB), `mer`
(`meridian-subset-200` — fixed frames 00000–00199, 200 × 47.5 MiB = 9.96 GB,
sha256 `398d3642…`), `merfull` (full 105 GB corpus, 2 confirmation points only —
pre-warm DynamoDB first, see experiment 04's throttling math).

Trial isolation: every import gets a whole-tree XOR with a distinct byte, so backend
dedup can never flatter a later trial. Cache warmth is read from pod-side `/srv/urc`
sizes (`pod-cache.tsv`), not client wall time.

Results land in `docs/results/data/01-fragment-sweep/<point>/`:
`*.jsonl` (per-op timings from the node), `window-*.json` (backend metrics per phase),
`inventory-*.json` (fragment distributions), `windows.tsv`, `pod-cache.tsv`,
`orchestration.log`, `cli-probe.txt`. The folder is gitignored.

## The full-corpus import outside a sweep point

`run-full-corpus.sh` normally follows `run-sweep-point.sh <point>` and reuses its backend and
node. To run it against any backbone and fleet (for example at the reference configuration,
after `fleet.sh apply A` and `seed-series.sh` of the experiment 02 harness), put this harness
on the fleet driver and override the sweep-point plumbing:

```
cd rig/experiments/01-fragment-sweep
N1=<driver instance id>              # the first fleet node
tar czf /tmp/harness-01.tgz -C . run-point.sh sparse-inner.sh -C ../../datasets hydrate.sh
aws s3 cp /tmp/harness-01.tgz s3://lore-bench-datasets-<acct>/_sync/harness-01.tgz --profile lore-bench --region us-east-2
# on the node (SSM): mkdir -p /work/harness && aws s3 cp …/harness-01.tgz /tmp/ && tar xzf /tmp/harness-01.tgz -C /work/harness
FULLCORPUS_OUT=../../../docs/results/data/<series>/fullcorpus \
BUCKET=<backend bucket from the backbone outputs> NODE=$N1 RESULTS_PREFIX=<series> \
bash run-full-corpus.sh frag64k
```

Sequence inside: hydrate 105.6 GB → pod import (XOR 199) → cold pod clone → cleanup → direct
import (XOR 211) → warm direct clone, with a 2 h ceiling per phase. A repeat must use fresh
trial bytes (`FULLCORPUS_XOR_POD`, `FULLCORPUS_XOR_DIRECT`) and a repository suffix
(`FULLCORPUS_REPO_SUFFIX`), or the backend deduplicates the upload away; `FULLCORPUS_PATHS`
selects the paths. To watch the client during the direct import, sample it from a second SSM
command on the driver:

```
for i in $(seq 1 480); do date -u +%FT%TZ; ps -C lore -o rss=,pcpu=,etimes= ; sleep 30; done > /work/results/client-sampler.txt
```

Afterwards pull per-minute `PutRequests` and `5xxErrors` for the import window
(`collect-metrics.sh window` gives totals; `aws cloudwatch get-metric-data` at period 60 gives
the curve), once the request metrics have settled. `bash warm-clone-full-corpus.sh` then clones
the pod-path repository warm through the pod that served its cold clone.
