#!/usr/bin/env python3
"""Run disjoint Swift Testing batches and target-qualified XCTest processes."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import select
import shutil
import signal
import subprocess
import sys
import time
from typing import NamedTuple

from test_plan import mac_batches, verify_swift_results, verify_xctest_results


def swift_testing_runners(test_ids):
    """Use the installed SwiftPM runner without reloading the graph per batch.

    CI already built these products in its dedicated directory. Keep discovery
    through SwiftPM and retain its macOS runtime library search paths.
    """
    products = Path(".build/debug").resolve(strict=True)
    modules = sorted({identifier.split(".", 1)[0] for identifier in test_ids
                      if not identifier.startswith("OwnershipModelTests.")})
    aggregate = "GrafttyPackageTests"
    # The Swift build engine emits a bundle per target. Prefer those products
    # over any cached aggregate, and require every discovered module's bundle.
    per_target = any(bundle.stem != aggregate for bundle in products.glob("*.xctest"))
    names = {module: module for module in modules} if per_target else {None: aggregate}
    binaries = {module: (products / f"{name}.xctest/Contents/MacOS/{name}").resolve(strict=True)
                for module, name in names.items()}
    swift = Path(subprocess.check_output(["xcrun", "--find", "swift"], text=True).strip())
    helper = swift.parent.parent / "libexec/swift/pm/swiftpm-testing-helper"
    if not helper.is_file() or not os.access(helper, os.X_OK):
        raise FileNotFoundError(f"SwiftPM test helper is unavailable: {helper}")
    platform = Path(subprocess.check_output(
        ["xcrun", "--sdk", "macosx", "--show-sdk-platform-path"], text=True).strip())
    environment = {}
    for key, paths in (("DYLD_FRAMEWORK_PATH", (platform / "Developer/Library/Frameworks",
                                               platform / "Developer/Library/PrivateFrameworks")),
                       ("DYLD_LIBRARY_PATH", (products, platform / "Developer/usr/lib"))):
        value = ":".join(filter(None, (os.environ.get(key), *(str(path) for path in paths))))
        environment[key] = value
    # Set DYLD_* in the launcher immediately before starting the helper.
    # The helper always gets SwiftPM's closed stdin pipe and captured output.
    return {module: [sys.executable, str(Path(__file__).resolve()), "--swift-testing-batch", json.dumps(environment),
                     str(helper), "--test-bundle-path", str(binary), "--testing-library", "swift-testing"]
            for module, binary in binaries.items()}


def capture_timeout_sample(pid, command):
    """Keep native stacks beside the batch's other uploaded diagnostics."""
    directory = Path(".ci-results/macos")
    if "--attachments-path" in command:
        directory = Path(command[command.index("--attachments-path") + 1])
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f"runner-timeout-{pid}.sample.txt"
    try:
        subprocess.run(["/usr/bin/sample", str(pid), "1", "1", "-file", str(path)],
                       stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT, timeout=10, check=True)
    except (OSError, subprocess.SubprocessError) as error:
        if not path.exists():
            path.write_text(f"Could not sample timed-out helper: {error}\n")


def terminate(signum, _frame):
    raise SystemExit(128 + signum)


@contextmanager
def termination_handler(handler):
    previous = {sig: signal.signal(sig, handler) for sig in (signal.SIGTERM, signal.SIGINT)}
    try:
        yield
    finally:
        for sig, original in previous.items():
            signal.signal(sig, original)


@contextmanager
def registering_child():
    """Defer cancellation until Popen's result is available to the reaper."""
    pending = []

    def defer(signum, _frame):
        pending.append(signum)

    with termination_handler(defer):
        yield
    if pending:
        raise SystemExit(128 + pending[0])


@termination_handler(terminate)
def run_swift_testing_batch(command, environment, *, timeout_seconds=180):
    """Bound native hangs independently of Swift's cooperative test deadlines."""
    process = None
    completed = False
    output_fd = sys.stdout.fileno()
    output_was_blocking = os.get_blocking(output_fd)
    try:
        with registering_child():
            process = subprocess.Popen(command, env={**os.environ, **environment},
                                       stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                       start_new_session=True)
            process.stdin.close()
        os.set_blocking(output_fd, False)
        deadline = time.monotonic() + timeout_seconds
        pending = b""
        ended = False
        while pending or not ended:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise subprocess.TimeoutExpired(command, timeout_seconds)
            readable, writable, _ = select.select(
                [process.stdout] if not pending and not ended else [],
                [output_fd] if pending else [], [], remaining)
            if writable:
                try:
                    pending = pending[os.write(output_fd, pending):]
                except BlockingIOError:
                    pass
            if readable:
                pending = os.read(process.stdout.fileno(), 65536)
                ended = not pending
        status = process.wait(timeout=max(0, deadline - time.monotonic()))
        completed = status == 0
        return status if status >= 0 else 128 - status
    except subprocess.TimeoutExpired:
        # stderr may share the same full pipe as stdout. Diagnostics must not
        # wait behind a blocked logger before sampling and killing the helper.
        error_fd = sys.stderr.fileno()
        error_was_blocking = os.get_blocking(error_fd)
        try:
            os.set_blocking(error_fd, False)
            os.write(error_fd, f"Swift test batch exceeded {timeout_seconds}s; capturing native stacks before termination\n".encode())
        except OSError:
            pass
        finally:
            os.set_blocking(error_fd, error_was_blocking)
        capture_timeout_sample(process.pid, command)
        return 124
    finally:
        with termination_handler(signal.SIG_IGN):
            if process is not None:
                # A failed helper may leave children even after closing stdout.
                if not completed:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                process.wait()
                process.stdout.close()
            os.set_blocking(output_fd, output_was_blocking)


