#!/usr/bin/env python3
"""Where the seconds of a cold-start attempt went, counted in frames on the air.

Each end records itself continuously (cold_start.py), and its own frames are by far the loudest
thing in its own recording. Frame starts are found there by matched filter on the chirp every
profile shares, keeping peaks within 10 dB of the loudest (an end's own frames all play at one
level; the much weaker peer frames and in-frame correlation sidelobes fall below). Each start is
placed on the attempt's clock (time zero = both ends running) through the recording's start time on
the host clock: the Mac's from its first audio callback, a phone's from logcat's epoch time of its
`rec_pcm begin` line corrected by the measured device offset (both within a few hundred ms).

Phases, from the event timeline:
  discovery     0 to the first `peer-found` at either end
  association   to the moment both ends report the connection active
  first message to the first sender's `receipt-confirmed`
  second message to the second sender's `receipt-confirmed`
On the frame bearer every frame is one profile frame, about 4 s, whether it carries a beacon, an
association message, the short text or a receipt.

Usage: cold_start_airtime.py BLOCK [DIRECTORY]   -> one Markdown row per attempt
"""
import json
from pathlib import Path
import re
import sys
import tempfile

import numpy as np
from scipy.signal import fftconvolve

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
SR = 48000
_HEAD = None


def head():
    global _HEAD
    if _HEAD is None:
        from scrambler_air_screen import Codec
        codec = Codec(tempfile.mkdtemp(prefix="airtime-"))
        prof = codec.profile(14)
        _, cap, _ = codec.sizes(prof)
        _HEAD = codec.encode(prof, bytes(cap))[:4096].astype(np.float64)
    return _HEAD


def own_frames(x):
    """Sample indices of the loudest family of chirp peaks (this end's own frames)."""
    m = np.abs(fftconvolve(x.astype(np.float64), head()[::-1], mode="valid"))
    work = m.copy()
    top = m.max()
    out = []
    while True:
        k = int(np.argmax(work))
        if work[k] < top / 3.16:
            break
        out.append((k, work[k] / top))
        work[max(0, k - 3 * SR):k + 3 * SR] = 0
    return sorted(out)


def recording_start_host(f, folder, end):
    if end == "mac":
        return f["mac_recording"]["first_sample_host"], np.load(folder / "mac-mic.npy")
    line = f.get(f"{end}_rec_begin") or ""
    m = re.match(r"\s*(\d+\.\d+)\s", line)
    raw = np.fromfile(folder / f"{end}-mic.pcm", "<i2").reshape(-1, 2).astype(np.float32) / 32768
    if not m:
        return None, raw[:, 0]
    return float(m.group(1)) + f[f"{end}_clock"]["host_minus_device_s"], raw[:, 0]


def events(folder, f):
    out = []
    for line in (folder / "timeline.txt").read_text().splitlines():
        parts = line.split()
        if len(parts) >= 2:
            out.append((float(parts[0]), parts[1], dict(re.findall(r"(\w+)=(\S+)", line))))
    return out


def ledger(folder):
    f = json.loads((folder / "attempt.json").read_text())
    ends = list(f["ends"])
    ev = events(folder, f)
    found = [t for t, e, d in ev if d.get("kind") == "peer-found"]
    active = {e: t for t, e, d in reversed(ev) if d.get("kind") == "connection" and d.get("state") == "active"}
    receipts = sorted(t for t, e, d in ev if d.get("kind") == "transfer" and d.get("dir") == "out"
                      and d.get("outcome") == "receipt-confirmed")
    t_found = min(found) if found else None
    t_conn = max(active.values()) if len(active) == 2 else None
    bounds = [0.0, t_found, t_conn] + receipts[:2] + [None] * (2 - len(receipts[:2]))
    cand = {}
    for end in ends:
        start, x = recording_start_host(f, folder, end)
        cand[end] = None if start is None else [(start + k / SR - f["t0_host"], r) for k, r in own_frames(x)]
    # A frame found loud in both recordings (a near peer can be within 10 dB of an end's own frames)
    # belongs to the end whose recording hears it louder relative to that recording's loudest.
    frames = {}
    for end in ends:
        other = [o for o in ends if o != end][0]
        if cand[end] is None:
            frames[end] = None
            continue
        frames[end] = [t for t, r in cand[end]
                       if not any(abs(t - u) < 1.0 and q > r for u, q in (cand[other] or []))]
    counts = []
    for i in range(4):
        lo, hi = bounds[i], bounds[i + 1]
        if lo is None or hi is None:
            counts.append(None)
            continue
        counts.append({e: sum(1 for t in (frames[e] or []) if lo - 0.5 <= t < hi - 0.5) for e in ends})
    return f, ends, bounds, counts, frames


def fmt(v):
    return "-" if v is None else f"{v:.1f}"


def main():
    block = sys.argv[1]
    root = Path(sys.argv[2] if len(sys.argv) > 2 else Path.home() / "dev/cyrinx-artifacts/garage/coldstart-20261202")
    print("| Attempt | Result | Peer first heard (s) | Frames before | Both connected (s) | Frames in association "
          "| First receipt (s) | Frames for it | Second receipt (s) | Frames for it | Frames by each end, whole run |")
    print("|---|---|---:|---|---:|---|---:|---|---:|---|---|")
    for path in sorted(root.glob(f"{block}-*/attempt.json"), key=lambda p: json.loads(p.read_text())["label"]):
        f, ends, b, c, frames = ledger(path.parent)

        def cnt(x):
            return "-" if x is None else " + ".join(f"{x[e]} {e}" for e in ends)
        s = f.get("summaries", {})
        rep = {e: s.get(e, {}).get("transmissions", s.get(e, {}).get("snapshot_transmissions")) for e in ends}
        total = ", ".join(f"{e} {len(frames[e]) if frames[e] is not None else '?'} (reported {rep[e]})"
                          for e in ends)
        print(f"| {f['label'].split('-', 1)[1]} | {'pass' if f['pass'] else 'FAIL'} | {fmt(b[1])} | {cnt(c[0])} | "
              f"{fmt(b[2])} | {cnt(c[1])} | {fmt(b[3])} | {cnt(c[2])} | {fmt(b[4])} | {cnt(c[3])} | {total} |")


if __name__ == "__main__":
    main()
