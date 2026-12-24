#!/usr/bin/env python3
"""Generate the control-bearer (C3-12) fixtures from the Python reference modem.

The Python floor modem in scratch/hw20k (rs16.py, mfsk.py) is the reference the C control
bearer is checked against. This script runs it and writes what the Swift tests compare:

  rs16   Tests/Fixtures/control/rs16_vectors.json: encodings of seeded random messages at
         every codeword length, and decodes of seeded corrupted codewords (in budget, at the
         budget edge and beyond it, with and without erasures) with rs16.decode's answer.

  pcm    Tests/Fixtures/control/pcm_manifest.json and pcm_*.f32: transmitted frames for every
         message class at every control geometry, from mfsk.modulate with the geometry's
         symbol duration, and from scratch/spikes/control_frame_c2/compact_ofdm.py for the
         compact geometry, little-endian float32.

The output is deterministic (fixed seeds, sorted keys), so rerunning a command on an
unchanged reference rewrites identical files:

  .venv/bin/python scripts/gen-control-fixtures.py rs16
  .venv/bin/python scripts/gen-control-fixtures.py pcm
"""
import argparse
import dataclasses
import json
import random
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scratch/hw20k"))
sys.path.insert(0, str(ROOT / "scratch/spikes/control_frame_c2"))
import rs16  # noqa: E402

OUT = ROOT / "Tests/Fixtures/control"
NSYM = 4


def rs16_vectors():
    rng = random.Random(0xC312)
    encodes = []
    for n in range(NSYM + 1, 16):
        for _ in range(20):
            msg = [rng.randrange(16) for _ in range(n - NSYM)]
            encodes.append({"message": msg, "codeword": rs16.encode(msg, NSYM)})
    decodes = []
    # (errors, erasures) cells: every in-budget cell, the cells just past the budget, and
    # heavier overloads where the decoder must refuse or miscorrect without crashing.
    cells = [(e, f) for e in range(3) for f in range(5) if 2 * e + f <= NSYM]
    cells += [(3, 0), (2, 1), (1, 3), (0, 5), (4, 0), (5, 0), (3, 2), (6, 0)]
    for n in (15, 11, 7, 5):
        for e, f in cells:
            if e + f > n:
                continue
            for _ in range(30 if n == 15 else 8):
                msg = [rng.randrange(16) for _ in range(n - NSYM)]
                cw = rs16.encode(msg, NSYM)
                pos = rng.sample(range(n), e + f)
                bad = list(cw)
                for p in pos[:e]:
                    bad[p] ^= rng.randrange(1, 16)
                # an erased symbol may or may not hold an error
                for p in pos[e:]:
                    bad[p] ^= rng.randrange(0, 16)
                erasures = sorted(pos[e:])
                got = rs16.decode(bad, NSYM, erase_pos=erasures) if f <= NSYM else None
                decodes.append({"received": bad, "erasures": erasures, "errors": e,
                                "sent": cw, "expected": got})
    return {"format": "cyrinx-rs16-vectors-v1", "field": "GF(16), x^4+x+1, alpha=2, fcr=0",
            "parity": NSYM, "generator": "scripts/gen-control-fixtures.py rs16",
            "reference": "scratch/hw20k/rs16.py", "encodes": encodes, "decodes": decodes}


# Control geometries: id -> symbol duration in seconds (the transmitted waveform does not
# depend on the receiver's detector skip).
GEOMETRIES = {1: 0.120, 2: 0.240, 3: 0.360}
CLASSES = {1: ("ack", 8), 2: ("beacon", 16), 3: ("capability", 64)}
TEXT_CLASSES = {4: ("text", 140), 5: ("long_text", 248)}  # compact geometry only
COMPACT_ID = 4
COMPACT_AMPLITUDE = 0.5
PCM_ABS_TOL = 1e-6


def padded_nibbles(payload, slot):
    """Wire version 1 body: [len u16 LE][payload zero-padded to slot][CRC-32 LE], as nibbles."""
    import zlib
    body = bytes([len(payload) & 0xFF, len(payload) >> 8]) + payload + bytes(slot - len(payload))
    body += zlib.crc32(body).to_bytes(4, "little")
    return [n for byte in body for n in (byte & 0xF, byte >> 4)]


