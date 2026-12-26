"""The one-time re-derive keeps trying when aw-server isn't up yet at start-up."""

import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from ttserver.app import Relay  # noqa: E402
from ttserver.store import Store  # noqa: E402


class FlakyAW:
    """Refuses connections for the first `fails` calls, like aw-server still starting."""

    def __init__(self, fails):
        self.fails = fails

    def buckets(self):
        if self.fails:
            self.fails -= 1
            raise ConnectionRefusedError(111, "Connection refused")
        return {}


class RederiveRetry(unittest.TestCase):
    def test_failure_is_retried_until_it_succeeds(self):
        with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as d:
            relay = Relay(Store(f"{d}/tt.db"), FlakyAW(fails=2))
            relay.backup_dir = f"{d}/backups"
            self.assertFalse(relay.try_rederive())
            self.assertFalse(relay.try_rederive())
            self.assertTrue(relay.try_rederive())
            self.assertIsNotNone(relay.store.meta("fusion_version"))

    def test_nothing_to_do_without_a_backup_dir(self):
        with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as d:
            relay = Relay(Store(f"{d}/tt.db"), FlakyAW(fails=5))
            self.assertTrue(relay.try_rederive())


if __name__ == "__main__":
    unittest.main()
