#!/usr/bin/env python3
"""Publish CI/CD metrics from GitHub Actions to CloudWatch (README §7).

  python3 pipeline-metrics.py OWNER/REPO WORKFLOW_FILE [DAYS]
  python3 pipeline-metrics.py ashikMostofaTonmoy/three-tier-terraform gitops-build.yml 14

For every finished run of the workflow in the last DAYS (max 14 - the
oldest timestamp CloudWatch accepts), publishes to namespace Ostad/CICD,
dimension Workflow=<file name without .yml>, at the run's own time:
  RunDuration   seconds from start to finish
  RunSucceeded  1 if the run succeeded, else 0
  RunFailed     1 if it failed, else 0
Reads the runs with the GitHub CLI (`gh`), writes with the AWS CLI.

In a real setup the workflow publishes these itself, as its last step
(`if: always()`), with AWS credentials from OIDC - see README §7.3.
"""
import datetime as dt
import json
import os
import subprocess
import sys
import tempfile


def iso(s):
    return dt.datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc)


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    repo, wf = sys.argv[1], sys.argv[2]
    days = min(int(sys.argv[3]) if len(sys.argv) > 3 else 14, 14)
    since = dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=days)
    out = subprocess.run(
        ["gh", "api", f"repos/{repo}/actions/workflows/{wf}/runs?per_page=100&status=completed"],
        check=True, capture_output=True, text=True).stdout
    runs = [r for r in json.loads(out)["workflow_runs"] if iso(r["run_started_at"]) > since]
    name = wf.rsplit(".", 1)[0]
    data = []
    for r in runs:
        start, end = iso(r["run_started_at"]), iso(r["updated_at"])
        ok = r["conclusion"] == "success"
        failed = r["conclusion"] in ("failure", "timed_out")
        ts = end.strftime("%Y-%m-%dT%H:%M:%SZ")
        dims = [{"Name": "Workflow", "Value": name}]
        data += [
            {"MetricName": "RunDuration", "Dimensions": dims, "Timestamp": ts,
             "Value": (end - start).total_seconds(), "Unit": "Seconds"},
            {"MetricName": "RunSucceeded", "Dimensions": dims, "Timestamp": ts, "Value": int(ok), "Unit": "Count"},
            {"MetricName": "RunFailed", "Dimensions": dims, "Timestamp": ts, "Value": int(failed), "Unit": "Count"},
        ]
        print(f"#{r['run_number']:<3} {ts}  {r['event']:<17} {r['conclusion']:<9} {(end - start).total_seconds():>5.0f} s")
    for i in range(0, len(data), 500):
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump(data[i:i + 500], f)
        try:
            subprocess.run(["aws", "cloudwatch", "put-metric-data", "--namespace", "Ostad/CICD",
                            "--metric-data", "file://" + f.name], check=True)
        finally:
            os.unlink(f.name)
    print(f"published {len(data)} data points for {len(runs)} runs to Ostad/CICD")


if __name__ == "__main__":
    main()
