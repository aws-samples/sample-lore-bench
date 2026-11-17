# Experiment 02 harness — instance shape & cache sizing

Design doc: [`docs/experiments/02-instance-and-cache-sizing.md`](../../../docs/experiments/02-instance-and-cache-sizing.md).
Architecture: [`docs/diagrams/02-instance-and-cache-sizing.png`](../../../docs/diagrams/02-instance-and-cache-sizing.png).
Results: [`docs/results/`](../../../docs/results/README.md), one folder per Lore release.

**The variable is the instance shape; everything else is pinned.** One durable backend
for the whole series (recycled once by `seed-series.sh`), the stock 64 KiB image
(`<lore-sha>-stock` — what customers run; worst-case per-fragment overhead makes the
floor conservative), and on every node a client built from the same tree as the server
(`LORE_CLIENT_URI`). Cells `a-c6m`/`a-c6l` (Graviton2) run the `-portable`
generic-codegen image; `a-c7m-n1` runs the same image on Graviton3 to isolate the
codegen penalty from the hardware.

**A series is one Lore release measured on one backend.** `LORE_BENCH_SERIES` names it
and selects the raw-data folder (`docs/results/data/<series>/`), the results-bucket
prefix and the AMI pin file (`ami-pins-<series>.env`, written by `seed-series.sh` and
kept for the whole series). Two series are recorded here: `02-instance-cache` (Lore
v0.8.6, images `4fa9870b86ef-cas1` / `-cas1-n1`, pins in `ami-pins.env`; also the
default when the variable is unset) and `lore-v0.10.1` (Lore v0.10.1, image
`95a9a834f184-stock`, pins in `ami-pins-lore-v0.10.1.env`). Use a new name for a new
run, so that it captures its own pins and never writes into a recorded series.

**Sync verb.** Every measured sync is a plain `lore revision sync`. `sync --reset`
re-materializes the whole working tree and is the repair path for a copy believed
corrupt. The v0.8.6 results ran their storms with `--reset` (stated in their
Conditions), so their storm timings are not comparable with what this harness measures.

| Script | Runs on | Does |
|---|---|---|
| `cells.tsv` | — | The cell table: shape × image × explicit memory/cache values per cell. |
| `fleet.sh apply <A\|B\|N>` | workstation | Client fleet: A = 3 nodes (small tier), B = 30 (medium), or an explicit node count. Node 1 is always the 8-vCPU driver. Also pushes the harness and hydrates corpora. `prep-nodes` builds the node working copies; `destroy` removes the fleet. |
| `seed-series.sh` | workstation | Once per series: recycle backend at reference shapes, replace pods, import the 4 seed repos, prep node working copies. |
| `run-cell.sh <cell>` | workstation | One cell end to end: retarget backbone, roll the write-tier ASG instance, provenance asserts (type + image on every server node), fleet trust/hosts refresh, scenario suite, collection. `--resume-from <phase>` restarts mid-cell. |
| `a2-crossover.sh` | workstation | Pod-versus-direct concurrency crossover at the reference configuration on the 30-node fleet: sync and commit storms on both paths at each N of `--n-list` (default `1 4 8 16 29`), `--reps` repetitions each. |
| `onboard-wave.sh` | workstation | N-way cold onboarding wave (scenario S2) as a measured phase: pod replaced before each wave, per-client clean / loud / silent verdict, pod-log signature counts, post-wave probe clone, S3 window, samplers. |
| `run-singlebox.sh <shape>` | workstation | Variant C: one single-box shape end to end (all stores on local NVMe, no S3 or DynamoDB). |
| `node-driver.sh` | fleet node | Workload phases (import/clone/seed-clone/churn-delta/storm-sync/drip/s8/commit-storm), with exp01's integrity gates. |
| `sampler.sh` | server nodes | 2 s resource series (CPU/mem/net/disk) per cell for bottleneck attribution — which resource saturates first. |
| `host-sampler.sh start\|collect` | workstation | 30 s host-level series on the write tier and pods (available memory, pressure-stall totals, `loreserver` RSS, root-volume reads), written on the host itself so it survives a host that is thrashing. |
| `rescue-node.sh <instance-id>` | workstation | Re-runs the fleet bootstrap on a node whose first boot skipped it. |
| `lib.sh` | workstation | Shared SSM/terraform/collection helpers; account-ID scrubbing. |
| `analyze.py` | workstation | Rebuilds the measurement tables from `docs/results/data/02-instance-cache/`. It reads that series only. |

## Scenario suites

**Suite A (small tier, 3 clients, both paths per CLAUDE.md):** S5 cold/warm hydration
clones (the write tier's NVMe is factory-fresh after every shape roll — the cold clone
IS the hydration measurement), sob+mer imports on both paths, S1 storm (~33 MB delta,
3 syncers) on both paths, S8 (20 iterative commits), S4 drip (10 min, canaries).

