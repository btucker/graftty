from contextlib import ExitStack
import hashlib
import io
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import supervisor as s


class RunnerTestCase(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.stack.enter_context(patch.dict(s.os.environ, {"HOME": str(self.root)}, clear=True))
        self.base = self.root / "base"
        self.base.mkdir()
        (self.base / "VERSION").write_text("1.0.0")
        self.current = self.root / "current"
        self.current.symlink_to(self.base)
        self.settings = self.root / "settings"
        self.settings.mkdir()
        self.runner = s.Runner(self.current, self.settings, ["serve"])
        self.idle = dict(running=True, paneCount=0, repositoryCount=1, tailcat=True)


class SupervisorTests(RunnerTestCase):
    def test_stable_upgrade_only(self):
        self.assertGreater(s.stable_version("1.10.0"), s.stable_version("1.9.0"))
        for version in ("1.0.1-beta.1", "../latest"):
            with self.assertRaises(ValueError):
                s.stable_version(version)
        for version in ("1.0.0", "0.9.0"):
            with patch.object(s.subprocess, "check_output", return_value=s.RELEASES + "/tag/v" + version):
                self.assertIsNone(self.runner.stage())

    def test_invalid_latest_is_not_reported_as_current(self):
        with patch.object(s.subprocess, "check_output", return_value=s.RELEASES + "/latest"):
            with self.assertRaises(ValueError):
                self.runner.stage()

    def test_disabled_during_download(self):
        runner = self.runner
        runner.automatic.touch()
        def stage():
            runner.automatic.unlink()
            return self.root / "next"
        with patch.object(runner, "status", return_value=self.idle), patch.object(runner, "stage", stage), \
             patch.object(runner, "replace") as replace:
            runner.check(False)
            replace.assert_not_called()
        self.assertEqual((self.settings / "phase").read_text(), "idle")

    def test_automatic_schedule_and_manual_override(self):
        runner = self.runner
        runner.automatic.touch()
        self.assertTrue(runner.due())
        with patch.object(runner, "status", return_value=self.idle), patch.object(runner, "stage", return_value=None):
            runner.check(False)
        self.assertFalse(runner.due())
        with patch.object(s.time, "monotonic", return_value=runner.next_check):
            self.assertTrue(runner.due())
        runner.manual.touch()
        self.assertTrue(runner.due())

    def test_busy_after_download(self):
        runner = self.runner
        (self.settings / "automatic").touch()
        with patch.object(runner, "status", side_effect=[self.idle, dict(self.idle, paneCount=1)]), \
             patch.object(runner, "stage", return_value=self.root / "next"), patch.object(runner, "replace") as replace:
            runner.check(False)
            replace.assert_not_called()
        self.assertEqual((self.settings / "phase").read_text(), "waiting")

    def test_no_download_before_opt_in_or_while_busy(self):
        with patch.object(self.runner, "stage") as stage, patch.object(self.runner, "status", return_value=dict(self.idle, paneCount=1)):
            self.assertFalse(self.runner.due())
            (self.settings / "check-now").touch()
            self.assertTrue(self.runner.due())
            self.runner.check(True)
            stage.assert_not_called()
            self.assertTrue(self.runner.manual.exists())
            self.assertFalse(self.runner.due())

    def test_download_rejects_bad_checksum_and_escape(self):
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode="w:gz") as tar:
            tar.addfile(tarfile.TarInfo("../outside"))
        for digest in ("0" * 64, hashlib.sha256(data.getvalue()).hexdigest()):
            with self.assertRaises(ValueError):
                s.extract(io.BytesIO(data.getvalue()), digest, self.root / "target")
        self.assertFalse((self.root / "outside").exists())

    @unittest.skipUnless(hasattr(tarfile, "data_filter"), "Requires the image Python tar filters")
    def test_download_from_end_of_file(self):
        with tempfile.TemporaryFile() as archive:
            with tarfile.open(fileobj=archive, mode="w:gz") as tar:
                item = tarfile.TarInfo("VERSION")
                item.size = 5
                tar.addfile(item, io.BytesIO(b"1.0.1"))
            archive.seek(0)
            checksum = hashlib.sha256(archive.read()).hexdigest()
            target = self.root / "target"
            s.extract(archive, checksum, target)
            self.assertEqual((target / "VERSION").read_text(), "1.0.1")

    def test_replacement_validation(self):
        self.assertTrue(s.ready(self.idle, self.idle))
        for key, value in (("running", False), ("tailcat", False), ("repositoryCount", 0)):
            self.assertFalse(s.ready(self.idle, dict(self.idle, **{key: value})))

    def test_failed_start_reverts_bundle(self):
        candidate = self.root / "next"
        candidate.mkdir()
        starts = []
        with patch.object(self.runner, "stop"), patch.object(self.runner, "start", side_effect=lambda: starts.append(self.current.resolve())), \
             patch.object(self.runner, "wait_ready", return_value=False):
            with self.assertRaises(RuntimeError):
                self.runner.replace(candidate, self.idle)
        self.assertEqual(starts, [candidate, self.base])
        self.assertEqual(self.current.resolve(), self.base)


