"""The clock-corrected receiver, then the echo-following one where it lost blocks, over simulated rooms.

    rooms_eval.py OUT.jsonl FROM TO [PROFILES] [SPEEDS]     e.g. rooms.jsonl 36 60 14,12 0,.01,.03

Rooms FROM up to but not including TO, one JSON line a frame. Needs scratch/sim. Results are SIMULATED.
"""
import argparse
import json
import sys
import time
from concurrent.futures import ProcessPoolExecutor
from dataclasses import replace
from pathlib import Path

import receiver

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "sim"))
import rooms  # noqa: E402
import study  # noqa: E402
from core import core  # noqa: E402


def one(job):
    seed, profile, speed, motion = job
    room = replace(study.room_for(seed), motion=motion if speed else "still", speed=speed)
    response = rooms.Response(room)
    wave, payload = core().encode(profile, seed)
    x = rooms.render(wave, room, response)
    shipped = core().batch(profile, x, payload)
    r = dict(seed=seed, profile=profile, speed=speed, blocks=shipped.blocks, shipped=shipped.ok, new=shipped.ok,
             motion=room.motion, wrong=0, snr=room.snr_db, rt60=room.rt60, noise=room.noise,
             dr=rooms.direct_to_reverberant_db(room, response))
    if shipped.ok < shipped.blocks:
        start = time.process_time()
        _, out, valid, report = receiver.decode(receiver.config(profile), x)
        same = (out == payload.reshape(-1, 256)).all(1)
        r |= dict(new=int((same & valid).sum()), wrong=int((~same & valid).sum()), rounds=report.rounds,
                  read_speed=report.speed[0], seconds=round(time.process_time() - start, 2))
    return r


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out")
    ap.add_argument("first", type=int)
    ap.add_argument("last", type=int)
    ap.add_argument("profiles", nargs="?", default="14,12")
    ap.add_argument("speeds", nargs="?", default="0,.01,.03,.1")
    ap.add_argument("--motion", default="hand", help="hand (wandering) or arc (a steady walk)")
    ap.add_argument("--jobs", type=int, default=4)
    a = ap.parse_args()
    core(), receiver.lib()
    jobs = [(seed, int(p), float(v), a.motion) for seed in range(a.first, a.last) for p in a.profiles.split(",")
            for v in a.speeds.split(",")]
    with open(a.out, "a") as out, ProcessPoolExecutor(a.jobs) as pool:
        for r in pool.map(one, jobs):
            out.write(json.dumps(r) + "\n")
            out.flush()


if __name__ == "__main__":
    main()
