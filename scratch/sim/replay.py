#!/usr/bin/env python3
"""Replay the modem's frames through rooms this project measured, and check the replay against
what the same rooms did to real frames. Rows are `simulated:measured-channel`.

A recording folder made by `scratch/garage/pair_matrix.py` holds, for each transmitting device and
each receiving one, a minute with nothing playing, one frame of each profile, and a sine sweep, all
at the same volume and placement. From the sweep comes the path's impulse response, from the quiet
minute its noise, and from the spacing of the frames' chirps the difference between the two clocks.
Nothing is fitted to the decode results. The real frames in the same recording are the answer key.

  python replay.py check FOLDER OUT.jsonl     predict every frame in the folder, and decode the real one
  python replay.py report OUT.jsonl           predicted against real

What this cannot show: anything about movement (the response is one moment's), a room or placement
nobody measured, or the speaker's distortion, which a sweep separates out rather than reproduces.
"""
import argparse
import itertools
import json
from pathlib import Path as File

import numpy as np
from scipy.signal import fftconvolve

from channel import resample
from core import core

EVIDENCE = "simulated:measured-channel"
SR = 48000
SWEEP = dict(f0=40.0, f1=22000.0, seconds=3.0, amp=0.4)
CHIRP = 4096
BEFORE, AFTER = int(0.050 * SR), int(0.500 * SR)  # response kept around its strongest arrival
LEAD, TAIL = 12000, 24000
CROP = 3072, 8000    # samples kept before and after a frame, real or predicted
REPEATS, TRACE = 6, 10 ** (-30 / 20)  # decodes of a real frame, with this much of its own room tone added again
DRAWS = 4            # stretches of room tone tried per frame
WORKS = 0.9          # a cell "works" when at least this share of its blocks arrive
AGREE = 7 / 8        # share of cells whose verdict must match for the replay to be trusted


def sweep():
    n = int(SWEEP["seconds"] * SR)
    t, k = np.arange(n) / SR, np.log(SWEEP["f1"] / SWEEP["f0"])
    s = np.sin(2 * np.pi * SWEEP["f0"] * SWEEP["seconds"] / k * (np.exp(t * k / SWEEP["seconds"]) - 1))
    ramp = int(0.01 * SR)
    env = np.ones(n)
    env[:ramp] = 0.5 - 0.5 * np.cos(np.pi * np.arange(ramp) / ramp)
    env[-ramp:] = env[:ramp][::-1]
    return s * env * SWEEP["amp"]


def refine(m, k):
    if not 0 < k < len(m) - 1:
        return float(k)
    a, b, c = m[k - 1:k + 2]
    return k + 0.5 * (a - c) / (a - 2 * b + c) if a - 2 * b + c else float(k)


