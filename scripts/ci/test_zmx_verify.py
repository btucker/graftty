#!/usr/bin/env python3
"""Unit tests for scripts/zmx/verify.sh Zig cache sharing and fetch retries."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/zmx"))
from zig_build import PACKAGES  # noqa: E402


class ZmxVerifyTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="graftty-zmx-verify-test-")
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name)
        (self.repo / "scripts/zmx").mkdir(parents=True)
        (self.repo / ".deps/zmx").mkdir(parents=True)
        shutil.copy(ROOT / "scripts/zmx/verify.sh", self.repo / "scripts/zmx/verify.sh")
        shutil.copy(ROOT / "scripts/zmx/zig_build.py", self.repo / "scripts/zmx/zig_build.py")
        (self.repo / "scripts/zmx/UPSTREAM_COMMIT").write_text("a" * 40 + "\n")
        (self.repo / "scripts/zmx/graftty.patch").write_text("")
        (self.repo / "scripts/zmx/paging.patch").write_text("")
        (self.repo / "scripts/zmx/compatibility_test.py").write_text("import sys\nsys.exit(0)\n")
        (self.repo / "scripts/test_zmx_compatibility.py").write_text("import sys\nsys.exit(0)\n")
        legacy_bytes = b"legacy-zmx-fixture"
        (self.repo / "scripts/zmx/LEGACY_GRAFTTY_COMMIT").write_text("b" * 40 + "\n")
        (self.repo / "scripts/zmx/LEGACY_ZMX_SHA256").write_text(hashlib.sha256(legacy_bytes).hexdigest() + "\n")
        (self.repo / ".deps/zmx/zmx").write_bytes(b"candidate-zmx-fixture")
        (self.repo / ".deps/zmx/VERSION").write_text("1.0.2-test\n")
        self.previous = self.repo / "previous-zmx"
        self.previous.write_bytes(b"previous-zmx-fixture")

        self.cache_dir = self.repo / "deps-cache"
        self.cache_dir.mkdir()
        self.tools = self.repo / "tools"
        self.tools.mkdir()
        self.calls = self.repo / "zig-calls.log"
        self.zig_cache_log = self.repo / "zig-global-cache.log"

        self._write_tool(
            self.repo / "scripts/deps",
            f"""import sys
cmd = sys.argv[1]
if cmd == 'prepare':
    sys.exit(0)
if cmd == 'cache-dir':
    print({str(self.cache_dir)!r})
elif cmd == 'key':
    print('k' * 64)
elif cmd == 'zig':
    print({str(self.tools / 'zig')!r})
""",
        )
        self._write_tool(
            self.tools / "git",
            f"""import sys
from pathlib import Path
args = sys.argv[1:]
if args and args[0] == 'init':
    Path(args[-1]).mkdir(parents=True, exist_ok=True)
    (Path(args[-1]) / 'build.zig.zon').write_text('.version = "1.0.2",\\n')
    sys.exit(0)
if 'cat-file' in args:
    sys.exit(0)
if 'show' in args:
    sys.stdout.buffer.write({legacy_bytes!r})
    sys.exit(0)
sys.exit(0)
""",
        )
        # The Codeberg packages are cached; test_zmx_zig_build.py covers fetching them.
        packages = self.repo / "zig-packages/p"
        packages.mkdir(parents=True)
        for _, _, expected in PACKAGES:
            (packages / f"{expected}.tar.gz").touch()
        self._write_tool(self.tools / "sleep", "pass\n")
        self._write_tool(
            self.tools / "zig",
            f"""import os, sys
from pathlib import Path
args = sys.argv[1:]
if args == ['env']:
    print('.global_cache_dir = "{packages.parent}",')
if args[:2] == ['fmt', '--check']:
    sys.exit(0)
if args[:2] == ['build', 'test']:
    Path({str(self.zig_cache_log)!r}).write_text(os.environ.get('ZIG_GLOBAL_CACHE_DIR', ''))
    calls = Path({str(self.calls)!r})
    previous = calls.read_text().splitlines() if calls.exists() else []
    with calls.open('a') as handle:
        handle.write('test\\n')
    mode = os.environ['GRAFTTY_TEST_VERIFY_MODE']
    if mode == 'transient-git' and not previous:
        print(
            'zig-pkg/translate_c-2.0.2/build.zig.zon:12:20: error: unable to discover remote git server capabilities: ProtocolError',
            file=sys.stderr,
        )
        sys.exit(43)
    if mode == 'permanent-git':
        print(
            'zig-pkg/translate_c-2.0.2/build.zig.zon:12:20: error: unable to discover remote git server capabilities: ProtocolError',
            file=sys.stderr,
        )
        sys.exit(43)
    if mode == 'test-failure':
        print('1/1 example.test...FAIL', file=sys.stderr)
        sys.exit(42)
    sys.exit(0)
""",
        )

    def _write_tool(self, path: Path, source: str):
        path.write_text(f"#!{sys.executable}\n" + source)
        path.chmod(0o755)

    def run_verify(self, mode: str):
        env = {
            **os.environ,
            "PATH": str(self.tools) + os.pathsep + os.environ["PATH"],
            "GRAFTTY_TEST_VERIFY_MODE": mode,
        }
        env.pop("ZIG_GLOBAL_CACHE_DIR", None)
        return subprocess.run(
            ["bash", str(self.repo / "scripts/zmx/verify.sh"), "--previous", str(self.previous)],
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )

    def test_shares_deps_zig_global_cache_and_retries_transient_git_fetch(self):
        result = self.run_verify("transient-git")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.zig_cache_log.read_text(), str(self.cache_dir / "zig-global"))
        self.assertEqual(self.calls.read_text().splitlines(), ["test", "test"])

    def test_permanent_fetch_error_is_bounded_and_preserves_exit_code(self):
        result = self.run_verify("permanent-git")
        self.assertEqual(result.returncode, 43, result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["test", "test", "test"])

    def test_unit_test_failure_is_not_retried(self):
        result = self.run_verify("test-failure")
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["test"])


if __name__ == "__main__":
    unittest.main()
