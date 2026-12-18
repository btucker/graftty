"""Exercise the native CI handoff without contacting GitHub or running a Mac build."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import threading
import unittest
from unittest.mock import patch

import native_wait


ROOT = Path(__file__).resolve().parents[2]
KEY = "native-archive-v1-ARM64-d717ab79" + "a" * 56
OTHER = KEY.replace("d717ab79", "ea562b88")
MAIN = dict(id=50191955744, head_sha="a" * 40, event="push", head_branch="main", status="pending")


def job(key, status="in_progress", conclusion=None):
    return dict(name=f"native-deps ({key})", status=status, conclusion=conclusion)


class NativeWaitTests(unittest.TestCase):
    def setUp(self):
        self.api = unittest.mock.Mock()
        self.sleep = unittest.mock.Mock()

    def wait(self, key=KEY, same_tree=True):
        with patch("builtins.print"), patch.object(native_wait, "api", self.api), patch("time.sleep", self.sleep):
            return native_wait.wait(key, MAIN["head_sha"] if same_tree else None, 123)

    def concurrent_misses(self, conclusion):
        run_ids = [50200433640, 50200570515, 50202336986, 50203900289, 50198632689]
        # Each barrier releases only once all five consumers have observed
        # the same snapshot, including the period before main's lookup.
        states = iter([[], [job(KEY, "queued")], [job(KEY)], [job(KEY, "completed", conclusion)]])
        jobs = next(states)

        def publish():
            nonlocal jobs
            jobs = next(states)

        barrier = threading.Barrier(5, action=publish, timeout=5)
        self.api.side_effect = lambda path: ({"jobs": jobs} if "/jobs" in path else {"workflow_runs": [MAIN]})
        with patch("builtins.print"), patch.object(native_wait, "api", self.api), \
                patch("time.sleep", side_effect=lambda _: barrier.wait()) as sleep, ThreadPoolExecutor(5) as pool:
            calls = [pool.submit(native_wait.wait, KEY, MAIN["head_sha"], i) for i in run_ids]
            delays = [call.result() for call in calls]
        self.assertEqual(sleep.call_count, 15)
        return delays

    def test_five_independent_misses_follow_one_queued_main_producer(self):
        self.concurrent_misses("success")

    def test_failed_main_spreads_five_misses_before_a_final_lookup(self):
        # Reproduce the 0.5 compatibility failure in 50191955744. No PR
        # produced an archive visible to its siblings.
        delays = self.concurrent_misses("failure")
        self.assertEqual(len(set(delays)), 5)
        self.assertTrue(all(0 < delay <= 600 for delay in delays))

    def test_pending_main_does_not_mask_finished_producer(self):
        pending = dict(MAIN, id=2)
        active = dict(MAIN, head_sha="b" * 40, status="in_progress")
        runs = {"workflow_runs": [pending, active]}
        self.api.side_effect = [runs, {"jobs": []}, {"jobs": [job(KEY)]},
                                runs, {"jobs": []}, {"jobs": [job(KEY, "completed", "success")]}]
        self.wait()
        self.assertEqual(self.api.call_count, 6)
        self.sleep.assert_called_once()

    def test_preexisting_main_build_without_key_in_name(self):
        self.api.side_effect = [{"workflow_runs": [MAIN]}, {"jobs": [dict(name="native-deps", status="queued")]},
                                {"workflow_runs": []}]
        self.wait()
        self.sleep.assert_called_once()

    def test_different_inputs_or_release_do_not_wait(self):
        for jobs in ([], [job(KEY)]):
            self.api.side_effect = [{"workflow_runs": [MAIN]}, {"jobs": jobs}]
            self.assertIsNone(self.wait(OTHER, same_tree=False))
        self.api.side_effect = [{"workflow_runs": [MAIN]}, {"jobs": [job(OTHER)]}]
        self.wait()
        self.sleep.assert_not_called()

    def test_matching_producer_on_another_main_commit(self):
        self.api.side_effect = [{"workflow_runs": [MAIN]}, {"jobs": [job(KEY)]},
                                {"workflow_runs": []}]
        self.wait(same_tree=False)
        self.sleep.assert_called_once()

    def test_provisional_match_with_different_key_does_not_stagger(self):
        runs = {"workflow_runs": [MAIN]}
        self.api.side_effect = [runs, {"jobs": []}, runs, {"jobs": [job(OTHER)]}]
        self.assertIsNone(self.wait())
        self.sleep.assert_called_once()

    def test_no_pr_producers_or_completed_runs(self):
        self.api.return_value = {"workflow_runs": [dict(MAIN, event="pull_request"),
                                                   dict(MAIN, head_branch="feature"),
                                                   dict(MAIN, status="completed")]}
        self.wait()
        self.sleep.assert_not_called()
        self.api.assert_called_once()

    def test_failure_cancellation_or_skipped_producer_stops_wait(self):
        for result in ("failure", "cancelled", "skipped", "timed_out"):
            self.api.side_effect = [{"workflow_runs": [MAIN]}, {"jobs": [job(KEY, "completed", result)]}]
            self.wait()
        self.sleep.assert_not_called()

    def test_queue_wait_is_shorter_than_a_running_build(self):
        for status, limit in (("queued", 15), ("in_progress", 75)):
            self.api.side_effect = lambda path: ({"jobs": [job(KEY, status)]} if "/jobs" in path
                                                 else {"workflow_runs": [MAIN]})
            with patch("time.monotonic", side_effect=[0, 0, limit * 60, 160 * 60]):
                self.wait()
            self.sleep.assert_called_once()
            self.sleep.reset_mock()

    def test_poll_budget_and_api_errors(self):
        self.api.side_effect = lambda path: ({"jobs": [job(KEY)]} if "/jobs" in path
                                             else {"workflow_runs": [MAIN]})
        with patch("time.monotonic", side_effect=[0, 0, 99999]):
            self.wait()
        self.sleep.assert_called_once()
        for error in (subprocess.TimeoutExpired("gh", 10), ValueError(), KeyError(), OSError()):
            self.api.side_effect = error
            self.wait()
        self.sleep.assert_called_once()

    def test_queued_run_comparison_tracks_the_real_archive_inputs(self):
        # Keep the existing v1 key and test against the actual shell driver.
        self.assertNotIn("Sources/GhosttyKit", native_wait.INPUTS)
        self.assertNotIn("Sources/GhosttyTerminal", native_wait.INPUTS)
        with tempfile.TemporaryDirectory() as tmp:
            gh = Path(tmp) / "gh"
            gh.write_text(
                '#!/bin/sh\n'
                'if [ "$1" = release ] && [ "$2" = list ]; then echo "$FAKE_TAG"; exit 0; fi\n'
                'if [ "$1" = release ] && [ "$2" = download ] && [ -n "$FAKE_RECORD" ]; then printf "%s" "$FAKE_RECORD"; exit 0; fi\n'
                'exit 1\n'
            )
            gh.chmod(0o755)
            # The Linux inputs command pins the producer's Xcode path, which
            # may not exist when this fixture uses Apple's /usr/bin/git.
            git = Path(tmp) / "git"
            git.write_text('#!/bin/sh\nunset DEVELOPER_DIR\nPATH="$REAL_PATH" exec git "$@"\n')
            git.chmod(0o755)
            tree = subprocess.check_output(["git", "ls-tree", "HEAD", "--", *native_wait.INPUTS], cwd=ROOT)

            def run_inputs(tag, record=""):
                output = Path(tmp) / f"outputs-{tag}-{len(record)}"
                output.unlink(missing_ok=True)
                env = dict(os.environ, REAL_PATH=os.environ["PATH"], PATH=tmp + ":" + os.environ["PATH"],
                           GITHUB_OUTPUT=str(output), FAKE_TAG=tag, FAKE_RECORD=record)
                subprocess.run(["scripts/ci/build-native-deps.sh", "inputs"], env=env, cwd=ROOT, check=True)
                return output.read_text()

            # Without native-deps-record.json, fall back to the release tag.
            fallback_out = run_inputs("v0.9.8")
            fallback_digest = hashlib.sha256(b"v0.9.8\n" + tree).hexdigest()
            self.assertIn(f"key=native-archive-v1-ARM64-{fallback_digest}\n", fallback_out)
            self.assertIn("tag=v0.9.8\n", fallback_out)

            # With native-deps-record.json, different tags shipping the same zmx.key share one cache key.
            zmx_key = "3" * 64
            record = '{"zmx":{"key":"' + zmx_key + '"}}'
            alpha1 = run_inputs("v0.9.9-alpha.1", record)
            alpha2 = run_inputs("v0.9.9-alpha.2", record)
            keyed_digest = hashlib.sha256(f"{zmx_key}\n".encode() + tree).hexdigest()
            self.assertIn(f"key=native-archive-v1-ARM64-{keyed_digest}\n", alpha1)
            self.assertIn(f"key=native-archive-v1-ARM64-{keyed_digest}\n", alpha2)
            self.assertIn("tag=v0.9.9-alpha.1\n", alpha1)
            self.assertIn("tag=v0.9.9-alpha.2\n", alpha2)

            # A release shipping a new zmx.key invalidates the archive key.
            bumped = run_inputs("v0.9.9-alpha.3", '{"zmx":{"key":"' + "4" * 64 + '"}}')
            self.assertNotIn(keyed_digest, bumped)

    def test_restore_publishes_only_a_complete_current_archive(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "native.tar"
            deps = root / "source"
            env = dict(os.environ, GRAFTTY_DEPS_CACHE=tmp)
            script = ROOT / "scripts/ci/restore-native-deps.sh"

            def restore():
                return subprocess.run(["bash", script, archive], cwd=root, env=env,
                                      stderr=subprocess.PIPE).returncode

            def package():
                with tarfile.open(archive, "w") as tar:
                    tar.add(deps, arcname=".")

            self.assertNotEqual(restore(), 0)
            archive.write_bytes(b"corrupt")
            self.assertNotEqual(restore(), 0)
            for name in ("GhosttyKit.xcframework/Info.plist", "Tailcat.xcframework/Info.plist",
                         "swift-nio-ssh/Package.swift", "zmx/zmx"):
                path = deps / name
                path.parent.mkdir(parents=True)
                path.write_text("fixture")
                path.chmod(0o755)
            package()
            self.assertNotEqual(restore(), 0)
            for component in ("ssh", "ghostty", "zmx"):
                key = subprocess.check_output([ROOT / "scripts/deps", "key", component],
                                              text=True, env=env).strip()
                suffix = " ios,macos" if component == "ghostty" else ""
                (deps / f"{component}.key").write_text(key + suffix)
            (deps / "tailcat.key").write_text("b" * 64 + " ios,macos")
            package()
            self.assertNotEqual(restore(), 0)  # Plists and keys without libraries.
            for variant in ("macos-arm64_x86_64", "ios-arm64", "ios-arm64_x86_64-simulator"):
                for framework, library in (("GhosttyKit", "libghostty.a"), ("Tailcat", "libTailcat.a")):
                    path = deps / f"{framework}.xcframework" / variant / library
                    path.parent.mkdir()
                    path.write_text("fixture")
            package()
            archive.rename(root / "good.tar")
            (deps / "zmx.key").write_text("stale")
            package()
            self.assertNotEqual(restore(), 0)
            self.assertFalse((root / ".deps").exists())
            (root / "good.tar").replace(archive)
            self.assertEqual(restore(), 0)
            self.assertTrue((root / ".deps/zmx/zmx").exists())

    def test_workflow_only_accepts_exact_hits_and_gates_every_build_step(self):
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        check, build = ci.split("  native-deps-check:\n")[1].split("  macos-build-and-test:\n")[0].split("  native-deps:\n")
        self.assertIn("runs-on: ubuntu-latest", check)
        self.assertIn("github.event.pull_request.head.repo.full_name == github.repository", check)
        self.assertIn("steps.lookup.outputs.cache-hit != 'true'", check)
        self.assertLess(check.index("id: lookup"), check.index("native_wait.py"))
        self.assertLess(check.index("native_wait.py"), check.index("id: recheck"))
        self.assertIn("steps.recheck.outputs.cache-hit == 'true'", check)
        self.assertIn("needs.native-deps-check.outputs.cache-hit != 'true'", build)
        self.assertNotIn("concurrency:", check + build)
        self.assertIn("native-deps ({0})", build)
        self.assertIn("runs-on: macos-26", build)
        self.assertNotIn("native_wait.py", build)
        verified = build.split("      - name: Package .deps")[1]
        self.assertIn("if: steps.recheck.outputs.cache-hit != 'true'", verified)
        self.assertIn("actions/cache/save@v4", verified)
        for step in ("fetch-zmx", "actions/setup-go@", "build-native-deps.sh build",
                     "test-ghostty", "test-zmx", "Save verified native archive"):
            block = next(b for b in build.split("      - name:") if step in b)
            self.assertIn("if: steps.recheck.outputs.cache-hit != 'true'", block)
        self.assertLess(build.index("test-zmx"), build.index("Save verified native archive"))
        self.assertIn("steps.recheck.outputs.cache-hit != 'true'", check)
        self.assertIn("steps.retry.outputs.cache-hit == 'true'", check)
        self.assertLess(check.index("id: recheck"), check.index('sleep "$DELAY"'))
        self.assertLess(check.index('sleep "$DELAY"'), check.index("id: retry"))
        self.assertEqual((check + build).count("lookup-only: true"), 2)
        self.assertEqual((check + build).count("enableCrossOsArchive: true"), 4)
        self.assertEqual(check.count("with: *native-lookup"), 2)
        self.assertNotIn("restore-keys:", check + build)


if __name__ == "__main__":
    unittest.main()
