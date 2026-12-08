#!/usr/bin/env python3
"""Anomaly-detection demo data for Ostad/Lesson24 Orders (README §6).

  python3 anomaly-demo.py history     # 14 days of normal traffic, one point every 5 minutes
  python3 anomaly-demo.py spike       # a burst: 4x normal for the last 15 minutes
  python3 anomaly-demo.py drop        # an outage: almost nothing for the last 15 minutes

The alarm uses the AVERAGE per 5 minutes, so sending a point for a
5-minute slot that already has one averages the two instead of adding
them up: re-running a mode can't distort the curve.

Normal = a daily rhythm (busy in the Dhaka afternoon/evening, quiet at
night) plus some noise. CloudWatch accepts timestamps up to two weeks
old, so the model gets a full history at once instead of waiting days.
Uses the AWS CLI (no Python packages needed); credentials and region come
from your AWS profile, as for every other command.
"""
import datetime as dt
import json
import math
import os
import random
import subprocess
import sys
import tempfile

NAMESPACE, METRIC = "Ostad/Lesson24", "Orders"
STEP = dt.timedelta(minutes=5)


def normal(t: dt.datetime) -> float:
    # Peak around 14:00 UTC (20:00 in Dhaka), low around 02:00 UTC.
    hour = t.hour + t.minute / 60
    daily = 60 + 45 * math.sin((hour - 8) / 24 * 2 * math.pi)
    return max(0.0, daily + random.gauss(0, 4))


def put(points):
    """points: list of (datetime, value). 500 per call stays well under the API limits."""
    for i in range(0, len(points), 500):
        batch = [
            {"MetricName": METRIC, "Timestamp": t.strftime("%Y-%m-%dT%H:%M:%SZ"),
             "Value": round(v, 1), "Unit": "Count"}
            for t, v in points[i:i + 500]
        ]
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump(batch, f)
        try:
            subprocess.run(["aws", "cloudwatch", "put-metric-data", "--namespace", NAMESPACE,
                            "--metric-data", "file://" + f.name], check=True)
        finally:
            os.unlink(f.name)
    print(f"published {len(points)} points of {NAMESPACE} {METRIC}")


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    now = dt.datetime.now(dt.timezone.utc).replace(second=0, microsecond=0)
    now -= dt.timedelta(minutes=now.minute % 5)
    if mode == "history":
        start, factor = now - dt.timedelta(days=14) + dt.timedelta(minutes=30), None  # stay inside the 2-week limit
    elif mode in ("spike", "drop"):
        start, factor = now - dt.timedelta(minutes=15), (4.0 if mode == "spike" else 0.05)
    else:
        sys.exit(__doc__)
    points, t = [], start
    while t <= now:
        v = normal(t)
        points.append((t, v * factor if factor else v))
        t += STEP
    put(points)


if __name__ == "__main__":
    main()
