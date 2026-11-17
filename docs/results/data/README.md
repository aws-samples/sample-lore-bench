# Raw experiment data (not published)

The results documents in [`docs/results/`](../README.md) cite raw per-run data: per-operation
JSONL with `ok` flags and run stamps, CloudWatch metric windows, fragment inventories, edge pod
cache snapshots, resource sampler series, and per-cell exclusion lists.

That data set is **not included in this repository**. This directory is gitignored (see the root
`.gitignore`) so that re-running a harness drops its output here without it being committed.

Output is filed by **series** — one Lore release measured on one backend. The experiment 02
harness and `rig/bring-up.sh` take the series name from `LORE_BENCH_SERIES`. The experiment 01
sweep always writes to `01-fragment-sweep/`; its full-corpus import takes an output folder in
`FULLCORPUS_OUT`:

| Series | Lore | Harness | Output lands in |
|---|---|---|---|
| `01-fragment-sweep` | v0.8.6 | [`rig/experiments/01-fragment-sweep/`](../../../rig/experiments/01-fragment-sweep/README.md) | `01-fragment-sweep/<point>/` |
| `02-instance-cache` | v0.8.6 | [`rig/experiments/02-instance-cache/`](../../../rig/experiments/02-instance-cache/README.md) | `02-instance-cache/<cell>/` |
| `lore-v0.10.1` | v0.10.1 | both harnesses | `lore-v0.10.1/<cell or phase>/` |
| a name of your own | the release you pinned | the experiment 02 harness | `<series>/<cell or phase>/` |

Each harness's `analyze.py` rebuilds the measurement tables of the v0.8.6 results documents from
the files written to `01-fragment-sweep/` and `02-instance-cache/`; it does not read a series of
another name. The Lore build, rig inputs, corpora and Region of every series are recorded in the
results document itself, so a re-run is comparable.
