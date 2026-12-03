#!/usr/bin/env python3
"""Post hoc diagnostic (not part of the preregistered decision): how alike are the room
responses estimated from two frames of one capture, and from frames of different captures of
the same session? Each response is estimated from a whole known frame (as an A2 probe), on
microphone 0, with the capture's clock offset removed; similarity is the peak of the normalized
cross-correlation of the two responses over lags of +/-2,400 samples (1.0 = identical up to a
delay and gain).

Usage: diag_stationarity.py STEM CELL [CELL ...]   (prints a table)
"""
import sys
from collections import defaultdict

import numpy as np
from scipy.fft import irfft, next_fast_len, rfft

import arms
import corpus
import teq

PROBE = dict(precursor=1000, tail=12000, ridge=3e-4)


def response(f, ppm):
    x = teq.to_receiver_clock(f.tx, ppm)
    h, _, _ = teq.estimate_channel(x, f.rx[0][corpus.LEAD:], PROBE["precursor"], PROBE["tail"], PROBE["ridge"])
    return h


def similarity(a, b):
    n = next_fast_len(len(a) + len(b))
    xc = irfft(rfft(a, n) * np.conj(rfft(b, n)), n)
    lags = np.r_[np.arange(0, 2400), np.arange(n - 2400, n)]
    return float(np.max(np.abs(xc[lags])) / (np.linalg.norm(a) * np.linalg.norm(b)))


def main():
    stem, cells = sys.argv[1], sys.argv[2:]
    frames = corpus.ladder_frames(stem, cells, {}, mics="first")
    groups = defaultdict(list)
    for f in frames:
        groups[f.extra["capture"]].append(f)
    hs = {}
    for cap, g in groups.items():
        ppm = arms.capture_ppm(g)
        hs[cap] = [response(f, ppm) for f in g]
    caps = list(hs)
    print("| Pair | Similarity |\n|---|---:|")
    for cap in caps:
        print(f"| {cap.split('/')[-1]} frame 0 vs frame 1 (same capture) | {similarity(*hs[cap][:2]):.3f} |")
    for a, b in zip(caps, caps[1:]):
        print(f"| {a.split('/')[-1]} vs {b.split('/')[-1]} (consecutive captures) | {similarity(hs[a][0], hs[b][0]):.3f} |")


if __name__ == "__main__":
    main()