**Suite B (medium tier, 30 clients through 2 pods):** cold-pod hydration clones, S1
storm (~205 MB delta, 15 syncers/pod), S4 drip (15 min), plus the direct-path storm on
the cells where the write tier is the variable (`b-ref`, `b-wx`, `b-wl`).

## Running a series at the pinned release

From the workstation, with `LORE_BENCH_ORCH` set and the host set up as in the top-level
[README](../../../README.md). Pass `--region us-east-2` on any AWS CLI call of your own.
Every script below applies or destroys without asking.

1. **Builds and backbone.** `bash rig/bring-up.sh` syncs `rig/` to the host, builds the
   server image and the client from the same tree, applies `rig/auth`, and applies the
   backbone at the reference shapes (running pods are replaced for a cold start).
   `--from sync|image|client|auth|backbone` resumes at a step.
2. **Fleet and series seed** (`cd rig/experiments/02-instance-cache`):
   ```
   export LORE_BENCH_SERIES=<series name>
   export LORE_CLIENT_URI=s3://lore-bench-datasets-<acct>/clients/v0101-stock/lore
   bash fleet.sh apply A         # 3 nodes; hydrates sob + mer on the driver
   bash seed-series.sh           # recycles the backend (fresh bucket + tables), imports the 4 seed repos, prep-nodes A
   ```
   Keep the `ami-pins-<series>.env` it writes for the whole series, and record it with the results.
3. **Reference cell.** `bash run-cell.sh a-ref` (suite A). Raw output lands in
   `docs/results/data/<series>/a-ref/`.
4. **Onboarding wave.**
   ```
   bash fleet.sh apply B                                          # grows the fleet 3 -> 30 (keeps nodes 1-3)
   bash onboard-wave.sh --n 15 --waves 3 --src pod1               # the first 15 nodes; the pod is replaced before each wave
   bash onboard-wave.sh --n 15 --waves 1 --src direct --tag wd    # roll the write tier first (see the script header)
   ```
   Per wave the script writes `wave-<k>-<node>.out` (stdout, stderr and exit code of the
   clone), `wave-<k>-verdict.tsv`, `wave-<k>-podlog-counts.txt`, `window-wave-<k>.json`,
   sampler series, and one `WAVE … clean=N loud=N silent=N` line in `orchestration.log`.
   `silent` counts clients that exited 0 with a tree that failed the integrity gates.
5. **29-way storms.**
   ```
   bash fleet.sh prep-nodes B                     # 30 working copies, batched 5 per pod
   bash a2-crossover.sh --n-list 29 --reps 2
   ```
6. **Host memory.** `bash host-sampler.sh start <write-tier and pod instance ids>` before a
   load phase; `bash host-sampler.sh collect <out-dir> <ids>` after it.
7. **Teardown.** `bash fleet.sh destroy`, then destroy the backbone on the host (top-level
   README, "Cost and teardown").

The 105 GB full-corpus import belongs to the experiment 01 harness:
[`../01-fragment-sweep/README.md`](../01-fragment-sweep/README.md).

## Mechanics worth knowing

- **Stable pod names.** Working-copy remotes use `edge-N.lore-bench`, mapped to the
  pod's current private IP in `/etc/hosts` on every fleet node and re-pointed by each
  cell's trust refresh; the pod cert carries a matching DNS SAN. Without this, every
  pod replacement (= every B cell) would orphan every pod-path working copy.
- **Write-tier rolls are explicit.** An ASG launch-template change does not replace the
  running instance; `run-cell.sh` terminates it in the ASG and waits for the new type.
  Pod/fleet shape changes force fresh instances via `terraform_data` triggers (a
  stop/start would silently lose the NVMe instance store).
- **Provenance asserts before every suite**: live instance types and the docker/ECS
  image tag on every server node must match the cell row, or the cell aborts.
- **Storm verification**: the delta writer publishes the sha256 of one churned file;
  every syncer compares after sync (plus the `.~loretemp` gate) — `lore` can exit 0
  with truncated files.
- Timings land in `docs/results/data/<series>/<cell>/` (windows.tsv,
  window-*.json, pod-cache.tsv, sampler series, per-node JSONL). The folder is gitignored.

## Required before a results doc is final

Per CLAUDE.md: a full adversarial multi-agent review of the drafted results — headline
numbers re-derived from the raw data under `docs/results/data/<series>/`, every claim
checked against its cited evidence, methodology attacked, limitations audited, findings
adversarially verified. The doc is a draft until that passes.

## Deviations / scope cuts (state them, don't hide them)

- S7 (messy merge) not run: branch/merge CLI mechanics unvalidated; S8 covers part of
  the per-op metadata story. Revisit with experiment 03.
- The large-tier anchor reuses exp01's full-corpus (105 GB) measurements at reference
  shapes rather than re-running them.
- Direct-path storms are skipped on pod-shape cells (write tier identical to b-ref;
  the direct path doesn't traverse pods).
- Fragment-size cross-check (floor winner × frag256k build) is an optional tail cell.
