# 05 — Multitenancy: how to host multiple tenants on Lore

## Question

How should a multi-tenant Lore service be structured on AWS — e.g. a single Lore commit server / write tier with multiple buckets and DynamoDB tables per tenant? This is primarily a design exercise; a few load-bearing claims are testable and listed at the end.

## What the code says (verified)

- **Lore is multi-tenant by design.** Partitions (16-byte opaque IDs) are the access boundary: every fragment and mutable-store key lives in exactly one partition, sessions are bound to partitions via JWT resource lists, and the partition is derived from the authenticated session — never asserted by the client (`lore/docs/explanation/system-design.md` §17). Dedup sits *underneath* the access model: `Put` always requires the bytes (defeating knows-the-hash attacks), and `Copy` requires authorization on both source and destination partitions.
- **Storage layout under partitions**: S3 objects are shared physical fragments keyed by flat hex hash; per-partition *registrations* live in DynamoDB as rows keyed `hash` + `repository_context` (partition‖context sort key — `modules/storage/dynamodb.tf:5`, `lore-aws/src/store/immutable_store.rs:85-117`). One S3 object can be registered in many partitions.
- **One server process binds one bucket and one table set** — `LORE__PLUGINS__AWS__IMMUTABLE_STORE__S3_BUCKET` etc. are singular (`modules/compute/task_definition.tf:140-144`). There is no partition→bucket routing today; "one write tier, many buckets" therefore means either one server *process per tenant* on shared compute, or an upstream plugin change.
- **Auth is off by default**: when `[server.auth]` is absent — as in every shipped config — gRPC accepts unauthenticated requests (`lore-server-config.md:211`). Any multi-tenant deployment requires the module's `auth_mode = cognito|external` and per-tenant partition grants in tokens; partitions without JWT enforcement are not a boundary.

## Three isolation models

**A — Pooled: shared everything, Lore-native partitions.** One server fleet, one bucket, one table set; tenants are partitions, isolation is enforced by Lore's access model.
- Cheapest; compute, request capacity, and storage fully amortized.
- **Cross-tenant dedup**: tenants on the same engine version share fragment storage (UE engine/starter content is likely a meaningful fraction for small projects — measurable, see below).
- **Cost attribution is fundamentally logical, not physical**: a shared S3 object may belong to k partitions, so per-tenant chargeback must come from Lore-side metrics (bytes registered per partition), never from the S3 bill.
- Cons: single blast radius (one bucket, one key, one table set); no per-tenant KMS CMKs; tenant offboarding relies on Lore obliteration (§19) rather than bucket deletion; noisy tenants share S3/DynamoDB capacity; commingled data may fail some customers' compliance bars.

**B — Shared write tier, per-tenant stores (the proposal).** One ECS cluster / ASG (the shared "write tier" compute), one Lore server *service* per tenant, each bound to its own bucket + 4 DynamoDB tables, routed by hostname/port. No Lore code changes needed — the per-process bucket binding becomes the tenant boundary; partitions become an intra-tenant (per-repo) mechanism.
- Per-tenant billing is trivial (per-bucket/per-table), per-tenant CMKs work, offboarding = delete the stack, DynamoDB noisy-neighbor isolation is free (each tenant's tables scale independently).
- Costs: no cross-tenant dedup; tenant density per instance is bounded by per-task memory reservation; edge pods bind to one durable backend, so they become per-tenant too — the edge tier stops being amortized, which may dominate the economics for many small tenants.
- The "single process routing partitions to per-tenant buckets" variant would restore shared edge pods but is an upstream plugin change — worth an ask if model B wins otherwise.

**C — Silo: full stack (or full account) per tenant.** Strongest isolation, aligned with AWS guidance for hard tenancy; quotas, billing, and audit come free. Idle write-tier compute per tenant and multiplied ops are the price. This is effectively "experiment 04's runbook, executed per customer."

**Likely answer is a hybrid** (standard SaaS pool/silo split): pool small tenants on partitions (A), silo large or compliance-sensitive tenants (C), with B as the middle tier if per-tenant cost attribution or CMKs are hard requirements. The experiments below find the crossover points.

## Testable questions

1. **Cross-tenant dedup value** (what B and C give up) — **early evidence**: importing the
   same project content into a *second repository* on one backend added 24 S3 objects / 250 KB for
   725 MiB of content, i.e. near-total dedup ([baseline results](../results/lore-v0.8.6/stackobot-baseline.md)).
   That is the pooled model's economic argument in miniature; the test below quantifies it for
   *different* projects sharing an engine version rather than identical content. Test: create N
   synthetic tenants importing UE sample projects on the same engine version; measure shared vs
   unique fragment bytes in the pooled store. If dedup is <10% for realistic tenant mixes, model A
   loses its main economic argument.
2. **Noisy neighbor**: tenant 1 runs experiment 04's bulk import while tenant 2 does interactive syncs — measure tenant 2's p99 under model A (shared bucket/tables/pods) vs model B (shared compute only).
3. **Tenant density / cost per tenant**: how many per-tenant server tasks fit per instance in model B (memory reservation is the binding constraint — `container_memory_reservation` auto-sizing) → $/tenant/month curves for A vs B vs C at 5/20/100 tenants, including the per-tenant edge pod problem.
4. **Partition enforcement harness** (security regression test, valuable regardless of model): tenant A learns tenant B's fragment hashes and attempts cross-partition Get/Put/Copy and existence probes; assert every path fails. Automatable against any deployment; should run in CI against new Lore versions.
5. **Auth overhead**: JWT validation + partition resolution cost at edge-pod request rates (compare `auth_mode = none` vs `cognito` on the standard workloads).

## Open questions / blockers

- Partition lifecycle tooling: how are partitions created, mapped to repositories, and reflected into token resource lists? Check the admin gRPC service and `lore-credential` before designing tenant onboarding; per-tenant token issuance (Cognito M2M vs external IdP) is the real operational surface of model A.
- Obliteration as offboarding: does obliterating a partition reclaim S3 storage for fragments still registered in other partitions correctly, and what does a full-tenant obliteration cost at scale? (§19; ties to test 1's shared-fragment ratio.)
- Model A wildcard tokens (operator/replication service accounts) are deployment-wide — their storage and rotation is the pooled model's crown-jewel risk; design the secrets handling before any shared deployment hosts real tenant data.
- Upstream ask: per-partition bucket/table routing in the `aws` plugin (enables shared edge pods with per-tenant storage). Raise after test 3 shows whether it matters economically.
