#!/usr/bin/env python3
"""Best-effort cleanup of one CI simulator, even when CoreSimulator stalls."""

import os
import signal
import subprocess
import sys


def delete_simulator(udid, timeout):
    for action in ("shutdown", "delete"):
        try:
            process = subprocess.Popen(
                ["xcrun", "simctl", action, udid],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True,
            )
        except OSError as error:
            print(f"::warning::Could not start simctl {action}: {error}", flush=True)
            continue
        with process:
            try:
                process.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                # Kill helpers too, without touching any other simulator's processes.
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                print(f"::warning::simctl {action} timed out after {timeout:g}s for {udid}", flush=True)


if __name__ == "__main__":
    delete_simulator(sys.argv[1], float(os.environ.get("IOS_SIMCTL_CLEANUP_TIMEOUT_SECONDS", "30")))
