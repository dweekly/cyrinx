#!/usr/bin/env python3
"""Markdown tables from a scored pair_matrix round (score.json).

Usage: pair_matrix_tables.py ROUND_DIRECTORY
Prints: blocks recovered per transmitter, receiver, profile and microphone selection (the first frame
after a minute of idle apart from the same profile later); room tone per receiving microphone; and per
sweep arrangement and microphone, the impulse response's peak over the noise before it and the
fraction of its energy arriving more than 16 ms and 85.3 ms after the direct sound.
"""
import json
from pathlib import Path
import sys

PROFILES = [1, 2, 7, 11, 12, 13, 14, 15]


def main():
    folder = Path(sys.argv[1])
    s = json.loads((folder / "score.json").read_text())
    print(f"Blocks recovered, round `{folder.name}` (verified against the bytes sent; `14*` is the first frame "
          "after a minute of idle, `14` the same profile later in the same segment):\n")
    head = ["14*"] + [str(p) for p in PROFILES]
    print("| From | To | Microphones | " + " | ".join(head) + " |")
    print("|---|---|---|" + "---:|" * len(head))
    for seg in s["segments"]:
        for r, e in seg["rx"].items():
            if "frames" not in e or not e["frames"]:
                continue
            sels = sorted({row["selection"] for row in e["frames"]}, key=["mic0", "mic1", "both"].index)
            for sel in sels:
                cells = {}
                for row in e["frames"]:
                    if row["selection"] != sel:
                        continue
                    key = "14*" if row["first_after_idle"] else str(row["profile"])
                    cells[key] = f"{row['verified']}/{row['blocks']}"
                name = "one" if sel == "mic0" and len(sels) == 1 else sel
                print(f"| {seg['tx']} | {r} | {name} | " + " | ".join(cells.get(h, "-") for h in head) + " |")
    print("\nRoom tone during the minute of idle (whole-band RMS, dBFS):\n")
    print("| Recording during | Receiver | Microphone | RMS (dBFS) |")
    print("|---|---|---|---:|")
    for seg in s["segments"]:
        for r, e in seg["rx"].items():
            for mic, v in (e.get("room_tone") or {}).items():
                print(f"| {seg['tx']} idle | {r} | {mic} | {v['rms_dbfs']} |")
    print("\nSweeps (impulse response per output arrangement and receiving microphone):\n")
    print("| From | Output | To | Microphone | Peak over noise (dB) | Energy after 16 ms | Energy after 85.3 ms |")
    print("|---|---|---|---|---:|---:|---:|")
    for seg in s["segments"]:
        for r, e in seg["rx"].items():
            for key, v in sorted((e.get("sweeps") or {}).items()):
                out, mic = key.split("/")
                late = v["late_energy_fraction_after_ms"]
                print(f"| {seg['tx']} | {out} | {r} | {mic} | {v['peak_snr_db']} | {late['16.0']:.3f} | "
                      f"{late['85.3']:.3f} |")


if __name__ == "__main__":
    main()