def place(x, frames, chirp, start):
    """Where each frame of a chunk starts in x: [(sample, how far its chirp stands out)].

    The chunk's start is the one whose expected chirp positions all correlate best. The frames are
    then lined up by the whole pattern of arrivals around their chirps, not by the strongest one:
    with two echoes of similar strength, noise can change which is strongest from frame to frame."""
    c = fftconvolve(x, chirp[::-1], mode="valid")
    m, step, reach = np.abs(c), 240, SR // 20
    offsets = [f["offset"] for f in frames]
    blur = np.log(np.maximum.reduceat(m, np.arange(0, len(m), step)) + 1e-12)
    lags = np.arange(start // step, len(blur) - offsets[-1] // step - 1)
    at = int(lags[np.argmax(np.sum([blur[lags + o // step] for o in offsets], axis=0))]) * step
    windows = [c[max(0, at + o - reach):at + o + reach + step] for o in offsets]
    base = windows[int(np.argmax([np.abs(w).max() for w in windows]))]
    anchor = refine(np.abs(base), int(np.argmax(np.abs(base))))
    found = []
    for o, w in zip(offsets, windows, strict=True):
        both = fftconvolve(w, base[::-1])
        lag = refine(both, int(np.argmax(both))) - (len(base) - 1)
        found.append((max(0, at + o - reach) + anchor + lag, float(np.abs(w).max() / np.median(np.abs(w)))))
    return found


def clock_ppm(found, frames):
    """Least-squares slope of heard against sent positions, over the frames whose chirp is clear."""
    clear = [(f["offset"], k) for (k, q), f in zip(found, frames, strict=True) if q > 20]
    if len(clear) < 2:
        return None
    sent, heard = np.array(clear, float).T
    return 1e6 * (np.polyfit(sent, heard, 1)[0] - 1)


def response(heard, s):
    """(h, sample of its strongest arrival): h convolved with the sweep gives `heard`. Regularized
    division; anything before sample 0 is at the end."""
    n = 1 << int(np.ceil(np.log2(len(heard) + len(s))))
    source, got = np.fft.rfft(s, n), np.fft.rfft(heard, n)
    power = np.abs(source) ** 2
    f = np.fft.rfftfreq(n, 1 / SR)
    band = (f > 100) & (f < 21500)
    h = np.fft.irfft(np.where(band, got * np.conj(source) / (power + 1e-3 * np.median(power[band])), 0), n)
    peak = int(np.argmax(np.abs(h[:len(heard)])))
    return h, peak


def quiet_tail(h):
    """Cut the response where it sinks into the sweep's own noise, which would otherwise act as echo."""
    level = np.array([np.mean(h[i:i + 480] ** 2) for i in range(0, len(h) - 479, 480)])
    floor = np.median(level[-10:])
    above = np.nonzero(level > 2 * floor)[0]
    stop = min(len(h), (int(above[-1]) + 1) * 480) if len(above) else len(h)
    fade = np.ones(len(h))
    fade[stop:] = 0
    ramp = min(480, stop)
    fade[stop - ramp:stop] = np.linspace(1, 0, ramp)
    return h * fade


def load(path):
    if path.suffix == ".npy":
        x = np.load(path)
        return x.reshape(len(x), -1).astype(float)
    return np.fromfile(path, "<i2").reshape(-1, 2).astype(float) / 32768.0


def links(folder):
    """Every (transmitter, receiver) with its measured paths, one per microphone, and its real frames."""
    folder = File(folder)
    record = json.loads((folder / "record.json").read_text())
    for segment in record["segments"]:
        tx = segment["tx"]
        sent = np.load(folder / f"tx-{tx}.npz")
        waves = [sent[f"chunk{c}"] for c in range(len(segment["chunks"]))]
        for rx in segment["receivers"]:
            path = folder / f"seg-{tx}.rx-{rx}.{'npy' if rx == 'mac' else 'pcm'}"
            if not path.exists():
                continue
            heard = load(path)
            yield measure(segment, waves, heard) | dict(tx=tx, rx=rx)


def measure(segment, waves, heard):
    """The microphones share one clock and one time origin, so their arrivals keep their spacing."""
    loud = heard[int((segment["idle_s"] + 1) * SR):]
    x = heard[:, int(np.argmax(np.mean(loud ** 2, axis=0) / np.mean(heard[2 * SR:20 * SR] ** 2, axis=0)))]
    chirp = waves[0][:CHIRP, 0].astype(float)
    at, frames, offsets = int((segment["idle_s"] - 5) * SR), [], []
    for chunk, wave in zip(segment["chunks"], waves, strict=True):
        if chunk["kind"] != "frames":
            break
        found = place(x, chunk["frames"], chirp, at)
        offsets.append((clock_ppm(found, chunk["frames"]), len(chunk["frames"])))
        for (start, quality), f in zip(found, chunk["frames"], strict=True):
            frames.append(dict(profile=f["profile"], start=int(round(start)), quality=quality,
                               payload=np.frombuffer(bytes.fromhex(f["payload_hex"]), np.uint8),
                               wave=wave[f["offset"]:f["offset"] + f["samples"], 0].astype(float)))
        at = frames[-1]["start"] + len(frames[-1]["wave"])
    known = [(p, n) for p, n in offsets if p is not None]
    ppm = sum(p * n for p, n in known) / sum(n for _, n in known) if known else 0.0
    s = sweep()
    both = chunk["offsets"][chunk["names"].index("both")]
    played = resample(waves[-1].astype(float).sum(axis=1), ppm)
    begin = at + int(np.argmax(np.abs(fftconvolve(x[at:], played[::-1], mode="valid")))) + int(round(both * (1 + ppm * 1e-6)))
    begin = max(0, begin - SR // 4)
    pairs = [response(resample(y[begin:begin + SR // 4 + len(s) + SR], -ppm), s) for y in heard.T]
    first = min(peak for _, peak in pairs) - BEFORE
    paths = np.stack([quiet_tail(np.roll(h, -first)[:BEFORE + AFTER]) for h, _ in pairs], axis=1)
    tone = heard[2 * SR:int((segment["idle_s"] - 2) * SR)]
    return dict(h=paths, ppm=ppm, clock_known=bool(known), tone=tone, frames=frames, heard=heard)


def predict(link, wave, draw):
    """What the receiver would have recorded, from the measured path, clock and room tone alone."""
    dry = np.stack([resample(np.concatenate([np.zeros(LEAD), fftconvolve(wave, h), np.zeros(TAIL)]), link["ppm"])
                    for h in link["h"].T], axis=1)
    room = link["tone"]
    at = int(np.random.default_rng([71, draw]).integers(0, max(1, len(room) - len(dry))))
    out = dry + np.resize(room[at:], dry.shape)
    begin = LEAD + BEFORE - CROP[0]
    return np.clip(out, -1, 1).astype(np.float32)[begin:begin + CROP[0] + len(wave) + CROP[1]]


def again(real, tone, draw):
    """The recorded frame with a trace more of the room's noise. A count that swings between draws is luck."""
    at = int(np.random.default_rng([72, draw]).integers(0, max(1, len(tone) - len(real))))
    return (real + TRACE * np.resize(tone[at:], real.shape)).astype(np.float32)


def check(folder, out):
    folder = File(folder)
    with open(out, "w") as f:
        f.write(json.dumps(dict(evidence_class=EVIDENCE, recording=folder.name, works=WORKS, agree=AGREE)) + "\n")
        for link in links(folder):
            mics = link["heard"].shape[1]
            for frame, use in itertools.product(link["frames"], [[m] for m in range(mics)] + [[0, 1]] * (mics > 1)):
                pid, start = frame["profile"], frame["start"]
                real = link["heard"][max(0, start - CROP[0]):start + len(frame["wave"]) + CROP[1], use]
                got = core().batch(pid, real, frame["payload"])
                guesses = [core().batch(pid, predict(link, frame["wave"], d)[:, use], frame["payload"])
                           for d in range(DRAWS)]
                repeats = [core().batch(pid, again(real, link["tone"][:, use], d), frame["payload"]).ok
                           for d in range(REPEATS)]
                row = dict(evidence_class=EVIDENCE, tx=link["tx"], rx=link["rx"], mic="+".join(map(str, use)), profile=pid,
                           ppm=round(link["ppm"], 2), clock_known=link["clock_known"],
                           found=round(frame["quality"], 1), blocks=got.blocks, real=got.ok, real_evm=got.evm,
                           real_repeats=repeats,
                           simulated=[g.ok for g in guesses], simulated_evm=[g.evm for g in guesses])
                f.write(json.dumps(row) + "\n")
                f.flush()


def report(path):
    head, *rows = (json.loads(line) for line in File(path).read_text().splitlines())
    print(f"## Replay of {head['recording']} against its own real frames\n")
    print("Simulated: mean over the room-tone draws. Real: the one frame recorded. Repeated: mean over decodes\n"
          "of that frame with a trace of its own room tone added.\n")
    print("| From | To | Microphone | Profile | Simulated | Real | Repeated | Same verdict |")
    print("| --- | --- | --- | --- | --- | --- | --- | --- |")
    same, steady, gap = [], [], []
    for r in rows:
        guess, real, repeated = (np.mean(r[k]) / r["blocks"] for k in ("simulated", "real", "real_repeats"))
        steady.append((guess >= WORKS) == (repeated >= WORKS))
        gap.append(abs(guess - repeated))
        same.append((guess >= WORKS) == (real >= WORKS))
        print(f"| {r['tx']} | {r['rx']} | {r['mic']} | {r['profile']} | {guess:.0%} | {real:.0%} | {repeated:.0%} | "
              f"{'yes' if same[-1] else '**no**'} |")
    over = sum(np.mean(r["simulated"]) / r["blocks"] >= WORKS > r["real"] / r["blocks"] for r in rows)
    print(f"\n{sum(same)} of {len(same)} verdicts agree; {over} of the misses are too hopeful. "
          f"The check, set before the first run, is {AGREE:.1%}: {'met' if np.mean(same) >= AGREE else 'NOT met'}.\n"
          f"Against the repeated decodes, {sum(steady)} agree, and the average gap is {np.mean(gap):.1%} of a "
          f"frame's blocks.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("check")
    c.add_argument("folder")
    c.add_argument("out")
    sub.add_parser("report").add_argument("out")
    args = parser.parse_args()
    if args.cmd == "check":
        check(args.folder, args.out)
    report(args.out)


if __name__ == "__main__":
    main()
