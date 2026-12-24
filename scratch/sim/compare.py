"""Two versions of the receiver on the same simulated sound: is the new one better, and where is it worse?

    compare.py <git commit> [--rooms 100 132] [--out rows.jsonl]

The C core of the commit and that of this checkout decode the same rendered samples, in random rooms,
through each device response, as rendered and with 200 ms of noise at four times the signal's level.
Rooms 0 to 99 are the ones `study.py` reports on, so judge a change on others.
SIMULATED: a gain here is a lead, not evidence about a real room.
"""
import argparse
import itertools
import json
import os
import subprocess
import tarfile
import tempfile
from concurrent.futures import ProcessPoolExecutor
from dataclasses import replace
from pathlib import Path

import numpy as np

import rooms
from core import CORE, Core, build
from study import EVIDENCE, room_for

MOTIONS = (("still", 0.0), ("hand", 0.01))
BURST_SAMPLES, BURST_LEVEL = 9600, 4.0
CORES = []


def build_both(commit, folder):
    """Library paths for `commit` and for this checkout."""
    root = CORE.parents[1]
    archive = Path(folder) / "core.tar"
    subprocess.run(["git", "archive", "-o", str(archive), commit, "Sources/CCyrinx"], cwd=root, check=True)
    with tarfile.open(archive) as tar:
        tar.extractall(Path(folder) / "old", filter="data")
    return [str(build(Path(folder) / "a", core_source=Path(folder) / "old/Sources/CCyrinx")),
            str(build(Path(folder) / "b"))]


def open_cores(paths):
    CORES[:] = [Core(path) for path in paths]


def with_burst(x, frame, seed):
    """`x` with loud noise over 200 ms, starting 35 to 65% of the way through the frame's `frame` samples."""
    rng = np.random.default_rng([77, seed])
    x = np.array(x, float)
    start = rooms.LEAD + int(frame * rng.uniform(0.35, 0.65))
    level = BURST_LEVEL * np.sqrt(np.mean(x[rooms.LEAD:rooms.LEAD + frame] ** 2))
    x[start:start + BURST_SAMPLES] += level * rng.normal(size=BURST_SAMPLES)
    return x


def run(cell):
    seed, (motion, speed), profile, devices = cell
    room = replace(room_for(seed), motion=motion, speed=speed, devices=devices)
    wave, payload = CORES[0].encode(profile, seed)
    heard = rooms.render(wave, room, rooms.Response(room))
    rows = []
    for sound, x in (("as rendered", heard), ("burst", with_burst(heard, len(wave), seed))):
        old, new = (core.batch(profile, x, payload) for core in CORES)
        rows.append(dict(evidence_class=EVIDENCE, seed=seed, motion=motion, speed=speed, profile=profile,
                         devices=devices, sound=sound, blocks=new.blocks, ok=[old.ok, new.ok],
                         wrong=[old.crc - old.ok, new.crc - new.ok]))
    return rows


def table(rows):
    """One line per sound, response and profile: whole frames and blocks, old to new, and frames changed."""
    lines = ["| Sound | Response | Profile | Whole frames | Blocks | Better | Worse |", "| --- " * 7 + "|"]
    for sound, devices, profile in sorted({(r["sound"], r["devices"], r["profile"]) for r in rows}):
        group = [r for r in rows if (r["sound"], r["devices"], r["profile"]) == (sound, devices, profile)]
        whole = [sum(r["ok"][i] == r["blocks"] for r in group) for i in (0, 1)]
        blocks = [sum(r["ok"][i] for r in group) for i in (0, 1)]
        better, worse = (sum(sign * (r["ok"][1] - r["ok"][0]) > 0 for r in group) for sign in (1, -1))
        lines.append(f"| {sound} | {devices} | {profile} | {whole[0]} to {whole[1]} of {len(group)} | "
                     f"{blocks[0]} to {blocks[1]} of {sum(r['blocks'] for r in group)} | {better} | {worse} |")
    wrong = [sum(r["wrong"][i] for r in rows) for i in (0, 1)]
    return "\n".join([*lines, "",
                      f"Blocks whose checksum passed with wrong bytes: {wrong[0]} old, {wrong[1]} new."])


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("commit")
    parser.add_argument("--rooms", type=int, nargs=2, default=(100, 132), metavar=("FIRST", "END"))
    parser.add_argument("--profiles", type=int, nargs="+", default=(11, 12, 13, 14, 15))
    parser.add_argument("--out", type=Path)
    parser.add_argument("--workers", type=int, default=os.cpu_count())
    args = parser.parse_args()
    cells = list(itertools.product(range(*args.rooms), MOTIONS, args.profiles, ("flat", *rooms.DEVICES)))
    with tempfile.TemporaryDirectory(prefix="cyrinx-compare-") as folder:
        paths = build_both(args.commit, folder)
        with ProcessPoolExecutor(args.workers, initializer=open_cores, initargs=(paths,)) as pool:
            rows = [row for group in pool.map(run, cells, chunksize=2) for row in group]
    if args.out:
        args.out.write_text("".join(json.dumps(row) + "\n" for row in rows))
    print(table(rows))


if __name__ == "__main__":
    main()
