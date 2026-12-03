#!/usr/bin/env python3
"""Addendum to comparison 2: the compact OFDM control frame, unchanged, through the device-pair
matrix's swept responses (cold-start agent, round `m1-20261202-210531`, recorded on 2026-12-02
from 21:05 PST, after this comparison's design was frozen at `991ecb4`). A fresh scoring set:
nothing here was used to build or tune the candidate, and nothing is retuned.

Links: all six ordered pairs of Mac, Pixel 7a and Moto G, including phone to phone. Each
response is the exponential sweep played on both output channels together (`both`), received on
microphone 0, deconvolved with the sweep's inverse filter and scaled by the sweep's own
autocorrelation peak, so it is at absolute gain from digital sweep to digital recording; cut at
its noise floor by `channels.denoise`. Room tone: the receiver's recording during the
transmitter's idle minute (2 s to 58 s). Trials and transactions exactly as `spike.py`.

Usage: addendum_matrix.py OUT_DIR [--trials 300] [--workers 10] [--archive DIR]
"""
import argparse
import hashlib
import json
import os
import sys
import time
from multiprocessing import Pool
from pathlib import Path

import numpy as np
from scipy.signal import fftconvolve

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import channels  # noqa: E402
import spike  # noqa: E402

SR = 48000
ROUND = "matrix-20261202/m1-20261202-210531"
SWEEP = dict(f0=40.0, f1=22000.0, seconds=3.0, amp=0.4, gap=1.5)  # pair_matrix.py at that round
PAIRS = [("mac", "pixel"), ("mac", "moto"), ("pixel", "mac"), ("pixel", "moto"), ("moto", "mac"), ("moto", "pixel")]
CANDIDATE = "compact-ofdm"
ATTENUATIONS = (0, 10)
SIZES = (16, 64)
_LINKS = {}


def sweep():
    n = int(SWEEP["seconds"] * SR)
    t = np.arange(n) / SR
    k = np.log(SWEEP["f1"] / SWEEP["f0"])
    s = np.sin(2 * np.pi * SWEEP["f0"] * SWEEP["seconds"] / k * (np.exp(t * k / SWEEP["seconds"]) - 1))
    ramp = int(0.01 * SR)
    env = np.ones(n)
    env[:ramp] = 0.5 - 0.5 * np.cos(np.pi * np.arange(ramp) / ramp)
    env[-ramp:] = env[:ramp][::-1]
    s = s * env * SWEEP["amp"]
    inverse = s[::-1] * np.exp(-t * k / SWEEP["seconds"])
    return s, inverse


def load_rx(path):
    if path.suffix == ".npy":
        x = np.load(path).astype(np.float64)
        return x.reshape(len(x), -1)
    return np.fromfile(path, "<i2").reshape(-1, 2).astype(np.float64) / 32768


def archive():
    return Path(os.environ.get("CYRINX_GARAGE_ARTIFACTS", Path.home() / "dev/cyrinx-artifacts/garage")) / ROUND


def links(inventory=None):
    if _LINKS:
        return _LINKS
    root = archive()
    s, inverse = sweep()
    scale = float(np.max(np.abs(fftconvolve(s, inverse))))
    for tx, rx in PAIRS:
        name = next(p for p in (root / f"seg-{tx}.rx-{rx}.pcm", root / f"seg-{tx}.rx-{rx}.npy") if p.exists())
        txz = root / f"tx-{tx}.npz"
        if inventory is not None:
            for p in (name, txz, root / "record.json"):
                inventory[str(p.relative_to(root.parent.parent))] = channels.sha256(p)
        rec = load_rx(name)
        chunk = np.load(txz)["chunk3"].astype(np.float64)  # the sweeps: ch0, ch1, both
        ref = chunk[:, 0] + chunk[:, 1]
        m = np.abs(fftconvolve(rec.sum(axis=1), ref[::-1], mode="valid"))
        at = int(np.argmax(m))
        off = 2 * (len(s) + int(SWEEP["gap"] * SR))  # the `both` sweep
        seg = rec[at + off - 4800: at + off + len(s) + int(1.2 * SR), 0]
        ir = fftconvolve(seg, inverse) / scale
        k0 = 4800 + len(s) - 1  # delay zero, relative to the located sweep
        peak = k0 - 2400 + int(np.argmax(np.abs(ir[k0 - 2400:k0 + 24000])))
        h = ir[peak - channels.PRECURSOR: peak - channels.PRECURSOR + channels.PRECURSOR + channels.HORIZON]
        h, cut = channels.denoise(h)
        tone = rec[2 * SR:58 * SR, 0]
        _LINKS[f"{tx}>{rx}"] = dict(ir=h, tone=tone, main_tap=int(np.argmax(np.abs(h))), cut_tap=cut,
                                    gain_db=float(10 * np.log10(np.sum(h ** 2))), source=name.name,
                                    tone_rms_dbfs=float(20 * np.log10(np.sqrt(np.mean(tone ** 2)) + 1e-12)))
    return _LINKS