# Most slow tests wait on timers, windows or child processes. Overlapping a few
# of them hides that waiting. Without a limit Swift Testing starts every test
# at once, and tests that check short deadlines fail for want of a core.
PARALLEL_WIDTH = 4


def parallelism(lane):
    if lane:
        return ["--no-parallel"]
    return ["--experimental-maximum-parallelization-width", str(PARALLEL_WIDTH)]


# TEMPORARY. Popped so nested runs of the planner tests do not inherit it.
KEEP_GOING = os.environ.pop("GRAFTTY_CI_KEEP_GOING", None) == "1"


class SwiftBatch(NamedTuple):
    name: str
    command: list[str]
    lane: str | None


def stop_batches(running):
    # Each launcher's SIGTERM handler kills its own helper process group.
    with termination_handler(signal.SIG_IGN):
        for process in running:
            process.terminate()
        for process in running:
            process.wait()
        running.clear()


@termination_handler(terminate)
def run_batches(jobs, evidence, max_workers=4):
    """Supervise launchers directly so cancellation reaches every helper."""
    running = {}
    waiting = list(jobs)

    def next_job():
        active = {job.lane for job in running.values()}
        for job in waiting:
            if job.lane is None:
                return job if not active - {None} else None
            if None not in active and job.lane not in active:
                return job
        return None

    try:
        while waiting or running:
            while len(running) < max_workers and (job := next_job()):
                waiting.remove(job)
                print(f"Starting {job.name} ({len(jobs) - len(waiting)}/{len(jobs)})", flush=True)
                with (evidence / f"{job.name}.log").open("wb") as log, registering_child():
                    process = subprocess.Popen(job.command, stdin=subprocess.DEVNULL,
                                               stdout=log, stderr=subprocess.STDOUT)
                    running[process] = job

            finished = [(process, status) for process in running if (status := process.poll()) is not None]
            if not finished:
                time.sleep(0.05)
            for process, status in finished:
                job = running.pop(process)
                if status and not KEEP_GOING:
                    stop_batches(running)
                print(f"::group::Swift Testing {job.name} (exit {status})", flush=True)
                with (evidence / f"{job.name}.log").open("rb") as log:
                    shutil.copyfileobj(log, sys.stdout.buffer)
                print("\n::endgroup::", flush=True)
                if status and not KEEP_GOING:
                    raise subprocess.CalledProcessError(status, job.command)
    finally:
        stop_batches(running)


def main():
    swift = ["swift", "test", "-Xcc", os.environ["GRAFTTY_RENDERER_CONTEXT"], "--skip-build"]
    inventory = subprocess.check_output(
        ["swift", "test", "list", "-Xcc", os.environ["GRAFTTY_RENDERER_CONTEXT"],
         "--skip-build", "--disable-xctest"], text=True).splitlines()
    inventory = [line.strip() for line in inventory if line.strip()]
    batches = mac_batches(inventory)
    xctest_inventory = subprocess.check_output(
        ["swift", "test", "list", "-Xcc", os.environ["GRAFTTY_RENDERER_CONTEXT"],
         "--skip-build", "--disable-swift-testing"], text=True).splitlines()
    xctest_inventory = [line.strip() for line in xctest_inventory if line.strip()]
    targets = sorted({identifier.split(".", 1)[0] for identifier in xctest_inventory
                      if not identifier.startswith("OwnershipModelTests.")})
    evidence = Path(".ci-results/macos")
    evidence.mkdir(parents=True, exist_ok=True)
    (evidence / "test-plan.json").write_text(json.dumps(
        {"discoveredSwiftTests": inventory, "swiftFilters": [batch.pattern for batch in batches],
         "discoveredXCTests": xctest_inventory, "xctestTargets": targets}, indent=2) + "\n")
    testing_runners = swift_testing_runners(inventory)
    result_paths = []
    jobs = []
    for index, batch in enumerate(batches, 1):
        for module in (batch.modules if None not in testing_runners else [None]):
            name = f"swift-{index}" + (f"-{module}" if module is not None else "")
            result = evidence / f"{name}.xml"
            result.unlink(missing_ok=True)
            attachments = evidence / "attachments" / name
            attachments.mkdir(parents=True, exist_ok=True)
            command = [*testing_runners[module], *parallelism(batch.lane), "--filter", batch.pattern,
                       "--attachments-path", str(attachments), "--xunit-output", str(result)]
            jobs.append(SwiftBatch(name, command, batch.lane))
            result_paths.append(result)
    run_batches(jobs, evidence)
    verified = verify_swift_results(inventory, result_paths)
    (evidence / "verified-swift-tests.json").write_text(json.dumps(verified, indent=2) + "\n")
    with open(os.devnull) as stdin:
        # SwiftPM starts one process per target. Select them all in one command:
        # each "swift test" spends about 10 seconds loading the package first.
        transcript = evidence / "xctest.log"
        print(f"::group::XCTest {' '.join(targets)}", flush=True)
        subprocess.run(["/usr/bin/script", "-q", str(transcript), *swift, "--disable-swift-testing",
                        "--filter", "^(" + "|".join(map(re.escape, targets)) + r")\."],
                       stdin=stdin, check=True)
        print("::endgroup::", flush=True)
        verified_xctests = verify_xctest_results(xctest_inventory, [transcript])
        (evidence / "verified-xctests.json").write_text(json.dumps(verified_xctests, indent=2) + "\n")


if __name__ == "__main__":
    if sys.argv[1:2] == ["--swift-testing-batch"]:
        sys.exit(run_swift_testing_batch(sys.argv[3:], json.loads(sys.argv[2])))
    main()
