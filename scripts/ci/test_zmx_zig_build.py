#!/usr/bin/env python3
"""Unit tests for the Codeberg fallback in scripts/zmx/zig_build.py."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/zmx"))
from zig_build import PACKAGES  # noqa: E402

PRIMARY = [f"fetch {url}" for url, _, _ in PACKAGES]
MIRROR = [f"fetch git+https://github.com/{repository}#{url.split('#')[1]}" for url, repository, _ in PACKAGES]
FALLBACK = [call for pair in zip(PRIMARY, MIRROR) for call in pair]


def manifest(expected):
    return f'.{{ .url = "git+https://codeberg.org/ziglang/x#abc",\n  .hash = "{expected}",\n }}'


FAKE_ZIG = f"""#!{sys.executable}
import os, sys, time
from pathlib import Path
args = sys.argv[1:]
cache = Path(os.environ['ZIG_GLOBAL_CACHE_DIR'])
if args == ['env']:
    print('.{{\\n    .global_cache_dir = "%s",\\n}}' % cache)
    sys.exit()
with open(os.environ['FAKE_CALLS'], 'a') as log:
    print(*args, file=log)
if args[0] == 'build':
    if 'FAKE_BUILD' in os.environ:
        print(os.environ['FAKE_BUILD'], file=sys.stderr)
        sys.exit(42)
    sys.exit()
if args == ['fetch', '--help']:
    sys.exit()
mode = os.environ.get('FAKE_CODEBERG' if 'codeberg.org' in args[1] else 'FAKE_GITHUB')
if mode == 'stall':
    time.sleep(60)
if mode == 'fail':
    print('error: unable to discover remote git server capabilities: ProtocolError', file=sys.stderr)
    sys.exit(43)
hashes = {({url.split("#")[1]: expected for url, _, expected in PACKAGES})!r}
digest = 'wrong-hash' if mode == 'mismatch' else hashes[args[1].split('#')[1]]
(cache / 'p').mkdir(parents=True, exist_ok=True)
(cache / 'p' / (digest + '.tar.gz')).touch()
print(digest)
"""


class CodebergFallbackTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="graftty-zmx-zig-build-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.source = self.root / "source"
        self.source.mkdir()
        (self.source / "build.zig.zon").write_text(manifest(PACKAGES[0][2]))
        for name, text in (("zig", FAKE_ZIG), ("sleep", "#!/bin/sh\n")):
            (self.root / name).write_text(text)
            (self.root / name).chmod(0o755)
        self.log = self.root / "calls"

    def run_build(self, timeout="10", **modes):
        self.log.write_text("")
        return subprocess.run(
            [sys.executable, "-B", str(ROOT / "scripts/zmx/zig_build.py"), str(self.root / "zig"), "build", "test"],
            cwd=self.source, capture_output=True, text=True, timeout=30,
            env={**os.environ, "PATH": f"{self.root}{os.pathsep}{os.environ['PATH']}",
                 "ZIG_GLOBAL_CACHE_DIR": str(self.root / "cache"), "FAKE_CALLS": str(self.log),
                 "GRAFTTY_ZMX_CODEBERG_TIMEOUT": timeout,
                 **{f"FAKE_{name.upper()}": mode for name, mode in modes.items()}})

    def calls(self):
        """Every call but the compile of Zig's package manager, which must come first."""
        calls = self.log.read_text().splitlines()
        if any(call.startswith("fetch ") for call in calls):
            self.assertEqual(calls.pop(0), "fetch --help")
        return calls

    def test_available_codeberg_does_not_use_the_mirrors(self):
        result = self.run_build()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), PRIMARY + ["build test"])

    def test_failing_codeberg_falls_back_to_github(self):
        result = self.run_build(codeberg="fail")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), FALLBACK + ["build test"])

    def test_stalled_codeberg_falls_back_in_bounded_time(self):
        started = time.monotonic()
        result = self.run_build(timeout="1", codeberg="stall")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), FALLBACK + ["build test"])
        self.assertLess(time.monotonic() - started, 25)

    def test_cached_packages_need_no_download(self):
        self.assertEqual(self.run_build().returncode, 0)
        result = self.run_build(codeberg="fail", github="fail")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), ["build test"])

    def test_compiler_error_keeps_its_status_and_starts_no_fallback(self):
        # Quoting download text in a source diagnostic must not retry either.
        for text in ("src/main.zig:1:1: error: invalid syntax",
                     "src/main.zig:1:1: error: unable to discover remote git server capabilities: ProtocolError"):
            result = self.run_build(build=text)
            self.assertEqual(result.returncode, 42, result.stderr)
            self.assertIn(text, result.stderr)
            self.assertEqual([call for call in self.calls() if "github.com" in call], [])
            self.assertEqual(self.calls().count("build test"), 1)

    def test_hash_mismatch_fails_without_fallback(self):
        result = self.run_build(codeberg="mismatch")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("hash mismatch", result.stderr)
        self.assertEqual(self.calls(), PRIMARY[:1])

    def test_mirror_hash_mismatch_fails(self):
        result = self.run_build(codeberg="fail", github="mismatch")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("hash mismatch", result.stderr)
        self.assertEqual(self.calls(), FALLBACK[:2])

    def test_both_sources_failing_is_bounded_and_keeps_the_status(self):
        result = self.run_build(codeberg="fail", github="fail")
        self.assertEqual(result.returncode, 43, result.stderr)
        self.assertEqual(self.calls(), PRIMARY[:1] + MIRROR[:1] * 3)

    def test_unlisted_codeberg_package_fails_the_build(self):
        package = self.source / "zig-pkg/new-package"
        package.mkdir(parents=True)
        (package / "build.zig.zon").write_text(manifest("other-hash"))
        result = self.run_build()
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("other-hash", result.stderr)


if __name__ == "__main__":
    unittest.main()
