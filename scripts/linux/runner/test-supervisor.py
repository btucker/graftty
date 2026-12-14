import hashlib
import io
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import supervisor as s


class SupervisorTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.base = self.root / "base"
        self.base.mkdir()
        (self.base / "VERSION").write_text("1.0.0")
        self.current = self.root / "current"
        self.current.symlink_to(self.base)
        self.settings = self.root / "settings"
        self.settings.mkdir()
        self.runner = s.Runner(self.current, self.settings, ["serve"])
        self.idle = dict(running=True, paneCount=0, repositoryCount=1, tailcat=True)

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


if __name__ == "__main__":
    unittest.main()
