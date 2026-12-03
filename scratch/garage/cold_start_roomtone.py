#!/usr/bin/env python3
"""Room tone at each microphone during the idle minute of every cold-start attempt of a block.

Usage: cold_start_roomtone.py BLOCK [DIRECTORY]
Prints, per attempt, the RMS level (dBFS) over the idle stretch (from 5 s after the recording starts
to 5 s before the link starts), whole band and 300 Hz to 17 kHz, at the Mac's microphone and at
each phone's first microphone. The idle stretch is located on the host clock from attempt.json.
"""
import json
from pathlib import Path
import sys

import numpy as np
from scipy.signal import butter, sosfiltfilt

SR = 48000
SOS = butter(4, [300, 17000], btype="band", fs=SR, output="sos")


def level(x):
    x = x.astype(np.float64)
    return 20 * np.log10(np.sqrt(np.mean(x ** 2)) + 1e-12), 20 * np.log10(np.sqrt(np.mean(sosfiltfilt(SOS, x) ** 2)) + 1e-12)


def main():
    block = sys.argv[1]
    root = Path(sys.argv[2] if len(sys.argv) > 2 else Path.home() / "dev/cyrinx-artifacts/garage/coldstart-20261202")
    print("| Attempt | Result | Mac idle dBFS (whole, 300-17k) | Phone idle dBFS (whole, 300-17k) | Load at start |")
    print("|---|---|---|---|---|")
    for path in sorted(root.glob(f"{block}-*/attempt.json"), key=lambda p: json.loads(p.read_text())["label"]):
        f = json.loads(path.read_text())
        folder = path.parent
        span = f["idle_end_host"] - f["idle_begin_host"]
        cells = []
        if (folder / "mac-mic.npy").exists():
            x = np.load(folder / "mac-mic.npy")
            lo = int((f["idle_begin_host"] - f["mac_recording"]["first_sample_host"] + 5) * SR)
            seg = x[max(0, lo):max(0, lo) + int((span - 10) * SR)]
            w, b = level(seg)
            cells.append(f"{w:.1f}, {b:.1f}")
        else:
            cells.append("-")
        ph = []
        for n in ("pixel", "moto"):
            p = folder / f"{n}-mic.pcm"
            if p.exists():
                raw = np.fromfile(p, "<i2").reshape(-1, 2)[:, 0] / 32768.0
                # rec_pcm starts just before the idle period
                seg = raw[5 * SR:int((span - 5) * SR)]
                w, b = level(seg)
                ph.append(f"{n} {w:.1f}, {b:.1f}")
        cells.append("; ".join(ph) or "-")
        load = f.get("load_start")
        print(f"| {f['label'].split('-', 1)[1]} | {'pass' if f['pass'] else 'FAIL'} | {cells[0]} | {cells[1]} | "
              f"{'not logged' if load is None else f'{load[0]:.0f}'} |")


if __name__ == "__main__":
    main()
