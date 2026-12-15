"""Optional complete police postings for the mid-mix rescue pass only."""
from copy import copy
from dataclasses import replace
import json
from pathlib import Path
import warnings

import numpy as np


def expanded_search(library, directory=None):
    directory = Path(__file__).parent if directory is None else Path(directory)
    binding = directory / "p5_index.json"
    if not binding.is_file():
        return None
    source = library.posting_index
    try:
        spec = json.loads(binding.read_text(encoding="utf-8"))
        if any(spec[k] != source.meta[k] for k in (
            "audio_revision", "metadata_sha256", "signature", "source_rows", "frame_bits"
        )):
            raise ValueError("police resource revision changed")
        if source.frame_bits != 10 or source.meta["binding"] != "metadata_sha256":
            raise ValueError("unexpected posting format")
        values = np.load(directory / "p5_full.npy", mmap_mode="r", allow_pickle=False)
        offsets = np.zeros(len(source.counts) + 1, dtype="<u8")
        np.cumsum(source.counts, dtype=offsets.dtype, out=offsets[1:])
        if (values.dtype != np.dtype("<u4") or values.shape != (spec["source_rows"],)
                or len(values) != int(offsets[-1]) or source.counts.max() > 60000):
            raise ValueError("incomplete police postings")
        # Only replace the searcher's read-only lookup view. Verification still
        # uses the upstream index, its weights and the original input samples.
        search = copy(library)
        search.posting_index = copy(source)
        search.posting_index.offsets = offsets
        search.posting_index.packed = values
        search.posting_index.cap = 60000
        search.cfg = replace(library.cfg, max_postings=search.posting_index.cap)
        return search
    except (OSError, ValueError, TypeError, KeyError, AttributeError, EOFError) as exc:
        warnings.warn(f"Using stock police search: {exc}", RuntimeWarning)
        return None


def _sparse_pairs(samples, rate):
    """Find pairs spanning sparse speech bursts separated by a quiet interval."""
    from scipy.ndimage import maximum_filter1d
    from .vendor import stft
    from .fingerprint import HOP

    if rate != 11025 or len(samples) < 512:
        return ()
    spec = np.abs(stft.stft(samples, n_fft=512, hop_length=HOP,
                           window=np.hanning(514)[1:-1])).T[:, :181]
    spec[:, :12] = 0
    # Restrict this search to sparse windows with two separated groups of
    # strong peaks. Silence, dense music and continuous tones do not qualify.
    threshold = spec.max() * 10**(-24 / 20)
    peaks = np.argwhere((spec > threshold) & (spec >= maximum_filter1d(spec, 3, axis=1)))
    if not 6 <= len(peaks) <= 80:
        return ()
    active = np.unique(peaks[:, 0])
    if (len(active) < 4 or active[-1] < len(spec) - 12
            or np.diff(active).max() < 12 or active[-1] - active[0] < 24):
        return ()
    selected = peaks[np.argsort(-spec[tuple(peaks.T)])[:48]]
    times, bins = selected.T
    # Each real pair may straddle an FFT boundary. Try neighbouring time
    # separations only for retrieval. Waveform verification uses original PCM.
    dt = times[None, :] - times[:, None]
    df = bins[None, :] - bins[:, None]
    source, target = np.where((dt >= 1) & (dt <= 63) & (np.abs(df) < 31))
    code = (bins[source] << 12) | ((df[source, target] & 63) << 6)
    delta = dt[source, target]
    out = []
    for shift in (-1, 0, 1):
        sep = delta + shift
        ok = (sep >= 2) & (sep <= 62)
        out.extend(zip(times[source][ok].tolist(), (code[ok] | sep[ok]).tolist()))
    return out


def supplement(search, query, samples, duration):
    """Second pass for the mid mix. Only called after a miss on the stock query."""
    from collections import defaultdict
    from scipy import signal
    from .police_fingerprint import fast_analyzer
    from .vendor.landmark import landmarks2hashes
    from .fingerprint import HOP

    if not hasattr(search, "detail"):
        search.detail = fast_analyzer(140)
        search.detail.maxpairsperpeak = 9
        search.highpass = signal.butter(3, 300, btype="high", fs=search.cfg.rate, output="sos")
    extra = signal.sosfilt(search.highpass, samples)
    details = defaultdict(set, {h: set(ts) for h, ts in query.items()})
    for phase in (HOP//4, 3*HOP//4):
        peaks = search.detail.find_peaks(extra[phase:], search.cfg.rate)
        for t, code in landmarks2hashes(search.detail.peaks2landmarks(peaks)):
            details[int(code)].add(int(t))
    rows = search._candidates(details, duration, short_rescue=True)
    if rows:
        return rows
    pairs = _sparse_pairs(samples, search.cfg.rate)
    if not pairs:
        return []
    sparse = defaultdict(set, {h: set(ts) for h, ts in query.items()})
    for t, code in pairs:
        sparse[code].add(t)
    return search._candidates(sparse, duration, short_rescue=True)
