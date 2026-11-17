#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Experiment 02 (instance & cache sizing) — reduce raw run data to the sizing tables.

Reads docs/results/data/02-instance-cache/<cell>/ (per-op JSONL, CloudWatch windows,
pod cache snapshots, resource-sampler series) plus cells.tsv, prints the measurement
tables and the envelope-vs-reference verdicts. Robust to partially-run series: any
missing cell/file/metric renders as '-' rather than crashing.

Only ok==true records feed timing stats; ok==false counts surface in the data-quality
section. JSONL files re-upload cumulatively per op (the node mirrors the whole file
after each emit), so records are deduped on (node, ts, op, seconds, bytes).
"""

import glob
import json
import os
import sys
from collections import defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
DATA = os.path.join(ROOT, "docs", "results", "data", "02-instance-cache")
CELLS_TSV = os.path.join(HERE, "cells.tsv")

# us-east-2 on-demand list prices, from the AWS pricing API
PRICE = {
    "c6gd.medium": 0.0384, "c6gd.large": 0.0768,
    "c7gd.medium": 0.0454, "c7gd.large": 0.0907, "c7gd.xlarge": 0.1814,
    "c8gd.medium": 0.04899, "c8gd.large": 0.09798, "c8gd.xlarge": 0.19596,
    "c8gd.2xlarge": 0.39192, "c8gd.4xlarge": 0.78384,
    "c9gd.medium": 0.0534, "c9gd.large": 0.1068, "c9gd.xlarge": 0.2136,
    "c9gd.2xlarge": 0.4272,
    "m8gd.large": 0.11532, "m8gd.xlarge": 0.23064, "m9gd.large": 0.1257,
    "r8gd.large": 0.14696,
}
# type -> (vcpu, mem_mib, nvme_gb, baseline_gbps) from describe-instance-types
SPEC = {
    "c6gd.medium": (1, 2048, 59, 0.500), "c6gd.large": (2, 4096, 118, 0.750),
    "c7gd.medium": (1, 2048, 59, 0.520), "c7gd.large": (2, 4096, 118, 0.937),
    "c7gd.xlarge": (4, 8192, 237, 1.876), "c7gd.2xlarge": (8, 16384, 474, 3.750),
    "c8gd.medium": (1, 2048, 59, 0.520), "c8gd.large": (2, 4096, 118, 0.937),
    "c8gd.xlarge": (4, 8192, 237, 1.875), "c8gd.2xlarge": (8, 16384, 474, 3.750),
    "c8gd.4xlarge": (16, 32768, 950, 7.500),
    "c9gd.medium": (1, 2048, 59, 0.550), "c9gd.large": (2, 4096, 118, 1.000),
    "c9gd.xlarge": (4, 8192, 237, 2.100), "c9gd.2xlarge": (8, 16384, 474, 4.250),
    "m8gd.large": (2, 8192, 118, 0.937), "m8gd.xlarge": (4, 16384, 237, 1.875),
    "m9gd.large": (2, 8192, 118, 1.000), "r8gd.large": (2, 16384, 118, 0.937),
}


def load_cells():
    cells = []
    if not os.path.exists(CELLS_TSV):
        return cells
    for line in open(CELLS_TSV):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        p = line.split("\t")
        if len(p) < 10:
            p = line.split()
        if len(p) < 10:
            continue
        cells.append({
            "idx": int(p[0]), "cell": p[1], "phase": p[2], "wt": p[3],
            "edge": p[4], "edge_count": int(p[5]), "image": p[6],
            "mem": p[7], "cache": p[8], "tier": p[9],
        })
    return cells


def load_excluded_tags(cell_dir):
    """excluded-tags.tsv: tag<TAB>reason — invalid measurements kept in the raw data
    for provenance but dropped from every statistic (counted in data quality)."""
    out = {}
    p = os.path.join(cell_dir, "excluded-tags.tsv")
    if os.path.exists(p):
        for ln in open(p):
            parts = ln.rstrip("\n").split("\t")
            if parts and parts[0]:
                out[parts[0]] = parts[1] if len(parts) > 1 else ""
    return out


def load_jsonl(cell_dir):
    seen, recs = set(), []
    excluded = load_excluded_tags(cell_dir)
    excluded_count = 0
    for path in sorted(glob.glob(os.path.join(cell_dir, "*.jsonl"))):
        for line in open(path, errors="replace"):
            line = line.strip()
            if not line:
                continue
            try:
                r = json.loads(line)
            except json.JSONDecodeError:
                continue
            if r.get("experiment") != "02-instance-cache":
                continue
            key = (r.get("node"), r.get("ts"), r.get("op"), r.get("seconds"), r.get("bytes"))
            if key in seen:
                continue
            seen.add(key)
            if ((r.get("extra") or {}).get("tag")) in excluded:
                excluded_count += 1
                continue
            recs.append(r)
    # reruns/resumes re-execute measurement groups: keep only the newest run stamp
    # within each (node, op, tag) group (records without stamps are all retained)
    def group(r):
        e = r.get("extra") or {}
        # tag OR repo distinguishes measurement groups: untagged ops (imports) from
        # different repos must not shadow each other across resumed runs
        return (r.get("node"), r.get("op"), e.get("tag") or e.get("repo") or "")
    newest = {}
    for r in recs:
        if not r.get("run"):
            continue
        g = group(r)
        if r["run"] > newest.get(g, ""):
            newest[g] = r["run"]
    dropped_stale = 0
    kept = []
    for r in recs:
        g = group(r)
        if r.get("run") and g in newest and r["run"] != newest[g]:
            dropped_stale += 1
            continue
        kept.append(r)
    if excluded_count or dropped_stale:
        print(f"  [data quality] {os.path.basename(cell_dir)}: {excluded_count} excluded-tag, {dropped_stale} stale-rerun records dropped")
    return kept


def pct(xs, p):
    if not xs:
        return None
    xs = sorted(xs)
    return xs[min(int(round(p / 100.0 * len(xs) + 0.5)) - 1, len(xs) - 1)]


def fnum(v, fmt="{:.2f}"):
    return fmt.format(v) if v is not None else "-"


def table(headers, rows, title):
    print(f"\n## {title}\n")
    if not rows:
        print("  (no data)")
        return
    widths = [max(len(str(h)), max((len(str(r[i])) for r in rows), default=0)) for i, h in enumerate(headers)]
    print("  " + "  ".join(str(h).ljust(w) for h, w in zip(headers, widths)))
    for r in rows:
        print("  " + "  ".join(str(c).ljust(w) for c, w in zip(r, widths)))


def sel(recs, op, **kw):
    out = []
    for r in recs:
        if r.get("op") != op or not r.get("ok"):
            continue
        # off-barrier fallback retries are valid recoveries but invalid storm samples
        if op == "storm_sync" and (r.get("extra") or {}).get("attempt") == 2:
            continue
        extra = r.get("extra") or {}
        match = True
        for k, v in kw.items():
            if k == "path":
                if r.get("path") != v:
                    match = False
            elif k == "corpus":
                if r.get("corpus") != v:
                    match = False
            elif k == "repo_suffix":
                if not str(extra.get("repo", "")).endswith(v):
                    match = False
            elif k == "tag":
                if extra.get("tag") != v:
                    match = False
            elif k == "cache":
                if extra.get("cache") != v:
                    match = False
            elif k == "tag_prefix":
                if not str(extra.get("tag", "")).startswith(v):
                    match = False
            else:
                if extra.get(k) != v:
                    match = False
        if match:
            out.append(r)
    return out


def secs(rs):
    return [r["seconds"] for r in rs]


def first_sec(rs):
    return rs[0]["seconds"] if rs else None


def mbps(r):
    if r and r["seconds"] > 0 and r["bytes"] > 0:
        return r["bytes"] / r["seconds"] / 1e6
    return None


# ---------------------------------------------------------------- samplers
def parse_sampler_lines(lines):
    rows = []
    for ln in lines:
        p = ln.split()
        if len(p) != 9:
            continue
        try:
            rows.append([float(x) for x in p])
        except ValueError:
            continue
    return rows


def sampler_series(cell_dir):
    """-> {label: rows} ; label carries role hints resolved by caller."""
    out = {}
    for path in glob.glob(os.path.join(cell_dir, "sampler-*.tsv")):
        out[os.path.basename(path)[len("sampler-"):-len(".tsv")]] = parse_sampler_lines(open(path, errors="replace").read().splitlines())
    for path in glob.glob(os.path.join(cell_dir, "sampler-*.txt")):
        name = os.path.basename(path)[len("sampler-"):-len(".txt")]
        lines, capture = [], False
        for ln in open(path, errors="replace"):
            if ln.startswith("SAMPLES-INLINE"):
                capture = True
                continue
            if ln.startswith("SAMPLES-END"):
                capture = False
                continue
            if capture:
                lines.append(ln.strip())
        if not lines:
            # SSM caps captured output and our reader keeps the TAIL — the
            # SAMPLES-INLINE header can be sliced off. Parse bare numeric rows
            # instead (parse_sampler_lines rejects partial/non-sample lines).
            lines = [ln.strip() for ln in open(path, errors="replace")]
        if lines:
            rows = parse_sampler_lines(lines)
            if rows:
                out[name] = rows
    return out


def sampler_peaks(rows):
    """rows of cumulative counters -> peaks over ~10s windows."""
    if len(rows) < 2:
        return None
    deltas = []
    for a, b in zip(rows, rows[1:]):
        dt = b[0] - a[0]
        if dt <= 0 or dt > 60:
            continue
        busy, total = b[1] - a[1], b[2] - a[2]
        deltas.append({
            "dt": dt,
            "cpu": 100.0 * busy / total if total > 0 else 0.0,
            "net": (b[4] - a[4] + b[5] - a[5]) / dt / 1e6,           # MB/s rx+tx
            "disk": ((b[6] - a[6]) + (b[7] - a[7])) * 512 / dt / 1e6,  # MB/s
            "mem": b[3] / 1e6,                                        # GB
        })
    if not deltas:
        return None
    win = max(1, int(round(10.0 / max(deltas[0]["dt"], 1))))

    def peak(key):
        vals = [d[key] for d in deltas]
        if len(vals) < win:
            return max(vals)
        return max(sum(vals[i:i + win]) / win for i in range(len(vals) - win + 1))

    gap = max((b[0] - a[0]) for a, b in zip(rows, rows[1:]))
    return {"cpu": peak("cpu"), "net": peak("net"), "disk": peak("disk"),
            "mem": max(d["mem"] for d in deltas), "n": len(rows), "max_gap": gap}


def pod_ids(cell_dir):
    ids = set()
    pc = os.path.join(cell_dir, "pod-cache.tsv")
    if os.path.exists(pc):
        for ln in open(pc):
            p = ln.split("\t")
            if len(p) >= 3:
                ids.add(p[2])
    return ids


# ---------------------------------------------------------------- windows
def load_windows(cell_dir):
    out = {}
    for path in glob.glob(os.path.join(cell_dir, "window-*.json")):
        label = os.path.basename(path)[len("window-"):-len(".json")]
        try:
            out[label] = json.load(open(path))
        except (json.JSONDecodeError, OSError):
            continue
    return out


def backend_flags(windows):
    s3_5xx, throttles = 0, 0
    for w in windows.values():
        s3 = w.get("s3", {})
        v = s3.get("5xxErrors", {})
        if isinstance(v, dict):
            s3_5xx += int(v.get("total") or 0)
        for t in (w.get("dynamodb") or {}).values():
            throttles += int((t.get("write_throttle_events") or {}).get("total") or 0)
            throttles += int((t.get("read_throttle_events") or {}).get("total") or 0)
    return s3_5xx, throttles


# ---------------------------------------------------------------- metric extraction
def a_metrics(recs):
    m = {}
    m["s5_sob_cold"] = first_sec(sel(recs, "clone", corpus="sob", path="direct", cache="cold"))
    m["s5_sob_warm"] = first_sec(sel(recs, "clone", corpus="sob", path="direct", cache="warm"))
    m["s5_mer_cold"] = first_sec(sel(recs, "clone", corpus="mer", path="direct", cache="cold"))
    m["s5_mer_warm"] = first_sec(sel(recs, "clone", corpus="mer", path="direct", cache="warm"))
    m["pod_clone_sob"] = first_sec(sel(recs, "clone", corpus="sob", path="pod1", cache="warm"))
    for key, suffix in (("imp_d_sob", "dsob"), ("imp_d_mer", "dmer"), ("imp_p_sob", "psob"), ("imp_p_mer", "pmer")):
        # newest matching record wins: an interrupted import may be redone under a
        # fresh repo name sharing the suffix (e.g. 02c6pmer -> 02c6bpmer)
        rs = sorted(sel(recs, "commit", repo_suffix=suffix), key=lambda r: r.get("ts") or "")
        m[key] = rs[-1]["seconds"] if rs else None
        m[key + "_mbps"] = mbps(rs[-1]) if rs else None
    for path, key in (("direct", "storm_d"), ("pod1", "storm_p")):
        ss = secs(sel(recs, "storm_sync", path=path))
        m[key + "_n"] = len(ss)
        m[key + "_p50"] = pct(ss, 50)
        m[key + "_max"] = max(ss) if ss else None
    m["s8_commit"] = pct(secs(sel(recs, "s8_commit")), 50)
    m["s8_push"] = pct(secs(sel(recs, "s8_push")), 50)
    for op in ("drip_status", "drip_sync", "drip_commit", "drip_push", "canary_status"):
        ss = secs(sel(recs, op))
        m[op + "_p50"] = pct(ss, 50)
        m[op + "_p90"] = pct(ss, 90)
        m[op + "_p99"] = pct(ss, 99)
        m[op + "_n"] = len(ss)
    m["fallbacks"] = sum(1 for r in recs if r.get("op") == "storm_sync" and (r.get("extra") or {}).get("attempt") == 2)
    return m


def b_metrics(recs):
    m = {}
    hyd = sel(recs, "clone", corpus="mer", cache="cold")
    m["hyd_pod1"] = first_sec([r for r in hyd if r.get("path") == "pod1"])
    m["hyd_pod2"] = first_sec([r for r in hyd if r.get("path") == "pod2"])
    for path, key in (("pod1", "storm_p1"), ("pod2", "storm_p2"), ("direct", "storm_d")):
        rs = sel(recs, "storm_sync", corpus="mer", path=path)
        ss = secs(rs)
        m[key + "_n"] = len(ss)
        m[key + "_p50"] = pct(ss, 50)
        m[key + "_p90"] = pct(ss, 90)
        m[key + "_p99"] = pct(ss, 99)
        rxs = [(r.get("extra") or {}).get("rx", 0) for r in rs]
        m[key + "_rx_med"] = pct(rxs, 50)
        # per-client delivery rate: comparable across cells despite history growth
        tp = [rx / s / 1e6 for rx, s in zip(rxs, ss) if s > 0 and rx > 0]
        m[key + "_mbps_p50"] = pct(tp, 50)
    for op in ("drip_commit", "drip_sync", "canary_status"):
        ss = secs(sel(recs, op))
        m[op + "_p50"] = pct(ss, 50)
        m[op + "_p90"] = pct(ss, 90)
        m[op + "_p99"] = pct(ss, 99)
    m["fallbacks"] = sum(1 for r in recs if r.get("op") == "storm_sync" and (r.get("extra") or {}).get("attempt") == 2)
    return m


def env_delta(v, ref):
    if v is None or ref is None or ref == 0:
        return None
    return 100.0 * (v - ref) / ref


def env_flag(d, worse_is_positive=True):
    if d is None:
        return "-"
    dd = d if worse_is_positive else -d
    if dd <= 10:
        return f"{d:+.1f}% (<=10)"
    if dd <= 15:
        return f"{d:+.1f}% (<=15)"
    return f"{d:+.1f}% BREACH"


def main():
    cells = load_cells()
    by_cell = {}
    for c in cells:
        d = os.path.join(DATA, c["cell"])
        if not os.path.isdir(d):
            continue
        by_cell[c["cell"]] = {
            "cfg": c, "dir": d, "recs": load_jsonl(d),
            "windows": load_windows(d),
        }

    a_cells = [c for c in cells if c["phase"] == "A" and c["cell"] in by_cell]
    b_cells = [c for c in cells if c["phase"] == "B" and c["cell"] in by_cell]
    A = {c["cell"]: a_metrics(by_cell[c["cell"]]["recs"]) for c in a_cells}
    B = {c["cell"]: b_metrics(by_cell[c["cell"]]["recs"]) for c in b_cells}

    # 1. hydration
    table(
        ["cell", "wt", "sob cold s", "sob warm s", "mer cold s", "mer warm s", "pod warm s"],
        [[c["cell"], c["wt"], fnum(A[c["cell"]]["s5_sob_cold"]), fnum(A[c["cell"]]["s5_sob_warm"]),
          fnum(A[c["cell"]]["s5_mer_cold"]), fnum(A[c["cell"]]["s5_mer_warm"]),
          fnum(A[c["cell"]]["pod_clone_sob"])] for c in a_cells],
        "1. Phase A — S5 hydration clones (fresh write-tier NVMe; cold = filling from S3)")

    # 2. imports
    table(
        ["cell", "d-sob s (MB/s)", "d-mer s (MB/s)", "p-sob s (MB/s)", "p-mer s (MB/s)"],
        [[c["cell"]] + [
            f"{fnum(A[c['cell']][k])} ({fnum(A[c['cell']][k + '_mbps'], '{:.0f}')})"
            for k in ("imp_d_sob", "imp_d_mer", "imp_p_sob", "imp_p_mer")]
         for c in a_cells],
        "2. Phase A — import commits (both paths)")

    # 3. storms
    table(
        ["cell", "direct n", "p50 s", "max s", "pod n", "p50 s", "max s", "rev-fallbacks"],
        [[c["cell"], A[c["cell"]]["storm_d_n"], fnum(A[c["cell"]]["storm_d_p50"]), fnum(A[c["cell"]]["storm_d_max"]),
          A[c["cell"]]["storm_p_n"], fnum(A[c["cell"]]["storm_p_p50"]), fnum(A[c["cell"]]["storm_p_max"]),
          A[c["cell"]]["fallbacks"]] for c in a_cells],
        "3. Phase A — S1 storm syncs (~33 MB delta, 3 clients)")

    # 4. s8 + drip
    table(
        ["cell", "s8 commit p50", "s8 push p50", "drip commit p50/p99", "drip sync p50/p99",
         "status p50/p99", "canary p99", "ops"],
        [[c["cell"], fnum(A[c["cell"]]["s8_commit"]), fnum(A[c["cell"]]["s8_push"]),
          f"{fnum(A[c['cell']]['drip_commit_p50'])}/{fnum(A[c['cell']]['drip_commit_p99'])}",
          f"{fnum(A[c['cell']]['drip_sync_p50'])}/{fnum(A[c['cell']]['drip_sync_p99'])}",
          f"{fnum(A[c['cell']]['drip_status_p50'])}/{fnum(A[c['cell']]['drip_status_p99'])}",
          fnum(A[c["cell"]]["canary_status_p99"]),
          sum(A[c["cell"]][o + "_n"] for o in ("drip_status", "drip_sync", "drip_commit"))]
         for c in a_cells],
        "4. Phase A — S8 iterative commits + S4 drip latencies (s)")

    # 5. phase B
    table(
        ["cell", "pods", "hyd p1 s", "hyd p2 s", "storm p1 p50/p99", "storm p2 p50/p99",
         "storm direct p50/p99", "drip commit p50/p99", "canary p99", "fallbacks"],
        [[c["cell"], c["edge"], fnum(B[c["cell"]]["hyd_pod1"]), fnum(B[c["cell"]]["hyd_pod2"]),
          f"{fnum(B[c['cell']]['storm_p1_p50'])}/{fnum(B[c['cell']]['storm_p1_p99'])}",
          f"{fnum(B[c['cell']]['storm_p2_p50'])}/{fnum(B[c['cell']]['storm_p2_p99'])}",
          f"{fnum(B[c['cell']]['storm_d_p50'])}/{fnum(B[c['cell']]['storm_d_p99'])}",
          f"{fnum(B[c['cell']]['drip_commit_p50'])}/{fnum(B[c['cell']]['drip_commit_p99'])}",
          fnum(B[c["cell"]]["canary_status_p99"]), B[c["cell"]]["fallbacks"]] for c in b_cells],
        "5. Phase B — medium tier through 2 pods (30 clients)")

    # 6. saturation
    rows = []
    for c in cells:
        if c["cell"] not in by_cell:
            continue
        d = by_cell[c["cell"]]["dir"]
        pods = pod_ids(d)
        for name, series in sorted(sampler_series(d).items()):
            pk = sampler_peaks(series)
            if not pk:
                continue
            nm = name[len(c["cell"]) + 1:] if name.startswith(c["cell"] + "-") else name
            tok = nm.split("-")[0]
            if tok == "wt":
                role = "wt"
            elif tok.startswith("pod"):
                role = tok
            elif any(p in name for p in pods):
                role = "pod"
            else:
                role = "?"
            spec_type = c["edge"] if role.startswith("pod") else c["wt"]
            base_gbps = SPEC.get(spec_type, (0, 0, 0, 0))[3]
            near = []
            if pk["cpu"] > 85:
                near.append("CPU")
            if base_gbps and pk["net"] > 0.85 * base_gbps * 125:
                near.append("NET>baseline")
            rows.append([c["cell"], name[:24], role, f"{pk['cpu']:.0f}%", f"{pk['net']:.0f}",
                         f"{pk['disk']:.0f}", f"{pk['mem']:.1f}",
                         ",".join(near) or "-", f"{pk['max_gap']:.0f}s"])
    table(["cell", "sampler", "role", "peak cpu", "net MB/s", "disk MB/s", "mem GB", "near-ceiling", "max gap"],
          rows, "6. Saturation (peak 10 s windows per host) — the attribution signal")

    # 7. backend health
    rows = []
    for c in cells:
        if c["cell"] not in by_cell:
            continue
        s3x, thr = backend_flags(by_cell[c["cell"]]["windows"])
        flag = " <-- NONZERO" if (s3x or thr) else ""
        rows.append([c["cell"], s3x, thr, len(by_cell[c["cell"]]["windows"]), flag])
    table(["cell", "S3 5xx", "DDB throttle events", "windows", ""], rows,
          "7. Backend health per cell (should be ~zero at small-tier scale)")

    # 8. envelope
    ref_a = A.get("a-ref")
    if ref_a:
        # paired=True metrics breach only when BOTH the p50 and the tail stat breach —
        # a single tail outlier must not flip a sizing verdict (review finding).
        # Tails use p90: nearest-rank p99 is the sample max below n~100.
        # (key, label, breach-pair-group, absolute materiality floor): a relative
        # breach only counts if the absolute delta also clears the floor — a 30ms->150ms
        # status call must not veto a $140/mo saving (0.25 s for latencies, 25 MB/s for
        # throughput). Sub-floor deltas still display.
        metrics = [("s5_mer_cold", "S5 mer cold (n=1)", False, 0.25),
                   ("imp_d_mer_mbps", "d-mer MB/s (n=1)", False, 25.0),
                   ("storm_d_p50", "storm p50", False, 0.25),
                   ("s8_commit", "s8 p50 (n=20)", False, 0.25),
                   ("drip_commit_p50", "drip p50", "drip", 0.25),
                   ("drip_commit_p90", "drip p90", "drip", 0.25),
                   ("canary_status_p90", "canary p90", False, 0.25)]
        rows = []
        for c in a_cells:
            m = A[c["cell"]]
            deltas, over10, over15 = [], {}, {}
            for key, label, pair, floor in metrics:
                worse_pos = "MB/s" not in label
                d = env_delta(m.get(key), ref_a.get(key))
                deltas.append(env_flag(d, worse_pos))
                if d is not None:
                    dd = d if worse_pos else -d
                    abs_d = abs((m.get(key) or 0) - (ref_a.get(key) or 0))
                    material = abs_d >= floor
                    grp = pair if pair else label
                    over10.setdefault(grp, []).append(dd > 10 and material)
                    over15.setdefault(grp, []).append(dd > 15 and material)
            breach10 = [g for g, v in over10.items() if all(v)]
            breach15 = [g for g, v in over15.items() if all(v)]
            hr = PRICE.get(c["wt"])
            verdict = ("REF" if c["cell"] == "a-ref" else
                       "no data" if not over10 else
                       "within 10%" if not breach10 else
                       ("within 15% (10% fails: " + ",".join(breach10) + ")") if not breach15 else
                       "BREACH: " + ",".join(breach15))
            rows.append([c["cell"], c["wt"]] + deltas +
                        [f"${hr:.4f}" if hr else "-", f"${hr * 730:.0f}" if hr else "-", verdict])
        table(["cell", "wt"] + [l for _, l, _, _ in metrics] + ["$/hr", "$/mo", "verdict"],
              rows, "8a. Envelope vs a-ref (write-tier sweep; deltas vs reference, higher=worse except MB/s; drip breaches only if p50 AND p90 breach)")
    ref_b = B.get("b-ref")
    if ref_b:
        # storm gating uses per-client throughput, not seconds: per-client sync bytes varied
        # across the series (measured with `sync --reset`; see the correction notice in the
        # results document), so seconds drift
        metrics = [("storm_p1_mbps_p50", "storm MB/s"), ("storm_p1_p50", "storm p50 (info)"),
                   ("hyd_pod1", "hydrate (n=1)"), ("drip_commit_p90", "drip p90"), ("canary_status_p90", "canary p90")]
        rows = []
        for c in b_cells:
            m = B[c["cell"]]
            deltas = [env_flag(env_delta(m.get(k), ref_b.get(k)), "MB/s" not in l) for k, l in metrics]
            breach = []
            for k, l in metrics:
                d = env_delta(m.get(k), ref_b.get(k))
                if d is None or "(info)" in l:
                    continue
                worse = -d if "MB/s" in l else d
                floor = 10.0 if "MB/s" in l else 0.25
                if worse > 15 and abs((m.get(k) or 0) - (ref_b.get(k) or 0)) >= floor:
                    breach.append(l)
            have = any(env_delta(m.get(k), ref_b.get(k)) is not None for k, _ in metrics)
            hr = PRICE.get(c["edge"])
            verdict = ("REF" if c["cell"] == "b-ref" else
                       "no data" if not have else
                       ("BREACH: " + ",".join(breach) if breach else "within 15%"))
            rows.append([c["cell"], c["edge"]] + deltas +
                        [f"${hr * 2:.4f}" if hr else "-", f"${hr * 2 * 730:.0f}" if hr else "-", verdict])
        table(["cell", "edge"] + [l for _, l in metrics] + ["2pods $/hr", "$/mo", "verdict"],
              rows, "8b. Envelope vs b-ref (pod sweep)")

    # 9. A2 crossover
    a2dir = os.path.join(DATA, "a2")
    if os.path.isdir(a2dir):
        recs = load_jsonl(a2dir)
        participants = {}
        ptsv = os.path.join(a2dir, "participants.tsv")
        if os.path.exists(ptsv):
            for ln in open(ptsv):
                p = ln.strip().split("\t")
                if len(p) >= 2:
                    participants[p[0]] = set(p[1].split())
        import re
        all_tags = sorted({(r.get("extra") or {}).get("tag") for r in recs
                           if (r.get("extra") or {}).get("tag")})
        rows = []
        for kind, op in (("sync", "storm_sync"), ("commit", "cstorm_commit")):
            for path, pfx in (("direct", {"sync": "a2sd", "commit": "a2cd"}[kind]),
                              ("pod", {"sync": "a2sp", "commit": "a2cp"}[kind])):
                ns = sorted({int(mm.group(1)) for t in all_tags
                             for mm in [re.match(rf"^{pfx}(\d+)(r\d+)?$", t)] if mm})
                for n in ns:
                    ss, reps = [], 0
                    for t in all_tags:
                        if not re.match(rf"^{pfx}{n}(r\d+)?$", t):
                            continue
                        reps += 1
                        rs = sel(recs, op, tag=t)
                        if t in participants:
                            rs = [r for r in rs if r.get("node") in participants[t]]
                        ss += secs(rs)
                    if ss:
                        rows.append([kind, path, n, reps, len(ss), fnum(pct(ss, 50)), fnum(pct(ss, 90)), fnum(max(ss))])
        table(["storm", "path", "N", "reps", "records", "p50 s", "p90 s", "max s"], rows,
              "9. A2 crossover — where does direct degrade vs pod? (homogeneous members; see a2/fleet-types.tsv)")

    # 10. variant C
    c_dirs = sorted(glob.glob(os.path.join(DATA, "c-*")))
    if c_dirs:
        rows = []
        for d in c_dirs:
            recs = load_jsonl(d)
            cell = os.path.basename(d)
            wt = (recs[0].get("wt_type") if recs else "-")
            imp_sob = sel(recs, "commit", corpus="sob")
            imp_mer = sel(recs, "commit", corpus="mer")
            cl_sob_c = first_sec(sel(recs, "clone", corpus="sob", cache="cold"))
            cl_sob_w = first_sec(sel(recs, "clone", corpus="sob", cache="warm"))
            cl_mer_c = first_sec(sel(recs, "clone", corpus="mer", cache="cold"))
            s8 = pct(secs(sel(recs, "s8_commit")), 50)
            hr = PRICE.get(wt)
            rows.append([cell, wt, fnum(mbps(imp_sob[0]) if imp_sob else None, "{:.0f}"),
                         fnum(mbps(imp_mer[0]) if imp_mer else None, "{:.0f}"),
                         fnum(cl_sob_c), fnum(cl_sob_w), fnum(cl_mer_c), fnum(s8),
                         f"${hr * 730:.0f}" if hr else "-"])
        table(["cell", "shape", "sob MB/s", "mer MB/s", "sob cold s", "sob warm s", "mer cold s", "s8 p50", "$/mo"],
              rows, "10. Variant C — single-box ceiling (local stores, no S3/DynamoDB)")

    # 11. data quality
    rows = []
    for c in cells:
        if c["cell"] not in by_cell:
            continue
        recs_all = by_cell[c["cell"]]["recs"]
        bad = defaultdict(int)
        for r in recs_all:
            if not r.get("ok"):
                bad[r.get("op")] += 1
        if bad:
            rows.append([c["cell"], ", ".join(f"{k}={v}" for k, v in sorted(bad.items()))])
    table(["cell", "ok=false counts"], rows, "11. Data-quality warnings")

    missing = [c["cell"] for c in cells if c["cell"] not in by_cell]
    if missing:
        print(f"\n(no data yet for: {', '.join(missing)})")


if __name__ == "__main__":
    sys.exit(main())
