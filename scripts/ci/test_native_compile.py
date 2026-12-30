"""A compile hit never confers verification."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
KEY = ROOT / "scripts/ci/native-compile-key.sh"


class CompileReuseTests(unittest.TestCase):
    def test_gate_changes_reuse_compilation_but_binary_inputs_do_not(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = dict(PATH=os.environ["PATH"], HOME=tmp, GIT_CONFIG_NOSYSTEM="1",
                       GIT_AUTHOR_NAME="test", GIT_AUTHOR_EMAIL="test@example.invalid",
                       GIT_COMMITTER_NAME="test", GIT_COMMITTER_EMAIL="test@example.invalid")

            def git(*args):
                subprocess.run(["git", *args], cwd=root, env=env, check=True)

            def change(filename):
                path = root / filename
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("test")
                git("add", filename)
                git("commit", "-qm", "fixture")
                return subprocess.check_output(["bash", KEY], cwd=root, env=env)

            git("init", "-q")
            previous = change("deps/go/VERSION")
            for gate in ("deps/README.md", "deps/ghostty/tests/probe.c",
                         "scripts/zmx/compatibility_test.py", "scripts/test_zmx_compatibility.py",
                         "Sources/GhosttyKit/file.swift", "scripts/zmx/verify.sh",
                         "scripts/zmx/zig_build.py"):
                self.assertEqual(change(gate), previous)
            for binary in ("deps/ghostty/support/compat.c", "scripts/zmx/build.sh", "scripts/zmx/UPSTREAM_COMMIT",
                           "scripts/zmx/GRAFTTY_REVISION", "scripts/zmx/graftty.patch",
                           "scripts/zmx/paging.patch", "deps/ssh/patch", "deps/zig/VERSION",
                           "scripts/ci/build-native-deps.sh", "scripts/build-tailcat-framework",
                           "Prototypes/Tailcat/UPSTREAM_COMMIT", "scripts/deps"):
                current = change(binary)
                self.assertNotEqual(current, previous, binary)
                previous = current

    def test_only_main_seeds_and_both_gates_guard_verified_saves(self):
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        build = ci.split("  native-deps:\n")[1].split("  macos-build-and-test:\n")[0]
        seed = build.split("Save compiled inputs")[1].split("      - name:")[0]
        self.assertIn("github.ref == 'refs/heads/main'", seed)
        self.assertIn("github.event_name == 'push'", seed)
        self.assertIn("github.event.pull_request.head.repo.full_name == github.repository", build)
        self.assertIn("github.run_attempt == 1", build)
        packaging = build.split("      - name: Package .deps")[1].split("      - name:")[0]
        self.assertIn("steps.stage-compiled.outcome != 'success'", packaging)
        self.assertLess(build.index("restore-native-deps.sh"), build.index("build-native-deps.sh build"))
        for gate in ("test-ghostty", "test-zmx"):
            self.assertLess(build.index(gate), build.index("Save verified native archive"))
            block = next(b for b in build.split("      - name:") if gate in b)
            self.assertIn("if: steps.recheck.outputs.cache-hit != 'true'\n", block)
        self.assertNotIn("compile-key", build.split("Save verified native archive")[1])


if __name__ == "__main__":
    unittest.main()
