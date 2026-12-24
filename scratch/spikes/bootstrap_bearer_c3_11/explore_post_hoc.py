#!/usr/bin/env python3
"""POST HOC, NON-DECIDING exploration after the frozen C3-11 run.

Written after the campaign result was seen. It does not change the C3-11
decision and is not evidence for any geometry; it only sizes questions for the
C3-12 design and for a separately preregistered Rank 12 spike:

1. symbol-duration sensitivity: the unchanged MFSK floor's tone plan, RS code and
   decoder, with longer symbols and a later detector window, decoded at the true
   frame start (genie timing) through every measured response with its room tone;
2. preamble visibility: the normalized-correlation peak rho of the true MFSK
   chirp in each measured channel, against the 0.20 detector threshold.

    explore_post_hoc.py RUN_DIR   -> RUN_DIR/post_hoc_exploration.json

The measured channels are rebuilt from the retained recordings into a fresh cache, and
the recordings must have the SHA-256 that RUN_DIR/manifest.json records, so the
exploration describes the same channels as the run it sits beside.
"""

import json
import os
import sys
import tempfile

import numpy as np
from scipy import signal

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mfsk_stream as ms  # noqa: E402
import spike  # noqa: E402

mfsk = ms.mfsk
SR = spike.SR
GEOMETRIES = [(0.120, 0.045), (0.240, 0.120), (0.240, 0.165), (0.360, 0.285)]
TRIALS = 30


def modulate(msg, t_sym):
    freqs = mfsk._tone_freqs()
    nibs = mfsk._rs_stream(mfsk._frame_nibbles(msg))
    slen = int(t_sym * SR)
    t = np.arange(slen) / SR
    parts = [mfsk._chirp(mfsk.CHIRP_F0, mfsk.CHIRP_F1, mfsk.CHIRP_DUR, SR), np.zeros(int(mfsk.GAP * SR))]
    for s in range(len(nibs) // mfsk.N_BLOCKS):
        sig = np.zeros(slen)
        for b in range(mfsk.N_BLOCKS):
            sig += np.sin(2 * np.pi * freqs[nibs[s * mfsk.N_BLOCKS + b] * mfsk.N_BLOCKS + b] * t)
        parts.append(mfsk._ramp(sig / (np.abs(sig).max() + 1e-12) * mfsk.AMP, SR))
    w = np.concatenate(parts)
    return w * (spike.PEAK / np.max(np.abs(w)))


def decode(x, start, n, t_sym, skip_s):
    body_len = 2 + n + 4
    n_cw, base_n, _, n_syms = mfsk._stream_geometry(body_len)
    slen, skip = int(t_sym * SR), int(skip_s * SR)
    wlen = slen - skip
    basis = np.exp(-2j * np.pi * np.outer(mfsk._tone_freqs(), np.arange(wlen) / SR))
    d0 = start + ms.L_REF + ms.GAP_SAMPLES
    E = np.array([np.abs(basis @ x[d0 + s * slen + skip:d0 + s * slen + skip + wlen]) ** 2 for s in range(n_syms)])
    nibs, confs = mfsk._decide(E)
    payload, ok = mfsk._decode_stream(nibs, confs, n_cw, base_n, body_len, n)
    return payload if ok else None


def main(run_dir):
    with open(os.path.join(run_dir, "manifest.json")) as fh:
        manifest = json.load(fh)
    want = manifest["input_sha256"]
    # Runs before the 2026-12-24 rerun cut their channels 5 ms before the strongest arrival.
    rerun = os.path.basename(os.path.normpath(run_dir)) == "run-20261224T075353Z"
    pre_tap_ms = manifest.get("channel_pre_tap_ms", 50.0 if rerun else 5.0)
    for name in [s + ".npz" for s in spike.CROSSCAL]:
        if spike.sha256_file(os.path.join(spike.ARTIFACTS, name)) != want.get(name):
            sys.exit(f"{name} differs from the run's recorded input")
    with tempfile.TemporaryDirectory() as tmp:     # the arrays are in memory once loaded
        spike.CACHE = os.path.join(tmp, "channels.npz")
        spike.build_channel_cache(pre_tap_ms=pre_tap_ms)
        ch = spike.channels()
    out = {"label": "post hoc, non-deciding; simulated through measured responses (retained replay)",
           "symbol_duration": [], "preamble_rho": []}
    for link, c in sorted(ch.items()):
        h, tap, tone = c["ir"], c["main_tap"], c["tone"]
        for t_sym, skip in GEOMETRIES:
            ok = 0
            for i in range(TRIALS):
                rng = np.random.default_rng([spike.MASTER_SEED, i, 77])
                msg = rng.integers(0, 256, 16, dtype=np.uint8).tobytes()
                tx = modulate(msg, t_sym)
                x = np.concatenate([np.zeros(12000), tx, np.zeros(SR)])
                y = signal.fftconvolve(x, h)[:len(x)]
                off = int(rng.integers(len(tone)))
                y = y + np.tile(tone, -(-(len(y) + off) // len(tone)))[off:off + len(y)]
                got = decode(y, 12000 + tap, 16, t_sym, skip)
                ok += got == msg
            n_syms = mfsk._stream_geometry(22)[3]
            airtime = (ms.L_REF + ms.GAP_SAMPLES) / SR + n_syms * t_sym
            out["symbol_duration"].append({"link": link, "t_sym_s": t_sym, "skip_s": skip, "genie_ok": ok,
                                           "trials": TRIALS, "beacon_airtime_s": round(airtime, 3)})
            print(f"{link:28s} T={t_sym*1000:4.0f} ms skip={skip*1000:4.0f} ms  {ok:2d}/{TRIALS}  "
                  f"beacon airtime {airtime:.2f} s", flush=True)
        # preamble visibility of the unchanged frame
        tx = spike.tx_frame("mfsk", bytes(16))
        x = np.concatenate([np.zeros(12000), tx, np.zeros(SR)])
        y = signal.fftconvolve(x, h)[:len(x)] + np.tile(tone, 4)[:len(x)]
        r = ms.MFSKReceiver()
        r.buf = y
        rho, _ = r._rho_from(0)
        out["preamble_rho"].append({"link": link, "rho_peak": round(float(rho.max()), 3)})
    with open(os.path.join(run_dir, "post_hoc_exploration.json"), "w") as fh:
        json.dump(out, fh, indent=1)


if __name__ == "__main__":
    main(sys.argv[1])