class ClaudeUpdateTests(RunnerTestCase):
    def setUp(self):
        super().setUp()
        self.launcher = self.root / ".local/bin/claude"
        self.launcher.parent.mkdir(parents=True)
        self.versions = self.root / ".local/share/claude/versions"
        self.versions.mkdir(parents=True)
        for version in ("1", "2"):
            tool = self.versions / version
            tool.write_text("""#!/bin/sh
set -eu
echo "$*" >> "$HOME/calls"
case "$*" in
    update) /bin/ln -sf "$HOME/.local/share/claude/versions/2" "$0" ;;
    --version) /usr/bin/readlink "$0" ;;
    *) exit 1 ;;
esac
""")
            tool.chmod(0o755)
        self.launcher.symlink_to(self.versions / "1")
        self.calls = self.root / "calls"
        self.runner.automatic.touch()
        self.stack.enter_context(patch.object(self.runner, "status", return_value=self.idle))
        self.stage = self.stack.enter_context(patch.object(self.runner, "stage", return_value=None))

    def test_automatic_update_when_bundle_current(self):
        self.runner.check(False)
        self.assertEqual(self.launcher.resolve(), self.versions / "2")
        self.assertEqual(self.calls.read_text().splitlines(), ["update", "--version"])
        self.assertEqual((self.settings / "phase").read_text(), "updated")
        self.runner.check(False)
        self.assertEqual((self.settings / "phase").read_text(), "current")

    def test_manual_with_background_updates_disabled(self):
        self.runner.automatic.unlink()
        self.runner.manual.touch()
        s.os.environ["DISABLE_AUTOUPDATER"] = "1"
        self.runner.check(True)
        self.assertEqual(self.launcher.resolve(), self.versions / "2")
        self.assertFalse(self.runner.manual.exists())

    def test_busy_then_idle(self):
        self.runner.status.return_value = dict(self.idle, paneCount=1)
        self.runner.check(False)
        self.assertFalse(self.calls.exists())
        self.runner.status.return_value = self.idle
        self.runner.check(False)
        self.assertTrue(self.calls.exists())

    def test_skip_missing_and_custom_commands(self):
        self.launcher.unlink()
        self.runner.check(False)
        self.launcher.write_text('#!/bin/sh\ntouch "$HOME/calls"\n')
        self.launcher.chmod(0o755)
        self.runner.check(False)
        custom = self.root / "custom"
        self.launcher.rename(custom)
        self.launcher.symlink_to(custom)
        self.runner.check(False)
        self.assertFalse(self.calls.exists())

    def test_respect_update_controls(self):
        for key in ("DISABLE_UPDATES", "DISABLE_AUTOUPDATER"):
            with patch.dict(s.os.environ, {key: "1"}):
                self.runner.check(False)
            config = self.root / ".claude/settings.json"
            config.parent.mkdir(exist_ok=True)
            config.write_text(s.json.dumps({"env": {key: "1"}}))
            self.runner.check(False)
            config.unlink()
        with patch.dict(s.os.environ, {"DISABLE_UPDATES": "true"}):
            self.runner.check(True)
        self.assertFalse(self.calls.exists())

    def test_disabled_while_checking_idle(self):
        def status():
            self.runner.automatic.unlink()
            return self.idle
        self.runner.status.side_effect = status
        self.runner.check(False)
        self.assertFalse(self.calls.exists())
        self.stage.assert_not_called()
        self.assertEqual((self.settings / "phase").read_text(), "idle")

    def test_relative_config_uses_claude_working_directory(self):
        s.os.environ["CLAUDE_CONFIG_DIR"] = "config"
        config = self.root / "config/settings.json"
        config.parent.mkdir()
        config.write_text('{"env":{"DISABLE_AUTOUPDATER":"1"}}')
        self.runner.check(False)
        self.assertFalse(self.calls.exists())

    def test_malformed_settings_do_not_block_bundle(self):
        config = self.root / ".claude/settings.json"
        config.parent.mkdir()
        for invalid in ("null", '{"env":null}', "{"):
            with self.subTest(invalid=invalid):
                config.write_text(invalid)
                self.stage.reset_mock()
                self.runner.check(False)
                self.stage.assert_called_once()
                self.assertFalse(self.calls.exists())
                self.assertEqual((self.settings / "phase").read_text(), "failed")

    def test_failed_update_does_not_block_bundle(self):
        self.launcher.write_text("#!/bin/sh\nexit 1\n")
        self.stage.return_value = self.root / "next"
        with patch.object(self.runner, "replace") as replace:
            self.runner.check(False)
            replace.assert_called_once_with(self.stage.return_value, self.idle)
        self.assertEqual((self.settings / "phase").read_text(), "failed")


if __name__ == "__main__":
    unittest.main()
