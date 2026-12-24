#!/usr/bin/env python3
"""Replay retained range-ladder recordings through the clock-corrected receiver and the echo-following one.

Retained-replay evidence, not an over-the-air run: real rooms, real speakers and microphones, but
no device was being moved on purpose. Every frame's payload is known, so each block is checked
against what was sent. Frames are found by their chirps. Each microphone is decoded alone, and where
a recording has two they are also decoded together ("both", placed by the first one's chirps).

Usage: real.py OUT.jsonl [--archive DIR] [--match TEXT] [--jobs N] [--whole N]
"""
import argparse
import json
import multiprocessing
import sys
import time
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parent / "garage"), str(HERE.parent / "hw20k"), str(HERE)]

import clib  # noqa: E402
import desk_receiver  # noqa: E402
import desk_retained_replay as retained  # noqa: E402
import linkprobe  # noqa: E402
import receiver  # noqa: E402
import resample_replay  # noqa: E402

NEEDED = ("name", "seed", "bits_per_bin", "rate", "n_sym", "f_lo", "f_hi", "nfft", "cp", "amp", "pilot_every")
LEAD, TAIL = 2048, 6000


def frames(path):
    """(row number, cell, microphone, frame number, window, payload, row) for what this receiver can take."""
    captures = np.load(path.with_suffix(".npz"))
    for number, line in enumerate(open(path)):
        row = json.loads(line)
        if "error" in row or any(k not in row for k in NEEDED) or row["bits_per_bin"] not in (2, 4):
            continue
        key = resample_replay.capture_key(row)
        if key not in captures.files:
            continue
        cfg = clib.make_cfg(**{k: row[k] for k in NEEDED if k not in ("name", "seed")})
        wave, payloads, geom = linkprobe.build(cfg, seed=row["seed"])
        x = captures[key + "@all-mics"] if key + "@all-mics" in captures.files else captures[key]
        x = np.asarray(x, dtype=np.float32).reshape(len(x), -1)
        inputs = [(str(mic), [mic]) for mic in range(x.shape[1])]
        if x.shape[1] == 2:
            inputs.append(("both", [0, 1]))
        for mic, channels in inputs:
            for i, at in enumerate(retained.chirp_starts(x[:, channels[0]].astype(float), wave, len(payloads))):
                window = x[max(0, at - LEAD):at + geom.frame_samples + TAIL, channels]
                if len(window) >= geom.frame_samples:
                    yield number, row["name"], mic, i, window.T, payloads, row


def matches(blocks, mask, payloads):
    """Blocks right and blocks marked valid but wrong, against whichever payload fits best."""
    best = (0, 0)
    for payload in payloads:
        sent = np.frombuffer(payload, np.uint8)[:blocks.size].reshape(-1, 256)
        same = (blocks[:len(sent)] == sent).all(1) & (mask[:len(sent)] == 1)
        best = max(best, (int(same.sum()), int(mask.sum()) - int(same.sum())))
    return best


def one(job):
    name, (number, cell, mic, i, window, payloads, row), run = job
    cfg = clib.make_cfg(**{k: row[k] for k in NEEDED if k not in ("name", "seed")})
    first, second = window[0], window[1] if len(window) == 2 else None
    old = desk_receiver.decode(cfg, first.astype(float), None if second is None else second.astype(float))
    ok = 0 if old is None else max(clib.ordered_verified_blocks(old, p) for p in payloads)
    own = receiver.Config(row["f_lo"], row["f_hi"], row["pilot_every"], row["bits_per_bin"], row["rate"].encode(),
                          row["n_sym"], row["nfft"], row["cp"], 48000, row["amp"], 3.3, 2000, 16000)
    r = dict(file=name, row=number, cell=cell, mic=mic, frame=i, bits=row["bits_per_bin"], shipped=ok)
    start = time.process_time()
    blocks = len(payloads[0]) // 256
    r |= dict(blocks=blocks, found=ok > 0)
    if ok < blocks or run:
        _, out, mask, report = receiver.decode(own, first, second, scrambler=0)
        right, wrong = matches(out, mask, payloads)
        r |= dict(new=right, wrong=wrong, found=report.inputs > 0, speed=report.speed[0], rounds=report.rounds,
                  seconds=round(time.process_time() - start, 2), ppm=round(report.ppm, 1))
    return r


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("out")
    ap.add_argument("--archive")
    ap.add_argument("--match", default="ladder")
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--whole", type=int, default=4, help="also run one in N of the frames already whole")
    a = ap.parse_args()
    receiver.lib()
    archive = Path(retained.archive_dir(a.archive))
    paths = [p for p in sorted(archive.rglob("*.jsonl")) if a.match in str(p) and p.with_suffix(".npz").exists()]
    if not paths:
        raise SystemExit(f"no recordings matching {a.match!r} in {archive}")

    def jobs():
        n = 0
        for p in paths:
            for frame in frames(p):
                n += 1
                yield str(p.relative_to(archive)), frame, n % a.whole == 0

    total = {}
    with multiprocessing.Pool(a.jobs) as pool, open(a.out, "w") as out:
        for r in pool.imap(one, jobs()):
            out.write(json.dumps(r) + "\n")
            out.flush()
            t = total.setdefault((r["file"], r["mic"], r["bits"]), [0] * 7)
            new = r.get("new", r["shipped"])
            for i, v in enumerate((1, r["blocks"], r["shipped"], new, r.get("wrong", 0), new < r["shipped"],
                                   r["found"])):
                t[i] += int(v)
    print("frames  blocks  shipped  new  valid-but-wrong  frames-worse  frames-found  file, microphone, bits per tone")
    for k, t in sorted(total.items()):
        print(*(f"{v:7d}" for v in t), *k)


if __name__ == "__main__":
    main()
