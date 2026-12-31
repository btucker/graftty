#!/usr/bin/env python3
"""Check test selection against inventories, including overlapping suite names."""
from collections import Counter
import importlib.util
import json
import os
import re
import runpy
import select
import signal
import subprocess
import sys
from pathlib import Path
import tempfile
import unittest
from unittest import mock

import test_plan

runner_spec = importlib.util.spec_from_file_location("mac_runner", Path(__file__).with_name("run-macos-tests.py"))
mac_runner = importlib.util.module_from_spec(runner_spec)
runner_spec.loader.exec_module(mac_runner)


class MacRunnerTests(unittest.TestCase):
    def setUp(self):
        # Swift/Foundation can pass a blocked SIGTERM mask to this harness on
        # Linux. Signal fixtures need delivery enabled in their child processes.
        previous_mask = signal.pthread_sigmask(signal.SIG_UNBLOCK, {signal.SIGTERM})
        self.addCleanup(signal.pthread_sigmask, signal.SIG_SETMASK, previous_mask)

    def run_fixture(self, outcome="complete", layout="legacy", split_suites=False):
        popen = subprocess.Popen
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            products = root / ".build/debug"
            if layout != "legacy":
                (root / ".build/out/Products/Debug").mkdir(parents=True)
                products.symlink_to("out/Products/Debug", target_is_directory=True)
            products.mkdir(parents=True, exist_ok=True)
            modules = ["KitTests", "OtherTests"]
            names = ["GrafttyPackageTests"] if layout == "legacy" else modules.copy()
            if layout.startswith("mixed"):
                names.append("GrafttyPackageTests")
            if layout.endswith("missing"):
                names.remove("OtherTests")
            binaries = {}
            for name in names:
                binary = products / f"{name}.xctest/Contents/MacOS/{name}"
                binary.parent.mkdir(parents=True)
                binary.touch()
                binaries[name] = binary.resolve()
            toolchain = root / "toolchain"
            helper = toolchain / "usr/libexec/swift/pm/swiftpm-testing-helper"
            helper.parent.mkdir(parents=True)
            if outcome != "missing-helper":
                helper.touch()
                helper.chmod(0o755)
            platform = root / "MacOSX.platform"
            commands = []
            other_suite = "Separate" if split_suites else "Parent"

            def discover(command, **kwargs):
                if command[:2] == ["swift", "test"]:
                    self.assertIn("list", command)
                    if "--disable-xctest" in command:
                        return "KitTests.Parent/parameterized(_:)\nKitTests.Parent/disabled()\n" + f"OtherTests.{other_suite}/second()\n"
                    return "MacTests.Native/testPass\n"
                if command == ["xcrun", "--find", "swift"]:
                    return str(toolchain / "usr/bin/swift") + "\n"
                if command == ["xcrun", "--sdk", "macosx", "--show-sdk-platform-path"]:
                    return str(platform) + "\n"
                self.fail(f"Unexpected discovery command: {command}")

            def execute(command, **kwargs):
                commands.append(command)
                if str(helper) in command:
                    binary = Path(command[command.index("--test-bundle-path") + 1])
                    self.assertEqual(binary, binaries[binary.name])
                    self.assertNotIn("--no-parallel", command)
                    self.assertEqual(command[command.index("--experimental-maximum-parallelization-width") + 1],
                                     str(mac_runner.PARALLEL_WIDTH))
                    expected_environment = {
                        "DYLD_FRAMEWORK_PATH": ":".join(("caller-frameworks", str(platform / "Developer/Library/Frameworks"),
                                                        str(platform / "Developer/Library/PrivateFrameworks"))),
                        "DYLD_LIBRARY_PATH": ":".join(("caller-libraries", str((root / ".build/debug").resolve()),
                                                      str(platform / "Developer/usr/lib"))),
                    }
                    self.assertEqual(json.loads(command[command.index("--swift-testing-batch") + 1]),
                                     expected_environment)
                    attachments = Path(command[command.index("--attachments-path") + 1])
                    self.assertTrue(attachments.is_relative_to(Path(".ci-results/macos")))
                    (attachments / "native-child.log").write_text("Native child diagnostics\n")
                    if outcome == "streams":
                        # Exercise the actual launcher and its redirected log.
                        probe = root / "runtime-environment.json"
                        code = ("import json,os,pathlib,select; "
                                "poll=select.poll(); poll.register(0,select.POLLIN); "
                                "result={key:os.environ.get(key) for key in "
                                "['DYLD_FRAMEWORK_PATH','DYLD_LIBRARY_PATH']}; "
                                "result['tty']=[os.isatty(fd) for fd in range(3)]; "
                                "result['stdinHangup']=bool(poll.poll(10000)[0][1] & select.POLLHUP); "
                                "pathlib.Path(" + repr(str(probe)) + ").write_text(json.dumps(result))")
                        process = popen([*command[:command.index(str(helper))], sys.executable, "-c", code],
                                        **kwargs)
                        self.assertEqual(process.wait(timeout=15), 0)
                        self.assertEqual(json.loads(probe.read_text()), {
                            **expected_environment, "tty": [False, False, False], "stdinHangup": True})
                    if outcome == "failed":
                        return mock.Mock(poll=mock.Mock(return_value=1))
                    xml = Path(command[command.index("--xunit-output") + 1])
                    cases = []
                    if binary.name in ("GrafttyPackageTests", "KitTests"):
                        cases.extend(['<testcase classname="KitTests.Parent" name="parameterized(_:)"/>',
                                      '<testcase classname="KitTests.Parent" name="disabled()"><skipped/></testcase>'])
                    if binary.name in ("GrafttyPackageTests", "OtherTests"):
                        cases.append(f'<testcase classname="OtherTests.{other_suite}" name="second()"/>')
                    xml.write_text('<testsuites>' if outcome == "truncated" else
                                   '<testsuites><testsuite>' + ''.join(cases) + '</testsuite></testsuites>')
                    return mock.Mock(poll=mock.Mock(return_value=0))
                else:
                    self.assertIn("--disable-swift-testing", command)
                    Path(command[2]).write_text("Test Case '-[MacTests.Native testPass]' passed (0.001 seconds).\n")

            previous = Path.cwd()
            try:
                os.chdir(root)
                with mock.patch.dict(os.environ, {"GRAFTTY_RENDERER_CONTEXT": "-DTEST",
                                                  "DYLD_FRAMEWORK_PATH": "caller-frameworks",
                                                  "DYLD_LIBRARY_PATH": "caller-libraries"}), \
                     mock.patch.object(mac_runner.subprocess, "check_output", side_effect=discover), \
                     mock.patch.object(mac_runner.subprocess, "Popen", side_effect=execute), \
                     mock.patch.object(mac_runner.subprocess, "run", side_effect=execute):
                    mac_runner.main()
                evidence = root / ".ci-results/macos"
                return commands, (evidence / "verified-swift-tests.json").read_text(), \
                    (evidence / "verified-xctests.json").read_text()
            finally:
                os.chdir(previous)

    def test_isolated_suites_run_one_test_at_a_time(self):
        self.assertEqual(mac_runner.parallelism("screen"), ["--no-parallel"])
        self.assertEqual(mac_runner.parallelism(None),
                         ["--experimental-maximum-parallelization-width", str(mac_runner.PARALLEL_WIDTH)])

    def test_pool_drains_before_lanes_and_runs_one_job_per_lane(self):
        lanes = {"a": None, "b": None, "c": None, "screen1": "screen", "screen2": "screen",
                 "native1": "native", "native2": "native"}
        running, polls, overlaps, completed = set(), Counter(), set(), []

        def start(command, **kwargs):
            name, = command
            for other in running:
                self.assertEqual(lanes[name] is None, lanes[other] is None, (name, other))
                self.assertTrue(lanes[name] is None or lanes[name] != lanes[other], (name, other))
                overlaps.add(frozenset((name, other)))
            running.add(name)
            self.assertLessEqual(len(running), 2)
            kwargs["stdout"].write((name + "\n").encode())

            def poll():
                polls[name] += 1
                if polls[name] < (4 if name == "screen1" else 2):
                    return None
                running.remove(name)
                completed.append(name)
                return 0

            return mock.Mock(poll=poll)

        with tempfile.TemporaryDirectory() as directory, mock.patch.object(mac_runner.subprocess, "Popen", start):
            jobs = [mac_runner.SwiftBatch(name, [name], lane) for name, lane in lanes.items()]
            mac_runner.run_batches(jobs, Path(directory), max_workers=2)
            for name in lanes:
                self.assertEqual((Path(directory) / f"{name}.log").read_text(), name + "\n")
        self.assertIn(frozenset(("a", "b")), overlaps)
        self.assertIn(frozenset(("screen1", "native1")), overlaps)
        self.assertIn(frozenset(("screen1", "native2")), overlaps)
        self.assertCountEqual(completed, lanes)

    def test_batch_failure_stops_queue_and_reaps_running_siblings(self):
        failed = mock.Mock(poll=mock.Mock(return_value=7))
        sibling = mock.Mock(poll=mock.Mock(return_value=None))
        with tempfile.TemporaryDirectory() as directory, mock.patch.object(
                mac_runner.subprocess, "Popen", side_effect=[failed, sibling]) as launch:
            jobs = [mac_runner.SwiftBatch(name, [name], None) for name in ("bad", "slow", "pending")]
            with self.assertRaises(subprocess.CalledProcessError) as caught:
                mac_runner.run_batches(jobs, Path(directory), max_workers=2)
        self.assertEqual(caught.exception.returncode, 7)
        self.assertEqual(launch.call_count, 2)
        sibling.terminate.assert_called_once()
        sibling.wait.assert_called_once()

    def test_success_does_not_refill_pool_ahead_of_ready_failure(self):
        ready = [mock.Mock(poll=mock.Mock(return_value=status)) for status in (0, 7)]
        with tempfile.TemporaryDirectory() as directory, mock.patch.object(
                mac_runner.subprocess, "Popen", side_effect=ready) as launch:
            jobs = [mac_runner.SwiftBatch(name, [name], None) for name in ("done", "bad", "pending")]
            with self.assertRaises(subprocess.CalledProcessError):
                mac_runner.run_batches(jobs, Path(directory), max_workers=2)
        self.assertEqual(launch.call_count, 2)

    def test_signal_during_helper_spawn_still_reaps_process_group(self):
        child = mock.Mock(pid=123)

        def spawn(*args, **kwargs):
            signal.raise_signal(signal.SIGTERM)
            return child

        with mock.patch.object(mac_runner.subprocess, "Popen", spawn), mock.patch.object(
                os, "killpg") as kill, self.assertRaises(SystemExit) as exit_status:
            mac_runner.run_swift_testing_batch(["helper"], {})
        self.assertEqual(exit_status.exception.code, 143)
        kill.assert_called_once_with(child.pid, signal.SIGKILL)
        child.wait.assert_called_once()

    def test_sigterm_interrupts_log_replay_and_stops_sibling(self):
        done = mock.Mock(poll=mock.Mock(return_value=0))
        slow = mock.Mock(poll=mock.Mock(return_value=None))
        jobs = [mac_runner.SwiftBatch(name, [name], None) for name in ("done", "slow")]

        def interrupted_write(*args):
            signal.raise_signal(signal.SIGTERM)
            self.fail("Signal did not interrupt the write")

        with tempfile.TemporaryDirectory() as directory, mock.patch.object(
                mac_runner.subprocess, "Popen", side_effect=[done, slow]), mock.patch.object(
                mac_runner.shutil, "copyfileobj", interrupted_write), self.assertRaises(SystemExit):
            mac_runner.run_batches(jobs, Path(directory))
        slow.terminate.assert_called_once()
        slow.wait.assert_called_once()

    def test_runs_swift_batches_without_reloading_the_package_graph(self):
        commands, swift_results, xctest_results = self.run_fixture()
        self.assertEqual(len(commands), 2)
        self.assertIn("KitTests.Parent/disabled()", swift_results)
        self.assertIn("KitTests.Parent/parameterized(_:)", swift_results)
        self.assertIn("MacTests.Native/testPass", xctest_results)

    def test_runs_every_target_product_and_verifies_shared_suite_names_once(self):
        commands, swift_results, xctest_results = self.run_fixture(layout="per-target")
        self.assertEqual(len(commands), 3)
        self.assertEqual(json.loads(swift_results), ["KitTests.Parent/disabled()",
                                                   "KitTests.Parent/parameterized(_:)",
                                                   "OtherTests.Parent/second()"])
        self.assertEqual(json.loads(xctest_results), ["MacTests.Native/testPass"])

    def test_mixed_cached_products_prefer_targets_without_loading_the_aggregate(self):
        commands, _, _ = self.run_fixture(layout="mixed")
        self.assertEqual(len(commands), 3)
        bundles = [command[command.index("--test-bundle-path") + 1]
                   for command in commands if "--test-bundle-path" in command]
        self.assertEqual([Path(bundle).name for bundle in bundles], ["KitTests", "OtherTests"])

    def test_batches_skip_irrelevant_bundles_and_verify_all_modules(self):
        with mock.patch.object(mac_runner, "mac_batches", side_effect=lambda inventory: test_plan.mac_batches(inventory, batch_size=1)):
            commands, swift_results, _ = self.run_fixture(layout="per-target", split_suites=True)
        self.assertEqual(len(commands), 3)
        reports = [Path(command[command.index("--xunit-output") + 1]).name
                   for command in commands if "--xunit-output" in command]
        self.assertEqual(reports, ["swift-1-KitTests.xml", "swift-2-OtherTests.xml"])
        self.assertEqual(json.loads(swift_results), ["KitTests.Parent/disabled()",
                                                   "KitTests.Parent/parameterized(_:)",
                                                   "OtherTests.Separate/second()"])

    def test_missing_target_never_falls_back_to_a_cached_aggregate(self):
        for layout in ("per-target-missing", "mixed-missing"):
            with self.subTest(layout=layout), self.assertRaises(FileNotFoundError):
                self.run_fixture(layout=layout)

    def test_helper_failure_is_not_a_successful_batch(self):
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_fixture("failed")

    def test_incomplete_helper_results_fail_even_after_exit_zero(self):
        with self.assertRaisesRegex(ValueError, "Incomplete Swift test results"):
            self.run_fixture("truncated")

    def test_missing_helper_fails_instead_of_skipping_tests(self):
        with self.assertRaises(FileNotFoundError):
            self.run_fixture("missing-helper")

    @unittest.skipUnless(sys.platform == "darwin", "Requires macOS runtime paths")
    def test_runtime_paths_and_swiftpm_streams_survive_log_redirection(self):
        self.run_fixture("streams")

    def test_batch_streams_raw_output_and_preserves_failure_and_signal_status(self):
        runner = str(Path(mac_runner.__file__).resolve())
        for code, expected_status in [("raise SystemExit(7)", 7),
                                      ("import signal; os.kill(os.getpid(),signal.SIGTERM)", 143)]:
            with self.subTest(code=code):
                result = subprocess.run([sys.executable, runner, "--swift-testing-batch", "{}",
                                         sys.executable, "-c",
                                         "import os; os.write(1,b'out\\xff'); os.write(2,b'err\\xfe'); " + code],
                                        capture_output=True, timeout=10)
                self.assertEqual(result.returncode, expected_status)
                self.assertEqual(result.stdout, b"out\xfferr\xfe")

    def test_terminating_launcher_reaps_its_running_helper(self):
        runner = str(Path(mac_runner.__file__).resolve())
        process = subprocess.Popen([sys.executable, runner, "--swift-testing-batch", "{}",
                                    sys.executable, "-c",
                                    "import os,signal; print(os.getpid(),flush=True); signal.pause()"],
                                   stdout=subprocess.PIPE)
        helper_pid = None
        try:
            self.assertTrue(select.select([process.stdout], [], [], 10)[0], "Helper did not start")
            helper_pid = int(process.stdout.readline())
            process.terminate()
            self.assertEqual(process.wait(timeout=10), 143)
            with self.assertRaises(ProcessLookupError):
                os.kill(helper_pid, 0)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            process.stdout.close()
            if helper_pid is not None:
                try:
                    os.kill(helper_pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass

    def test_batch_deadline_captures_diagnostics_and_reaps_a_stuck_helper(self):
        with tempfile.TemporaryDirectory() as directory:
            evidence = Path(directory) / "sample.txt"
            code = (
                "import importlib.util,pathlib,sys; "
                f"spec=importlib.util.spec_from_file_location('runner',{mac_runner.__file__!r}); "
                "runner=importlib.util.module_from_spec(spec); spec.loader.exec_module(runner); "
                f"runner.capture_timeout_sample=lambda pid,command: pathlib.Path({str(evidence)!r}).write_text(str(pid)); "
                # Report readiness without starting another interpreter inside the 200 ms deadline.
                "sys.exit(runner.run_swift_testing_batch(['/bin/sh','-c','echo ready; exec sleep 60'],"
                "{},timeout_seconds=0.2))"
            )
            result = subprocess.run([sys.executable, "-c", code], capture_output=True, timeout=10,
                                    env={**os.environ, "PYTHONPATH": str(Path(mac_runner.__file__).parent)})
            self.assertEqual(result.returncode, 124, result.stderr)
            self.assertEqual(result.stdout, b"ready\n")
            self.assertIn(b"exceeded", result.stderr)
            helper_pid = int(evidence.read_text())
            with self.assertRaises(ProcessLookupError):
                os.kill(helper_pid, 0)

    def test_full_downstream_log_pipe_cannot_block_the_batch_deadline(self):
        code = (
            "import importlib.util,sys; "
            f"spec=importlib.util.spec_from_file_location('runner',{mac_runner.__file__!r}); "
            "runner=importlib.util.module_from_spec(spec); spec.loader.exec_module(runner); "
            "runner.capture_timeout_sample=lambda pid,command: None; "
            "sys.exit(runner.run_swift_testing_batch([sys.executable,'-c',"
            "\"import os,time; os.write(1,b'x'*(1024*1024)); time.sleep(100)\"],{},timeout_seconds=0.2))"
        )
        process = subprocess.Popen([sys.executable, "-c", code], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   env={**os.environ, "PYTHONPATH": str(Path(mac_runner.__file__).parent)})
        try:
            # Intentionally leave stdout unread until the deadline has ended.
            self.assertEqual(process.wait(timeout=5), 124)
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=5)
            process.stdout.close()
            process.stderr.close()


