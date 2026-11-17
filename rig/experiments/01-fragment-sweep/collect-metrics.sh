#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Experiment 01 — workstation-side backend metrics collector. Run AFTER a phase or a
# point completes; pulls the S3/DynamoDB side of the story for a time window and takes
# a full fragment inventory of the current backend generation.
#
# Usage:
#   collect-metrics.sh window    <bucket> <start-iso8601> <end-iso8601> <out.json>
#   collect-metrics.sh inventory <bucket> <out.json>
#   collect-metrics.sh enable-request-metrics <bucket>
#
# Notes:
#   * S3 request metrics (PutRequests/GetRequests/5xxErrors) only exist if the
#     EntireBucket metrics configuration was enabled — do that at backend recycle time
#     (enable-request-metrics), BEFORE the imports. 503 SlowDown lands in 5xxErrors.
#   * DynamoDB consumed WCU/RCU + throttles come per table; table names are the stock
#     CGDT names (lore-dev-*).
#   * The inventory lists every object: fragment count, stored bytes, and the size
#     DISTRIBUTION (FastCDC yields a distribution, not a constant). At 64 KiB expected
#     size a 10 GB corpus is ~160k objects — a listing takes ~1 min; budget for it.
set -euo pipefail
PROFILE="${AWS_PROFILE_OVERRIDE:-lore-bench}"
REGION=us-east-2
TABLES=(lore-dev-fragments lore-dev-fragment-metadata lore-dev-mutable-typed-store lore-dev-locks)

CMD=${1:?subcommand}; shift

case "$CMD" in
enable-request-metrics)
  BUCKET=${1:?bucket}
  aws s3api put-bucket-metrics-configuration --profile "$PROFILE" --region "$REGION" \
    --bucket "$BUCKET" --id EntireBucket --metrics-configuration '{"Id":"EntireBucket"}'
  echo "request metrics enabled on $BUCKET (metrics appear with ~15 min delay)"
  ;;

window)
  BUCKET=${1:?bucket} START=${2:?start} END=${3:?end} OUT=${4:?out.json}
  python3 - "$BUCKET" "$START" "$END" "$OUT" <<'PY'
import datetime, json, subprocess, sys
bucket, start, end, out = sys.argv[1:5]
PROFILE, REGION = "lore-bench", "us-east-2"
TABLES = ["lore-dev-fragments", "lore-dev-fragment-metadata",
          "lore-dev-mutable-typed-store", "lore-dev-locks"]

# CloudWatch only returns 60s datapoints whose period START falls inside the range, so a
# 20-second phase window can miss every datapoint and read as zero. Pad out to whole
# minutes (floor start, ceil end). Consequence: a padded window can include up to ~60s of
# an adjacent phase's activity — acceptable because phases here are seconds apart and the
# alternative is silently reporting zero.
def parse(t):
    return datetime.datetime.strptime(t, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
_s, _e = parse(start), parse(end)
_s = _s.replace(second=0) - datetime.timedelta(minutes=1)
_e = (_e.replace(second=0) + datetime.timedelta(minutes=2))
start_padded = _s.strftime("%Y-%m-%dT%H:%M:%SZ")
end_padded = _e.strftime("%Y-%m-%dT%H:%M:%SZ")

def cw(namespace, metric, dims, stat="Sum", period=60):
    start, end = start_padded, end_padded
    cmd = ["aws", "cloudwatch", "get-metric-statistics", "--profile", PROFILE,
           "--region", REGION, "--namespace", namespace, "--metric-name", metric,
           "--start-time", start, "--end-time", end, "--period", str(period),
           "--statistics", stat, "--dimensions"] + \
          [f"Name={k},Value={v}" for k, v in dims]
    r = json.loads(subprocess.check_output(cmd))
    pts = sorted(r["Datapoints"], key=lambda p: p["Timestamp"])
    return {"total": sum(p[stat] for p in pts),
            "peak_per_period": max((p[stat] for p in pts), default=0),
            "points": len(pts)}

result = {"bucket": bucket, "window": [start, end],
          "window_padded": [start_padded, end_padded], "dynamodb": {}, "s3": {}}
for t in TABLES:
    d = [("TableName", t)]
    result["dynamodb"][t] = {
        "wcu": cw("AWS/DynamoDB", "ConsumedWriteCapacityUnits", d),
        "rcu": cw("AWS/DynamoDB", "ConsumedReadCapacityUnits", d),
        "write_throttle_events": cw("AWS/DynamoDB", "WriteThrottleEvents", d),
        "read_throttle_events": cw("AWS/DynamoDB", "ReadThrottleEvents", d),
    }
s3dims = [("BucketName", bucket), ("FilterId", "EntireBucket")]
for m in ["AllRequests", "PutRequests", "GetRequests", "5xxErrors", "4xxErrors",
          "BytesUploaded", "BytesDownloaded"]:
    try:
        result["s3"][m] = cw("AWS/S3", m, s3dims)
    except subprocess.CalledProcessError:
        result["s3"][m] = {"error": "metric unavailable"}
with open(out, "w") as f:
    json.dump(result, f, indent=2, default=str)
print(f"wrote {out}")
PY
  ;;

inventory)
  BUCKET=${1:?bucket} OUT=${2:?out.json}
  python3 - "$BUCKET" "$OUT" <<'PY'
import json, math, subprocess, sys
bucket, out = sys.argv[1:3]
sizes, token = [], None
while True:
    cmd = ["aws", "s3api", "list-objects-v2", "--profile", "lore-bench",
           "--region", "us-east-2", "--bucket", bucket, "--max-items", "500000",
           "--query", "{s:Contents[].Size,t:NextToken}", "--output", "json"]
    if token:
        cmd += ["--starting-token", token]
    r = json.loads(subprocess.check_output(cmd))
    sizes += r["s"] or []
    token = r.get("t")
    if not token:
        break
sizes.sort()
n = len(sizes)
total = sum(sizes)
hist = {}
for s in sizes:
    b = 1 << max(s - 1, 1).bit_length()   # power-of-2 upper bound bucket
    hist[b] = hist.get(b, 0) + 1
def pct(p): return sizes[min(int(p / 100 * n), n - 1)] if n else 0
with open(out, "w") as f:
    json.dump({
        "bucket": bucket, "objects": n, "stored_bytes": total,
        "mean": total // n if n else 0,
        "p10": pct(10), "p50": pct(50), "p90": pct(90), "p99": pct(99),
        "max": sizes[-1] if n else 0,
        "size_histogram_pow2_upper": {str(k): v for k, v in sorted(hist.items())},
    }, f, indent=2)
print(f"{n} objects, {total} bytes -> {out}")
PY
  ;;

*) echo "unknown subcommand $CMD" >&2; exit 2 ;;
esac
