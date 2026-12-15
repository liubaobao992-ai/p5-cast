"""Regression checks for the optional police search index and its builder."""
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from p5_mid import expanded_search


@dataclass(frozen=True)
class Config:
    max_postings: int = 1000


class SearchTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name)
        self.spec = dict(audio_revision="A", metadata_sha256="B", signature="S",
                         source_rows=3, frame_bits=10, binding="metadata_sha256")
        self.stock = SimpleNamespace(frame_bits=10, meta=self.spec.copy(), cap=1000,
                                     counts=np.array([0, 2, 1], dtype="<u4"))
        self.lib = SimpleNamespace(posting_index=self.stock, cfg=Config())
        self.file = self.path / "p5_index.json"
        self.file.write_text(json.dumps(self.spec))
        np.save(self.path / "p5_full.npy", np.array([1025, 2049, 2048], dtype="<u4"))

    def test_separate_read_only_view(self):
        view = expanded_search(self.lib, self.path)
        self.assertEqual(view.posting_index.offsets.tolist(), [0, 0, 2, 3])
        self.assertFalse(view.posting_index.packed.flags.writeable)
        self.assertEqual(view.cfg.max_postings, view.posting_index.cap)
        self.assertIs(self.lib.posting_index, self.stock)
        self.assertFalse(hasattr(self.stock, "packed"))
        self.assertEqual(self.stock.cap, self.lib.cfg.max_postings)
        self.assertEqual(self.stock.cap, 1000)

    def test_missing_index(self):
        self.file.unlink()
        self.assertIsNone(expanded_search(self.lib, self.path))

    def test_stale_revision(self):
        self.stock.meta["audio_revision"] = "new"
        with self.assertWarnsRegex(RuntimeWarning, "revision changed"):
            self.assertIsNone(expanded_search(self.lib, self.path))

    def test_bad_length(self):
        np.save(self.path / "p5_full.npy", np.array([1, 2], dtype="<u4"))
        with self.assertWarnsRegex(RuntimeWarning, "incomplete"):
            self.assertIsNone(expanded_search(self.lib, self.path))

    def test_transpose_includes_last_track(self):
        import stage
        tool = self.path / "reindex.dylib"
        subprocess.run(["clang", "-dynamiclib", HERE / "reindex.c", "-o", tool], check=True)
        item = dict(id="police_unified", index="ref.index.json",
                    track_index="track.index.json", revision="A")
        (self.path / "resources.json").write_text(json.dumps({"resources": [item]}))
        (self.path / item["index"]).write_text(json.dumps(self.spec))
        rows = np.array([(1 << 20) | 1, 2, (1 << 20) | 1], dtype="<u4")
        metadata = dict(version=1, track_slots=3, rows=3, metadata_sha256="B",
                        packed_sha256=hashlib.sha256(rows).hexdigest())
        (self.path / item["track_index"]).write_text(json.dumps(metadata))
        counts = np.zeros(2**20, dtype="<u4")
        counts[:3] = self.stock.counts
        np.save(self.path / "ref.counts.npy", counts)
        np.save(self.path / "track.offsets.npy", np.array([0, 0, 1, 3], dtype="<u4"))
        np.save(self.path / "track.packed.npy", rows)
        stage.reindex(self.path, self.path, tool)
        view = expanded_search(self.lib, self.path)
        self.assertEqual(view.posting_index.packed.tolist(), [1025, 2049, 2048])


if __name__ == "__main__":
    unittest.main()
