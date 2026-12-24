"""Score the echo-following receiver on simulated rooms its developers have not seen.

    held_back.py OUT.jsonl FROM TO [--held]     e.g. scores.jsonl 51000 51048

Rooms FROM up to but not including TO, one JSON line a frame, with one and two microphones: still and wandering
at 1, 3 and 10 cm/s, or with --held moving as measured for people holding a phone. Without --held the profiles
are 14 and 12; with it, 11 too. Results are SIMULATED.

A range is held back only once: after its score has been seen, use a fresh one. Used so far: 7300-7347,
21000-21047, 33000-33047, 47000-47047 and 52000-52099.
"""
import argparse
import json
import sys
import time
from collections import defaultdict
from concurrent.futures import ProcessPoolExecutor
from dataclasses import replace
from pathlib import Path

import receiver

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "sim"))
import rooms  # noqa: E402
import study  # noqa: E402
from core import core  # noqa: E402

SPEEDS = (0, .01, .03, .1)


def conditions(held):
    """(profile, motion, speed, devices, microphones) for each frame sent in a room."""
    motions = [("held", rooms.HELD_SPEED)] if held else [("hand" if v else "still", v) for v in SPEEDS]
    links = [(p, "flat", mics) for mics in (1, 2) for p in ((14, 12, 11) if held else (14, 12))]
    return [(p, motion, speed, devices, mics) for motion, speed in motions
            for p, devices, mics in links + [(14, "pixel2mac", 1)]]


def one(job):
    seed, (profile, motion, speed, devices, mics) = job
    room = replace(study.room_for(seed), motion=motion, speed=speed, devices=devices, mics=mics)
    wave, payload = core().encode(profile, seed)
    x = rooms.render(wave, room)
    usual = core().batch(profile, x, payload, receiver=1)
    start = time.process_time()
    _, out, valid, _ = receiver.decode(receiver.config(profile), *([x] if mics == 1 else x.T.copy()))
    same = (out == payload.reshape(-1, 256)).all(1)
    return dict(evidence_class="simulated:synthetic", seed=seed, profile=profile, motion=motion, speed=speed,
                devices=devices, mics=mics, blocks=len(same), usual=usual.ok, new=int((same & valid).sum()),
                wrong=int((~same & valid).sum()), seconds=round(time.process_time() - start, 2))


def table(rows):
    """Whole frames with the usual receiver and with this one, by condition."""
    groups = defaultdict(list)
    for r in rows:
        groups[r["profile"], r["devices"], r["mics"], r["motion"], r["speed"]].append(r)
    lines = ["| Profile | Devices | Microphones | Movement | Frames | Usual, whole | This, whole | Worse | Wrong blocks |",
             "| --- | --- | --- | --- | --- | --- | --- | --- | --- |"]
    for (profile, devices, mics, motion, speed), g in sorted(groups.items()):
        whole = [sum(r[k] == r["blocks"] for r in g) for k in ("usual", "new")]
        name = f"{motion} {speed * 100:g} cm/s" if motion == "hand" else motion
        lines.append(f"| {profile} | {devices} | {mics} | {name} | {len(g)} | {whole[0]} | {whole[1]} | "
                     f"{sum(r['new'] < r['usual'] for r in g)} | {sum(r['wrong'] for r in g)} |")
    return "\n".join(lines)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out")
    ap.add_argument("first", type=int)
    ap.add_argument("last", type=int)
    ap.add_argument("--held", action="store_true", help="move as measured for people holding a phone")
    ap.add_argument("--jobs", type=int, default=4)
    a = ap.parse_args()
    core(), receiver.lib()
    jobs = [(seed, c) for seed in range(a.first, a.last) for c in conditions(a.held)]
    rows = []
    with open(a.out, "x") as out, ProcessPoolExecutor(a.jobs) as pool:
        for r in pool.map(one, jobs):
            rows.append(r)
            out.write(json.dumps(r) + "\n")
            out.flush()
    print("SIMULATED\n\n" + table(rows))


if __name__ == "__main__":
    main()
