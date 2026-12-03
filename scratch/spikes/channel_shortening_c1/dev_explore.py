#!/usr/bin/env python3
"""Development exploration on the development split only (preregistration.json, "development").

Not a scored run. For each frame prints the decoder as it is (released and clock-corrected
receivers) and the decoder after a shortening filter, trained either on the frame's own
preamble and training symbols (--mode own) or on another frame of the same capture used as a
known probe (--mode probe; the probe is the capture's first dense frame, or its first frame).

Usage: dev_explore.py NAME --mode own|probe [--cells a,b] [--device moto|pixel] [--limit N]
                      [--precursor P] [--tail T] [--ridge R] [--target L] [--lam X] [--filt N]
"""
import argparse
import time
from collections import defaultdict

import numpy as np

import arms
import corpus

DEVELOPMENT = {"scrambler-air-20261130-a", "ladder-desk-2p5ft-down-20261110T174246",
               "ladder-desk-2p5ft-up-20261110T174746"}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("name")
    ap.add_argument("--mode", choices=("own", "probe"), default="own")
    ap.add_argument("--cells", default="")
    ap.add_argument("--device", default=None)
    ap.add_argument("--limit", type=int, default=None)
    ap.add_argument("--precursor", type=int, default=300)
    ap.add_argument("--tail", type=int, default=4800)
    ap.add_argument("--ridge", type=float, default=3e-3)
    ap.add_argument("--target", type=int, default=200)
    ap.add_argument("--lam", type=float, default=1e-2)
    ap.add_argument("--filt", type=int, default=65536)
    a = ap.parse_args()
    if a.name not in DEVELOPMENT:
        raise SystemExit("development exploration is limited to the development split")
    p = dict(precursor=a.precursor, tail=a.tail, ridge=a.ridge, target_len=a.target, lam=a.lam, filt_len=a.filt)
    inv = {}
    if a.name.startswith("scrambler"):
        frames = [f for f in corpus.screen_frames(a.name, inv) if f.extra["dense"] or f.scrambler]
    else:
        frames = corpus.ladder_frames(a.name, a.cells.split(","), inv)
    if a.device:
        frames = [f for f in frames if f.device == a.device]
    captures = defaultdict(list)
    for f in frames:
        captures[f.extra["capture"]].append(f)
    shown = 0
    for cap, group in captures.items():
        # Before the freeze this used one clock estimate from the whole capture (results/RUNS.md,
        # development observations); it now uses only frames received by each frame's decode time,
        # as the scored driver does.
        print(f"capture {cap}: {len(group)} frames", flush=True)
        trained = None
        if a.mode == "probe":
            trained = (group[0], None)
        for f in group:
            if trained and f is trained[0]:
                continue
            if trained:
                trained = (trained[0], arms.probe(trained[0], p, arms.capture_ppm(group, upto=f)))
            if a.limit is not None and shown >= a.limit:
                return
            shown += 1
            t = time.time()
            b0 = corpus.decode(f, f.rx, 0)
            b1 = corpus.decode(f, f.rx, 1)
            if a.mode == "own":
                z, tr = arms.own(f, p)
            else:
                tr = trained[1]
                z = tr.apply(f)
            c0 = corpus.decode(f, z, 0)
            c1 = corpus.decode(f, z, 1)
            info = tr.figures()
            ev = lambda r: None if r[1] is None else round(r[1], 3)  # noqa: E731
            print(f"  {f.key} {f.cell} of {f.blocks}: as-is {b0[0]}/{b1[0]} (evm {ev(b1)}) "
                  f"filtered {c0[0]}/{c1[0]} (evm {ev(c1)}) {info} {time.time() - t:.1f}s", flush=True)


if __name__ == "__main__":
    main()
