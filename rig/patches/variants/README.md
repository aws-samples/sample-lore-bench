# Experiment 01 fragment-size variants

> **These patches apply to Lore v0.8.6 only.** They were written against v0.8.6
> (`4fa9870b86ef`). On v0.10.1 (`95a9a834f184`) `git apply --check` fails for all
> five (`lore-storage/src/concurrency.rs` context moved for the four fragment-size patches;
> `.cargo/config.toml` + `lore-base/build.rs` for `n1.patch`). Re-derive the four
> fragment-size patches before running the sweep on another release — the stock constants are
> unchanged (`FRAGMENT_SIZE_MINIMUM` 32 KiB at `lore-storage/src/concurrency.rs:12`;
> `FRAGMENT_SIZE_EXPECTED` 64 KiB / `FRAGMENT_SIZE_THRESHOLD` 256 KiB at
> `lore-base/src/types/mod.rs:44,47`), so the table below still describes the intended
> sweep. `n1.patch` is **not needed from v0.10.1**: lore's Dockerfile gates the Neoverse-V1 tuning on
> `TARGETARCH=arm64`, so `build-loreserver.sh <commit> portable` produces the generic
> aarch64 build without a patch.

**These are NOT upstream commits** — unlike the numbered patches one level up, which are
cherry-picks of commits that exist in Epic's tree, these are benchmark-only variants authored
for [experiment 01](../../../docs/experiments/01-fragment-size-sweep.md). They live in this
subdirectory precisely so `build-loreserver.sh`'s `rig/patches/*.patch` glob never picks one
up by accident and contaminates a default build. A variant is applied only when passed
explicitly: `build-loreserver.sh <commit> <suffix> variants/<label>.patch`, and the image tag
carries the label (e.g. `95a9a834f184-frag256k`; the v0.8.6 series used `4fa9870b86ef-cas1-frag256k`).

Each patch scales all three compile-time fragment-size constants by the same factor,
holding the stock geometry **MINIMUM = EXPECTED/2, THRESHOLD = 4× EXPECTED**:

| Patch | `FRAGMENT_SIZE_MINIMUM` | `FRAGMENT_SIZE_EXPECTED` | `FRAGMENT_SIZE_THRESHOLD` |
|---|---|---|---|
| (stock — same at v0.8.6 and v0.10.1) | 32 KiB | 64 KiB | 256 KiB |
| `frag128k.patch` | 64 KiB | 128 KiB | 512 KiB |
| `frag256k.patch` | 128 KiB | 256 KiB | 1 MiB |
| `frag512k.patch` | 256 KiB | 512 KiB | 2 MiB |
| `frag1m.patch` | 512 KiB | 1 MiB | 4 MiB |

## Why THRESHOLD scales with EXPECTED (the ratio decision)

Considered holding `FRAGMENT_SIZE_THRESHOLD` at the stock 256 KiB while sweeping EXPECTED.
Rejected, for three reasons:

1. **It's impossible above 256 KiB.** FastCDC requires min < avg ≤ max
   (`lore-storage/src/fragment_engine.rs:48-54` passes the three constants directly as the
   min/avg/max tuple), so the 512k and 1M points cannot exist with a 256 KiB max.
2. **Scaling everything keeps the sweep one-variable.** With the stock geometry preserved,
   the FastCDC chunk-size *distribution shape* is self-similar across points — only the
   scale changes. Pinning THRESHOLD would change the distribution's shape (truncation) at
   the same time as its center, conflating two effects.
3. **The single-fragment cutoff is part of the treatment, not a confound.** Files at or
   below THRESHOLD are stored whole (`lore-storage/src/write.rs:636,790`), so scaling it
   moves the "small files aren't fragmented" line: 256 KiB stock → 4 MiB at the 1M point.
   For game content this matters — most of Stack O Bot's files sit under 1 MiB, so at the
   larger points nearly the whole corpus becomes single-fragment and the observed mean
   fragment size decouples from EXPECTED. That is a real consequence of choosing bigger
   fragments, and the sweep should measure it, not mask it. Results must report the
   observed fragment size distribution per corpus, not assume EXPECTED.

Knock-on constants that derive from these three (verified by grep at v0.8.6, all scale
automatically and consistently because client and server build from the same tree):

- FastCDC tuple — `lore-storage/src/fragment_engine.rs:50-52`
- Single-fragment cutoff — `lore-storage/src/write.rs:636` and `:790`
- Wire validation `0 < size_payload <= THRESHOLD` — `lore-base/src/types/mod.rs:313`
  (server side re-validates: `lore-storage/src/write.rs:237`, so a stock client against a
  larger-threshold server *silently* produces stock-sized fragments, while a larger-threshold
  client against a stock server *fails loudly*; both directions are wrong — build both sides)
- Transport `MAX_CHUNK_SIZE` — `lore-transport/src/quic/storage_service/mod.rs:13`
- Query batching `MAX_FRAGMENTS` — `lore-server/src/protocol/storage/query.rs:22`
- Fragment-list chunk sizing — `lore-storage/src/fragment_engine.rs:282`
- Concurrency budget clamp — `lore-storage/src/concurrency.rs:28`; the 1 GiB in-flight
  budget (`FRAGMENT_BUDGET_KIB`) is deliberately **not** scaled, so max-size fragments in
  flight drop from ~4096 (stock) to ~256 (1M point). Fewer-but-larger in-flight units is an
  inherent property of larger fragments; record it when interpreting parallelism results.
- `history_step_size` validation (`lore-server/src/settings.rs:197`) only loosens as
  THRESHOLD grows — no action needed.

## Retire when

Upstream makes fragment sizing a runtime config (worth an upstream request — it would remove the
patched-build requirement entirely).
