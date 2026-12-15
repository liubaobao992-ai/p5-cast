"""Exercise the patched discovery worker in a staged GameSub package."""
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import patch

if __name__ == "__main__":
    package = Path(sys.argv.pop(1)).resolve()
    if not (package / "gamesub" / "priority_verify.py").is_file():
        raise SystemExit("Expected the staged directory containing gamesub")
    sys.path.insert(0, str(package))


class ScheduleTests(unittest.TestCase):
    def setUp(self):
        from gamesub.priority_verify import DiscoveryWorker
        provider = SimpleNamespace(minimum_interval=0.25, complete_resources={"police_unified"})
        with patch("threading.Thread.start"):
            self.worker = DiscoveryWorker(provider, source="rescue")
        resource = SimpleNamespace(id="police_unified", config=SimpleNamespace(warmup=1.5))
        self.groups = {"police": [SimpleNamespace(resource=resource, generation=0)]}

    def submit(self, time, count, segment=0, rate=48000):
        window = SimpleNamespace(end=time, sample_end=count, pcm_segment=segment,
                                 rate=rate, samples=range(2 * rate))
        self.worker.pending = None
        self.worker.submit(window, self.groups)
        return self.worker.pending is not None

    def test_jitter_preserves_sample_grid_and_real_timestamps(self):
        self.assertTrue(self.submit(10.002, 72000))
        self.assertFalse(self.submit(10.127, 78000))
        self.assertTrue(self.submit(10.250, 84000))
        self.assertEqual(self.worker.last_submitted, 10.250)
        self.assertFalse(self.submit(10.258, 84000))
        self.assertTrue(self.submit(10.501, 96000))

    def test_reset_forgets_both_clocks(self):
        self.assertTrue(self.submit(10, 72000))
        self.worker.reset()
        self.assertTrue(self.submit(10.002, 72000))

    def test_discontinuity_or_new_rate_uses_original_deadline(self):
        self.assertTrue(self.submit(10, 72000))
        self.assertFalse(self.submit(10.125, 90000, segment=80000))
        self.assertFalse(self.submit(10.125, 96000, rate=44100))
        self.assertTrue(self.submit(10.25, 96000, segment=80000))

    def test_no_sample_clock_uses_original_deadline(self):
        self.assertTrue(self.submit(10, None, None))
        self.assertFalse(self.submit(10.125, None, None))
        self.assertTrue(self.submit(10.25, None, None))


if __name__ == "__main__":
    unittest.main()
