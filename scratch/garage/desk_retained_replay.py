#!/usr/bin/env python3
"""Replay the 2026-11-30 ladder captures through the promoted clock-corrected receiver.

The desk profiles 11 to 15 (docs/DESK_PROFILES.md) take their geometry from five cells of the
ladder run on 2026-11-30 (Moto G at 20 cm and Pixel 7a at 63 cm from a MacBook). Those captures
were scored that night by the research decoder (scratch/garage/clock_offset.c with the coherent
fit switched on). This replays the same retained captures through the receiver now in the codec,
reached the way the batch decoder reaches it (desk_receiver.py), and prints each cell's verified
blocks beside what the ladder recorded.

This is retained-replay evidence, not an over-the-air run. The captures were transmitted
unscrambled, so they are decoded with the scrambler off; the registered desk profiles are the
same geometries scrambled.

Scoring follows linkprobe.score: windows of one frame plus SEARCH_SLACK on the same
SEARCH_STEP grid, keeping each frame's best ordered count of verified blocks. Only the windows
that hold a whole frame from its chirp onward are decoded, which are the ones that can verify
any block, so a replay takes seconds rather than minutes.

Microphones: on the downlink each phone recorded two. Each is scored alone, then both together
with synchronization on each in turn, as ladder.py --blind did. The research decoder combined
the two by maximal ratio; the promoted receiver uses the codec's automatic selection between
the first microphone and the combination, as the batch decoder does.

Usage: desk_retained_replay.py [--archive DIR] [--json OUT]
"""

import argparse
import json
import os
import sys

import numpy as np

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(_HERE), "hw20k"))
sys.path.insert(0, _HERE)

import clib  # noqa: E402
import desk_receiver  # noqa: E402
import linkprobe  # noqa: E402
import resample_replay  # noqa: E402
import retain  # noqa: E402

# (file, cell name, registered desk profile with that geometry)
CELLS = [
    ("ladder-moto-20cm-20261130-down-20261130T230508.jsonl", "qpsk-full-g85", 11),
    ("ladder-moto-20cm-20261130-down-20261130T230508.jsonl", "16qam-full-g85", 12),
    ("ladder-moto-20cm-20261130-down-20261130T230508.jsonl", "16qam-full-g171", 13),
    ("ladder-pixel-63cm-20261130-down-20261130T230901.jsonl", "qpsk-full-g85", 11),
    ("ladder-pixel-63cm-20261130-down-20261130T230901.jsonl", "16qam-full-g85", 12),
    ("ladder-pixel-63cm-20261130-down-20261130T230901.jsonl", "16qam-full-g171", 13),
    ("ladder-moto-20cm-20261130-up-20261130T231553.jsonl", "qpsk-full-g171", 14),
    ("ladder-moto-20cm-20261130-up-20261130T231553.jsonl", "16qam-full-g171", 15),
    ("ladder-pixel-63cm-20261130-up-20261130T231701.jsonl", "qpsk-full-g171", 14),
    ("ladder-pixel-63cm-20261130-up-20261130T231701.jsonl", "16qam-full-g171", 15),
]
CHIRP_LEN = 4096


def archive_dir(override=None):
    return os.path.expanduser(override or os.environ.get(retain.ENV_VAR) or retain.DEFAULT_DIR)


def missing(archive):
    """The files this replay needs that are not in `archive`."""
    names = {name for name, _, _ in CELLS}
    return sorted(f for name in names for f in (name, name[:-6] + ".npz")
                  if not os.path.exists(os.path.join(archive, f)))


def chirp_starts(rx, wave, frames):
    """Sample index of each transmitted frame's chirp in rx, strongest first, one per frame."""
    chirp = np.asarray(wave[:CHIRP_LEN], dtype=float)
    n = len(rx) + len(chirp)
    size = 1 << (n - 1).bit_length()
    corr = np.abs(np.fft.irfft(np.fft.rfft(rx, size) * np.conj(np.fft.rfft(chirp, size)), size))[:len(rx)]
    starts = []
    for _ in range(frames):
        peak = int(np.argmax(corr))
        starts.append(peak)
        corr[max(0, peak - 100000):peak + 100000] = 0  # frames are about 200000 samples apart
    return sorted(starts)


