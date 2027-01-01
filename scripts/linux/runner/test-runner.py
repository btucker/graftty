#!/usr/bin/env python3
"""Check the archive-to-image boundary without a Docker daemon."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent


class RunnerBuildTests(unittest.TestCase):
    def test_architecture_and_private_build_context(self):
        cache = "ghcr.io/example/graftty-runner:cache-x86_64"
        cached = ["--cache-from", f"type=registry,ref={cache}", "--build-arg", "BUILDKIT_INLINE_CACHE=1",
                  "--build-arg", "PACKAGES_WEEK=2026-52"]
        for architecture, platform, environment, extra in (
                ("x86_64", "linux/amd64", {}, []), ("aarch64", "linux/arm64", {}, []),
                ("x86_64", "linux/amd64", {"GRAFTTY_RUNNER_CACHE_IMAGE": cache,
                                            "GRAFTTY_RUNNER_PACKAGES_WEEK": "2026-52"}, cached)):
            with self.subTest(architecture=architecture, cached=bool(extra)), tempfile.TemporaryDirectory() as directory:
                scratch = Path(directory)
                archive = scratch / f"graftty-linux-1.2.3-{architecture}.tar.gz"
                archive.write_bytes(b"fixture archive")
                (scratch / "private-key").write_text("must never enter the context")
                record = scratch / "record.json"
                docker = scratch / "docker"
                docker.write_text(f"#!{sys.executable}\n" + """
import json, os, pathlib, sys
context = pathlib.Path(sys.argv[-1])
pathlib.Path(os.environ['RECORD']).write_text(json.dumps({
    'args': sys.argv[1:], 'context': str(context),
    'files': sorted(p.name for p in context.iterdir()),
    'archive': (context / 'graftty-linux.tar.gz').read_text(),
}))
""")
                docker.chmod(0o755)
                result = subprocess.run(["bash", str(ROOT / "build.sh"), str(archive), "graftty-runner:test"],
                                        env={**os.environ, "PATH": str(scratch) + os.pathsep + os.environ["PATH"],
                                             "RECORD": str(record), **environment}, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                built = json.loads(record.read_text())
                self.assertEqual(built["args"][:-1], ["build", "--platform", platform, "--tag", "graftty-runner:test"] + extra)
                self.assertEqual(built["files"], ["Dockerfile", "graftty-linux.tar.gz", "install-packages.sh", "supervisor.py"])
                self.assertEqual(built["archive"], "fixture archive")
                self.assertFalse(Path(built["context"]).exists(), "Temporary build context was left behind")

    def test_rejects_unknown_architecture(self):
        result = subprocess.run(["bash", str(ROOT / "build.sh"), "/tmp/graftty-linux-1.2.3-mips.tar.gz"],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 64)
        self.assertIn("architecture", result.stderr)


class RunnerLayerTests(unittest.TestCase):
    def test_unchanged_libraries_and_packages_have_their_own_layers(self):
        recipe = (ROOT / "Dockerfile").read_text()
        final = recipe[recipe.rindex("\nFROM "):]
        packages = final.index("&& /tmp/install-packages.sh")
        libraries = final.index("COPY --from=bundle /bundle-lib /opt/graftty-base/lib")
        application = final.index("COPY --from=bundle /bundle /opt/graftty-base")
        self.assertLess(final.index("ARG PACKAGES_WEEK"), packages)
        self.assertLess(packages, libraries)
        self.assertLess(libraries, application)
        self.assertNotIn("ADD graftty-linux", final)


class RunnerPackageTests(unittest.TestCase):
    def install(self, slow):
        """Runs the script with a stand-in for apt-get that hangs on the `slow` servers."""
        with tempfile.TemporaryDirectory() as directory:
            scratch = Path(directory)
            sources, log = scratch / "ubuntu.sources", scratch / "log"
            sources.write_text("URIs: http://archive.ubuntu.com/ubuntu/\nURIs: http://security.ubuntu.com/ubuntu/\n")
            usual, used = scratch / "archives", scratch / "used"
            usual.mkdir()
            apt = scratch / "apt-get"
            apt.write_text(f"#!{sys.executable}\n" + """
