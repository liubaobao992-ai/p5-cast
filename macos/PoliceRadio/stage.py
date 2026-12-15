"""Build a standalone, uninstalled GameSub package. Requires v2.2.5.2 and the local police library."""
import argparse
import ctypes
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

import numpy as np

HERE = Path(__file__).resolve().parent


def require(ok, label):
    if not ok:
        raise ValueError(label)


def reindex(root, package, tool):
    resources = json.loads((root / "resources.json").read_text())["resources"]
    item, = [r for r in resources if r["id"] == "police_unified"]
    index = root / item["index"]
    track = root / item["track_index"]
    spec = json.loads(index.read_text())
    meta = json.loads(track.read_text())
    require(meta["version"] == 1 and spec["frame_bits"] == 10 and
            spec["audio_revision"] == item["revision"] and
            spec["metadata_sha256"] == meta["metadata_sha256"] and
            spec["source_rows"] == meta["rows"], "incompatible indexes")

    def read(path, part, size):
        data = np.load(path.with_name(path.name.removesuffix("index.json") + part + ".npy"),
                       mmap_mode="r", allow_pickle=False)
        require(data.dtype == np.dtype("<u4") and data.shape == (size,) and
                data.flags.c_contiguous, part)
        return data

    slots, size = meta["track_slots"], meta["rows"]
    require(1 < slots <= 2**22 and 0 < size < 2**32, "index size")
    counts = read(index, "counts", 2**20)
    bounds = read(track, "offsets", slots+1)
    rows = read(track, "packed", size)
    require(hashlib.sha256(rows).hexdigest() == meta["packed_sha256"], "source checksum")
    offsets = np.zeros(len(counts)+1, dtype="<u8")
    np.cumsum(counts, dtype=offsets.dtype, out=offsets[1:])
    require(offsets[-1] == size and counts.max() <= 60000, "index counts")
    cursor = offsets.copy()
    result = np.lib.format.open_memmap(package / "p5_full.npy", mode="w+", dtype="<u4", shape=(size,))
    fill = ctypes.CDLL(str(tool)).transpose_posts
    fill.argtypes = [ctypes.c_void_p]*5 + [ctypes.c_uint32]*2
    status = fill(*(x.ctypes.data for x in (bounds, rows, offsets, cursor, result)), slots, size)
    require(status == 0 and np.array_equal(cursor[:-1], offsets[1:]), "invalid transpose")
    result.flush()
    binding = {k:spec[k] for k in ("audio_revision", "metadata_sha256", "signature", "source_rows", "frame_bits")}
    binding["payload_sha256"] = hashlib.sha256(result).hexdigest()
    (package / "p5_index.json").write_text(json.dumps(binding, indent=2)+"\n")


def stage(source, root, out):
    src = source / "scripts/gamesub"
    out.mkdir(parents=True, exist_ok=False)
    package = out / "gamesub"
    with TemporaryDirectory(dir=out) as temp:
        work = Path(temp)
        shutil.copytree(src / "native/compat", work / "native/compat")
        shutil.copytree(src / "python/gamesub", work / "python/gamesub",
                        ignore=shutil.ignore_patterns("__pycache__", "*.pyc", "*.dylib", "*.dll"))
        def run(*args):
            subprocess.run(args, cwd=work, check=True)
        run("/usr/bin/patch", "-f", "-p1", "-i", HERE / "police-search.patch")
        (work / "python/gamesub").rename(package)
        shutil.copy2(HERE / "p5_mid.py", package)
        compat = package / "libgamesub_compat.dylib"
        run("clang++", "-std=c++20", "-O3", "-fvisibility=hidden", "-Wall", "-Wextra",
            "-dynamiclib", *sorted((work / "native/compat").glob("*.cpp")),
            "-Wl,-install_name,@rpath/libgamesub_compat.dylib", "-o", compat)
        run("codesign", "-f", "-s", "-", compat)
        run("codesign", "--verify", "--strict", compat)
        run("clang", "-O3", "-dynamiclib", HERE / "reindex.c", "-o", "reindex.dylib")
        reindex(root, package, work / "reindex.dylib")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("source", "root", "out"):
        parser.add_argument(key, type=Path)
    args = parser.parse_args()
    stage(args.source.resolve(), args.root.resolve(), args.out.absolute())
