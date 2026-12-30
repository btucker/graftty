#!/usr/bin/env python3
"""Exercise installer paths, service arguments, upgrades, and library selection."""
import importlib.util
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT.parent / "zmx"))
from zig_build import PACKAGES  # noqa: E402

def reset_fixture_signals():
    """Swift Testing may ignore/block signals; simulate a normal SSH shell."""
    signals = {signal.SIGTERM, signal.SIGINT, signal.SIGHUP}
    for value in signals:
        signal.signal(value, signal.SIG_DFL)
    signal.pthread_sigmask(signal.SIG_UNBLOCK, signals)

def write_flock(path):
    """Use the same flock primitive for portable macOS/Linux shell tests."""
    path.write_text(f"#!{sys.executable}\n" + """
import fcntl, subprocess, sys
args = sys.argv[1:]
unlock = args[0] == '-u'
if unlock: args.pop(0)
if args[0].isdigit():
    fcntl.flock(int(args[0]), fcntl.LOCK_UN if unlock else fcntl.LOCK_EX)
else:
    with open(args[0], 'a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        sys.exit(subprocess.call(args[1:], pass_fds=(lock.fileno(),)))
""")
    path.chmod(0o755)

def write_timeout(path):
    """Bound fixture commands without requiring GNU coreutils on macOS."""
    path.write_text(f"#!{sys.executable}\n" + """
import subprocess, sys
# Support the invocation used by install.sh; the fake host has no descendants.
assert sys.argv[1] == '--kill-after=1', sys.argv
try:
    sys.exit(subprocess.run(sys.argv[3:], timeout=float(sys.argv[2])).returncode)
except subprocess.TimeoutExpired:
    sys.exit(124)
""")
    path.chmod(0o755)

class PackagingBuildTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="graftty-package-build-")
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name)
        scripts = self.repo / "scripts/linux"
        scripts.mkdir(parents=True)
        for name in ("package.sh", "launcher.sh", "install.sh"):
            shutil.copy(ROOT / name, scripts / name)
        shutil.copy(ROOT.parent / "swiftpm", self.repo / "scripts/swiftpm")
        (self.repo / "scripts/zmx").mkdir()
        (self.repo / "scripts/zmx/UPSTREAM_COMMIT").write_text("fixture\n")
        (self.repo / "LICENSE").write_text("fixture\n")
        for resource in ("ghostty", "terminfo"):
            (self.repo / "Sources/GrafttyKit/GhosttyResources" / resource).mkdir(parents=True)
        self.tools = self.repo / "tools"
        self.tools.mkdir()
        self.cache = self.repo / "shared cache"
        self.env = {**os.environ, "PATH": str(self.tools) + os.pathsep + os.environ["PATH"],
                    "CI": "false", "GRAFTTY_SWIFTPM_SHARED_DIR": str(self.cache),
                    "GRAFTTY_TEST_REPO": str(self.repo)}

        self.env.pop("GRAFTTY_LINUX_BUILD_CONFIG", None)
        self.env.pop("GRAFTTY_LINUX_BUILD_JOBS", None)

        def executable(path, body):
            path.write_text(body)
            path.chmod(0o755)

        python = f"#!{sys.executable}\n"
        executable(self.tools / "uname", "#!/bin/sh\nif [ \"$1\" = -s ]; then echo Linux; else echo x86_64; fi\n")
        executable(self.tools / "git", '#!/bin/sh\nprintf "%s\\n" "$GRAFTTY_TEST_REPO"\n')
        write_flock(self.tools / "flock")
        executable(self.tools / "swift", python + """
from pathlib import Path
import sys
args = sys.argv[1:]
config = args[args.index('-c') + 1]
with Path('swift.log').open('a') as log:
    print(*args, file=log)
build = (Path(args[args.index('--scratch-path') + 1]) if '--scratch-path' in args else Path('.build')) / config
build.mkdir(parents=True, exist_ok=True)
if '--show-bin-path' in args:
    print(build)
else:
    if not (Path(__import__('os').environ['GRAFTTY_TEST_REPO']) / '.deps/tailcat-linux/libtailcat.a').exists():
        sys.exit('Tailcat was not prepared before the build')
    binary = build / args[args.index('--product') + 1]
    binary.write_text('#!/bin/sh\\n# expected worktree\\nexit 0\\n')
    binary.chmod(0o755)
    resource = build / 'Graftty_GrafttyKit.resources'
    resource.mkdir(exist_ok=True)
    (resource / 'marker').write_text('expected worktree')
""")
        executable(scripts / "build-zmx.sh", '#!/bin/sh\nprintf \'#!/bin/sh\\nexit 0\\n\' > "$2"\nchmod 755 "$2"\n')
        # The runner links Tailcat, so packaging prepares it before any build.
        executable(self.repo / "scripts/deps", '#!/bin/sh\nprintf "%s\\n" "$*" >> "$GRAFTTY_TEST_REPO/deps.log"\n'
                   'mkdir -p "$GRAFTTY_TEST_REPO/.deps/tailcat-linux"\n: > "$GRAFTTY_TEST_REPO/.deps/tailcat-linux/libtailcat.a"\n')
        (scripts / "bundle-libraries.py").write_text("from pathlib import Path\nimport sys\n(Path(sys.argv[1]) / 'libswiftCore.so').touch()\n")
        # At the first artifact copy, impersonate another worktree build. It
        # can overwrite the shared products only when packaging lost its lock.
        native_install = shutil.which("install")
        executable(self.tools / "install", python + f"""
import fcntl, os, subprocess, sys
from pathlib import Path
cache = Path(os.environ['GRAFTTY_SWIFTPM_SHARED_DIR'])
if os.environ['CI'] == 'true':
    os.execv({native_install!r}, sys.argv)
with open(cache / 'build.lock', 'a') as lock:
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        pass
    else:
        build = cache / 'build/release'
        for name in ('graftty-runner', 'graftty-cli'):
            (build / name).write_text('#!/bin/sh\\n# other worktree\\nexit 0\\n')
        (build / 'Graftty_GrafttyKit.resources/marker').write_text('other worktree')
sys.exit(subprocess.call([{native_install!r}] + sys.argv[1:]))
""")
        executable(self.tools / "sha256sum", python + "import hashlib, sys\nfrom pathlib import Path\np = Path(sys.argv[1])\nprint(hashlib.sha256(p.read_bytes()).hexdigest() + '  ' + str(p))\n")

    def test_shared_build_is_locked_until_artifacts_are_copied(self):
        result = subprocess.run(["bash", str(self.repo / "scripts/linux/package.sh"), "test"],
                                env=self.env, text=True, capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        archive = self.repo / "dist/graftty-linux-test-x86_64.tar.gz"
        with tarfile.open(archive) as bundle:
            for name in ("libexec/graftty-runner", "libexec/graftty-cli", "libexec/Graftty_GrafttyKit.resources/marker"):
                self.assertIn(b"expected worktree", bundle.extractfile("./" + name).read(), name)

    def test_package_prepares_ssh_and_tailcat(self):
        result = subprocess.run(["bash", str(self.repo / "scripts/linux/package.sh"), "test"],
                                cwd=self.repo, env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        prepared = (self.repo / "deps.log").read_text().splitlines()
        self.assertIn("prepare ssh", prepared)
        self.assertIn("prepare tailcat", prepared)

    def test_ci_package_uses_release_by_default_and_matches_test_flags_in_debug(self):
        fixtures = ["Graftty_GrafttyKitTests.resources", "Graftty_GrafttyProtocolTests.bundle"]
        for name in fixtures:
            (self.repo / ".build/debug" / name).mkdir(parents=True)
        for config in ("release", "debug"):
            with self.subTest(config=config):
                env = {**self.env, "CI": "true"}
                if config == "debug":
                    env["GRAFTTY_LINUX_BUILD_CONFIG"] = "debug"
                log = self.repo / "swift.log"
                log.write_text("")
                result = subprocess.run(["bash", str(self.repo / "scripts/linux/package.sh"), "test"],
                                        env=env, text=True, capture_output=True, timeout=20)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                with tarfile.open(self.repo / "dist/graftty-linux-test-x86_64.tar.gz") as bundle:
                    self.assertIn("./libexec/Graftty_GrafttyKit.resources/marker", bundle.getnames())
                    for name in fixtures:
                        self.assertNotIn("./libexec/" + name, bundle.getnames())
                flags = "-Xswiftc -no-toolchain-stdlib-rpath " if config == "release" else ""
                self.assertEqual(log.read_text().splitlines(), [
                    f"build --jobs 4 -c {config} {flags}{action}"
                    for action in ("--product graftty-runner", "--product graftty-cli", "--show-bin-path")
                ])

    def test_invalid_build_config_fails_before_swift(self):
        result = subprocess.run(["bash", str(self.repo / "scripts/linux/package.sh"), "test"],
                                env={**self.env, "CI": "true", "GRAFTTY_LINUX_BUILD_CONFIG": "typo"},
                                text=True, capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 64)
        self.assertFalse((self.repo / "swift.log").exists())

    def test_ci_packages_the_tested_zmx_without_rebuilding(self):
        zmx = self.repo / "tested zmx"
        zmx.write_text("#!/bin/sh\n# tested by CI\nexit 0\n")
        zmx.chmod(0o755)
        (self.repo / "scripts/linux/build-zmx.sh").write_text("#!/bin/sh\nexit 42\n")
        result = subprocess.run(["bash", str(self.repo / "scripts/linux/package.sh"), "test"],
                                env={**self.env, "CI": "true", "GRAFTTY_LINUX_ZMX": str(zmx)},
                                text=True, capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        with tarfile.open(self.repo / "dist/graftty-linux-test-x86_64.tar.gz") as bundle:
            self.assertEqual(bundle.extractfile("./bin/zmx").read(), zmx.read_bytes())

    def test_legacy_launcher_runs_the_runner(self):
        result = subprocess.run(["bash", str(self.repo / "scripts/linux/package.sh"), "test"],
                                env=self.env, text=True, capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        unpacked = self.repo / "unpacked"
        with tarfile.open(self.repo / "dist/graftty-linux-test-x86_64.tar.gz") as bundle:
            bundle.extractall(unpacked, filter="tar")
        root = unpacked
        self.assertFalse((root / "libexec/graftty-host").exists())
        runner = root / "libexec/graftty-runner"
        runner.write_text('#!/bin/sh\necho "runner $*"\n')
        runner.chmod(0o755)
        for launcher in ("graftty-runner", "graftty-host"):
            ran = subprocess.run([str(root / "bin" / launcher), "--help"], text=True, capture_output=True, timeout=10)
            self.assertEqual(ran.returncode, 0, ran.stderr)
            self.assertEqual(ran.stdout.strip(), "runner --help", launcher)
        # Symlinked launcher (standalone ~/.local/bin install) must also resolve the bundle.
        symlink_dir = self.repo / "local-bin"
        symlink_dir.mkdir()
        link = symlink_dir / "graftty-runner"
        link.symlink_to(root / "bin/graftty-runner")
        ran = subprocess.run([str(link), "--help"], text=True, capture_output=True, timeout=10)
        self.assertEqual(ran.returncode, 0, ran.stderr)
        self.assertEqual(ran.stdout.strip(), "runner --help")

    def test_deduplicates_ghostty_resources_and_drops_mac_web_assets(self):
        # Update the fake swift stub to emit duplicate ghostty/terminfo + Web Resources.
        swift_stub = self.tools / "swift"
        swift_stub.write_text(swift_stub.read_text() + """
    for sub in ('ghostty', 'terminfo', 'Resources'):
        (resource / sub).mkdir(exist_ok=True)
        (resource / sub / 'probe').write_text('fixture')
""")
        result = subprocess.run(["bash", str(self.repo / "scripts/linux/package.sh"), "test"],
                                env=self.env, text=True, capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        unpacked = self.repo / "unpacked-dedup"
        with tarfile.open(self.repo / "dist/graftty-linux-test-x86_64.tar.gz") as bundle:
            bundle.extractall(unpacked, filter="tar")
        kit_res = unpacked / "libexec/Graftty_GrafttyKit.resources"
        self.assertFalse((kit_res / "Resources").exists())
        for shared in ("ghostty", "terminfo"):
            self.assertTrue((kit_res / shared).is_symlink(), shared)
            self.assertEqual(os.readlink(kit_res / shared), f"../../share/{shared}")

    def test_relative_shared_cache_is_rejected(self):
        self.env["GRAFTTY_SWIFTPM_SHARED_DIR"] = "relative-cache"
        result = subprocess.run(["bash", str(self.repo / "scripts/linux/package.sh"), "test"],
                                env=self.env, text=True, capture_output=True, timeout=20)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("absolute", result.stderr)
        self.assertFalse((self.repo / "relative-cache").exists())

class ZmxRevisionPinTests(unittest.TestCase):
    def test_build_scripts_do_not_hardcode_the_revision(self):
        for script in (ROOT / "build-zmx.sh", ROOT.parent / "zmx/build.sh"):
            self.assertIsNone(re.search(r"graftty[0-9]", script.read_text()), script)

class ZmxBuildTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="graftty-zmx-build-")
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name)
        scripts = self.repo / "scripts/linux"
        scripts.mkdir(parents=True)
        shutil.copy(ROOT / "build-zmx.sh", scripts / "build-zmx.sh")
        pins = self.repo / "scripts/zmx"
        pins.mkdir()
        zig_pin = self.repo / "deps/zig"
        zig_pin.mkdir(parents=True)
        shutil.copy(ROOT.parent.parent / "deps/zig/VERSION", zig_pin / "VERSION")
        for name in ("UPSTREAM_COMMIT", "GRAFTTY_REVISION", "graftty.patch", "paging.patch",
                     "always-run-tests.patch", "zig_build.py"):
            shutil.copy(ROOT.parent / "zmx" / name, pins / name)
        self.tools = self.repo / "tools"
        self.tools.mkdir()
        self.calls = self.repo / "calls"
        self.env = {**os.environ, "PATH": str(self.tools) + os.pathsep + os.environ["PATH"],
                    "GRAFTTY_TEST_ZMX_CALLS": str(self.calls),
                    "GRAFTTY_TEST_ZIG_VERSION": (zig_pin / "VERSION").read_text().strip()}
        self.output = self.repo / "out/zmx"
        # The Codeberg packages are cached; test_zmx_zig_build.py covers fetching them.
        packages = self.repo / "zig-packages/p"
        packages.mkdir(parents=True)
        for _, _, expected in PACKAGES:
            (packages / f"{expected}.tar.gz").touch()
        self.env["GRAFTTY_TEST_ZIG_PACKAGES"] = str(packages.parent)
        write_flock(self.tools / "flock")
        self.executable("git", r"""
import os, sys
from pathlib import Path
if sys.argv[1] == 'clone':
    root = Path(sys.argv[-1])
    root.mkdir()
    (root / 'build.zig.zon').write_text('.version = "0.7.0",\n')
if 'checkout' in sys.argv and os.environ['GRAFTTY_TEST_ZMX_FAILURE'] == 'checkout':
    sys.exit(47)
""")
        self.executable("sleep", "pass\n")
        self.executable("zig", r"""
import os, sys
from pathlib import Path
args = sys.argv[1:]
if args == ['version']:
    print(os.environ['GRAFTTY_TEST_ZIG_VERSION'])
elif args == ['env']:
    print('.global_cache_dir = "%s",' % os.environ['GRAFTTY_TEST_ZIG_PACKAGES'])
elif args[0] == 'build':
    calls = Path(os.environ['GRAFTTY_TEST_ZMX_CALLS'])
    previous = calls.read_text().splitlines() if calls.exists() else []
    step = 'test' if args[1] == 'test' else 'release'
    with calls.open('a') as handle: handle.write(step + '\n')
    mode = os.environ['GRAFTTY_TEST_ZMX_FAILURE']
    if mode == 'safe-tests' and '-Doptimize=ReleaseSafe' not in args:
        print('Tests and shipped binary must use ReleaseSafe', file=sys.stderr)
        sys.exit(44)
    if mode in ('compiler', 'compiler-http', 'compiler-git', 'test'):
        diagnostics = {'compiler': 'src/main.zig:1:1: error: invalid syntax',
                       'compiler-http': 'src/main.zig:1:1: error: HTTP response read failure: ConnectionResetByPeer',
                       'compiler-git': 'src/main.zig:1:1: error: unable to discover remote git server capabilities: ProtocolError',
                       'test': '1/1 example.test...FAIL'}
        print(diagnostics[mode], file=sys.stderr)
        sys.exit(42)
    if mode == 'permanent' or (mode == 'transient' and step not in previous):
        print('build.zig.zon:14:20: error: HTTP response read failure: ConnectionResetByPeer', file=sys.stderr)
        sys.exit(43)
    if mode == 'permanent-git' or (mode == 'transient-git' and step not in previous):
        print('./build.zig.zon:12:20: error: unable to discover remote git server capabilities: ProtocolError', file=sys.stderr)
        sys.exit(43)
    if step == 'release':
        version = next(arg for arg in args if arg.startswith('-Dversion='))
        Path(os.environ['GRAFTTY_TEST_ZMX_CALLS'] + '.version').write_text(version.split('=', 1)[1])
        output = Path(args[args.index('--prefix') + 1]) / 'bin/zmx'
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text('#!/bin/sh\nexit 0\n')
""")

    def executable(self, name, source):
        path = self.tools / name
        path.write_text(f"#!{sys.executable}\n" + source)
        path.chmod(0o755)

    def run_build(self, mode):
        return subprocess.run(["bash", str(self.repo / "scripts/linux/build-zmx.sh"), "aarch64", str(self.output)],
                              env={**self.env, "GRAFTTY_TEST_ZMX_FAILURE": mode}, capture_output=True, text=True, timeout=15)

    def test_version_suffix_comes_from_the_revision_pin(self):
        (self.repo / "scripts/zmx/GRAFTTY_REVISION").write_text("graftty99\n")
        result = self.run_build("success")
        self.assertEqual(result.returncode, 0, result.stderr)
        commit = (self.repo / "scripts/zmx/UPSTREAM_COMMIT").read_text().strip()
        version = Path(str(self.calls) + ".version").read_text()
        self.assertEqual(version, f"0.7.0-g{commit[:7]}-graftty99")

    def test_malformed_revision_is_rejected_before_building(self):
        (self.repo / "scripts/zmx/GRAFTTY_REVISION").write_text("grafty12\n")
        result = self.run_build("success")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("Invalid Graftty zmx revision", result.stderr)
        self.assertFalse(self.calls.exists())
        self.assertFalse(self.output.exists())

    def test_changed_revision_gets_a_new_source_tree(self):
        self.env["GRAFTTY_ZMX_CACHE_DIR"] = str(self.repo / "cache")
        self.assertEqual(self.run_build("success").returncode, 0)
        (self.repo / "scripts/zmx/GRAFTTY_REVISION").write_text("graftty99\n")
        self.assertEqual(self.run_build("success").returncode, 0)
        self.assertEqual(len(list((self.repo / "cache").glob("*/source/.graftty-prepared"))), 2)

    def test_tests_use_the_shipped_safety_mode(self):
        result = self.run_build("safe-tests")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.output.exists())

    def test_transient_dependency_failure_is_retried_in_both_steps(self):
        result = self.run_build("transient")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["test", "test", "release", "release"])
        self.assertTrue(self.output.exists())

    def test_transient_git_protocol_error_is_retried_in_both_steps(self):
        result = self.run_build("transient-git")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["test", "test", "release", "release"])
        self.assertTrue(self.output.exists())

    def test_permanent_git_protocol_error_is_bounded_and_preserves_failure(self):
        result = self.run_build("permanent-git")
        self.assertEqual(result.returncode, 43, result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["test", "test", "test"])
        self.assertIn("ProtocolError", result.stderr)
        self.assertFalse(self.output.exists())

    def test_compiler_diagnostic_with_git_protocol_text_is_not_retried(self):
        result = self.run_build("compiler-git")
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["test"])
        self.assertFalse(self.output.exists())

    def test_dependency_retries_are_bounded_and_preserve_failure(self):
        result = self.run_build("permanent")
        self.assertEqual(result.returncode, 43, result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["test", "test", "test"])
        self.assertIn("ConnectionResetByPeer", result.stderr)
        self.assertFalse(self.output.exists())

    def test_compiler_failure_is_not_retried(self):
        result = self.run_build("compiler")
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["test"])
        self.assertFalse(self.output.exists())

    def test_test_failure_is_not_retried(self):
        result = self.run_build("test")
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["test"])
        self.assertFalse(self.output.exists())

    def test_compiler_diagnostic_with_download_text_is_not_retried(self):
        result = self.run_build("compiler-http")
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["test"])
        self.assertFalse(self.output.exists())

    def test_failed_source_preparation_can_be_retried(self):
        self.env["GRAFTTY_ZMX_CACHE_DIR"] = str(self.repo / "cache")
        failed = self.run_build("checkout")
        self.assertEqual(failed.returncode, 47, failed.stderr)
        result = self.run_build("success")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["test", "release"])

    def test_warm_cache_preserves_test_execution(self):
        cache = self.repo / "cache"
        self.env["GRAFTTY_ZMX_CACHE_DIR"] = str(cache)
        for _ in range(2):
            result = self.run_build("success")
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["test", "release", "test", "release"])
        self.assertEqual(len(list(cache.glob("*/source/.graftty-prepared"))), 1)
        self.assertTrue(self.output.exists())

    def test_changed_build_inputs_get_a_new_source_tree(self):
        self.env["GRAFTTY_ZMX_CACHE_DIR"] = str(self.repo / "cache")
        self.assertEqual(self.run_build("success").returncode, 0)
        patch = self.repo / "scripts/zmx/paging.patch"
        patch.write_text(patch.read_text() + "\n")
        self.assertEqual(self.run_build("success").returncode, 0)
        self.assertEqual(len(list((self.repo / "cache").glob("*/source/.graftty-prepared"))), 2)

    def test_warm_cache_does_not_hide_a_test_failure(self):
        self.env["GRAFTTY_ZMX_CACHE_DIR"] = str(self.repo / "cache")
        self.assertEqual(self.run_build("success").returncode, 0)
        self.output.unlink()
        result = self.run_build("test")
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["test", "release", "test"])
        self.assertFalse(self.output.exists())

