#!/usr/bin/env python3
"""Make the batch replay's capture of a desk profile with a clock offset, with the Python modem.

The replay (scripts/check-batch-replay.py) decodes one frame of a registered desk profile
(docs/DESK_PROFILES.md) through every binding, looked up by its registered ID, so that each
binding is shown to reach the clock-corrected receiver the profile names. This writes that frame
from the Python reference modem, so the bindings decode audio the C core did not make, through
a channel written here: an exponentially decaying echo tail reaching 30 ms, a sample-clock
offset of OFFSET_PPM, and white noise. The released receiver loses blocks of this capture and
the clock-corrected one recovers them all; the replay list pins both.

Usage:
  desk_replay_capture.py emit     # write the capture and print what the replay list needs
  desk_replay_capture.py verify   # regenerate and compare with the committed capture
"""
import hashlib
import json
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import modem as M  # noqa: E402

REPO = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
REGISTRY = os.path.join(REPO, "Tests", "Fixtures", "profiles", "cyrinx_profiles_v2.json")
PROFILE_ID = 13
OFFSET_PPM = 45.0
CAPTURE = os.path.join(REPO, "Tests", "Fixtures", "conformance", f"registered-{PROFILE_ID}-clock-offset.f32")
SEED = 0xDE5C
PRE_PAD, POST_PAD = 1500, 3000
ECHO_TAPS, ECHO_MIN, ECHO_MAX, ECHO_GAIN, ECHO_DECAY = 48, 48, 1440, 0.2, 480.0
SNR_DB = 25.0
SINC_HALF = 32
BITS = {0: 1, 1: 2, 2: 4, 3: 6, 4: 8}
RATES = {0: "1/2", 1: "2/3", 2: "3/4", 3: "5/6"}


def resample(x, ppm):
    """out[i] = x(i * (1 + ppm * 1e-6)) by Hann-windowed sinc over 64 taps; zero outside x."""
    n = len(x)
    t = np.arange(n) * (1.0 + ppm * 1e-6)
    base = np.floor(t).astype(np.int64)
    frac = t - base
    out = np.zeros(n)
    for offset in range(1 - SINC_HALF, SINC_HALF + 1):
        idx = base + offset
        valid = (idx >= 0) & (idx < n)
        distance = frac - offset
        weight = np.sinc(distance) * (0.5 + 0.5 * np.cos(np.pi * distance / SINC_HALF))
        out[valid] += x[idx[valid]] * weight[valid]
    return out


def channel(wave, rng):
    x = np.concatenate([np.zeros(PRE_PAD), wave.astype(float), np.zeros(POST_PAD)])
    y = x.copy()
    for _ in range(ECHO_TAPS):
        delay = int(rng.integers(ECHO_MIN, ECHO_MAX))
        gain = (1 if rng.integers(0, 2) else -1) * ECHO_GAIN * np.exp(-delay / ECHO_DECAY)
        y[delay:] += gain * x[:-delay]
    y = resample(y, OFFSET_PPM)
    sigma = np.sqrt(np.mean(wave.astype(float) ** 2) / 10 ** (SNR_DB / 10))
    return y + rng.normal(size=len(y)) * sigma


def build():
    with open(REGISTRY) as handle:
        row = next(p for p in json.load(handle)["profiles"] if p["id"] == PROFILE_ID)
    assert row["payloadScrambler"] == M.SCRAMBLER_FRAMED_BITS_V1, "the profile is not scrambled"
    assert row["receiver"] == 1, "the profile does not name the clock-corrected receiver"
    band = M.Config(f_lo=row["lowFrequencyHz"], f_hi=row["highFrequencyHz"], pilot_every=row["pilotEvery"],
                    nfft=row["fftSize"], cp=row["cyclicPrefix"], sr=row["sampleRate"])
    cfg = M.Config(f_lo=row["lowFrequencyHz"], f_hi=row["highFrequencyHz"], pilot_every=row["pilotEvery"],
                   bits_per_bin={b: BITS[row["modulation"]] for b in band.data_idx},
                   rate=RATES[row["codeRate"]], n_sym=row["symbolCount"], amp=row["amplitude"],
                   clip_sigma=row["clipSigma"], nfft=row["fftSize"], cp=row["cyclicPrefix"],
                   sr=row["sampleRate"], chirp_f0=row["chirpF0"], chirp_f1=row["chirpF1"],
                   payload_scrambler=row["payloadScrambler"])
    assert cfg.n_blocks == row["blockCount"], (cfg.n_blocks, row["blockCount"])
    rng = np.random.default_rng(SEED)
    payload = rng.integers(0, 256, cfg.payload_bytes, dtype=np.uint8).tobytes()
    wave = M.modulate_frame(cfg, payload)
    capture = channel(wave, rng).astype("<f4")
    return row, cfg, payload, capture


def main():
    command = sys.argv[1] if len(sys.argv) > 1 else ""
    if command not in ("emit", "verify"):
        print(__doc__)
        return 2
    row, cfg, payload, capture = build()
    digest = hashlib.sha256(capture.tobytes()).hexdigest()
    if command == "verify":
        with open(CAPTURE, "rb") as handle:
            committed = hashlib.sha256(handle.read()).hexdigest()
        if committed != digest:
            print(f"FAILED: regenerated {digest[:12]} differs from the committed {committed[:12]}")
            return 1
        print("the committed capture is what the Python modem and this channel make")
        return 0
    with open(CAPTURE, "wb") as handle:
        handle.write(capture.tobytes())
    print(json.dumps({
        "path": os.path.relpath(CAPTURE, REPO), "registered_profile": PROFILE_ID,
        "identity": row["identitySha256"], "frame_samples": cfg.frame_samples, "blocks": cfg.n_blocks,
        "samples": len(capture), "pcm_sha256": digest,
        "valid_payload_sha256": hashlib.sha256(payload).hexdigest(),
    }, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