def score(cfg, rx, payloads, geom, wave, rx2=None):
    """(verified, per_frame, best_evm) as linkprobe.score, through the clock-corrected receiver."""
    window = geom.frame_samples + linkprobe.SEARCH_SLACK
    best = [0] * len(payloads)
    best_evm = None
    starts = set()
    for chirp in chirp_starts(rx, wave, len(payloads)):
        first = max(0, chirp - linkprobe.SEARCH_SLACK) // linkprobe.SEARCH_STEP * linkprobe.SEARCH_STEP
        for start in range(first, chirp + 1, linkprobe.SEARCH_STEP):
            if start + geom.frame_samples <= len(rx):
                starts.add(start)
    for start in sorted(starts):
        decoded = desk_receiver.decode(cfg, rx[start:start + window],
                                       None if rx2 is None else rx2[start:start + window])
        if decoded is None:
            continue
        if np.isfinite(decoded["evm"]) and (best_evm is None or decoded["evm"] < best_evm):
            best_evm = float(decoded["evm"])
        for i, payload in enumerate(payloads):
            best[i] = max(best[i], clib.ordered_verified_blocks(decoded, payload))
    return sum(best), best, best_evm


def recorded(row):
    """What the ladder's research decoder recorded for this row, by microphone label."""
    if "blind_per_mic" in row:
        return {str(m["mic"]): m["verified"] for m in row["blind_per_mic"]}
    return {"0": row["blind"]["verified"]} if "blind" in row else {}


def replay(archive):
    """One result per (cell, microphone arrangement)."""
    results = []
    loaded = {}
    for name, cell, profile_id in CELLS:
        if name not in loaded:
            rows = [json.loads(line) for line in open(os.path.join(archive, name))]
            loaded[name] = (rows, np.load(os.path.join(archive, name[:-6] + ".npz")))
        rows, captures = loaded[name]
        row = next(r for r in rows if r["name"] == cell and "error" not in r)
        cfg = clib.make_cfg(bits_per_bin=row["bits_per_bin"], rate=row["rate"], n_sym=row["n_sym"],
                            f_lo=row["f_lo"], f_hi=row["f_hi"], nfft=row["nfft"], cp=row["cp"],
                            amp=row["amp"], pilot_every=row["pilot_every"])
        wave, payloads, geom = linkprobe.build(cfg, seed=row["seed"])
        key = resample_replay.capture_key(row)
        all_mics = captures.get(key + "@all-mics") if key + "@all-mics" in captures.files else None
        if all_mics is not None:
            mics = np.asarray(all_mics, dtype=float)
            arrangements = [("0", mics[:, 0], None), ("1", mics[:, 1], None),
                            ("both, sync on 0", mics[:, 0], mics[:, 1]),
                            ("both, sync on 1", mics[:, 1], mics[:, 0])]
        else:
            arrangements = [("0", np.asarray(captures[key], dtype=float), None)]
        research = recorded(row)
        for label, rx, rx2 in arrangements:
            verified, per_frame, evm = score(cfg, rx, payloads, geom, wave, rx2)
            results.append({"file": name, "cell": cell, "profile": profile_id, "direction": row["direction"],
                            "mics": label, "scheduled": row["scheduled"], "promoted": verified,
                            "per_frame": per_frame, "best_evm": evm, "research": research.get(label),
                            "live": row["verified"]})
    return results


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--archive", default=None, help=f"default ${retain.ENV_VAR} or {retain.DEFAULT_DIR}")
    ap.add_argument("--json", default=None, help="write every result here")
    a = ap.parse_args()
    archive = archive_dir(a.archive)
    absent = missing(archive)
    if absent:
        raise SystemExit(f"retained captures not found in {archive}: {', '.join(absent)}")
    results = replay(archive)
    print("Retained-replay evidence, not an over-the-air run. Verified blocks of scheduled.")
    print(f"{'capture':<28}{'cell':<17}{'id':>3}  {'microphones':<16}{'promoted':>10}{'research':>10}"
          f"{'released':>10}")
    for r in results:
        phone = r["file"].split("-20261130")[0].replace("ladder-", "")
        research = "-" if r["research"] is None else f"{r['research']}/{r['scheduled']}"
        released = f"{r['live']}/{r['scheduled']}" if r["mics"] == "0" else ""
        print(f"{phone + ' ' + r['direction']:<28}{r['cell']:<17}{r['profile']:>3}  {r['mics']:<16}"
              f"{str(r['promoted']) + '/' + str(r['scheduled']):>10}{research:>10}{released:>10}")
    if a.json:
        with open(a.json, "w") as fh:
            json.dump(results, fh, indent=1)


if __name__ == "__main__":
    main()
