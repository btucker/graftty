import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

from probe import Probe


class ProbeCleanupTests(unittest.TestCase):
    def test_failed_unauthenticated_wake_is_stopped(self):
        with tempfile.TemporaryDirectory() as directory:
            Path(directory, "secrets.json").write_text("{}")
            probe = Probe(SimpleNamespace(state_dir=directory, url="https://worker.example"))
            probe.request = Mock(return_value={})
            probe.stop = Mock()
            with self.assertRaisesRegex(RuntimeError, "Unauthenticated wake succeeded"):
                probe.run()
            probe.stop.assert_called_once()
