"""Give a main push time to populate the native cache, never authorize a hit."""
import json
import os
import subprocess
import time


# Before main's Ubuntu lookup runs there is no keyed job yet. Compare the
# merge tree to its base for that case only. test_native_wait checks this
# list against build-native-deps.sh, whose own bytes are part of the v1 key.
INPUTS = (
    "scripts/ci/build-native-deps.sh", "deps", "scripts/deps", "scripts/build-tailcat-framework",
    "scripts/zmx", "scripts/test_zmx_compatibility.py", "Prototypes/Tailcat/UPSTREAM_COMMIT",
    "Sources/GhosttyKit", "Sources/GhosttyTerminal",
)


def api(path):
    return json.loads(subprocess.check_output(
        ["gh", "api", f"repos/btucker/graftty/actions/{path}"], timeout=15,
    ))


def producer(key, matching_base):
    # Main runs are already serialized by CI's per-ref concurrency group.
    # Re-list to notice replaced pending runs, including runs with no jobs.
    runs = api("workflows/ci.yml/runs?branch=main&event=push&per_page=20")
    pending = None
    for run in runs["workflow_runs"]:
        if run["event"] != "push" or run["head_branch"] != "main" or run["status"] == "completed":
            continue
        jobs = api(f"runs/{run['id']}/jobs?per_page=100")["jobs"]
        native = next((j for j in jobs if j["name"].startswith("native-deps (")), None)
        if native:
            # Includes the actual release tag, even if it changed after queueing.
            if native["name"] == f"native-deps ({key})":
                # Recheck immediately on completion, even if another matching
                # push is pending behind the rest of this workflow.
                return None if native["status"] == "completed" else (run["id"], native["status"])
            continue

        if run["head_sha"] != matching_base:
            continue
        # No keyed job yet, or main is still running the previous workflow.
        # A matching tree is only a reason to wait. Never consume its outputs.
        legacy = next((j for j in jobs if j["name"] == "native-deps"), None)
        if legacy:
            return None if legacy["status"] == "completed" else (run["id"], legacy["status"])
        check = next((j for j in jobs if j["name"] == "native-deps-check"), None)
        if not check or check["conclusion"] in (None, "success"):
            pending = (run["id"], "pending-inputs")
    return pending


def wait(key, matching_base, consumer_id):
    """Return a retry delay for the caller to use if the cache still misses."""
    retry_delay = None
    # Don't spend a full build budget behind a queued workflow. A running
    # producer gets the observed compile + gates, including time already spent.
    start = time.monotonic()
    while (elapsed := time.monotonic() - start) < 75 * 60:
        try:
            current = producer(key, matching_base)
        except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError):
            print("Main run lookup unavailable. Rechecking the cache.")
            return retry_delay
        if not current:
            return retry_delay
        run_id, status = current
        remaining = (75 if status == "in_progress" else 15) * 60 - elapsed
        if remaining <= 0:
            break
        # The release tag can differ even if the merge tree matches.
        # Stagger only after observing a matching producer job.
        if status != "pending-inputs":
            retry_delay = 1 + consumer_id % 600
        print(f"Waiting for main CI run {run_id} for {key} ({int(remaining)}s left)", flush=True)
        time.sleep(min(90, remaining))
    print("Main wait expired. Rechecking the cache.")
    return retry_delay


if __name__ == "__main__":
    base = os.environ["BASE_SHA"]
    same = subprocess.run(["git", "diff", "--quiet", base, "HEAD", "--", *INPUTS]).returncode == 0
    delay = wait(os.environ["NATIVE_KEY"], base if same else None, int(os.environ["GITHUB_RUN_ID"]))
    if delay is not None:
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            print(f"retry-delay={delay}", file=output)