class InstallZigTests(unittest.TestCase):
    def test_missing_host_checksum_is_reported(self):
        with tempfile.TemporaryDirectory(prefix="graftty-install-zig-") as temp:
            repo = Path(temp)
            (repo / "scripts/linux").mkdir(parents=True)
            shutil.copy(ROOT / "install-zig.sh", repo / "scripts/linux/install-zig.sh")
            (repo / "deps/zig").mkdir(parents=True)
            shutil.copy(ROOT.parent.parent / "deps/zig/VERSION", repo / "deps/zig/VERSION")
            (repo / "deps/zig/checksums").write_text("# no hosts\n")
            tools = repo / "tools"
            tools.mkdir()
            (tools / "uname").write_text("#!/bin/sh\necho x86_64\n")
            (tools / "uname").chmod(0o755)
            env = {**os.environ, "PATH": str(tools) + os.pathsep + os.environ["PATH"]}
            result = subprocess.run(["bash", str(repo / "scripts/linux/install-zig.sh"), str(repo / "zig")],
                                    env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("No pinned Zig", result.stderr)
            self.assertFalse((repo / "zig").exists())

class InstallerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="graftty-installer-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.archive = self.root / "archive"
        self.archive.mkdir()
        for name in ("bin", "lib", "libexec", "share"):
            (self.archive / name).mkdir()
        for name in ("graftty", "graftty-runner", "graftty-host", "zmx"):
            target = self.archive / "bin" / name
            target.write_text("""#!/bin/sh
if [ "$1" = status ]; then echo '{"running":true,"sshPort":8801}'; fi
exit 0
""")
            target.chmod(0o755)
        (self.archive / "VERSION").write_text("0.1.0-test\n")
        shutil.copy(ROOT / "install.sh", self.archive / "install.sh")
        self.home = self.root / 'user with spaces'
        self.home.mkdir()
        # Installer tests must not borrow GNU tools from a developer's PATH.
        self.env = {**os.environ, "HOME": str(self.home), "PATH": os.defpath}
        self.env.pop("XDG_CONFIG_HOME", None)
        self.env.pop("XDG_DATA_HOME", None)
        tools = self.root / "tools"
        tools.mkdir()
        write_flock(tools / "flock")
        write_timeout(tools / "timeout")
        self.env["PATH"] = str(tools) + os.pathsep + self.env["PATH"]

    def install(self, *args, success=True):
        result = subprocess.run(["bash", str(self.archive / "install.sh"), *args],
                                env=self.env, text=True, capture_output=True,
                                preexec_fn=reset_fixture_signals)
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0)
        return result

    def test_custom_ports_and_repeat_upgrade(self):
        self.install("--no-start", "--bind-address", "0.0.0.0", "--ssh-port", "9001", "--http-port", "9000")
        service = self.home / ".config/systemd/user/graftty-runner.service"
        text = service.read_text()
        self.assertIn("KillMode=process\n", text)
        self.assertIn(' --bind-address 0.0.0.0 --ssh-port 9001 --http-port 9000 ', text)
        self.assertIn('ExecStart="' + str(self.home), text)
        cli = self.home / ".local/bin/graftty"
        self.assertTrue(cli.is_symlink())
        self.assertTrue(cli.exists())
        self.install("--no-start")
        self.assertTrue(cli.exists())
        previous = list((self.home / ".local/share/graftty/releases").glob("*.previous.*"))
        self.assertEqual(len(previous), 1)
        self.assertTrue((previous[0] / "bin/zmx").exists())

    def test_maintenance_preserves_service_configuration_and_skips_setup(self):
        self.install("--no-start", "--bind-address", "0.0.0.0", "--ssh-port", "9001", "--http-port", "9000")
        service = self.home / ".config/systemd/user/graftty-runner.service"
        before = service.read_text()
        (self.archive / "VERSION").write_text("0.2.0-test\n")
        self.install("--maintenance", "--no-start")
        after = service.read_text()
        self.assertEqual(after, before.replace("0.1.0-test", "0.2.0-test"))
        self.assertIn("--ssh-port 9001 --http-port 9000", after)

    def test_maintenance_rewrites_execstart_assignment_whitespace(self):
        host = self.archive / "bin/graftty-runner"
        host.write_text('#!/bin/sh\nif [ "$1" = --version ]; then echo 0.1.0-test; fi\n')
        self.install("--no-start")
        service = self.home / ".config/systemd/user/graftty-runner.service"
        before = service.read_text()
        old_release = str(self.home / ".local/share/graftty/releases/0.1.0-test")
        new_release = str(self.home / ".local/share/graftty/releases/0.2.0-test")
        (self.archive / "VERSION").write_text("0.2.0-test\n")
        host.write_text('''#!/bin/sh
if [ "$1" = --version ]; then echo 0.2.0-test; fi
if [ "$1" = status ]; then echo '{"running":true,"sshPort":8801}'; fi
''')
        started_version = self.root / "started-version"
        self.env["STARTED_VERSION"] = str(started_version)
        systemctl = self.root / "tools/systemctl"
        systemctl.write_text(f"#!{sys.executable}\n" + '''
import os, pathlib, re, shlex, subprocess, sys
unit = pathlib.Path(os.environ['HOME']) / '.config/systemd/user/graftty-runner.service'
operation = sys.argv[2]
if operation == 'show':
    print(unit if 'FragmentPath' in ' '.join(sys.argv) else 'process')
elif operation == 'cat':
    print(unit.read_text())
elif operation == 'restart':
    line = re.search(r'^\\s*ExecStart\\s*=\\s*(.*)$', unit.read_text(), re.M)[1]
    executable = shlex.split(line)[0]
    version = subprocess.check_output([executable, '--version'], text=True)
    pathlib.Path(os.environ['STARTED_VERSION']).write_text(version)
''')
        systemctl.chmod(0o755)
        for directive in ("  ExecStart=", "ExecStart =", "\tExecStart = "):
            with self.subTest(directive=directive):
                service.write_text(before.replace("ExecStart=", directive) + f"\nEnvironment=ASSET={old_release}/share\n")
                # Recreate the current command links for this independent unit.
                for command in ("graftty", "graftty-runner", "zmx"):
                    link = self.home / ".local/bin" / command
                    link.unlink()
                    link.symlink_to(Path(old_release) / "bin" / command)
                self.install("--maintenance")
                after = service.read_text()
                executable = next(line for line in after.splitlines() if line.lstrip().startswith("ExecStart"))
                self.assertIn(new_release + "/bin/graftty-runner", executable)
                self.assertNotIn(old_release + "/bin/graftty-runner", executable)
                self.assertIn(f"Environment=ASSET={old_release}/share", after)
                self.assertEqual(started_version.read_text().strip(), "0.2.0-test")

    def test_maintenance_rejects_missing_effective_executable_before_mutation(self):
        self.install("--no-start")
        service = self.home / ".config/systemd/user/graftty-runner.service"
        previous = (self.home / ".local/bin/graftty-runner").resolve()
        original = service.read_text()
        (self.archive / "VERSION").write_text("0.2.0-test\n")
        for command in ('"/custom/host"', f'"{previous}-custom"', f'"/custom/wrapper" "{previous}"'):
            with self.subTest(command=command):
                before = original.replace(f'"{previous}"', command)
                before += f"\nEnvironment=OLD_HOST={previous}\n"
                service.write_text(before)
                result = self.install("--maintenance", "--no-start", success=False)
                self.assertIn("service executable", result.stderr)
                self.assertEqual(service.read_text(), before)
                self.assertEqual((self.home / ".local/bin/graftty-runner").resolve(), previous)
                self.assertFalse((previous.parent.parent.parent / "0.2.0-test").exists())

    def test_maintenance_rejects_effective_killmode_override(self):
        self.install("--no-start")
        service = self.home / ".config/systemd/user/graftty-runner.service"
        before = service.read_text()
        systemctl = self.root / "tools/systemctl"
        systemctl.write_text('#!/bin/sh\nif [ "$2" = is-active ]; then exit 0; fi\necho control-group\n')
        systemctl.chmod(0o755)
        result = self.install("--maintenance", success=False)
        self.assertIn("effective KillMode=process", result.stderr)
        self.assertEqual(service.read_text(), before)
        self.assertEqual(list((self.home / ".local/share/graftty/releases").glob(".install-*")), [])

    def test_maintenance_rejects_execstart_override_with_whitespace(self):
        self.install("--no-start")
        service = self.home / ".config/systemd/user/graftty-runner.service"
        before = service.read_text()
        systemctl = self.root / "tools/systemctl"
        systemctl.write_text('#!/bin/sh\ncase "$2" in show) case "$*" in *FragmentPath*) echo "$HOME/.config/systemd/user/graftty-runner.service" ;; *) echo process ;; esac ;; cat) cat "$HOME/.config/systemd/user/graftty-runner.service"; printf "  ExecStart =\\n  ExecStart = /old/graftty-runner serve\\n" ;; esac\n')
        systemctl.chmod(0o755)
        result = self.install("--maintenance", success=False)
        self.assertIn("ExecStart overrides", result.stderr)
        self.assertEqual(service.read_text(), before)

    def test_maintenance_rejects_foreground_host_before_changing_service(self):
        self.install("--no-start")
        service = self.home / ".config/systemd/user/graftty-runner.service"
        before = service.read_text()
        systemctl = self.root / "tools/systemctl"
        systemctl.write_text('#!/bin/sh\nexit 3\n')
        systemctl.chmod(0o755)
        result = self.install("--maintenance", success=False)
        self.assertIn("existing user service to be active", result.stderr)
        self.assertEqual(service.read_text(), before)

    def test_running_maintenance_preserves_disabled_autostart_and_skips_setup(self):
        self.install("--no-start")
        (self.archive / "VERSION").write_text("0.2.0-test\n")
        log = self.root / "maintenance.log"
        self.env["SYSTEMCTL_TEST_LOG"] = str(log)
        systemctl = self.root / "tools/systemctl"
        systemctl.write_text('''#!/bin/sh
printf '%s\\n' "$*" >> "$SYSTEMCTL_TEST_LOG"
case "$2" in
    show) case "$*" in *FragmentPath*) echo "$HOME/.config/systemd/user/graftty-runner.service" ;; *) echo process ;; esac ;;
    cat) cat "$HOME/.config/systemd/user/graftty-runner.service" ;;
esac
''')
        systemctl.chmod(0o755)
        host = self.archive / "bin/graftty-runner"
        host.write_text('''#!/bin/sh
if [ "$1" = setup ]; then echo 'Setup must not run' >&2; exit 42; fi
if [ "$1" = status ]; then echo '{"running":true,"sshPort":8801}'; fi
''')
        self.install("--maintenance")
        self.assertNotIn("--user enable graftty-runner.service", log.read_text())
        self.assertIn("--user restart graftty-runner.service", log.read_text())

    def test_maintenance_rechecks_reviewed_build_after_lock(self):
        self.install("--no-start")
        service = self.home / ".config/systemd/user/graftty-runner.service"
        before = service.read_text()
        preflight = self.root / "preflight.sh"
        preflight.write_text('#!/bin/sh\necho "Reviewed build changed" >&2\nexit 75\n')
        self.env["GRAFTTY_MAINTENANCE_PREFLIGHT_FILE"] = str(preflight)
        result = self.install("--maintenance", "--no-start", success=False)
        self.assertIn("Reviewed build changed", result.stderr)
        self.assertEqual(service.read_text(), before)
        self.assertEqual(list((self.home / ".local/share/graftty/releases").glob(".install-*")), [])

    def test_cancelled_release_rename_restores_previous_directory(self):
        self.install("--no-start")
        previous = (self.home / ".local/bin/graftty-runner").resolve()
        native_mv = shutil.which("mv", path=os.defpath)
        fake_mv = self.root / "tools/mv"
        fake_mv.write_text(f"#!{sys.executable}\n" + f"""
import os, signal, subprocess, sys
code = subprocess.call([{native_mv!r}] + sys.argv[1:])
if code == 0 and '.previous.' in sys.argv[-1]:
    os.kill(os.getppid(), signal.SIGTERM)
sys.exit(code)
""")
        fake_mv.chmod(0o755)
        self.install("--maintenance", "--no-start", success=False)
        self.assertTrue(previous.exists())
        self.assertEqual((self.home / ".local/bin/graftty-runner").resolve(), previous)
        self.assertEqual(list(previous.parent.parent.parent.glob("*.previous.*")), [])

    def test_rejects_invalid_options_before_installing(self):
        for args in (("--ssh-port", "0"), ("--http-port", "65536"),
                     ("--ssh-port", "22;echo"), ("--bind-address", "host\nExecStart=oops"),
                     ("--ssh-port", "00080", "--http-port", "80")):
            self.install("--no-start", *args, success=False)
        self.assertFalse((self.home / ".config/systemd/user/graftty-runner.service").exists())

    def test_semver_build_metadata_is_supported(self):
        (self.archive / "VERSION").write_text("1.2.3+build.4\n")
        self.install("--no-start")
        self.assertTrue((self.home / ".local/share/graftty/releases/1.2.3+build.4/bin/graftty").exists())

    def test_version_cannot_escape_release_directory(self):
        (self.archive / "VERSION").write_text("..\n")
        self.install("--no-start", success=False)
        self.assertFalse((self.home / ".local/share/graftty/releases").exists())

    def test_systemctl_invocations_are_user_scoped(self):
        fake = self.root / "fake-bin"
        fake.mkdir()
        systemctl = fake / "systemctl"
        log = self.root / "systemctl.log"
        systemctl.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$SYSTEMCTL_TEST_LOG"\ncase "$*" in *is-active*) exit 1 ;; esac\n')
        systemctl.chmod(0o755)
        self.env.update(PATH=str(fake) + os.pathsep + self.env["PATH"], SYSTEMCTL_TEST_LOG=str(log))
        self.install()
        self.assertEqual(log.read_text().splitlines(), ["--user is-active --quiet graftty-runner.service", "--user daemon-reload", "--user enable graftty-runner.service", "--user restart graftty-runner.service"])

    def test_running_upgrade_stops_before_setup_and_recovers_failure(self):
        self.install("--no-start")
        service = self.home / ".config/systemd/user/graftty-runner.service"
        previous_service = service.read_text()
        previous_cli = (self.home / ".local/bin/graftty").readlink()
        fake = self.root / "fake-bin"
        fake.mkdir()
        log = self.root / "operations.log"
        systemctl = fake / "systemctl"
        systemctl.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$SYSTEMCTL_TEST_LOG"\n')
        systemctl.chmod(0o755)
        host = self.archive / "bin/graftty-runner"
        host.write_text('#!/bin/sh\necho setup >> "$SYSTEMCTL_TEST_LOG"\nexit 42\n')
        self.env.update(PATH=str(fake) + os.pathsep + self.env["PATH"], SYSTEMCTL_TEST_LOG=str(log))
        self.install(success=False)
        operations = log.read_text().splitlines()
        self.assertLess(operations.index("--user stop graftty-runner.service"), operations.index("setup"))
        self.assertIn("--user start graftty-runner.service", operations)
        self.assertEqual(service.read_text(), previous_service)
        self.assertEqual((self.home / ".local/bin/graftty").readlink(), previous_cli)
        self.assertIn("exit 0", (self.home / ".local/bin/graftty-runner").read_text())

    def test_failed_readiness_stops_replacement_before_restoring_service(self):
        self.install("--no-start")
        previous_service = (self.home / ".config/systemd/user/graftty-runner.service").read_text()
        fake = self.root / "fake-bin"
        fake.mkdir()
        log = self.root / "operations.log"
        systemctl = fake / "systemctl"
        systemctl.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$SYSTEMCTL_TEST_LOG"\n')
        systemctl.chmod(0o755)
        host = self.archive / "bin/graftty-runner"
        host.write_text("""#!/bin/sh
if [ "$1" = status ]; then echo '{"running":false,"sshPort":8801}'; fi
exit 0
""")
        self.env.update(PATH=str(fake) + os.pathsep + self.env["PATH"], SYSTEMCTL_TEST_LOG=str(log),
                        GRAFTTY_INSTALL_READY_TIMEOUT_SECONDS="1")
        self.install(success=False)
        operations = log.read_text().splitlines()
        restart = operations.index("--user restart graftty-runner.service")
        self.assertEqual(operations[restart + 1], "--user stop graftty-runner.service")
        self.assertEqual(operations[-1], "--user start graftty-runner.service")
        self.assertEqual((self.home / ".config/systemd/user/graftty-runner.service").read_text(), previous_service)

    def test_wrong_ssh_port_does_not_complete_installation(self):
        fake = self.root / "fake-bin"
        fake.mkdir()
        systemctl = fake / "systemctl"
        log = self.root / "operations.log"
        systemctl.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$SYSTEMCTL_TEST_LOG"\ncase "$*" in *is-active*) exit 1 ;; esac\n')
        systemctl.chmod(0o755)
        self.env.update(PATH=str(fake) + os.pathsep + self.env["PATH"], SYSTEMCTL_TEST_LOG=str(log),
                        GRAFTTY_INSTALL_READY_TIMEOUT_SECONDS="1")
        self.install("--ssh-port", "9001", success=False)
        self.assertEqual(log.read_text().splitlines()[-1], "--user stop graftty-runner.service")

    def test_concurrent_upgrade_cannot_roll_back_another_install(self):
        self.install("--no-start")
        (self.archive / "VERSION").write_text("0.2.0-test\n")
        replacement = self.root / "replacement"
        shutil.copytree(self.archive, replacement)
        entered = self.root / "setup-entered"
        release = self.root / "setup-release"
        running = self.root / "running"
        running.touch()
        self.env.update(GRAFTTY_TEST_ENTERED=str(entered), GRAFTTY_TEST_RELEASE=str(release),
                        GRAFTTY_TEST_RUNNING=str(running))
        systemctl = self.root / "tools/systemctl"
        systemctl.write_text('''#!/bin/sh
case "$*" in
    *is-active*) test -f "$GRAFTTY_TEST_RUNNING" ;;
    *stop*) rm -f "$GRAFTTY_TEST_RUNNING" ;;
    *start*) touch "$GRAFTTY_TEST_RUNNING" ;;
esac
''')
        systemctl.chmod(0o755)
        (self.archive / "bin/graftty-runner").write_text('''#!/bin/sh
touch "$GRAFTTY_TEST_ENTERED"
for attempt in $(seq 1 200); do
    test ! -f "$GRAFTTY_TEST_RELEASE" || exit 42
    sleep 0.02
done
exit 42
''')
        first = subprocess.Popen(["bash", str(self.archive / "install.sh")], env=self.env,
                                 text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        second = None
        try:
            deadline = time.monotonic() + 5
            while not entered.exists() and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertTrue(entered.exists(), "First installer did not reach setup")
            second = subprocess.Popen(["bash", str(replacement / "install.sh")], env=self.env,
                                      text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            # An unlocked installer finishes while the first is paused. A
            # serialized installer waits until the failed install rolls back.
            try:
                second.communicate(timeout=0.5)
            except subprocess.TimeoutExpired:
                pass
        finally:
            release.touch()
            first.communicate(timeout=10)
            if second is not None:
                second_output = second.communicate(timeout=10)
        self.assertNotEqual(first.returncode, 0)
        self.assertEqual(second.returncode, 0, second_output)
        installed = self.home / ".local/share/graftty/releases/0.2.0-test/bin/graftty-runner"
        self.assertTrue(installed.exists(), "The failed install removed the successful replacement")
        self.assertEqual((self.home / ".local/bin/graftty-runner").resolve(), installed.resolve())

    def test_systemd_percent_and_dollar_escaping(self):
        self.home = self.root / 'user $dollar'
        self.home.mkdir()
        self.env["HOME"] = str(self.home)
        self.install("--no-start", "--bind-address", "fe80::1%eth0")
        service = (self.home / ".config/systemd/user/graftty-runner.service").read_text()
        self.assertIn('user $$dollar', service)
        self.assertIn('--bind-address fe80::1%%eth0', service)

    def legacy_install(self, extra_service_lines="", running=True, enabled=True):
        """Lay down what an installer from before the runner rename left behind."""
        release = self.home / ".local/share/graftty/releases/0.1.0-legacy"
        (release / "bin").mkdir(parents=True)
        for name in ("graftty", "graftty-host", "zmx"):
            binary = release / "bin" / name
            binary.write_text('#!/bin/sh\nif [ "$1" = status ]; then echo \'{"running":true,"sshPort":8801}\'; fi\nexit 0\n')
            binary.chmod(0o755)
        (release / "VERSION").write_text("0.1.0-legacy\n")
        links = self.home / ".local/bin"
        links.mkdir(parents=True)
        for name in ("graftty", "graftty-host", "zmx"):
            (links / name).symlink_to(release / "bin" / name)
        units = self.home / ".config/systemd/user"
        units.mkdir(parents=True)
        legacy = units / "graftty-host.service"
        legacy.write_text(f"""[Unit]
Description=Graftty Linux host
After=network.target

[Service]
Type=simple
ExecStart="{release}/bin/graftty-host" serve --bind-address 0.0.0.0 --ssh-port 8801 --http-port 8800 --zmx "{release}/bin/zmx"
{extra_service_lines}Restart=on-failure
KillMode=process
UMask=0077

[Install]
WantedBy=default.target
""")
        log = self.root / "systemctl.log"
        state = self.root / "units"
        state.mkdir()
        if running:
            (state / "graftty-host.service.active").touch()
        if enabled:
            (state / "graftty-host.service.enabled").touch()
        systemctl = self.root / "tools/systemctl"
        systemctl.write_text('''#!/bin/sh
printf '%s\\n' "$*" >> "$SYSTEMCTL_TEST_LOG"
units="$HOME/.config/systemd/user"
case "$2" in
    is-active) test -f "$UNIT_STATE/$4.active"; exit $? ;;
    is-enabled) test -f "$UNIT_STATE/$4.enabled"; exit $? ;;
    enable) touch "$UNIT_STATE/$3.enabled" ;;
    disable) rm -f "$UNIT_STATE/$3.enabled" ;;
    start|restart) touch "$UNIT_STATE/$3.active" ;;
    stop) rm -f "$UNIT_STATE/$3.active" ;;
    show) case "$*" in *FragmentPath*) echo "$units/$3" ;; *) echo process ;; esac ;;
    cat) cat "$units/$3" ;;
esac
exit 0
''')
        systemctl.chmod(0o755)
        self.env.update(SYSTEMCTL_TEST_LOG=str(log), UNIT_STATE=str(state))
        return legacy, log, state

    def test_fresh_install_writes_runner_unit(self):
        log = self.root / "systemctl.log"
        systemctl = self.root / "tools/systemctl"
        systemctl.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$SYSTEMCTL_TEST_LOG"\ncase "$*" in *is-active*) exit 1 ;; esac\n')
        systemctl.chmod(0o755)
        self.env["SYSTEMCTL_TEST_LOG"] = str(log)
        self.install()
        self.assertEqual(log.read_text().splitlines()[-3:], ["--user daemon-reload", "--user enable graftty-runner.service", "--user restart graftty-runner.service"])
        units = self.home / ".config/systemd/user"
        self.assertFalse((units / "graftty-host.service").exists())
        service = (units / "graftty-runner.service").read_text()
        self.assertIn("Description=Graftty remote runner\n", service)
        self.assertIn("/bin/graftty-runner\" serve ", service)

    def test_maintenance_migrates_legacy_unit(self):
        legacy, log, state = self.legacy_install("Environment=FOO=bar\n")
        (self.archive / "VERSION").write_text("0.2.0-test\n")
        self.install("--maintenance")
        units = self.home / ".config/systemd/user"
        self.assertFalse(legacy.exists())
        service = (units / "graftty-runner.service").read_text()
        release = self.home / ".local/share/graftty/releases/0.2.0-test"
        self.assertIn(f'ExecStart="{release}/bin/graftty-runner" serve --bind-address 0.0.0.0 --ssh-port 8801 --http-port 8800 --zmx "{release}/bin/zmx"', service)
        self.assertIn("Environment=FOO=bar\n", service)
        self.assertIn("KillMode=process\n", service)
        self.assertNotIn("graftty-host", service)
        operations = log.read_text().splitlines()
        order = ["--user stop graftty-host.service", "--user disable graftty-host.service",
                 "--user enable graftty-runner.service", "--user restart graftty-runner.service"]
        self.assertEqual([op for op in operations if op in order], order)
        self.assertTrue((state / "graftty-runner.service.enabled").exists())
        self.assertFalse((state / "graftty-host.service.enabled").exists())

    def test_maintenance_migration_keeps_disabled_autostart(self):
        legacy, log, state = self.legacy_install(enabled=False)
        self.install("--maintenance")
        self.assertNotIn("--user enable graftty-runner.service", log.read_text())
        self.assertFalse(legacy.exists())

    def test_no_start_migration_keeps_autostart(self):
        legacy, log, state = self.legacy_install(running=False)
        self.install("--no-start")
        self.assertFalse(legacy.exists())
        self.assertTrue((state / "graftty-runner.service.enabled").exists())
        self.assertFalse((state / "graftty-runner.service.active").exists())

    def test_no_start_migration_reports_a_running_legacy_service(self):
        legacy, log, state = self.legacy_install()
        result = self.install("--no-start")
        self.assertNotIn("--user stop graftty-host.service", log.read_text())
        self.assertIn("graftty-host.service is still running", result.stderr)

    def test_failed_migration_restores_legacy_unit(self):
        legacy, log, state = self.legacy_install()
        before = legacy.read_text()
        (self.archive / "bin/graftty-runner").write_text("""#!/bin/sh
if [ "$1" = status ]; then echo '{"running":false,"sshPort":8801}'; fi
exit 0
""")
        self.env["GRAFTTY_INSTALL_READY_TIMEOUT_SECONDS"] = "1"
        self.install("--maintenance", success=False)
        units = self.home / ".config/systemd/user"
        self.assertEqual(legacy.read_text(), before)
        self.assertFalse((units / "graftty-runner.service").exists())
        operations = log.read_text().splitlines()
        self.assertEqual(operations[-2:], ["--user enable graftty-host.service", "--user start graftty-host.service"])
        self.assertTrue((state / "graftty-host.service.enabled").exists())
        self.assertTrue((state / "graftty-host.service.active").exists())
        self.assertFalse((state / "graftty-runner.service.enabled").exists())
        self.assertTrue((self.home / ".local/bin/graftty-host").resolve().is_relative_to(self.home / ".local/share/graftty/releases/0.1.0-legacy"))

    def test_maintenance_refuses_inactive_legacy_unit(self):
        legacy, log, state = self.legacy_install(running=False)
        before = legacy.read_text()
        result = self.install("--maintenance", success=False)
        self.assertIn("existing user service to be active", result.stderr)
        self.assertEqual(legacy.read_text(), before)
        self.assertFalse((self.home / ".local/share/graftty/releases/0.1.0-test").exists())

    def test_reinstall_over_legacy_unit_migrates_it(self):
        legacy, log, state = self.legacy_install()
        self.install()
        self.assertFalse(legacy.exists())
        self.assertTrue((self.home / ".config/systemd/user/graftty-runner.service").exists())
        self.assertIn("--user disable graftty-host.service", log.read_text())

    def test_migration_moves_legacy_dropins(self):
        legacy, log, state = self.legacy_install()
        dropins = self.home / ".config/systemd/user/graftty-host.service.d"
        dropins.mkdir()
        (dropins / "override.conf").write_text("[Service]\nEnvironment=KEEP=me\n")
        self.install("--maintenance")
        moved = self.home / ".config/systemd/user/graftty-runner.service.d/override.conf"
        self.assertEqual(moved.read_text(), "[Service]\nEnvironment=KEEP=me\n")
        self.assertFalse(dropins.exists())

    def test_failed_migration_restores_legacy_dropins(self):
        legacy, log, state = self.legacy_install()
        dropins = self.home / ".config/systemd/user/graftty-host.service.d"
        dropins.mkdir()
        (dropins / "override.conf").write_text("[Service]\nEnvironment=KEEP=me\n")
        (self.archive / "bin/graftty-runner").write_text("""#!/bin/sh
if [ "$1" = status ]; then echo '{"running":false,"sshPort":8801}'; fi
exit 0
""")
        self.env["GRAFTTY_INSTALL_READY_TIMEOUT_SECONDS"] = "1"
        self.install("--maintenance", success=False)
        self.assertEqual((dropins / "override.conf").read_text(), "[Service]\nEnvironment=KEEP=me\n")
        self.assertFalse((self.home / ".config/systemd/user/graftty-runner.service.d").exists())

    def both_units(self):
        """A renamed install that an older installer also wrote a legacy unit beside."""
        legacy, log, state = self.legacy_install()
        runner = self.home / ".config/systemd/user/graftty-runner.service"
        runner.write_text("[Service]\nExecStart=/old/graftty-runner serve\nKillMode=process\n")
        (state / "graftty-runner.service.enabled").touch()
        (state / "graftty-runner.service.active").touch()
        return legacy, runner, log, state

    def test_install_removes_a_legacy_unit_beside_the_runner(self):
        legacy, runner, log, state = self.both_units()
        self.install()
        self.assertFalse(legacy.exists())
        operations = log.read_text().splitlines()
        self.assertIn("--user stop graftty-host.service", operations)
        self.assertIn("--user disable graftty-host.service", operations)
        self.assertFalse((state / "graftty-host.service.enabled").exists())
        self.assertTrue((state / "graftty-runner.service.enabled").exists())

    def test_failed_install_restores_both_units(self):
        legacy, runner, log, state = self.both_units()
        legacy_before, runner_before = legacy.read_text(), runner.read_text()
        (self.archive / "bin/graftty-runner").write_text("""#!/bin/sh
if [ "$1" = status ]; then echo '{"running":false,"sshPort":8801}'; fi
exit 0
""")
        self.env["GRAFTTY_INSTALL_READY_TIMEOUT_SECONDS"] = "1"
        self.install(success=False)
        self.assertEqual(legacy.read_text(), legacy_before)
        self.assertEqual(runner.read_text(), runner_before)
        self.assertTrue((state / "graftty-host.service.enabled").exists())
        self.assertTrue((state / "graftty-runner.service.enabled").exists())

    def test_failed_install_restores_disabled_runner_autostart(self):
        legacy, runner, log, state = self.both_units()
        (state / "graftty-runner.service.enabled").unlink()
        (self.archive / "bin/graftty-runner").write_text("""#!/bin/sh
if [ "$1" = status ]; then echo '{"running":false,"sshPort":8801}'; fi
exit 0
""")
        self.env["GRAFTTY_INSTALL_READY_TIMEOUT_SECONDS"] = "1"
        self.install(success=False)
        self.assertIn("--user enable graftty-runner.service", log.read_text())
        self.assertFalse((state / "graftty-runner.service.enabled").exists())
        self.assertTrue((state / "graftty-host.service.enabled").exists())

    def test_legacy_command_link_is_kept(self):
        self.install("--no-start")
        release = self.home / ".local/share/graftty/releases/0.1.0-test"
        for name in ("graftty-runner", "graftty-host"):
            self.assertEqual((self.home / ".local/bin" / name).resolve(), (release / "bin" / name).resolve())

class BuildToolsTests(unittest.TestCase):
    def run_install_step(self, update_failures=0, download_statuses=(), install_status=0):
        workflow = (ROOT.parent.parent / ".github/workflows/linux.yml").read_text()
        step = workflow.split("      - name: Install build tools\n        run: |\n", 1)[1]
        step = step.split("      - name:", 1)[0]
        script = "\n".join(line[10:] for line in step.splitlines())
        with tempfile.TemporaryDirectory() as directory:
            tools = Path(directory)
            log = tools / "calls"
            log.touch()
            sources = tools / "ubuntu.sources"
            sources.write_text("URIs: http://archive.ubuntu.com/ubuntu/\n"
                               "URIs: http://security.ubuntu.com/ubuntu/\n"
                               "URIs: http://ports.ubuntu.com/ubuntu-ports/\n"
                               "Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n")
            (tools / "sed").write_text(f"#!{sys.executable}\n" + f"""
import subprocess, sys
assert sys.argv[-1] == '/etc/apt/sources.list.d/ubuntu.sources', sys.argv
sys.exit(subprocess.call([{shutil.which('sed')!r}, *sys.argv[1:-1], {str(sources)!r}]))
""")
            # Simulate timeout(1) killing apt, without network access or root.
            (tools / "timeout").write_text(f"#!{sys.executable}\n" + f"""
from pathlib import Path
import sys
log = Path({str(log)!r})
calls = log.read_text().splitlines() if log.exists() else []
operation = 'update' if sys.argv[-1] == 'update' else 'install'
if '--download-only' in sys.argv:
    operation = 'download'
elif operation == 'install':
    assert '--no-download' in sys.argv
with log.open('a') as handle: handle.write(operation + '\\n')
if operation == 'update':
    sys.exit(124 if calls.count('update') < {update_failures} else 0)
if operation == 'download':
    statuses = {download_statuses!r}
    index = calls.count('download')
    sys.exit(statuses[index] if index < len(statuses) else 0)
sys.exit({install_status})
""")
            (tools / "sleep").write_text("#!/bin/sh\nexit 0\n")
            for tool in ("timeout", "sleep", "sed"):
                (tools / tool).chmod(0o755)
            (tools / "scripts/linux").mkdir(parents=True)
            zig = tools / "scripts/linux/install-zig.sh"
            zig.write_text("#!/bin/sh\nexit 0\n")
            zig.chmod(0o755)
            result = subprocess.run(["bash", "-eo", "pipefail", "-c", script], cwd=tools,
                                    env={**os.environ, "PATH": str(tools) + os.pathsep + os.environ["PATH"],
                                         "GITHUB_PATH": str(tools / "github-path")},
                                    capture_output=True, text=True, timeout=10)
            return result, log.read_text().splitlines(), sources.read_text()

    def test_ubuntu_mirror_keeps_arm_sources_and_signing_keys(self):
        result, _, sources = self.run_install_step()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(sources, "URIs: http://azure.archive.ubuntu.com/ubuntu/\n"
                                 "URIs: http://azure.archive.ubuntu.com/ubuntu/\n"
                                 "URIs: http://ports.ubuntu.com/ubuntu-ports/\n"
                                 "Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n")

    def test_update_timeout_is_retried_before_installing(self):
        result, calls, _ = self.run_install_step(update_failures=1)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, ["update", "update", "download", "install"])

    def test_repeated_update_failure_stops_before_installing(self):
        result, calls, _ = self.run_install_step(update_failures=10)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, ["update"] * 3)

    def test_successful_update_is_not_repeated(self):
        result, calls, _ = self.run_install_step()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, ["update", "download", "install"])

    def test_download_timeout_resumes_before_install(self):
        result, calls, _ = self.run_install_step(download_statuses=(124, 0))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(calls, ["update", "download", "download", "install"])

    def test_download_failures_stop_before_install(self):
        for statuses in [(100,), (124, 124)]:
            with self.subTest(statuses=statuses):
                result, calls, _ = self.run_install_step(download_statuses=statuses)
                self.assertEqual(result.returncode, statuses[-1], result.stderr)
                self.assertEqual(calls, ["update"] + ["download"] * len(statuses))

    def test_install_failure_is_not_swallowed(self):
        result, calls, _ = self.run_install_step(install_status=100)
        self.assertEqual(result.returncode, 100, result.stderr)
        self.assertEqual(calls, ["update", "download", "install"])

