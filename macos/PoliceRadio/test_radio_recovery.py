"""Deterministic synthetic tests for the P5 Cast police recovery path.

Pass the staging directory containing gamesub as the first argument.
"""
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest

import numpy as np

if __name__ == '__main__':
    sys.path.insert(0, str(Path(sys.argv.pop(1)).resolve()))


class RadioRecoveryTests(unittest.TestCase):
    def test_silent_dense_and_unfinished_windows_do_not_expand(self):
        from gamesub.p5_mid import _sparse_pairs
        samples = np.random.default_rng(7).normal(size=22050)
        self.assertFalse(_sparse_pairs(samples, 11025))
        self.assertFalse(_sparse_pairs(np.zeros_like(samples), 11025))
        self.assertFalse(_sparse_pairs(samples[:300], 11025))

    def test_pair_coordinates_are_bounded(self):
        from gamesub.p5_mid import _sparse_pairs
        samples = np.zeros(22050)
        for start, freq in ((6000, 710), (19000, 890)):
            t = np.arange(2000)
            samples[start:start+len(t)] = np.hanning(len(t)) * np.sin(2*np.pi*t*freq/11025)
        pairs = _sparse_pairs(samples, 11025)
        self.assertTrue(pairs)
        self.assertLessEqual(len(pairs), 3 * 48 * 47 // 2)
        self.assertTrue(all(0 <= h < (1 << 20) and 2 <= (h & 63) <= 62 for t,h in pairs))
        self.assertTrue(any(h & 63 > 32 for t,h in pairs))

    def test_longer_fit_recovers_short_local_phase_error(self):
        from gamesub.police_sequence import Sequence, Hyp
        rate = 11025
        seq = Sequence(SimpleNamespace(cfg=SimpleNamespace(rate=rate)), mode=1)
        rng = np.random.default_rng(45)
        block = seq.B
        ref = rng.normal(size=10 * block)
        ref[block:2*block] *= .25
        query = ref - .65 * np.roll(ref, 7)
        query[block:2*block] = np.roll(ref, 7)[block:2*block]
        by_time = np.array([(i, i * 64 + 3) for i in range(1, 10)])
        seq.features = lambda rid: (ref, by_time, {})
        seq.weight = lambda code: 1.
        hyp = Hyp('id', 'public', '', 1, 'mid', 0., 0.)
        hyp.hashes = set(map(tuple, by_time))
        result = seq._process(hyp, {'mid': query}, len(query)/rate, {'mid': query})
        self.assertTrue(result['ok'])
        self.assertAlmostEqual(hyp.aligned, 0., places=5)
        self.assertGreaterEqual(result['blocks'], 2)
        for i in hyp.blocks:
            self.assertTrue((i+1)*block/rate <= hyp.fit[0] or i*block/rate >= hyp.fit[1])

    def test_weak_common_prefix_waits_for_third_independent_block(self):
        from gamesub.police_sequence import Sequence, Hyp
        rate = 11025
        seq = Sequence(SimpleNamespace(cfg=SimpleNamespace(rate=rate)), mode=1)
        rng = np.random.default_rng(1024)
        block = seq.B
        ref = rng.normal(size=17 * block)
        query = rng.normal(size=17 * block)
        query[block:2*block] += .44 * ref[block:2*block]
        for i in (4, 10, 16):
            query[i*block:(i+1)*block] = ref[i*block:(i+1)*block]
        by_time = np.array([(i, i * 64 + 3) for i in range(1, 10)])
        seq.features = lambda rid: (ref, by_time, {})
        seq.weight = lambda code: 1.
        hyp = Hyp('id', 'public', '', 1, 'mid', 0., 0.)
        hyp.hashes = set(map(tuple, by_time))
        def step(piece):
            return seq._process(hyp, {'mid': piece}, len(piece)/rate, {'mid': piece})
        prefix = step(query[:14*block])
        self.assertEqual(prefix['blocks'], 2)
        self.assertFalse(prefix['ok'])
        self.assertTrue(step(query)['ok'])

    def test_interleave_only_for_single_unified_resource(self):
        from gamesub.compat_group import LegacyPoliceProvider
        def provider(backend):
            item = SimpleNamespace(id="police", backend=backend, config=SimpleNamespace(interval=.25))
            return LegacyPoliceProvider([item],phase="rescue")
        self.assertEqual(provider("police_target").minimum_interval, .25)
        self.assertEqual(provider("police_unified").minimum_interval, .125)


if __name__ == '__main__':
    unittest.main()
