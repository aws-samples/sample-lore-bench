# 07 — On-prem edge pod (hybrid studio)

## Question

A studio with existing on-prem infrastructure runs an **edge pod in its own data center**, backed by the AWS write tier and durable store. Does that beat an all-cloud deployment for LAN-attached artists, and what does it cost? When should we recommend it?

## Why this is economically interesting

An edge pod is a **cache with no durable state** (composite store: local NVMe over the durable AWS tier — see [00-test-rig.md](00-test-rig.md)). That makes the hybrid case a data-transfer arbitrage:

- **All-cloud, remote artists**: every artist's sync pulls fragments from a cloud edge pod across the internet. N artists syncing the same nightly delta ≈ **N × egress** (~$0.09/GB), plus WAN latency on every fetch.
- **On-prem pod**: the delta crosses the WAN **once** into the on-prem cache; the N artists then pull it over LAN at ~zero marginal cost and LAN latency.

So the headline hypothesis: **on-prem edge pods convert N× egress into 1× egress + LAN fan-out**, and the crossover depends on team size per site, delta size, and how much the team re-reads. Against that sit the costs the cloud config doesn't have: hardware, ops, patching, cert rotation, and a single-site failure domain.

## What the code and module say (verified)

- An edge pod is just `loreserver` in `composite` mode whose durable tier is `replicated` to the write tier (`lore://<write-tier>:41340`, QUIC) plus the mutable-store hop (`grpcs://<write-tier>:41337` after our patch). Nothing in that requires the pod to be inside the VPC — it needs **egress to 41337/41340** and the write tier's CA cert (`ca_certificate_pem`, which our module writes to `/opt/edge/certs/write-tier-ca.pem`).
- **Blocker in the stock CGDT module**: write-tier replication ingress is scoped to a *referenced security group* (`main.tf:97-113`, `referenced_security_group_id = aws_security_group.server.id`). An on-prem pod has no security group, so it cannot reach the replication port at all. Our wrapper must add **CIDR-based** ingress on 41340 (TCP+UDP) and 41337 for the on-prem pod's public IP — narrowly scoped to that one address, never a range.
- The write tier must therefore be reachable from the internet (public subnet or NAT/DX path). That widens the exposure surface versus the current design where only edge pods talk to it — the security review below is not optional.

## Configurations to compare

Same workload (medium-tier morning rush from [workload-profiles.md](workload-profiles.md)), same dataset, same pinned image:

| Config | Artists' path to fragments | What it isolates |
|---|---|---|
| **A — all-cloud, remote clients** (today's rig) | LAN → internet → cloud edge pod → S3 | baseline: per-client WAN egress |
| **B — on-prem pod** | LAN → on-prem pod (NVMe) → internet → write tier/S3 | one WAN crossing, LAN fan-out |
| **C — on-prem pod, constrained uplink** | same as B with a shaped uplink | how much uplink a studio actually needs |
| **D — hybrid** | LAN → on-prem pod; CI stays on cloud edge pods | whether splitting workloads by role wins |

## How to simulate "on-prem" credibly

No physical DC, so the primary rig uses an **EC2 instance in a different region with no peering** — it reaches the write tier over the public internet exactly as a studio would, with `tc netem` shaping the uplink to represent a studio circuit:

- Uplink sweep: **1 Gbps / 500 Mbps / 200 Mbps / 100 Mbps**, with added RTT matching the fleet-region ladder (~50/150/200 ms).
- "LAN clients" are additional instances in the *same* pseudo-on-prem VPC (sub-millisecond to the pod), standing in for artists on the studio LAN.
- Record shaping parameters in the run manifest — the shaped uplink is a controlled condition, not noise.

**Reality check variant**: run one pod as a container on the operator's own machine/LAN (genuinely off-cloud) to confirm the pseudo-on-prem setup doesn't hide something about real home/office networks (asymmetric bandwidth, carrier-grade NAT with per-port source addresses, MTU/QUIC path issues). Not a benchmark, a validity check.

## Metrics

- **Artist-visible**: p50/p99 sync and clone time for LAN clients (B/C/D) vs remote clients (A); time-to-first-byte on a cold vs warm on-prem cache.
- **Egress**: GB and $ crossing the WAN per config per day, from CUR — the central comparison. Expect A to scale with client count and B to scale with unique delta size.
- **Uplink**: utilisation over the nightly-integrate and morning-rush windows; the uplink Mbps at which the morning rush stops fitting in the window (this is the sizing answer studios actually want).
- **Cache**: hit rate on the on-prem pod; how much NVMe is needed to hold a working set at each tier.
- **Resilience**: with the uplink severed, which operations still succeed (warm reads should; commits/pushes should not) and how gracefully the client reports it. This is a genuine selling point or dealbreaker for a studio.
- **Total cost of ownership**: hardware amortisation + power + ops hours vs the cloud egress it avoids, at 10/30/100 artists per site.

## Output

- A recommendation rule of the form "at ≥N artists per site with ≥X GB/day of delta, an on-prem edge pod pays for itself; below that, stay all-cloud" — with the uplink floor for each tier.
- A runbook for deploying an on-prem pod: the exact CIDR-scoped SG rules, CA distribution, config, and monitoring, plus the security caveats.
- An upstream note: the module can't currently express a non-VPC peer, and CIDR-based replication ingress would be a reasonable addition (see also the `replication_peers` variable, which assumes host:port peers and may already anticipate this).

## Open questions / blockers

- **Security review before any apply**: exposing the write tier's replication port to an internet CIDR is a real change in posture. Options to evaluate first: site-to-site VPN or Direct Connect (closest to how a studio would actually do it, and it removes the public-ingress question entirely), versus raw CIDR-scoped ingress for the benchmark only. Recommend testing the VPN variant since that is what we would advise a customer to run.
- Does an on-prem pod need to be a **topology peer** (`topology.fixed`, `replication_peers`) rather than a plain composite-store client? That changes whether the write tier pushes to it or it only pulls — and therefore the whole egress model. Read `lore-storage`'s replicated store before designing the run.
- Does the write tier's self-signed cert include a SAN valid from outside the VPC? Its clients are currently in-VPC only; an on-prem pod resolving a public address will hit the same SAN problem we fixed for edge pods.
- Cert/token rotation for a pod we don't control the lifecycle of — 1-year self-signed certs are fine in-cloud where terraform replaces instances freely, less so on hardware in a studio closet.
- Interaction with [06 pre-warming](06-edge-pod-prewarming.md): an on-prem pod on a 100 Mbps uplink may need to start warming hours before shift start; the pre-warm schedule becomes uplink-dependent.

Architecture: [`../diagrams/07-onprem-edge-pod.png`](../diagrams/07-onprem-edge-pod.png)
