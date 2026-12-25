#!/usr/bin/env python3
"""Write or check the desk profiles' rows in the canonical profile registry source.

Desk profiles 11 to 18 (docs/DESK_PROFILES.md) are scrambled and decoded by the clock-corrected
receiver. Their identity uses the v3 serialization: the domain string
"cyrinx-profile-identity-v3", the v1 identity fields big-endian (doubles as IEEE-754 bit
patterns), then the scrambler mode and the receiver as big-endian 32-bit values. This computes
the stream and its SHA-256 here, with struct and hashlib, and each block count with the Python
reference modem, so the fixture is not taken from the C library it is used to test.

Usage:
  desk_profile_identities.py emit     # add or replace rows 11 to 18 in cyrinx_profiles_v2.json
  desk_profile_identities.py verify   # recompute and compare with the committed rows
"""
import hashlib
import json
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import modem as M  # noqa: E402

REPO = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
REGISTRY = os.path.join(REPO, "Tests", "Fixtures", "profiles", "cyrinx_profiles_v2.json")
DOMAIN = b"cyrinx-profile-identity-v3"
SCRAMBLED = 1
CLOCK_CORRECTED = 1
QPSK, QAM16 = 1, 2
RATE_1_2, RATE_2_3 = 0, 1
RATE_NAME = {RATE_1_2: "1/2", RATE_2_3: "2/3"}
BITS = {QPSK: 2, QAM16: 4}

# id, name, modulation, code rate, low Hz, high Hz, cyclic prefix, symbols, where it comes from.
# Every one: FFT 8192, 48 kHz, a pilot every 8 bins, amplitude 0.5, clip 3.3 sigma,
# chirp 2000 to 16000 Hz. Rows 11 to 15 are cells of scratch/garage/ladder.py as sent on 2026-11-30.
DESK = [
    (11, "Desk QPSK", QPSK, RATE_1_2, 300.0, 23000.0, 4096, 13, "the downlink ladder cell qpsk-full-g85"),
    (12, "Desk 16-QAM", QAM16, RATE_1_2, 300.0, 23000.0, 4096, 13, "the downlink ladder cell 16qam-full-g85"),
    (13, "Desk 16-QAM, long guard", QAM16, RATE_1_2, 300.0, 23000.0, 8192, 10,
     "the downlink ladder cell 16qam-full-g171"),
    (14, "Desk QPSK, narrow band", QPSK, RATE_1_2, 300.0, 17000.0, 8192, 10, "the uplink ladder cell qpsk-full-g171"),
    (15, "Desk 16-QAM, narrow band", QAM16, RATE_1_2, 300.0, 17000.0, 8192, 10,
     "the uplink ladder cell 16qam-full-g171"),
    (16, "Desk 16-QAM, narrow band, fast", QAM16, RATE_2_3, 300.0, 17000.0, 4096, 15,
     "a comparison of seven signals between two phones on 2026-12-24"),
    (17, "Desk QPSK, narrow band, short", QPSK, RATE_1_2, 300.0, 17000.0, 4096, 3,
     "a comparison of ten signals between two phones on 2026-12-24"),
    (18, "Desk 16-QAM, narrow band, short", QAM16, RATE_2_3, 300.0, 17000.0, 4096, 4,
     "a comparison of ten signals between two phones on 2026-12-24"),
]
FFT, SAMPLE_RATE, PILOT_EVERY = 8192, 48000, 8
AMPLITUDE, CLIP_SIGMA, CHIRP_F0, CHIRP_F1 = 0.5, 3.3, 2000.0, 16000.0


def serialize(row):
    fields = struct.pack(
        ">ddIIIIIIIdddd", row["lowFrequencyHz"], row["highFrequencyHz"], row["fftSize"],
        row["cyclicPrefix"], row["sampleRate"], row["pilotEvery"], row["symbolCount"], row["modulation"],
        row["codeRate"], row["amplitude"], row["clipSigma"], row["chirpF0"], row["chirpF1"])
    stream = DOMAIN + fields + struct.pack(">II", row["payloadScrambler"], row["receiver"])
    assert len(stream) == 110, len(stream)
    return stream


def rows():
    out = []
    for ident, name, modulation, rate, low, high, cp, n_sym, cell in DESK:
        band = M.Config(f_lo=low, f_hi=high, pilot_every=PILOT_EVERY, nfft=FFT, cp=cp, sr=SAMPLE_RATE)
        cfg = M.Config(f_lo=low, f_hi=high, pilot_every=PILOT_EVERY,
                       bits_per_bin={b: BITS[modulation] for b in band.data_idx}, rate=RATE_NAME[rate], n_sym=n_sym,
                       amp=AMPLITUDE, clip_sigma=CLIP_SIGMA, nfft=FFT, cp=cp, sr=SAMPLE_RATE,
                       chirp_f0=CHIRP_F0, chirp_f1=CHIRP_F1, payload_scrambler=SCRAMBLED)
        row = {"id": ident, "name": f"{name}, from {cell}", "classification": 2,
               "modulation": modulation, "codeRate": rate, "lowFrequencyHz": low,
               "highFrequencyHz": high, "fftSize": FFT, "cyclicPrefix": cp, "sampleRate": SAMPLE_RATE,
               "pilotEvery": PILOT_EVERY, "symbolCount": n_sym, "blockCount": cfg.n_blocks,
               "amplitude": AMPLITUDE, "clipSigma": CLIP_SIGMA, "chirpF0": CHIRP_F0, "chirpF1": CHIRP_F1}
        row["payloadScrambler"] = SCRAMBLED
        row["receiver"] = CLOCK_CORRECTED
        stream = serialize(row)
        row["identitySha256"] = hashlib.sha256(stream).hexdigest()
        row["identityScheme"] = "sha256/cyrinx-profile-identity-v3"
        if ident == 11:
            row["identitySerializedHex"] = stream.hex()
        out.append(row)
    return out


def main():
    command = sys.argv[1] if len(sys.argv) > 1 else ""
    if command not in ("emit", "verify"):
        print(__doc__)
        return 2
    with open(REGISTRY) as handle:
        registry = json.load(handle)
    computed = rows()
    ids = {row["id"] for row in computed}
    if command == "verify":
        committed = [row for row in registry["profiles"] if row["id"] in ids]
        if committed != computed:
            print("FAILED: the committed desk rows differ from the recomputed ones")
            return 1
        print("the committed desk rows are what this computes")
        return 0
    registry["profiles"] = [row for row in registry["profiles"] if row["id"] not in ids] + computed
    with open(REGISTRY, "w") as handle:
        json.dump(registry, handle, indent=2)
        handle.write("\n")
    for row in computed:
        print(row["id"], row["blockCount"], row["identitySha256"])
    return 0


if __name__ == "__main__":
    sys.exit(main())
