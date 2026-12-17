#!/usr/bin/env python3
"""Best-effort cleanup of one CI simulator, even when CoreSimulator stalls."""

import os
import subprocess
import sys


def delete_simulator(udid, timeout):
    for action in ("shutdown", "delete"):
        try:
            subprocess.run(
                ["xcrun", "simctl", action, udid],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=timeout,
            )
        except subprocess.TimeoutExpired:
            print(f"::warning::simctl {action} timed out after {timeout}s for {udid}", flush=True)


if __name__ == "__main__":
    delete_simulator(sys.argv[1], int(os.environ.get("IOS_SIMCTL_CLEANUP_TIMEOUT_SECONDS", "60")))
