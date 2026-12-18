#!/usr/bin/env python3
"""Bound xcodebuild startup and simulator launch without timing out running tests."""

import os
import select
import signal
import subprocess
import sys
import time


# Either test framework can run first. Leave any reported error to xcodebuild
# so a slow failure report cannot turn into a simulator retry.
LAUNCH_COMPLETE = (b"Test Suite '", b"Test Case '", b"Test run started",
                   b"Testing started", b"error:", b"** TEST ")


def run(command, startup_timeout, launch_timeout):
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          start_new_session=True) as process:
        try:
            output = process.stdout.fileno()
            if not select.select([output], [], [], startup_timeout)[0]:
                print(f"::warning::xcodebuild startup timed out: no output within {startup_timeout} seconds",
                      flush=True)
                return 124

            # The banner and result path can arrive long before CoreSimulator
            # launches the test process. More setup chatter must not reset this clock.
            deadline = time.monotonic() + launch_timeout
            tail = b""
            while chunk := os.read(output, 65536):
                sys.stdout.buffer.write(chunk)
                sys.stdout.buffer.flush()
                if deadline is None:
                    continue
                data = tail + chunk
                if any(marker in data for marker in LAUNCH_COMPLETE):
                    deadline = None
                    continue
                tail = data[-64:]  # A marker may straddle two reads.
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not select.select([output], [], [], remaining)[0]:
                    print(f"::warning::xcodebuild startup timed out: no tests started within {launch_timeout} seconds",
                          flush=True)
                    return 124
            status = process.wait()
            return status if status >= 0 else 128 - status
        finally:
            if process.returncode is None:
                # A descendant that inherited the pipe can also stall startup.
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass


if __name__ == "__main__":
    # On hosted runners the cold unit batch can take nearly three minutes
    # to emit its first line even when it completes successfully.
    timeout = int(os.environ.get("IOS_XCODEBUILD_STARTUP_TIMEOUT_SECONDS", "300"))
    launch_timeout = int(os.environ.get("IOS_XCODEBUILD_TEST_START_TIMEOUT_SECONDS", "600"))
    sys.exit(run(sys.argv[1:], timeout, launch_timeout))
