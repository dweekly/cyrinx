"""The clock-corrected and the echo-following receiver with one microphone and with two, over simulated rooms.

    two_microphones.py OUT.jsonl FROM TO [PROFILES] [SPEEDS]     e.g. two.jsonl 36 60 14,12 .01,.03,.1

The microphones are 10 cm apart and move together. Each has noise and late reverberation of its own, which flatters
the pair a little. Needs scratch/sim. Results are SIMULATED.
"""
import argparse
import json
import sys
from collections import defaultdict
from concurrent.futures import ProcessPoolExecutor
from dataclasses import replace
from pathlib import Path

import numpy as np
import receiver

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "sim"))
import rooms  # noqa: E402
import study  # noqa: E402
from core import core  # noqa: E402

MOTION = 31  # the purpose rooms.track draws its random numbers for
OWN = rooms._rng


def pair(wave, room):
    first = rooms.render(wave, room)
    rooms._rng = lambda r, purpose: OWN(r, purpose) if purpose == MOTION else np.random.default_rng([100 + purpose, r.seed])
    try:
        second = rooms.render(wave, replace(room, mic=(room.mic[0] + .1, *room.mic[1:])))
    finally:
        rooms._rng = OWN
    n = min(len(first), len(second))
    return first[:n], second[:n]


def one(job):
    seed, profile, speed = job
    room = replace(study.room_for(seed), motion="hand" if speed else "still", speed=speed)
    wave, payload = core().encode(profile, seed)
    sent = payload.reshape(-1, 256)
    x = pair(wave, room)
    r = dict(seed=seed, profile=profile, speed=speed, blocks=len(sent), wrong=0)
    for name, args in (("first", x[:1]), ("second", x[1:]), ("both", x)):
        _, got, valid, report = receiver.decode(receiver.config(profile), *args)
        same = (got == sent).all(1)
        r[name], r["usual " + name] = int((same & valid).sum()), report.shipped
        r["wrong"] += int((~same & valid).sum())
    return r


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out")
    ap.add_argument("first", type=int)
    ap.add_argument("last", type=int)
    ap.add_argument("profiles", nargs="?", default="14,12")
    ap.add_argument("speeds", nargs="?", default=".01,.03,.1")
    ap.add_argument("--jobs", type=int, default=4)
    a = ap.parse_args()
    core(), receiver.lib()
    jobs = [(seed, int(p), float(v)) for seed in range(a.first, a.last) for p in a.profiles.split(",")
            for v in a.speeds.split(",")]
    whole = defaultdict(lambda: defaultdict(int))
    with open(a.out, "a") as out, ProcessPoolExecutor(a.jobs) as pool:
        for r in pool.map(one, jobs):
            out.write(json.dumps(r) + "\n")
            out.flush()
            for name in ("usual first", "usual both", "first", "second", "both"):
                whole[r["profile"], r["speed"]][name] += r[name] == r["blocks"]
            whole[r["profile"], r["speed"]]["wrong blocks"] += r["wrong"]
    for k, v in sorted(whole.items()):
        print("profile %d, %g m/s, whole frames:" % k, dict(v))


if __name__ == "__main__":
    main()
