import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


PREFLIGHT = Path(__file__).with_name("preflight.sh").resolve()


class PreflightTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.env = dict(PATH=str(self.root), HOME=str(self.root))
        for tool in ("dirname", "mkdir"):
            (self.root / tool).symlink_to(shutil.which(tool))
        for tool in ("git", "curl", "tar", "gzip", "awk", "flock", "sha256sum",
                     "sed", "find", "grep", "swiftc", "swift-test"):
            self.stub(tool, 'echo called > "$HOME/unexpected"; exit 1')
        self.host("x86_64")

    def stub(self, name, body):
        path = self.root / name
        path.write_text("#!/bin/sh\n" + body + "\n")
        path.chmod(0o755)

    def host(self, arch):
        self.stub("uname", f'if [ "$1" = -s ]; then echo Linux; else echo {arch}; fi')

    def check(self, status):
        before = set(self.root.iterdir())
        result = subprocess.run([PREFLIGHT], cwd=self.root, env=self.env,
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, status, result.stdout + result.stderr)
        self.assertEqual(set(self.root.iterdir()), before)
        return result.stdout

    def test_missing_tools(self):
        output = self.check(1)
        self.assertIn("missing: swift", output)
        self.assertIn("missing: clang", output)
        self.assertNotIn("scripts/swiftpm test", output)

    def test_arm_with_custom_compiler(self):
        self.host("aarch64")
        self.env["CC"] = "gcc -m64"
        self.stub("gcc", 'test "$1" = -m64')
        self.stub("swift", "echo 'Swift version 6.2'")
        self.assertIn("scripts/swiftpm test", self.check(0))

    def test_old_swift_and_missing_headers(self):
        self.stub("swift", "echo 'Swift version 6.1'")
        self.stub("clang", "exit 1")
        output = self.check(1)
        self.assertIn("Swift 6.2", output)
        self.assertIn("zlib", output)

    def test_dependency_utilities(self):
        (self.root / "sed").unlink()
        self.assertIn("missing: sed", self.check(1))

    def test_missing_custom_compiler(self):
        self.env["CC"] = str(self.root / "missing-compiler")
        output = self.check(1)
        self.assertIn("CC", output)
        self.assertNotIn(str(self.root), output)

    def test_unsupported_host(self):
        self.host("unsupported")
        self.assertIn("unsupported", self.check(1))


if __name__ == "__main__":
    unittest.main()