import os, pathlib, sys, time
sources = pathlib.Path(os.environ['GRAFTTY_APT_SOURCES']).read_text()
servers = sorted({line.split('/')[2] for line in sources.splitlines()})
with open(os.environ['LOG'], 'a') as log:
    print(' '.join(servers), 'download' if '--download-only' in sys.argv else 'update' if 'update' in sys.argv else 'install', file=log)
usual = pathlib.Path(os.environ['USUAL'])
folder = pathlib.Path(next((a.split('=', 1)[1] for a in sys.argv if a.startswith('Dir::Cache::archives=')), usual))
if 'update' in sys.argv:
    # Ubuntu's image does this in /etc/apt/apt.conf.d/docker-clean.
    for package in usual.glob('*.deb'): package.unlink()
elif '--download-only' in sys.argv:
    (folder / (servers[0] + '.deb')).touch()
    if servers[0] in os.environ['SLOW'].split(): time.sleep(60)
else:
    pathlib.Path(os.environ['USED']).write_text('\\n'.join([str(folder)] + sorted(p.name for p in folder.glob('*.deb'))))
""")
            apt.chmod(0o755)
            result = subprocess.run(["sh", str(ROOT / "install-packages.sh"), "git"], capture_output=True, text=True, timeout=30,
                                    env={**os.environ, "PATH": str(scratch) + os.pathsep + os.environ["PATH"], "LOG": str(log),
                                         "USUAL": str(usual), "USED": str(used), "SLOW": " ".join(slow),
                                         "GRAFTTY_APT_SOURCES": str(sources), "GRAFTTY_APT_SECONDS": "2"})
            self.assertEqual(result.returncode, 0, result.stderr)
            folder, *self.downloads = used.read_text().splitlines()
            self.assertFalse(Path(folder).exists(), "The downloads were left in the image")
            return log.read_text().splitlines()

    def test_uses_the_nearest_server_while_it_is_fast(self):
        azure = "azure.archive.ubuntu.com"
        self.assertEqual(self.install([]), [f"{azure} update", f"{azure} download", f"{azure} install"])

    def test_leaves_a_server_that_is_too_slow(self):
        azure, main = "azure.archive.ubuntu.com", "archive.ubuntu.com"
        self.assertEqual(self.install([azure]), [f"{azure} update", f"{azure} download",
                                                 f"{main} update", f"{main} download", f"{main} install"])

    def test_takes_its_time_when_every_server_is_slow(self):
        main = "archive.ubuntu.com"
        self.assertEqual(self.install(["azure.archive.ubuntu.com", main])[-2:], [f"{main} update", f"{main} install"])
        self.assertEqual(self.downloads, [f"{main}.deb", "azure.archive.ubuntu.com.deb"], "Finished downloads were lost")


class RunnerTagTests(unittest.TestCase):
    def test_full_versions_and_latest(self):
        for version, tags in (("v1.2.3", ["1.2.3", "latest"]),
                              ("v1.2.3-beta.2", ["1.2.3-beta.2"]),
                              ("v1.2.3+notarized.1", ["1.2.3_notarized.1", "latest"]),
                              ("v1.2.3-beta.2+build.4", ["1.2.3-beta.2_build.4"])):
            with self.subTest(version=version):
                result = subprocess.run(["bash", str(ROOT / "tags.sh"), version], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.splitlines(), tags)

    def test_invalid_versions_do_not_publish_tags(self):
        for version in ("latest", "../escape", "v1.2.3-beta.01", "v1.2.3+" + "x" * 128):
            with self.subTest(version=version):
                result = subprocess.run(["bash", str(ROOT / "tags.sh"), version], capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")


if __name__ == "__main__":
    unittest.main()
