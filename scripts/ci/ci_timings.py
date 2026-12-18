"""Report CI job metadata only. Requires gh with read access, no logs or artifacts.

python3 scripts/ci/ci_timings.py --limit 50
Phases are first-attempt samples of completed steps in non-canceled runs.
They overlap across jobs. Latency includes reruns and gaps up to final status.
"""
import argparse
from collections import Counter, defaultdict
from datetime import datetime
import json
import math
import statistics
import subprocess


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", "repos/btucker/graftty/actions/" + path],
                                              timeout=30))


def recent(limit):
    for run in api(f"workflows/ci.yml/runs?per_page={limit}")["workflow_runs"]:
        jobs = []
        page = 1
        while True:
            batch = api(f"runs/{run['id']}/jobs?filter=all&per_page=100&page={page}")
            jobs.extend(batch["jobs"])
            if not batch["jobs"] or len(jobs) >= batch["total_count"]:
                break
            page += 1
        yield dict(run, jobs=jobs)


def first(run):
    # GitHub copies earlier successful jobs into partial reruns, sometimes
    # with created_at later than started_at. Never add those samples twice.
    return [j for j in run["jobs"] if j.get("run_attempt", 1) == 1]


def version(run):
    jobs = first(run)
    check = next((j for j in jobs if j["name"] == "native-deps-check"), None)
    if check:
        if any(s["name"] == "Restore compiled inputs for validation" for j in jobs for s in j.get("steps", [])):
            return "Ubuntu + compiled inputs"
        if any(s["name"].startswith("Wait for a matching") for s in check.get("steps", [])):
            return "Ubuntu + shared wait"
        return "Ubuntu lookup"
    ios = [j for j in jobs if j["name"].startswith("ios-test (")]
    if not ios:
        return "other or incomplete"
    if any("self-hosted" in j.get("labels", []) for j in ios):
        return "Mac lookup + mini"
    if len(ios) > 1:
        return "Mac lookup + hosted shards"
    return "Mac lookup + hosted iOS"


def cache(jobs):
    """Classify native verification only. A skipped job alone proves nothing."""
    native = next((j for j in jobs if j["name"].split(" ")[0] == "native-deps"), None)
    if not native:
        return "unknown"
    if native["conclusion"] == "skipped":
        if any(j["name"] == "native-deps-check" and j["conclusion"] == "success" and
               any(s["name"] == "Look up verified native archive" and s["conclusion"] == "success"
                   for s in j.get("steps", [])) for j in jobs):
            return "warm"
        return "unknown"
    for step in native.get("steps", []):
        if step["name"] == "Build native dependencies":
            if step["conclusion"] != "skipped" and step["started_at"]:
                return "cold"
            if native["conclusion"] == "success":
                return "warm"
    return "unknown"


def minutes(start, stop):
    def parse(t):
        return datetime.fromisoformat(t.replace("Z", "+00:00"))
    return (parse(stop) - parse(start)).total_seconds() / 60


def lane(job):
    name = job["name"]
    if name.startswith("ios-test ("):
        return "iOS"
    if name == "macos-build-and-test":
        return "Mac"
    if name.split(" ")[0] == "native-deps":
        return "Native"
    if name.startswith("linux-build-and-test / build"):
        return "Linux"
    return None


def summarize(runs):
    data = defaultdict(list)
    for run in {r["id"]: r for r in runs}.values():
        if not run["conclusion"]:
            continue
        start = run["created_at"]
        duration = minutes(start, run["updated_at"])
        if run["conclusion"] == "cancelled":
            data["Canceled after"].append(duration)
            continue
        jobs = first(run)
        ready = [j["created_at"] for j in jobs if j.get("created_at")]
        origin = min(ready, default=start)
        data["Workflow dispatch"].append(minutes(start, origin))
        if run["run_attempt"] > 1:
            ends = [j["completed_at"] for j in jobs if j.get("completed_at")]
            if ends and max(ends) <= run["updated_at"]:
                data["After attempt one"].append(minutes(max(ends), run["updated_at"]))
        feedback = [j["completed_at"] for j in jobs if j.get("completed_at") and (
            j["conclusion"] in ("failure", "timed_out") or
            (j["conclusion"] == "success" and j["name"] not in ("classify", "native-deps-check")
             and lane(j) != "Native"))]
        if feedback:
            data["First feedback"].append(minutes(start, min(feedback)))
        if run["event"] == "pull_request":
            data["PR latency"].append(duration)
            data["PR " + cache(jobs)].append(duration)
        for job in jobs:
            platform = lane(job)
            if not platform or job["conclusion"] in ("skipped", "cancelled"):
                continue
            if job.get("created_at") and job.get("started_at"):
                data[platform + " dependencies"].append(minutes(origin, job["created_at"]))
                data[platform + " queue"].append(minutes(job["created_at"], job["started_at"]))
            tests = []
            for step in job.get("steps", []):
                if step["conclusion"] not in ("success", "failure", "timed_out") or not step.get("completed_at"):
                    continue
                name = step["name"]
                elapsed = minutes(step["started_at"], step["completed_at"])
                if name.startswith(("Build native dependencies", "Build app + tests", "Build GrafttyMobile")):
                    data[platform + " build"].append(elapsed)
                elif name.startswith(("Test package targets", "Test GrafttyMobile", "Ownership model corpus",
                                      "Run the Ghostty gate", "Run the zmx compatibility")):
                    tests.append(elapsed)
                elif name == "Run portable tests":
                    data["Linux build + tests"].append(elapsed)
            if tests:
                data[platform + " tests"].append(sum(tests))
    return data


def stats(values):
    return len(values), statistics.median(values), sorted(values)[math.ceil(0.95 * len(values)) - 1]


def report(runs):
    groups = defaultdict(list)
    for run in {r["id"]: r for r in runs}.values():
        if run["event"] == "pull_request":
            groups["All PRs"].append(run)
        groups[f"{run['event']} / {version(run)}"].append(run)
    print("Minutes by workflow shape. Goals only: first feedback 10, warm PR 15, cold PR 30.")
    print("First feedback = first failure or successful non-setup check. PR latency includes reruns.")
    print("Dependencies = first job creation to job creation. Queue = creation to start. Phases overlap.")
    print("Native cache counts use first attempts. Active and canceled runs are excluded from phase timings.")
    for group, rows in groups.items():
        results = Counter(r["conclusion"] or "active" for r in rows)
        retries = sum(r["run_attempt"] - 1 for r in rows)
        caches = Counter(cache(first(r)) for r in rows)
        print(f"\n{group} ({len(rows)} runs)  {dict(results)}  extra attempts {retries}")
        print(f"Native verification  {dict(caches)}")
        print(f"{'Metric':<24} {'n':>4} {'median':>8} {'p95':>8}")
        for metric, values in sorted(summarize(rows).items()):
            n, median, p95 = stats(values)
            print(f"{metric:<24} {n:4d} {median:8.2f} {p95:8.2f}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--limit", type=int, default=30)
    args = parser.parse_args()
    if not 1 <= args.limit <= 100:
        parser.error("choose a limit between 1 and 100")
    report(recent(args.limit))