class MacPlanTests(unittest.TestCase):
    def test_heavy_suites_run_in_dedicated_batches_ahead_of_regular_batches(self):
        tests = [
            "KitTests.AlphaTests/test()",
            "KitTests.LinuxHostPackagingTests/packaging()",
            "MacTests.RendererBuildTests/renderer()",
            "MacTests.ZetaTests/test()",
            "KitTests.DedicatedChromeBackendTests/chrome()",
        ]
        batches = test_plan.mac_batches(tests, batch_size=20)
        self.assertEqual([batch.lane for batch in batches], [None, None, None, None, "screen"])
        self.assertTrue(re.search(batches[0].pattern, "KitTests.LinuxHostPackagingTests/packaging()"))
        self.assertFalse(re.search(batches[0].pattern, "KitTests.AlphaTests/test()"))
        self.assertTrue(re.search(batches[1].pattern, "MacTests.RendererBuildTests/renderer()"))
        self.assertFalse(re.search(batches[1].pattern, "MacTests.ZetaTests/test()"))
        for test in tests:
            self.assertEqual(sum(bool(re.search(batch.pattern, test)) for batch in batches), 1, test)

    def test_shared_mac_resources_get_exclusive_processes(self):
        names = ["FilePreviewWindowTests", "FilePreviewWindowConstraintTests", "DedicatedChromeBackendTests",
                 "MacPagedOutputDeadlockTests", "ZmxNativeHostManagedIntegrationTests", "WebServerAsyncLifecycleTests"]
        ids = [f"MacTests.{name}/test()" for name in names] + ["MacTests.Ordinary/test()"]
        batches = test_plan.mac_batches(ids)
        self.assertEqual({name: batch.lane for name in names for batch in batches if re.search(batch.pattern, f"MacTests.{name}/test()")},
                         dict(zip(names, ["screen", "screen", "screen", "screen", "native", "native"])))
        for batch in batches:
            self.assertEqual(sum(bool(re.search(batch.pattern, test)) for test in ids), 1)

    def test_batches_pack_suites_from_the_same_bundle_together(self):
        tests = ["KitTests.A/test()", "OtherTests.B/test()", "KitTests.C/test()", "OtherTests.D/test()"]
        batches = test_plan.mac_batches(tests, batch_size=2)
        self.assertEqual([batch.modules for batch in batches], [("KitTests",), ("OtherTests",)])
        for batch in batches:
            self.assertEqual([test for test in tests if re.search(batch.pattern, test)],
                             [test for test in tests if test.startswith(batch.modules[0] + ".")])

    def test_isolated_suites_run_without_unrelated_suites(self):
        tests = ["MacTests.VoiceDictationTests/test()", "MacTests.WebAccessSettingsTests/test()",
                 "MacTests.IsolatedSuiteTests/first()",
                 "MacTests.IsolatedSuiteTests/second()"]
        with mock.patch.object(test_plan, "MAC_LANES", {"screen": {"IsolatedSuiteTests"}}):
            patterns = test_plan.mac_filters(tests)
        selected = [[test for test in tests if re.search(pattern, test)] for pattern in patterns]
        self.assertIn(tests[2:], selected)
        self.assertEqual(sorted(test for batch in selected for test in batch), sorted(tests))

    def test_xctest_completions_match_discovery_including_skips(self):
        tests = ["MacTests.Native/testPass", "MacTests.Native/testSkipped"]
        with tempfile.TemporaryDirectory() as directory:
            transcript = Path(directory) / "xctest.log"
            transcript.write_text("Test Case '-[MacTests.Native testPass]' started.\n"
                                  "Test Case '-[MacTests.Native testPass]' passed (0.010 seconds).\n"
                                  "Test Case '-[MacTests.Native testSkipped]' skipped (0.001 seconds).\n")
            self.assertEqual(test_plan.verify_xctest_results(tests, [transcript]), tests)
            for inventory, results in [(tests + ["MacTests.Native/testMissing"], [transcript]),
                                       (tests, [transcript, transcript]), (tests[:1], [transcript])]:
                with self.assertRaises(ValueError):
                    test_plan.verify_xctest_results(inventory, results)

    def test_xctest_started_or_failed_is_not_a_successful_completion(self):
        with tempfile.TemporaryDirectory() as directory:
            transcript = Path(directory) / "xctest.log"
            for status in ["started.", "failed (0.010 seconds)."]:
                transcript.write_text(f"Test Case '-[MacTests.Native testPass]' {status}\n")
                with self.assertRaises(ValueError):
                    test_plan.verify_xctest_results(["MacTests.Native/testPass"], [transcript])

    def test_incomplete_results_identify_the_batch_and_fail(self):
        with tempfile.TemporaryDirectory() as directory:
            result = Path(directory) / "swift-22.xml"
            result.write_text('<?xml version="1.0" encoding="UTF-8"?>\n<testsuites>\n')
            with self.assertRaisesRegex(ValueError, "Incomplete Swift test results.*swift-22.xml"):
                test_plan.verify_swift_results(["MacTests.Sidebar/test()"], [result])

    def test_execution_results_match_discovery_including_disabled_and_nested_tests(self):
        tests = ["KitTests.Parent/Child/nested()", "KitTests.Parent/parameterized(_:)",
                 "KitTests.Parent/backlog()", "KitTests.topLevel()", "OwnershipModelTests.Corpus/run()"]
        with tempfile.TemporaryDirectory() as directory:
            result = Path(directory) / "results.xml"
            result.write_text('''<testsuites><testsuite>
              <testcase classname="KitTests.Parent.Child" name="nested()"/>
              <testcase classname="KitTests.Parent" name="parameterized(_:)"/>
              <testcase classname="KitTests.Parent" name="backlog()"><skipped/></testcase>
              <testcase classname="KitTests" name="topLevel()"/>
            </testsuite></testsuites>''')
            self.assertEqual(test_plan.verify_swift_results(tests, [result]), sorted(tests[:-1]))
            for inventory, results in [(tests + ["KitTests.New/test()"], [result]),
                                       (tests, [result, result]), (tests[:-2], [result])]:
                with self.assertRaises(ValueError):
                    test_plan.verify_swift_results(inventory, results)

    def test_every_discovered_test_matches_exactly_one_batch(self):
        tests = [
            "ProtocolTests.PagedTerminalTests/roundTrip()",
            "MacTests.MacPagedTerminalTests/realTerminal()",
            "KitTests.ZmxAttachEngineTests/attach()",
            "KitTests.PagedZmxAttachEngineTests/history()",
            "KitTests.Parent/Child/nested()",
            "KitTests.Child/standalone()",
            "KitTests.Parent/parent()",
            "OtherTests.Parent/anotherModule()",
            "KitTests.TopLevel()",
            "OwnershipModelTests.OwnershipModelSmoke/corpus()",
        ]
        filters = test_plan.mac_filters(tests, batch_size=2)
        for test in tests:
            for identifier in [test, test.split(".", 1)[1]]:
                matches = sum(bool(re.search(pattern, identifier)) for pattern in filters)
                self.assertEqual(matches, 0 if test.startswith("OwnershipModelTests.") else 1, identifier)

    def test_substrings_are_not_selected(self):
        [pattern] = test_plan.mac_filters(["ProtocolTests.PagedTerminalTests/roundTrip()"])
        self.assertIsNone(re.search(pattern, "MacTests.MacPagedTerminalTests/realTerminal()"))
        self.assertIsNone(re.search(pattern, "PagedTerminalTestsExtra/roundTrip()"))

    def test_empty_or_malformed_discovery_fails(self):
        for tests in [[], ["warning: no tests"], ["OwnershipModelTests.Smoke/corpus()"]]:
            with self.subTest(tests=tests), self.assertRaises(ValueError):
                test_plan.mac_filters(tests)