class LibraryTests(unittest.TestCase):
    def test_glibc_and_loader_stay_on_target(self):
        spec = importlib.util.spec_from_file_location("bundle_libraries", ROOT / "bundle-libraries.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        for name in ("libc.so.6", "libm.so.6", "libpthread.so.0", "ld-linux-aarch64.so.1"):
            self.assertTrue(module.SYSTEM_LIBRARIES.match(name))
        for name in ("libswiftCore.so", "libFoundation.so", "libcurl.so.4", "libstdc++.so.6", "libicuuc.so.74"):
            self.assertFalse(module.SYSTEM_LIBRARIES.match(name))

    def test_strip_elf_skips_non_elf_and_surfaces_strip_failures(self):
        spec = importlib.util.spec_from_file_location("bundle_libraries", ROOT / "bundle-libraries.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            script = root / "not-elf"
            script.write_text("#!/bin/sh\nexit 0\n")
            fake_strip = root / "strip"
            fake_strip.write_text("#!/bin/sh\necho 'bad elf' >&2\nexit 1\n")
            fake_strip.chmod(0o755)
            # Non-ELF files are skipped without invoking strip.
            module.strip_elf(script, str(fake_strip))
            # ELF files surface strip failures instead of swallowing them.
            elf = root / "fake.so"
            elf.write_bytes(b"\x7fELF" + b"\x00" * 16)
            with self.assertRaises(RuntimeError) as context:
                module.strip_elf(elf, str(fake_strip))
            self.assertIn("bad elf", str(context.exception))

if __name__ == "__main__":
    unittest.main()
