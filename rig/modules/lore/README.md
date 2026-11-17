# rig/modules/lore — patched copy of the CGDT Lore module

Copy of `cloud-game-development-toolkit/modules/unreal/lore` at the pinned submodule
SHA, per the CLAUDE.md rule (copy or wrap, never edit the submodule in place).
`examples/` and `tests/` dropped from the copy; everything else starts verbatim.

The copy exists for two reasons: **experiment 02** (instance & cache sizing) sweeps instance
families the stock module does not know, and Lore ≥ v0.9.0 needs diff (3) to start.

## Diffs from stock (all candidate upstream fixes for CGDT)

1. **`modules/compute/asg.tf` — extended `is_arm64` family list.** Stock misses
   c6gd/m6gd/r6gd (Graviton2), m8gd/r8gd (Graviton4), and c9gd/m9gd/r9gd (Graviton5);
   an unlisted family silently gets an x86_64 ECS AMI and an `X86_64` task definition,
   so the instance never joins the cluster / the task never places.
2. **`locals.tf` — `require_instance_store` regex** widened to `[cmr][6-9]gd`, and the
   arm64-image check extended with the same families as (1).
3. **`modules/compute/task_definition.tf` — fragment state table (lore ≥ v0.9.0).**
   Adds `LORE__PLUGINS__AWS__IMMUTABLE_STORE__DYNAMODB_FRAGMENT_STATE_TABLE` (required,
   no alias — the write tier crash-loops without it) and moves the legacy key to the
   `…DYNAMODB_FRAGMENT_METADATA_TABLE` spelling. Both point at the existing
   `-fragment-metadata` table, per lore's v0.9.0 release notes (key schema unchanged; the
   two row shapes coexist). No new table, no IAM change. Stock CGDT at the pinned
   submodule SHA sets only `…DYNAMODB_METADATA_TABLE`, so a stock
   deployment of lore ≥ v0.9.0 cannot start. **Flag upstream.**

## What is deliberately NOT patched

`modules/compute/locals.tf`'s `instance_memory_map` / `instance_store_bytes` lookup
tables still only know a handful of types. For any swept shape the backbone passes
**explicit** `container_memory_reservation` and `cache_max_size_bytes` (see the shape
table in `rig/experiments/02-instance-cache/run-cell.sh`) — an unknown type otherwise
defaults to a 28 GiB reservation (never schedules on small boxes) and a 749 GB cache
(overflows small NVMe).

## Retire when

CGDT extends the family lists and sets the fragment state table upstream, or the
experiment series ends and the backbone returns to the stock submodule source.