class IOSRunnerTests(unittest.TestCase):
    def test_cold_start_has_five_minutes_before_simulator_recovery(self):
        runner = Path(__file__).with_name("run-ios-xcodebuild.py")
        command = [sys.executable, "-c", "raise SystemExit(65)"]
        with mock.patch.dict(os.environ):
            os.environ.pop("IOS_XCODEBUILD_STARTUP_TIMEOUT_SECONDS", None)
            with (mock.patch.object(sys, "argv", [str(runner), *command]),
                  mock.patch("select.select", wraps=select.select) as wait_for_output,
                  self.assertRaises(SystemExit) as status):
                runpy.run_path(str(runner), run_name="__main__")

        self.assertEqual(wait_for_output.call_args.args[-1], 300)
        self.assertEqual(status.exception.code, 65)

    def test_shard_script_passes_test_timeouts_and_bounds_stuck_simctl_cleanup(self):
        script = Path(__file__).resolve().parents[1] / "run-ios-test-shard.sh"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / ".derivedData/Build/Products").mkdir(parents=True)
            (root / ".derivedData/Build/Products/GrafttyMobile.xctestrun").write_text("")
            fake_bin = root / "bin"
            fake_bin.mkdir()
            recorded = root / "xcodebuild-args.txt"
            (fake_bin / "xcodebuild").write_text(
                "#!/usr/bin/env bash\n"
                f"printf '%s\\n' \"$@\" > {str(recorded)!r}\n"
                "echo 'Test Suite passed'\n"
            )
            (fake_bin / "xcodebuild").chmod(0o755)
            (fake_bin / "xcrun").write_text(
                "#!/usr/bin/env bash\n"
                "sleep 30\n"
            )
            (fake_bin / "xcrun").chmod(0o755)
            env = {
                **os.environ,
                "PATH": f"{fake_bin}:{os.environ['PATH']}",
                "SHARD_NAME": "browser",
                "SIMULATOR_UDID": "SIM-123",
                "TEST_ARGUMENTS": "-only-testing:GrafttyMobileBrowserTests",
                "IOS_SIMCTL_CLEANUP_TIMEOUT_SECONDS": "0.2",
                "RESULTS_DIRECTORY": str(root / "results"),
            }
            env.pop("IOS_TEST_DEFAULT_TIMEOUT_SECONDS", None)
            env.pop("IOS_TEST_MAX_TIMEOUT_SECONDS", None)
            result = subprocess.run(["bash", str(script)], cwd=root, env=env,
                                    capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            for action in ("shutdown", "delete"):
                self.assertIn(f"simctl {action} timed out after 0.2s for SIM-123", result.stdout)
            args = recorded.read_text().splitlines()
            self.assertIn("-test-timeouts-enabled", args)
            self.assertEqual(args[args.index("-test-timeouts-enabled") + 1], "YES")
            self.assertEqual(args[args.index("-default-test-execution-time-allowance") + 1], "90")
            self.assertEqual(args[args.index("-maximum-test-execution-time-allowance") + 1], "180")
            self.assertIn("-only-testing:GrafttyMobileBrowserTests", args)

    def test_shard_script_short_circuits_destination_failure_and_bounds_stuck_simctl_list(self):
        script = Path(__file__).resolve().parents[1] / "run-ios-test-shard.sh"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / ".derivedData/Build/Products").mkdir(parents=True)
            (root / ".derivedData/Build/Products/GrafttyMobile.xctestrun").write_text("")
            fake_bin = root / "bin"
            fake_bin.mkdir()
            attempts = root / "attempts.txt"
            (fake_bin / "xcodebuild").write_text(
                "#!/usr/bin/env bash\n"
                f"echo x >> {str(attempts)!r}\n"
                f"if [[ $(wc -l < {str(attempts)!r}) -eq 1 ]]; then\n"
                "  echo 'xcodebuild: error: Unable to find a device matching the provided destination specifier:'\n"
                "  exit 70\n"
                "fi\n"
                "echo 'Test Suite passed'\n"
            )
            (fake_bin / "xcodebuild").chmod(0o755)
            simctl_list_calls = root / "simctl-list-calls.txt"
            (fake_bin / "xcrun").write_text(
                "#!/usr/bin/env bash\n"
                "if [[ \"$1\" == --sdk ]]; then echo 27.1; exit 0; fi\n"
                "if [[ \"$1\" == simctl && \"$2\" == list && \"$3\" == runtimes ]]; then\n"
                "  echo '{\"runtimes\":[{\"platform\":\"iOS\",\"version\":\"27.0\",\"identifier\":\"com.apple.CoreSimulator.SimRuntime.iOS-27-0\",\"isAvailable\":true,\"supportedDeviceTypes\":[{\"name\":\"iPhone 17\"}]}]}'\n"
                "  exit 0\n"
                "fi\n"
                "if [[ \"$1\" == simctl && \"$2\" == create ]]; then echo SIM-RETRY; exit 0; fi\n"
                "if [[ \"$1\" == simctl && \"$2\" == list && \"$3\" == devices ]]; then\n"
                f"  echo called >> {str(simctl_list_calls)!r}\n"
                "  sleep 30\n"
                "fi\n"
                "exit 0\n"
            )
            (fake_bin / "xcrun").chmod(0o755)
            env = {
                **os.environ,
                "PATH": f"{fake_bin}:{os.environ['PATH']}",
                "SHARD_NAME": "browser",
                "SIMULATOR_UDID": "SIM-123",
                "TEST_ARGUMENTS": "-only-testing:GrafttyMobileBrowserTests",
                "IOS_SIMCTL_CLEANUP_TIMEOUT_SECONDS": "0.2",
                "RESULTS_DIRECTORY": str(root / "results"),
            }
            result = subprocess.run(["bash", str(script)], cwd=root, env=env,
                                    capture_output=True, text=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(len(attempts.read_text().splitlines()), 2)
            self.assertFalse(simctl_list_calls.exists(), "destination_resolution_failed should short-circuit before simctl list")


class IOSPlanTests(unittest.TestCase):
    def assertBatchesSelectEachTestOnce(self, batches, tests):
        for test in tests:
            selections = []
            for batch in batches:
                matches = any(test == argument.split(":", 1)[1]
                              or test.startswith(argument.split(":", 1)[1] + "/")
                              for argument in batch)
                selections.append(not matches if batch[0].startswith("-skip-testing:") else matches)
            self.assertEqual(sum(selections), 1, test)

    def test_combined_cli_preserves_all_five_processes_and_selects_each_test_once(self):
        result = subprocess.run([sys.executable, "-B", str(Path(test_plan.__file__)), "all"],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        batches = [line.split() for line in result.stdout.splitlines()]
        self.assertEqual(batches, [
            test_plan.ios_arguments("unit"),
            test_plan.ios_arguments("browser"),
        ] + [
            ["-only-testing:" + suite for suite in group]
            for group in test_plan.IOS_INTEGRATION_GROUPS
        ])
        tests = [suite + "/fixture()" for suite in test_plan.IOS_INTEGRATION_SUITES]
        tests += ["GrafttyMobileKitTests/NewSuite/test()",
                  "GrafttyMobileBrowserTests/RootViewTests/test()",
                  "GrafttyMobileBrowserTests/NewBrowserSuite/test()",
                  "GrafttyRemoteClientTests/SSHAuthLoopbackTestsExtra/test()",
                  "GrafttyFutureTests/SomeSuite/test()"]
        self.assertBatchesSelectEachTestOnce(batches, tests)

    def test_shard_clis_partition_every_existing_and_new_suite_once(self):
        batches = []
        for shard in ("unit", "browser", "integration"):
            result = subprocess.run([sys.executable, "-B", str(Path(test_plan.__file__)), shard],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            batches.extend(line.split() for line in result.stdout.splitlines())
        self.assertEqual(len(batches), 5)
        tests = [suite + "/fixture()" for suite in test_plan.IOS_INTEGRATION_SUITES]
        tests += ["GrafttyMobileKitTests/NewSuite/newTest()",
                  "GrafttyMobileBrowserTests/RemoteBrowserButtonTests/nativePreview()",
                  "GrafttyRemoteClientTests/SSHAuthLoopbackTestsExtra/newTest()",
                  "GrafttyFutureTests/SomeSuite/test()"]
        self.assertBatchesSelectEachTestOnce(batches, tests)

    def test_complement_covers_existing_and_new_suites_once(self):
        tests = [suite + "/fixture()" for suite in test_plan.IOS_INTEGRATION_SUITES]
        tests += ["GrafttyMobileKitTests/NewSuite/newTest()",
                  "GrafttyMobileBrowserTests/RemoteBrowserButtonTests/nativePreview()",
                  "GrafttyRemoteClientTests/SSHAuthLoopbackTestsExtra/newTest()"]
        for test in tests:
            self.assertEqual(sum(test_plan.ios_selects(group, test) for group in ("unit", "browser", "integration")), 1)
        self.assertTrue(test_plan.ios_selects("browser", "GrafttyMobileBrowserTests/RemoteBrowserButtonTests/nativePreview()"))
        self.assertTrue(test_plan.ios_selects("unit", tests[-1]))

    def test_arguments_share_the_same_partition(self):
        self.assertEqual(test_plan.ios_arguments("unit"),
                         ["-skip-testing:" + test_plan.IOS_BROWSER_TARGET]
                         + ["-skip-testing:" + suite for suite in test_plan.IOS_INTEGRATION_SUITES])
        self.assertEqual(test_plan.ios_arguments("browser"),
                         ["-only-testing:" + test_plan.IOS_BROWSER_TARGET])
        self.assertEqual(test_plan.ios_arguments("integration"),
                         ["-only-testing:" + suite for suite in test_plan.IOS_INTEGRATION_SUITES])
        with self.assertRaises(ValueError):
            test_plan.ios_arguments("typo")


class SimulatorSourceTests(unittest.TestCase):
    def test_remote_client_simulator_sources_keep_all_ios_and_loopback_tests(self):
        root = Path(__file__).resolve().parents[2]
        project = (root / "Apps/GrafttyMobile/project.yml").read_text()
        match = re.search(r'  GrafttyRemoteClientTests:\n.*?    sources:\n'
                          r'(?:      #[^\n]*\n)*      - path: \.\./\.\./Tests/GrafttyRemoteClientTests\n'
                          r'        includes:\n          - "([^"]+)"\n    settings:', project, re.DOTALL)
        self.assertIsNotNone(match)
        client = root / "Tests/GrafttyRemoteClientTests"
        selected = set(client.glob(match.group(1)))
        self.assertEqual({path.stem for path in selected},
                         {suite.split("/")[1] for suite in test_plan.IOS_INTEGRATION_SUITES
                          if suite.startswith("GrafttyRemoteClientTests/")})
        for path in client.rglob("*.swift"):
            if re.search(r"UIKit|WebKit|WKWebView|os\(iOS\)|targetEnvironment\(simulator\)", path.read_text()):
                self.assertIn(path, selected)


if __name__ == "__main__":
    unittest.main()