def run_trial(task):
    link_key, att, size, i = task
    ch = links()[link_key]
    s = spike.seed("matrix", link_key, att, size, i)
    msg = np.random.default_rng([s, 7]).integers(0, 256, size, dtype=np.uint8).tobytes()
    y, ppm, _ = spike.stream(link_key, ch, att, spike.tx(CANDIDATE, msg, "m2p"), s)
    got = spike.rx(CANDIDATE, y, "m2p")
    return dict(link=link_key, att=att, size=size, trial=i, ppm=ppm, delivered=msg in got,
                wrong=sum(1 for p in got if p != msg), airtime_s=spike.airtime(CANDIDATE, size, "m2p"))


def report(out):
    import gzip
    plain = out / "trials.jsonl"
    fh = open(plain) if plain.exists() else gzip.open(str(plain) + ".gz", "rt")  # retained runs are gzipped
    rows = [json.loads(line) for line in fh]
    by = {}
    for r in rows:
        by.setdefault((r["link"], r["att"], r["size"]), []).append(r)
    for v in by.values():
        v.sort(key=lambda r: r["trial"])
    meta = json.loads((out / "manifest.json").read_text())["links"]
    lines = ["# Comparison 2 addendum: compact OFDM through the device-pair matrix", "",
             "Simulated through responses swept on 2026-12-02 (`m1-20261202-210531`), after the design was frozen; "
             "not retuned. Not an over-the-air result.", "",
             "| Link | Gain dB | Response cut (ms) | Room tone dBFS | 16 B, 0 dB | 16 B, 10 dB | 64 B, 0 dB | 64 B, 10 dB | Wrong |",
             "|---|---:|---:|---:|---:|---:|---:|---:|---:|"]
    for tx, rx in PAIRS:
        lk = f"{tx}>{rx}"
        cells = []
        wrong = 0
        for size in SIZES:
            for att in ATTENUATIONS:
                rs = by.get((lk, att, size), [])
                cells.append(f"{sum(r['delivered'] for r in rs)}/{len(rs)}")
                wrong += sum(r["wrong"] for r in rs)
        m = meta[lk]
        lines.append(f"| {lk} | {m['gain_db']:.1f} | {(m['cut_tap'] - m['main_tap']) / 48:.0f} | {m['tone_rms_dbfs']:.1f} | "
                     + " | ".join(cells) + f" | {wrong} |")
    lines += ["", "## Transactions within 10 s (observed sequences, as `spike.py`)", "",
              "| Pair | Initiator | Transaction | Att dB | Sequences | Within 5 s | Within 10 s | Wilson 95% |",
              "|---|---|---|---:|---:|---:|---:|---|"]
    for a, b in [("mac", "pixel"), ("mac", "moto"), ("pixel", "moto")]:
        for init, (fwd, back) in ((a, (f"{a}>{b}", f"{b}>{a}")), (b, (f"{b}>{a}", f"{a}>{b}"))):
            for tname, (so, sb) in spike.TRANSACTIONS.items():
                for att in ATTENUATIONS:
                    po, pb = by[(fwd, att, so)], by[(back, att, sb)]
                    t_round = po[0]["airtime_s"] + pb[0]["airtime_s"] + 2 * spike.OVERHEAD_S
                    times = spike.sequences([r["delivered"] for r in po], [r["delivered"] for r in pb], t_round,
                                            spike.SEQUENCES)
                    n = len(times)
                    w5 = sum(t <= 5.0 for t in times)
                    w10 = sum(t <= 10.0 for t in times)
                    lo, hi = spike.wilson(w10, n)
                    lines.append(f"| {a}-{b} | {init} | {tname} | {att} | {n} | {w5}/{n} | {w10}/{n} | {lo:.3f} to {hi:.3f} |")
    (out / "REPORT.md").write_text("\n".join(lines) + "\n")
    print("\n".join(lines))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--trials", type=int, default=300)
    ap.add_argument("--workers", type=int, default=10)
    ap.add_argument("--report-only", action="store_true")
    a = ap.parse_args()
    out = Path(a.out)
    if a.report_only:
        report(out)
        return
    out.mkdir(parents=True)
    import clib_core
    clib_core.lib()
    inv = {}
    meta = {k: {kk: (vv if not isinstance(vv, np.ndarray) else len(vv)) for kk, vv in v.items()}
            for k, v in links(inv).items()}
    files = sorted(HERE.glob("*.py"))
    (out / "manifest.json").write_text(json.dumps(dict(
        inputs=inv, links=meta, candidate=CANDIDATE, trials=a.trials, attenuations=ATTENUATIONS, sizes=SIZES,
        harness={p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in files},
        started_utc=time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())), indent=1, default=float))
    tasks = [(f"{tx}>{rx}", att, size, i) for tx, rx in PAIRS for att in ATTENUATIONS for size in SIZES
             for i in range(a.trials)]
    started, done = time.time(), 0
    with Pool(a.workers) as pool, open(out / "trials.jsonl", "w") as fh:
        for r in pool.imap_unordered(run_trial, tasks, chunksize=4):
            fh.write(json.dumps(r) + "\n")
            fh.flush()
            done += 1
            if done % 200 == 0 or done == len(tasks):
                el = time.time() - started
                print(f"[{done}/{len(tasks)}] {el / 60:.1f} min, about {el / done * (len(tasks) - done) / 60:.1f} min left",
                      flush=True)
    (out / "done.json").write_text(json.dumps(dict(seconds=time.time() - started)))
    report(out)


if __name__ == "__main__":
    main()
