# Server patches applied on top of the pinned stable release

The stable-release-only policy (CLAUDE.md) allows carrying **specific upstream commits**
cherry-picked onto the pinned tag, when a documented defect blocks benchmarking. Each patch
here is an unmodified `git format-patch` export of a commit that exists upstream, so the
build stays reproducible and the delta stays auditable.

Applied by `build-loreserver.sh` (SSM) before `docker build`; images built with patches carry
a tag suffix (e.g. `v0.8.6-cas1`) so benchmark runs record exactly what they ran. An
unpatched build is tagged `-stock`.

**At the current pin (v0.10.1 = `95a9a834f184`) no base patches are carried.** The `*.patch`
glob is empty on purpose; `build-loreserver.sh` handles that.

Benchmark-only variant patches (experiment 01 fragment sizes) live in
[`variants/`](variants/README.md) — a subdirectory so the `*.patch` glob here never applies
one implicitly. They follow the same format-patch convention but are **not** upstream commits.

## Patches carried at other pins

### Lore v0.8.6 — 0001-lore-aws-fix-zero-expected-dynamodb-cas.patch (image suffix `-cas1`)

The v0.8.6 results in [`docs/results/lore-v0.8.6/`](../../docs/results/README.md) ran with this
patch. It is not carried at v0.10.1 and the patch file is not kept here.

- **Upstream commit**: `2f780ca` — "lore-aws: Fix zero-expected DynamoDB CAS condition to
  match the local mutable store behaviour". **Shipped in v0.9.0**
  (`git merge-base --is-ancestor 2f780ca v0.10.1` holds). To rebuild the v0.8.6 image,
  export it again: `git -C lore format-patch -1 2f780ca`.
- **Why v0.8.6 needs it**: `branch::create` on an empty default branch writes a `{value=0000…}`
  row, then the first real push's CAS condition (`attribute_not_exists(...)`) fails. Because
  DynamoDB returns the old item, the code reads `0000…` back and concludes the swap
  succeeded — so **commits silently never advance the branch pointer and clones come back
  empty**. AWS-mutable-store-only, which is why local testing doesn't catch it.
- **Symptom**: commit reported success, 118 fragments landed in S3, every clone
  returned `Branch main revision 0000…`.
- **Scope**: `lore-aws/src/store/mutable_store.rs` (server-side only — the stock v0.8.6
  release CLI stayed valid on clients) plus two integration tests from the same commit.