def reference_frame(mfsk, payload, slot, t_sym):
    """mfsk.modulate at symbol duration t_sym, trailing 100 ms pad removed. A full-slot payload
    goes through mfsk.modulate itself; a shorter one through the same steps with its padded
    body (mfsk.modulate has no padding)."""
    import numpy as np
    mfsk.T_SYM = t_sym
    sr = mfsk.SR
    if len(payload) == slot:
        assert padded_nibbles(payload, slot) == mfsk._frame_nibbles(payload)
        wave = mfsk.modulate(payload)
    else:
        nibs = mfsk._rs_stream(padded_nibbles(payload, slot))
        freqs = mfsk._tone_freqs()
        slen = int(mfsk.T_SYM * sr)
        t = np.arange(slen) / sr
        parts = [mfsk._chirp(mfsk.CHIRP_F0, mfsk.CHIRP_F1, mfsk.CHIRP_DUR, sr), np.zeros(int(mfsk.GAP * sr))]
        for s in range(len(nibs) // mfsk.N_BLOCKS):
            sig = np.zeros(slen)
            for b in range(mfsk.N_BLOCKS):
                sig += np.sin(2 * np.pi * freqs[nibs[s * mfsk.N_BLOCKS + b] * mfsk.N_BLOCKS + b] * t)
            parts.append(mfsk._ramp(sig / (np.abs(sig).max() + 1e-12) * mfsk.AMP, sr))
        parts.append(np.zeros(int(0.1 * sr)))
        wave = np.concatenate(parts).astype(np.float32)
    pad = int(0.1 * sr)
    return wave[:len(wave) - pad], mfsk._rs_stream(padded_nibbles(payload, slot))


def compact_frame(payload, slot):
    """The compact geometry's frame. An ACK's 8-byte slot has its own interleaver in the C core and
    none in the reference, so the 8-byte slot is not compared."""
    import compact_ofdm
    g = dataclasses.replace(compact_ofdm.G, falling=True)
    return (compact_ofdm.encode(payload, g, slot) * COMPACT_AMPLITUDE).astype("float32")


def pcm_vectors():
    """Frames for every class and geometry the references have. Geometry 1 frames and the compact
    beacon are stored whole; the others, and the shorter-than-slot capability fragments that check
    the padding rule, every eighth sample (whole, the set would add 4.6 MB)."""
    import hashlib
    import numpy as np
    import mfsk
    t_sym0 = mfsk.T_SYM
    cases = []
    rng = random.Random(0xC3120)
    plan = [(g, c, CLASSES[c][1]) for g in GEOMETRIES for c in CLASSES] + [(1, 3, 23)]
    for geometry, cls, length in plan:
        name, slot = CLASSES[cls]
        payload = bytes(rng.randrange(256) for _ in range(length))
        frame, stream = reference_frame(mfsk, payload, slot, GEOMETRIES[geometry])
        stride = 1 if geometry == 1 and length == slot else 8
        stored = np.ascontiguousarray(frame[::stride], dtype="<f4")
        file = f"pcm_g{geometry}_{name}{'' if length == slot else f'_{length}'}.f32"
        (OUT / file).write_bytes(stored.tobytes())
        cases.append({"geometry": geometry, "class": cls, "payload_hex": payload.hex(),
                      "frame_samples": len(frame), "stride": stride, "file": file,
                      "stored_samples": len(stored), "stream": stream,
                      "sha256": hashlib.sha256(stored.tobytes()).hexdigest()})
    mfsk.T_SYM = t_sym0
    compact_classes = CLASSES | TEXT_CLASSES
    for cls, length in ((2, 16), (3, 64), (3, 23), (4, 140), (4, 23), (5, 248)):
        name, slot = compact_classes[cls]
        payload = bytes(rng.randrange(256) for _ in range(length))
        frame = compact_frame(payload, slot)
        stride = 1 if cls == 2 else 8
        stored = np.ascontiguousarray(frame[::stride], dtype="<f4")
        file = f"pcm_g{COMPACT_ID}_{name}{'' if length == slot else f'_{length}'}.f32"
        (OUT / file).write_bytes(stored.tobytes())
        cases.append({"geometry": COMPACT_ID, "wire_version": 2, "class": cls, "payload_hex": payload.hex(),
                      "frame_samples": len(frame), "stride": stride, "file": file,
                      "stored_samples": len(stored),
                      "sha256": hashlib.sha256(stored.tobytes()).hexdigest()})
    return {"format": "cyrinx-control-pcm-v1", "wire_version": 1, "sample_rate": 48000,
            "float_abs_tol": PCM_ABS_TOL, "generator": "scripts/gen-control-fixtures.py pcm",
            "reference": "scratch/hw20k/mfsk.py modulate, trailing 100 ms pad removed; geometry 4: "
                         "scratch/spikes/control_frame_c2/compact_ofdm.py encode, falling chirp",
            "cases": cases}


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("what", choices=["rs16", "pcm"])
    args = parser.parse_args()
    OUT.mkdir(parents=True, exist_ok=True)
    if args.what == "rs16":
        path = OUT / "rs16_vectors.json"
        path.write_text(json.dumps(rs16_vectors(), sort_keys=True, separators=(",", ":")) + "\n")
        print(f"wrote {path.relative_to(ROOT)}")
    if args.what == "pcm":
        path = OUT / "pcm_manifest.json"
        path.write_text(json.dumps(pcm_vectors(), sort_keys=True, indent=1) + "\n")
        print(f"wrote {path.relative_to(ROOT)} and its .f32 frames")
    return 0


if __name__ == "__main__":
    sys.exit(main())
