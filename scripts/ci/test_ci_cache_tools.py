#!/usr/bin/env python3
"""Unit tests for CI mtime normalization, rolling cache pruning, and workflow invariants."""
import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]


def load_module(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(filename))
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


normalize_mtimes = load_module("normalize_git_mtimes", "normalize-git-mtimes.py")
prune_caches = load_module("prune_old_caches", "prune-old-caches.py")


class NormalizeGitMtimesTests(unittest.TestCase):
    def test_normalizes_tracked_files_deterministically_and_skips_symlinks(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = {
                "PATH": os.environ["PATH"],
                "HOME": tmp,
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_AUTHOR_NAME": "test",
                "GIT_AUTHOR_EMAIL": "test@example.invalid",
                "GIT_COMMITTER_NAME": "test",
                "GIT_COMMITTER_EMAIL": "test@example.invalid",
            }

            def git(*args):
                subprocess.run(["git", *args], cwd=root, env=env, check=True, stdout=subprocess.DEVNULL)

            git("init", "-q")
            a = root / "Sources/A.swift"
            b = root / "Sources/B.swift"
            a.parent.mkdir(parents=True)
            a.write_text("let a = 1\n")
            b.write_text("let b = 1\n")
            link = root / "Sources/link.swift"
            link.symlink_to("A.swift")
            untracked = root / "untracked.txt"
            untracked.write_text("keep my mtime\n")
            os.utime(untracked, (1_800_000_000, 1_800_000_000))

            git("add", "Sources/A.swift", "Sources/B.swift", "Sources/link.swift")
            git("commit", "-qm", "initial")

            count = normalize_mtimes.normalize_repo(root)
            self.assertEqual(count, 2)
            a_mtime_1 = a.stat().st_mtime
            b_mtime_1 = b.stat().st_mtime
            self.assertGreaterEqual(a_mtime_1, normalize_mtimes.EPOCH_START)
            self.assertLess(a_mtime_1, normalize_mtimes.EPOCH_START + normalize_mtimes.EPOCH_SPAN)
            self.assertEqual(a_mtime_1, int(a_mtime_1))
            self.assertEqual(int(untracked.stat().st_mtime), 1_800_000_000)

            # Verify safe.directory is passed so root-in-Docker CI containers
            # never hit git's dubious-ownership error on host-owned checkouts.
            with mock.patch.object(
                normalize_mtimes.subprocess, "check_output", wraps=normalize_mtimes.subprocess.check_output
            ) as check_output:
                normalize_mtimes.normalize_repo(root)
            command = check_output.call_args.args[0]
            self.assertIn(f"safe.directory={root.resolve()}", command)

            # Touching files to NOW and re-normalizing restores identical timestamps.
            os.utime(a, None)
            os.utime(b, None)
            normalize_mtimes.normalize_repo(root)
            self.assertEqual(a.stat().st_mtime, a_mtime_1)
            self.assertEqual(b.stat().st_mtime, b_mtime_1)

            # Editing B changes B's timestamp while keeping A unchanged.
            b.write_text("let b = 2\n")
            git("add", "Sources/B.swift")
            git("commit", "-qm", "edit B")
            normalize_mtimes.normalize_repo(root)
            self.assertEqual(a.stat().st_mtime, a_mtime_1)
            self.assertNotEqual(b.stat().st_mtime, b_mtime_1)


class PruneOldCachesTests(unittest.TestCase):
    def test_select_stale_caches_keeps_newest_and_respects_ref_and_prefix(self):
        caches = [
            {"id": 1, "ref": "refs/heads/main", "key": "macos-build-v4-aaa", "created_at": "2026-12-18T10:00:00Z"},
            {"id": 2, "ref": "refs/heads/main", "key": "macos-build-v4-bbb", "created_at": "2026-12-18T12:00:00Z"},
            {"id": 3, "ref": "refs/heads/main", "key": "macos-build-v4-ccc", "created_at": "2026-12-18T11:00:00Z"},
            {"id": 4, "ref": "refs/pull/1/merge", "key": "macos-build-v4-ddd", "created_at": "2026-12-18T09:00:00Z"},
            {"id": 5, "ref": "refs/heads/main", "key": "native-archive-v1-eee", "created_at": "2026-12-18T08:00:00Z"},
        ]
        stale = prune_caches.select_stale_caches(caches, ref="refs/heads/main", prefix="macos-build-v4-", keep_latest=1)
        self.assertEqual([c["id"] for c in stale], [3, 1])

        stale_zero = prune_caches.select_stale_caches(caches, ref="refs/heads/main", prefix="macos-build-v4-", keep_latest=0)
        self.assertEqual([c["id"] for c in stale_zero], [2, 3, 1])

        stale_pin = prune_caches.select_stale_caches(
            caches, ref="refs/heads/main", prefix="macos-build-v4-", keep_latest=1, keep_key="macos-build-v4-ccc"
        )
        self.assertEqual([c["id"] for c in stale_pin], [2, 1])

    def test_prune_paginates_and_deletes_only_stale_entries(self):
        pages = [
            {
                "total_count": 3,
                "actions_caches": [
                    {"id": 10, "ref": "refs/heads/main", "key": "linux-build-v2-x86_64-old1", "created_at": "2026-12-18T01:00:00Z"},
                    {"id": 11, "ref": "refs/heads/main", "key": "linux-build-v2-x86_64-new", "created_at": "2026-12-18T03:00:00Z"},
                ],
            },
            {
                "total_count": 3,
                "actions_caches": [
                    {"id": 12, "ref": "refs/heads/main", "key": "linux-build-v2-x86_64-old2", "created_at": "2026-12-18T02:00:00Z"},
                ],
            },
        ]
        deleted = []

        def fake_request(repo, path, token, *, method="GET"):
            self.assertEqual(repo, "btucker/graftty")
            self.assertEqual(token, "tok")
            if method == "GET":
                page = int(path.split("page=")[-1])
                return pages[page - 1]
            self.assertEqual(method, "DELETE")
            deleted.append(path)
            return None

        with mock.patch.object(prune_caches, "api_request", side_effect=fake_request):
            count = prune_caches.prune(
                "btucker/graftty",
                "tok",
                ref="refs/heads/main",
                prefix="linux-build-v2-x86_64-",
                keep_latest=1,
            )
        self.assertEqual(count, 2)
        self.assertEqual(deleted, ["caches/12", "caches/10"])


class WorkflowSpeedupInvariantsTests(unittest.TestCase):
    def test_workflows_wire_license_check_mtime_normalization_local_ios_cache_and_pruning(self):
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        linux = (ROOT / ".github/workflows/linux.yml").read_text()

        verify_specs = ci.split("  verify-specs:\n")[1].split("  native-deps-check:\n")[0]
        self.assertIn("deps/ghostty/tests/check-licenses.sh", verify_specs)
        self.assertIn("scripts/ci/test_ci_cache_tools.py", verify_specs)

        mac = ci.split("  macos-build-and-test:\n")[1].split("  ios-test-shards:\n")[0]
        self.assertIn("scripts/ci/normalize-git-mtimes.py", mac)

        ios = ci.split("  ios-test-shards:\n")[1].split("  ios-build-and-test:\n")[0]
        self.assertIn("id: ios-dirs", ios)
        self.assertIn("steps.ios-dirs.outputs.local-cache != 'true'", ios)
        self.assertIn("DERIVED_DATA_DIR: ${{ steps.ios-dirs.outputs.derived-data-dir }}", ios)
        self.assertIn("scripts/ci/normalize-git-mtimes.py", ios)

        prune = ci.split("  prune-main-caches:\n")[1]
        self.assertIn("github.ref == 'refs/heads/main'", prune)
        self.assertIn("actions: write", prune)
        self.assertIn("scripts/ci/prune-old-caches.py", prune)

        # Keep linux.yml permissions read-only so release.yml can continue calling it.
        self.assertIn("scripts/ci/normalize-git-mtimes.py", linux)
        self.assertNotIn("actions: write", linux)

    def test_ios_shard_runner_respects_custom_derived_data_dir(self):
        script = ROOT / "scripts/run-ios-test-shard.sh"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            custom_dd = root / "local-derived-data"
            (custom_dd / "Build/Products").mkdir(parents=True)
            xctestrun = custom_dd / "Build/Products/GrafttyMobile.xctestrun"
            xctestrun.write_text("")
            fake_bin = root / "bin"
            fake_bin.mkdir()
            recorded = root / "xcodebuild-args.txt"
            (fake_bin / "xcodebuild").write_text(
                "#!/usr/bin/env bash\n"
                f"printf '%s\\n' \"$@\" > {str(recorded)!r}\n"
                "echo 'Test Suite passed'\n"
            )
            (fake_bin / "xcodebuild").chmod(0o755)
            (fake_bin / "xcrun").write_text("#!/usr/bin/env bash\nexit 0\n")
            (fake_bin / "xcrun").chmod(0o755)
            env = {
                **os.environ,
                "PATH": f"{fake_bin}:{os.environ['PATH']}",
                "SHARD_NAME": "all",
                "SIMULATOR_UDID": "SIM-LOCAL",
                "TEST_ARGUMENTS": "-only-testing:GrafttyMobileBrowserTests",
                "DERIVED_DATA_DIR": str(custom_dd),
                "RESULTS_DIRECTORY": str(root / "results"),
            }
            result = subprocess.run(["bash", str(script)], cwd=root, env=env, capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            args = recorded.read_text().splitlines()
            self.assertEqual(args[args.index("-xctestrun") + 1], str(xctestrun))


if __name__ == "__main__":
    unittest.main()
