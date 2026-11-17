#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Experiment 01 — S3 + DynamoDB monthly TCO model, built from measured coefficients.

Prints the tables for the results doc's TCO section. Everything here is derived from
the sweep's inventories (fragment counts, size distributions, churn deltas) plus AWS
us-east-2 list prices; instance/cache costs for the write tier and edge pods are
deliberately out of scope.

Measured coefficients baked in below (sources in comments):
  * fragments per byte of source, per corpus per point  (first-import inventory deltas)
  * churn: objects created and stored-bytes added per byte changed (churn inventory deltas;
    frag64k SOB uses the single-churn manual inventory — the in-run delta spans two commits)
  * DynamoDB row sizes: 86 B (fragments) + 77 B (fragment-metadata), 2 writes per fragment
    (DescribeTable on the 1.9M-row full-corpus backend)
  * clones served from write-tier/pod NVMe generate ZERO S3 GETs (measured: every clone
    window shows GetRequests=0) — S3 GET cost is a cold-path bound, not a steady-state line
"""

# ---------------- us-east-2 list prices (flag as list, not CUR) ----------------
S3_STD = 0.023          # $/GB-mo, Standard, first 50 TB
IT_FA = 0.023           # Intelligent-Tiering Frequent Access
IT_IA = 0.0125          # IT Infrequent Access (30 d no access)
IT_AIA = 0.004          # IT Archive Instant Access (90 d no access)
IT_MON = 0.0025 / 1000  # $/object-mo monitoring, objects >= 128 KB only
PUT = 0.005 / 1000
GET = 0.0004 / 1000
LC_TO_IT = 0.01 / 1000  # lifecycle transition request into INTELLIGENT_TIERING
DDB_WRITE = 0.625 / 1e6
DDB_READ = 0.125 / 1e6
DDB_STORE = 0.25        # $/GB-mo
DDB_ROW_BYTES = 86 + 77 # per fragment across both tables (measured)
STD_IA = 0.0125         # standalone Standard-IA (128 KB minimum billable size)
GIR = 0.004             # Glacier Instant Retrieval (128 KB minimum billable size)
GB = 2 ** 30            # S3 billing GB-month is binary (2^30 bytes)
TIB = 1024 ** 4

POINTS = ["64 KiB", "128 KiB", "256 KiB", "512 KiB", "1 MiB"]

# ---------------- measured coefficients per point ----------------
# game (Stack O Bot): fragments per source byte; churn objects and stored-bytes-added per
# changed byte (churn spec: 6,553,600 B changed; frag64k from single-churn manual delta)
GAME = {
    "frag_per_byte":  [10205 / 760559191, 5831 / 760559191, 3868 / 760559191,
                       2907 / 760559191, 2421 / 760559191],
    "churn_obj_per_b":[265 / 6553600, 195 / 6553600, 158 / 6553600,
                       137 / 6553600, 121 / 6553600],
    "churn_amp":      [3.08, 4.49, 7.02, 11.38, 18.72],
    "stored_ratio":   0.885,
    # eligible = objects strictly >128 KiB, from first-import size histograms
    "it_obj_frac":    [0.071, 0.484, 0.504, 0.367, 0.252],
    "it_byte_frac":   [0.188, 0.846, 0.972, 0.979, 0.980],
}
# media (meridian): subset coefficients x1.25 object-count bias measured at full corpus
# (frag64k full: 1,092,513 frags / 105,625,533,699 B; frag1m full: 70,225)
MEDIA = {
    "frag_per_byte":  [1092513 / 105625533699,          # measured at full corpus
                       40453 / 9956779600 * 1.25,       # subset x bias
                       20485 / 9956779600 * 1.25,
                       10381 / 9956779600 * 1.25,
                       70225 / 105625533699],           # measured at full corpus
    "churn_obj_per_b":[524 / 41943040, 299 / 41943040, 184 / 41943040,
                       126 / 41943040, 84 / 41943040],
    "churn_amp":      [0.97, 1.03, 1.12, 1.33, 1.56],
    "stored_ratio":   0.698,                            # full-corpus, mixed content
    # meridian-only, via bucketwise histogram delta (no SOB contamination)
    "it_obj_frac":    [0.047, 0.501, 0.930, 0.979, 0.962],
    "it_byte_frac":   [0.122, 0.702, 0.980, 1.000, 1.000],
}

SCENARIOS = [
    dict(name="A. Small game team (2-5 people)", coeff=GAME,
         head_gb=20, churn_frac=0.035, churn_days=21, clones_mo=4.33,
         note="head 20 GB uasset-profile, 3.5% of head changed per workday, "
              "1 full clone per week"),
    dict(name="B. Medium game studio (20-40 people)", coeff=GAME,
         head_gb=150, churn_frac=0.02, churn_days=21, clones_mo=26,
         note="head 150 GB, 2% per workday, nightly CI full read + ~5 fresh clones"),
    dict(name="C. Media / post-production team", coeff=MEDIA,
         head_gb=5000, churn_frac=0.02, churn_days=4.33, clones_mo=2,
         note="5 TB frame/master-profile, 2% of corpus re-rendered per week, "
              "2 full restores"),
]


def scenario_table(s):
    c = s["coeff"]
    head_b = s["head_gb"] * GB
    stored_gb = s["head_gb"] * c["stored_ratio"]
    churn_b_mo = head_b * s["churn_frac"] * s["churn_days"]
    print(f"\n### {s['name']}\n\n_{s['note']}; steady month, after the initial import._\n")
    print("| monthly line | " + " | ".join(POINTS) + " |")
    print("|---|" + "---|" * 5)
    rows = {k: [] for k in ["S3 storage (Standard)", "S3 PUTs (churn)",
                            "DynamoDB writes (churn)", "DynamoDB storage",
                            "storage growth from churn", "**steady total**",
                            "_worst-case cold clone GETs_", "_first-month import adds_"]}
    for i in range(5):
        frags_head = head_b * c["frag_per_byte"][i]
        churn_obj = churn_b_mo * c["churn_obj_per_b"][i]
        churn_growth_gb = churn_b_mo * c["churn_amp"][i] / GB
        s3_store = stored_gb * S3_STD
        s3_puts = churn_obj * PUT
        ddb_w = churn_obj * 2 * DDB_WRITE
        ddb_store = frags_head * DDB_ROW_BYTES / GB * DDB_STORE
        growth = churn_growth_gb * S3_STD
        total = s3_store + s3_puts + ddb_w + ddb_store + growth
        cold_gets = s["clones_mo"] * frags_head * (GET + DDB_READ)
        first = frags_head * PUT + frags_head * 2 * DDB_WRITE
        rows["S3 storage (Standard)"].append(f"${s3_store:,.2f}")
        rows["S3 PUTs (churn)"].append(f"${s3_puts:,.2f}")
        rows["DynamoDB writes (churn)"].append(f"${ddb_w:,.2f}")
        rows["DynamoDB storage"].append(f"${ddb_store:,.2f}")
        rows["storage growth from churn"].append(f"${growth:,.2f} (+{churn_growth_gb:,.0f} GB)")
        rows["**steady total**"].append(f"**${total:,.2f}**")
        rows["_worst-case cold clone GETs_"].append(f"${cold_gets:,.2f}")
        rows["_first-month import adds_"].append(f"${first:,.2f}")
    for k, v in rows.items():
        print(f"| {k} | " + " | ".join(v) + " |")


def it_whatif():
    print("\n### Intelligent-Tiering what-if (objects PUT into IT, which the module today does NOT do)\n")
    print("Steady state with COLD_FRAC of tier-eligible bytes resting in Archive Instant Access")
    print("($0.004/GB) and the remainder Frequent ($0.023). Monitoring $0.0025/1k eligible objects.\n")
    for corpus, c, head_gb in [("game, 1 TiB stored", GAME, TIB / GB * GAME["stored_ratio"]),
                               ("media, 1 TiB stored", MEDIA, TIB / GB * MEDIA["stored_ratio"])]:
        src_b = TIB
        print(f"**{corpus.split(',')[0]} corpus, 1 TiB source ({head_gb:,.0f} GB stored):**\n")
        print("| point | eligible bytes | monitoring $/mo | net $/mo @30% cold | @50% cold | vs Standard bill |")
        print("|---|---|---|---|---|---|")
        for i in range(5):
            frags = src_b * c["frag_per_byte"][i]
            elig_obj = frags * c["it_obj_frac"][i]
            elig_gb = head_gb * c["it_byte_frac"][i]
            mon = elig_obj * IT_MON
            std_bill = head_gb * S3_STD
            def net(cold):
                saved = elig_gb * cold * (S3_STD - IT_AIA)
                return saved - mon
            print(f"| {POINTS[i]} | {c['it_byte_frac'][i]*100:.0f}% ({elig_gb:,.0f} GB) "
                  f"| ${mon:,.2f} | {'+' if net(.3)>0 else '−'}${abs(net(.3)):,.2f} "
                  f"| {'+' if net(.5)>0 else '−'}${abs(net(.5)):,.2f} | ${std_bill:,.2f} |")
        print()


def small_object_math():
    print("### Why 64 KiB fragments cannot be tiered profitably (per-object math)\n")
    o = 66206  # measured mean stored fragment at 64 KiB
    std = o / GB * S3_STD
    ia = max(o, 131072) / GB * STD_IA          # 128 KB minimum billable
    gir = max(o, 131072) / GB * GIR
    # Glacier Flexible/Deep Archive: +32 KB Glacier index + 8 KB Standard metadata
    fr = (o + 32768) / GB * 0.0036 + 8192 / GB * S3_STD
    da = (o + 32768) / GB * 0.00099 + 8192 / GB * S3_STD
    print(f"Mean stored fragment at the default: {o:,} B. Monthly storage per object:\n")
    print(f"- S3 Standard: ${std:.9f}")
    print(f"- Standard-IA (billed as 128 KB minimum): ${ia:.9f}  -> {ia/std:.2f}x Standard")
    print(f"- Glacier Instant Retrieval (128 KB minimum): ${gir:.9f} -> {gir/std:.2f}x")
    print(f"- Glacier Flexible (+40 KB per-object overhead): ${fr:.9f} -> {fr/std:.2f}x, restore required")
    print(f"- Deep Archive (+40 KB overhead): ${da:.9f} -> {da/std:.2f}x, 12+ h restore")


if __name__ == "__main__":
    print("# S3 + DynamoDB monthly TCO (generated by tco.py)")
    for s in SCENARIOS:
        scenario_table(s)
    print()
    it_whatif()
    small_object_math()
