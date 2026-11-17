#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Experiment 01 — cross-point analysis.

Reads docs/results/data/01-fragment-sweep/<point>/ (JSONL + inventories + windows)
and prints the summary tables the results doc is built from. Storage numbers come
from inventory DELTAS in run order (each import/churn's delta isolates its own
objects because phases are strictly sequential per point).
"""
import glob
import json
import os
import sys

BASE = os.path.join(os.path.dirname(__file__), "../../../docs/results/data/01-fragment-sweep")
POINTS = ["frag64k", "frag128k", "frag256k", "frag512k", "frag1m"]
EXPECTED = {"frag64k": 64, "frag128k": 128, "frag256k": 256, "frag512k": 512, "frag1m": 1024}
SOB_BYTES = 760_559_191
MER_BYTES = 9_956_779_600
MERFULL_BYTES = 105_625_533_699   # manifest.tsv sum; see run-point.sh for why not the doc's figure
SOB_CHURN = 6_553_600      # 20 files x 5 x 64 KiB spans
MER_CHURN = 41_943_040     # 4 frames x 16 x 640 KiB spans


def load_point(point):
    d = os.path.join(BASE, point)
    ops = []
    for f in glob.glob(os.path.join(d, "*.jsonl")):
        with open(f) as fh:
            for line in fh:
                line = line.strip()
                if line:
                    ops.append(json.loads(line))
    inv = {}
    for f in glob.glob(os.path.join(d, "inventory-*.json")):
        key = os.path.basename(f)[len("inventory-"):-len(".json")]
        inv[key] = json.load(open(f))
    win = {}
    for f in glob.glob(os.path.join(d, "window-*.json")):
        key = os.path.basename(f)[len("window-"):-len(".json")]
        win[key] = json.load(open(f))
    return {"ops": ops, "inv": inv, "win": win}


def find_ops(ops, **kw):
    out = []
    for o in ops:
        if all(o.get(k) == v or (o.get("extra") or {}).get(k) == v for k, v in kw.items()):
            out.append(o)
    return out


def fmt_mb_s(bytes_, secs):
    return f"{bytes_ / secs / 1e6:.0f}" if secs else "-"


def main():
    data = {p: load_point(p) for p in POINTS if os.path.isdir(os.path.join(BASE, p))}

    print("## Import (commit) — wall time and client throughput\n")
    print("| point | sob pod s (MB/s) | sob direct s (MB/s) | mer pod s (MB/s) | mer direct s (MB/s) |")
    print("|---|---|---|---|---|")
    for p, d in data.items():
        row = [p]
        for corpus, path, size in [("sob", "pod", SOB_BYTES), ("sob", "direct", SOB_BYTES),
                                   ("mer", "pod", MER_BYTES), ("mer", "direct", MER_BYTES)]:
            o = [x for x in find_ops(d["ops"], op="commit", corpus=corpus, path=path) if x["ok"]]
            row.append(f"{o[0]['seconds']:.2f} ({fmt_mb_s(size, o[0]['seconds'])})" if o else "-")
        print("| " + " | ".join(row) + " |")

    print("\n## Commit wire bytes (tx) — compression interaction\n")
    print("| point | sob tx (ratio) | mer tx (ratio) |")
    print("|---|---|---|")
    for p, d in data.items():
        row = [p]
        for corpus, size in [("sob", SOB_BYTES), ("mer", MER_BYTES)]:
            o = [x for x in find_ops(d["ops"], op="commit", corpus=corpus, path="pod") if x["ok"]]
            if o and (o[0].get("extra") or {}).get("tx"):
                tx = o[0]["extra"]["tx"]
                row.append(f"{tx/1e9:.2f} GB ({tx/size:.2f})")
            else:
                row.append("-")
        print("| " + " | ".join(row) + " |")

    print("\n## Storage after first import (fresh backend -> sob-pod import delta = SOB alone)\n")
    print("| point | sob frags | sob stored | ratio | mean frag | mer frags | mer stored | ratio | mean frag | frags/frame |")
    print("|---|---|---|---|---|---|---|---|---|---|")
    for p, d in data.items():
        inv = d["inv"]
        sob = inv.get("after-sob-pod-import")
        row = [p]
        if sob:
            row += [f"{sob['objects']:,}", f"{sob['stored_bytes']/1e6:.0f} MB",
                    f"{sob['stored_bytes']/SOB_BYTES:.3f}", f"{sob['mean']/1024:.0f} KiB"]
        else:
            row += ["-"] * 4
        # mer delta: after-mer-pod-import minus the last prior inventory
        mer_after = inv.get("after-mer-pod-import")
        prior = inv.get("after-sob-direct-import") or inv.get("after-sob-pod-churn")
        if mer_after and prior:
            frags = mer_after["objects"] - prior["objects"]
            stored = mer_after["stored_bytes"] - prior["stored_bytes"]
            # NB: prior lacks sob-direct churn objects (~small); note in doc
            row += [f"{frags:,}", f"{stored/1e9:.2f} GB", f"{stored/MER_BYTES:.3f}",
                    f"{stored/frags/1024:.0f} KiB", f"{frags/200:.0f}"]
        else:
            row += ["-"] * 5
        print("| " + " | ".join(row) + " |")

    print("\n## Churn — bytes uploaded per byte changed (dedup granularity)\n")
    print("| point | sob commit s | sob delta | amp | mer commit s | mer delta | amp |")
    print("|---|---|---|---|---|---|---|")
    for p, d in data.items():
        inv = d["inv"]
        row = [p]
        # frag64k's after-sob-pod-churn spans TWO churn commits (the teardown-panic
        # recovery re-ran churn with a second seed at that point only); the -churn101-manual
        # inventory was taken between the two commits and isolates a single churn.
        for corpus, churn_bytes, before_k, after_k in [
                ("sob", SOB_CHURN, "after-sob-pod-import",
                 "after-sob-pod-churn101-manual" if "after-sob-pod-churn101-manual" in inv
                 else "after-sob-pod-churn"),
                ("mer", MER_CHURN, "after-mer-pod-import", "after-mer-pod-churn")]:
            o = [x for x in find_ops(d["ops"], op="churn_commit", corpus=corpus) if x["ok"]]
            secs = f"{o[0]['seconds']:.2f}" if o else "-"
            b, a = inv.get(before_k), inv.get(after_k)
            if b and a:
                delta = a["stored_bytes"] - b["stored_bytes"]
                row += [secs, f"{delta/1e6:.1f} MB", f"{delta/churn_bytes:.2f}x"]
            else:
                row += [secs, "-", "-"]
        print("| " + " | ".join(row) + " |")

    print("\n## Clones (seconds; client page cache dropped; warmth from pod-side cache)\n")
    print("| point | corpus | pod cold | pod warm | direct warm | pod refill (from WT) |")
    print("|---|---|---|---|---|---|")
    for p, d in data.items():
        for corpus in ["sob", "mer"]:
            cold = [x for x in find_ops(d["ops"], op="clone", corpus=corpus, cache="cold", path="pod2") if x["ok"]]
            warm = [x for x in find_ops(d["ops"], op="clone", corpus=corpus, cache="warm", path="pod2") if x["ok"]]
            dwarm = [x for x in find_ops(d["ops"], op="clone", corpus=corpus, cache="warm", path="direct") if x["ok"]]
            refill = [x for x in find_ops(d["ops"], op="clone", corpus=corpus, cache="cold", path="pod1") if x["ok"]]
            fmt = lambda xs: "/".join(f"{x['seconds']:.2f}" for x in xs) if xs else "-"
            print(f"| {p} | {corpus} | {fmt(cold)} | {fmt(warm)} | {fmt(dwarm)} | {fmt(refill)} |")

    print("\n## Sparse sync (10 mid-reel frames = 497.8 MB / 100 sob files)\n")
    print("| point | corpus | path | s | rx bytes | rx/content |")
    print("|---|---|---|---|---|---|")
    for p, d in data.items():
        for o in find_ops(d["ops"], op="sparse"):
            if not o["ok"]:
                continue
            ex = o.get("extra") or {}
            want = ex.get("want_bytes") or o["bytes"]
            tag = ex.get("tag", "")
            if o["corpus"] == "mer" and tag in ("s1", "s2"):
                continue  # superseded black-leader-frame runs
            print(f"| {p} | {o['corpus']} | {o['path']} | {o['seconds']:.2f} | {ex.get('rx','-'):,} | {ex.get('rx',0)/want:.2f} |")

    print("\n## Backend load per import window (padded to whole minutes)\n")
    print("| point | window | frag WCU | meta WCU | peak frag WCU/min | DDB write throttles | S3 PUT | S3 5xx (SlowDown) | 5xx rate |")
    print("|---|---|---|---|---|---|---|---|---|")
    for p, d in data.items():
        for k in ["sob-pod-import", "mer-pod-import", "sob-direct-import", "mer-direct-import"]:
            w = d["win"].get(k)
            if not w:
                continue
            ddb = w["dynamodb"]
            s3 = w["s3"]
            def g(m):
                v = s3.get(m, {})
                return v.get("total", 0) if isinstance(v, dict) and "total" in v else None
            puts, errs = g("PutRequests"), g("5xxErrors")
            thr = sum(t["write_throttle_events"]["total"] for t in ddb.values())
            rate = f"{errs/puts*100:.2f}%" if puts and errs is not None else "-"
            print(f"| {p} | {k} | {ddb['lore-dev-fragments']['wcu']['total']:.0f} "
                  f"| {ddb['lore-dev-fragment-metadata']['wcu']['total']:.0f} "
                  f"| {ddb['lore-dev-fragments']['wcu']['peak_per_period']:.0f} "
                  f"| {thr:.0f} "
                  f"| {puts:.0f} | {errs:.0f} | {rate} |" if puts is not None else
                  f"| {p} | {k} | - | - | - | - | - | - | - |")

    print("\n## Fragment size distribution (stored bytes, from inventory after sob-pod import)\n")
    for p, d in data.items():
        sob = d["inv"].get("after-sob-pod-import")
        if sob:
            print(f"- {p}: p10={sob['p10']:,} p50={sob['p50']:,} p90={sob['p90']:,} "
                  f"p99={sob['p99']:,} max={sob['max']:,}")

    # ---- S3 Intelligent-Tiering eligibility: objects < 128 KB are never auto-tiered and
    # carry no monitoring fee, so what matters is the share of BYTES in >= 128 KB objects.
    print("\n## Intelligent-Tiering: share of stored bytes in objects >= 128 KB\n")
    print("| point | sob objects >=128KB | sob bytes share | mer objects >=128KB | mer bytes share |")
    print("|---|---|---|---|---|")
    for p, d in data.items():
        row = [p]
        for key in ["after-sob-pod-import", "after-mer-pod-import"]:
            inv = d["inv"].get(key)
            if not inv:
                row += ["-", "-"]
                continue
            hist = {int(k): v for k, v in inv["size_histogram_pow2_upper"].items()}
            # bucket key is the power-of-2 UPPER bound; approximate bucket mean as 0.75*upper
            tot_b = sum(0.75 * k * v for k, v in hist.items())
            big_b = sum(0.75 * k * v for k, v in hist.items() if k >= 131072)
            big_n = sum(v for k, v in hist.items() if k >= 131072)
            row += [f"{big_n:,}", f"{big_b/tot_b*100:.0f}%" if tot_b else "-"]
        print("| " + " | ".join(row) + " |")

    # ---- Full-corpus confirmation vs subset extrapolation
    print("\n## Full corpus (105.6 GB) vs 200-frame subset extrapolation\n")
    print("| point | path | commit s | MB/s | fragments | vs subset x10.61 | stored | ratio | mean frag |")
    print("|---|---|---|---|---|---|---|---|---|")
    for p, d in data.items():
        inv, ops = d["inv"], d["ops"]
        before = inv.get("fullcorpus-before")
        sub = inv.get("after-mer-pod-import")
        sub_prior = inv.get("after-sob-direct-import") or inv.get("after-sob-pod-churn")
        sub_frags = (sub["objects"] - sub_prior["objects"]) if (sub and sub_prior) else None
        prev = before
        for path, key in [("pod", "fullcorpus-after-pod-import"),
                          ("direct", "fullcorpus-after-direct-import")]:
            cur = inv.get(key)
            if not (cur and prev):
                continue
            frags = cur["objects"] - prev["objects"]
            stored = cur["stored_bytes"] - prev["stored_bytes"]
            o = [x for x in find_ops(ops, op="commit", corpus="merfull", path=path) if x["ok"]]
            secs = o[0]["seconds"] if o else None
            pred = f"{frags/(sub_frags*10.61)*100:.0f}%" if sub_frags else "-"
            print(f"| {p} | {path} | {secs:.2f} | {fmt_mb_s(MERFULL_BYTES, secs)} "
                  f"| {frags:,} | {pred} | {stored/1e9:.2f} GB | {stored/MERFULL_BYTES:.3f} "
                  f"| {stored/frags/1024:.0f} KiB |" if secs else
                  f"| {p} | {path} | - | - | {frags:,} | {pred} | {stored/1e9:.2f} GB "
                  f"| {stored/MERFULL_BYTES:.3f} | {stored/frags/1024:.0f} KiB |")
            prev = cur
        for o in find_ops(d["ops"], op="clone", corpus="merfull"):
            if o["ok"]:
                ex = o.get("extra") or {}
                print(f"| {p} | clone {o['path']} ({ex.get('cache')}) | {o['seconds']:.2f} "
                      f"| {fmt_mb_s(MERFULL_BYTES, o['seconds'])} | - | - | - | - | - |")

    # ---- Cost model per TiB imported, from MEASURED fragment counts (us-east-2)
    print("\n## Cost per TiB imported, scaled from measured fragment counts (us-east-2)\n")
    # Measured at v0.8.6: one state row + one metadata row per fragment. On v0.10.1 it is still
    # ~2 write units per fragment — one association row (fragments table) + one state row (former
    # metadata table); moving fragment metadata onto the S3 object did not remove a DynamoDB write
    # (docs/results/lore-v0.10.1/reference-configuration.md).
    DDB_ROWS_PER_FRAGMENT = 2
    print("S3 PUT $0.005/1k, GET $0.0004/1k, DynamoDB on-demand write $0.625/M "
          f"({DDB_ROWS_PER_FRAGMENT} rows per fragment, measured at v0.8.6), read $0.125/M.\n")
    print("| point | corpus | fragments/TiB | import PUTs | DDB writes | full-clone GETs | total |")
    print("|---|---|---|---|---|---|---|")
    TIB = 1024 ** 4
    for p, d in data.items():
        for corpus, key, size in [("Stack O Bot", "after-sob-pod-import", SOB_BYTES),
                                  ("meridian", "after-mer-pod-import", MER_BYTES)]:
            inv = d["inv"].get(key)
            if not inv:
                continue
            if corpus == "meridian":
                prior = d["inv"].get("after-sob-direct-import") or d["inv"].get("after-sob-pod-churn")
                if not prior:
                    continue
                frags = inv["objects"] - prior["objects"]
            else:
                frags = inv["objects"]
            per_tib = frags * TIB / size
            puts = per_tib / 1000 * 0.005
            ddb = per_tib * DDB_ROWS_PER_FRAGMENT / 1e6 * 0.625
            gets = per_tib / 1000 * 0.0004
            print(f"| {p} | {corpus} | {per_tib/1e6:.2f}M | ${puts:.2f} | ${ddb:.2f} "
                  f"| ${gets:.2f} | ${puts+ddb+gets:.2f} |")


if __name__ == "__main__":
    main()
