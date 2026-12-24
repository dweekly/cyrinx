#!/usr/bin/env python3
"""Offline look at one cold-start attempt: what the batch decoder recovers from a receiver's own
continuous recording, frame by frame.

For a Mac-phone attempt the two ends send different profiles (Mac 12, phone 14), so every frame in a
recording can be attributed by which profile decodes it. Frame starts are found by matched filter on
the shared chirp preamble; each candidate is decoded as each profile and the better result kept.

Usage: cold_start_offline.py ATTEMPT_DIRECTORY [--receiver mac|pixel|moto]
Prints one row per frame candidate: time in the recording, correlation peak over median, level,
profile attributed, valid blocks of total, and the decoder's EVM.
"""
import argparse
import json
from pathlib import Path
import sys
import tempfile

import numpy as np
from scipy.signal import fftconvolve

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from scrambler_air_screen import Codec  # noqa: E402

SR = 48000


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("attempt")
    ap.add_argument("--receiver", default="mac")
    a = ap.parse_args()
    folder = Path(a.attempt)
    facts = json.loads((folder / "attempt.json").read_text())
    if a.receiver == "mac":
        rx = np.load(folder / "mac-mic.npy").astype(np.float32)[:, None]
    else:
        rx = np.fromfile(folder / f"{a.receiver}-mic.pcm", "<i2").reshape(-1, 2).astype(np.float32) / 32768
    codec = Codec(tempfile.mkdtemp(prefix="cold-offline-"))
    profiles = sorted({p["tx"] for p in facts["profiles"].values()})
    heads = {}
    for pid in profiles:
        prof = codec.profile(pid)
        _, cap, _ = codec.sizes(prof)
        heads[pid] = codec.encode(prof, bytes(cap))[:4096].astype(np.float64)
    ref = heads[profiles[0]]
    m = np.abs(fftconvolve(rx.sum(axis=1).astype(np.float64), ref[::-1], mode="valid"))
    med = np.median(m) + 1e-12
    work = m.copy()
    peaks = []
    while True:
        k = int(np.argmax(work))
        if work[k] < 12 * med:
            break
        peaks.append(k)
        work[max(0, k - 3 * SR):k + 3 * SR] = 0
    print(f"{folder.name} receiver={a.receiver} candidates={len(peaks)} profiles={profiles}")
    print("   t_rec_s  peak/med  level_dBFS  profile  valid/total  evm")
    for k in sorted(peaks):
        best = None
        for pid in profiles:
            prof = codec.profile(pid)
            frame, _, blocks = codec.sizes(prof)
            win = rx[max(0, k - 3072):k + frame + 8000]
            cap = win[:, 0] if rx.shape[1] == 1 else win.reshape(-1)
            d = codec.decode(prof, np.ascontiguousarray(cap, np.float32), rx.shape[1])
            valid = sum(d["mask"]) if d["status"] == 0 else 0
            if best is None or valid / blocks > best[1] / best[2]:
                best = (pid, valid, blocks, d["evm_rms"])
        level = 20 * np.log10(np.sqrt(np.mean(rx[k:k + 48000].astype(np.float64) ** 2)) + 1e-12)
        print(f"  {k / SR:8.2f}  {m[k] / med:8.1f}  {level:10.1f}  {best[0]:7d}  {best[1]:5d}/{best[2]:<5d}  "
              f"{best[3]:.3f}")


if __name__ == "__main__":
    main()
