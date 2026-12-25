"""Which ordinary rooms, distances and noises stop two phones? A Pixel 7a and a Moto G as measured, in simulation.

    distance_study.py run rows.jsonl [--commit HASH] [--rooms N] [--workers N]
    distance_study.py table rows.jsonl

Loudness is taken from the garage: there, 36.5 cm apart and at full volume, a data sound was about 48 dB louder than
the quiet (docs/research/simulated-garage-2026-12-25.md). Here the phones play as loudly, so that the sound at the
other phone gets weaker with the distance, less so where the room echoes. The noise is 10, 25 or 35 dB louder than in
that quiet garage. Those steps are choices, not a survey of rooms. SIMULATED: a failure here is a lead, and a success
is not evidence about a room. Results: docs/research/simulated-distances-2026-12-25.md.
"""
import argparse
import gzip
import itertools
import json
import os
import tempfile
from concurrent.futures import ProcessPoolExecutor, as_completed
from dataclasses import replace
from pathlib import Path

import numpy as np

import conversation
import rooms
from core import CORE, Core, at_commit, build
from garage_talks import APART
from study import EVIDENCE

GARAGE_SNR = 48.0  # dB, at APART
DISTANCES = (0.5, 1.0, 2.0, 3.0)  # metres
ROOMS = {  # size in metres, reverberation time in seconds
    "furnished bedroom": ((4.0, 3.5, 2.5), 0.35),
    "living room": ((6.0, 5.0, 2.6), 0.55),
    "bare or tiled room": ((4.5, 3.5, 2.6), 0.9)}
LOUDER = (10.0, 25.0, 35.0)  # dB more noise than in the garage
HOLDS = {"still": 0.0, "held": rooms.HELD_SPEED}
DEVICES = "pixel-moto"
CORES = []


def place(kind, distance, seed):
    """Two phones `distance` apart at table height, at least 40 cm from the walls."""
    size, rt60 = ROOMS[kind]
    rng = np.random.default_rng([73, seed, round(100 * distance)])
    while True:
        source = np.array([rng.uniform(0.4, s - 0.4) for s in size[:2]] + [rng.uniform(0.7, 1.1)])
        turn = rng.uniform(0, 2 * np.pi)
        mic = source + distance * np.array([np.cos(turn), np.sin(turn), 0.0])
        if all(0.4 <= m <= s - 0.4 for m, s in zip(mic[:2], size[:2], strict=True)):
            break
    return rooms.Room(size, rt60, tuple(map(float, source)), tuple(map(float, mic)),
                      directivity_db=float(rng.uniform(0, 10)), noise=str(rng.choice(("pink", "babble", "fan"))),
                      ppm=float(rng.uniform(-30, 30)), seed=seed, mics=2)


def loudness(room):
    """How loud a sound is at the other phone, in dB, between 2 and 20 kHz."""
    click = np.zeros(rooms.SR)
    click[0] = 1.0
    path = conversation.Path(room.still())
    return 10 * np.log10(rooms.band_power(path.heard(click, 0, len(click))))


def reference():
    """The same in the garage: at APART in a room like it."""
    from garage_talks import garage
    return float(np.mean([loudness(garage(seed)) for seed in range(8)]))


def open_core(path):
    CORES[:] = [Core(path), reference()]


def one(job):
    kind, distance, louder, hold, seed, made_by = job
    room = place(kind, distance, seed)
    snr = GARAGE_SNR + loudness(room) - CORES[1] - louder
    room = replace(room, snr_db=snr, motion=hold, speed=HOLDS[hold])
    number = seed * 1000 + round(100 * distance)
    result, _ = conversation.converse(CORES[0], room, number, texts=2, sizes=(600, 10800), pause=(0.5, 10.0),
                                      devices=DEVICES)
    return dict(evidence_class=EVIDENCE, place=kind, distance=distance, louder=louder, hold=hold, seed=seed,
                devices=DEVICES, made_by=made_by, room=room.describe(),
                direct_to_reverberant_db=rooms.direct_to_reverberant_db(room), **result)


def run(args):
    with tempfile.TemporaryDirectory(prefix="cyrinx-distance-") as folder:
        source = at_commit(args.commit, folder) if args.commit else CORE
        made_by = dict(core=args.commit or "checkout", code=conversation.code_version(source))
        path = str(build(Path(folder) / "core", True, source))
        done = set()
        if args.rows.exists():
            before = read(args.rows)
            if any(r["made_by"] != made_by for r in before):
                raise SystemExit(f"{args.rows} was made by other code; use a new file")
            done = {tuple(r[k] for k in ("place", "distance", "louder", "hold", "seed")) for r in before}
        jobs = [job for seed in range(args.rooms) for job in itertools.product(ROOMS, DISTANCES, LOUDER, HOLDS, (seed,))
                if job not in done]
        with ProcessPoolExecutor(args.workers, initializer=open_core, initargs=(path,)) as pool, \
                args.rows.open("a") as out:
            for result in as_completed([pool.submit(one, (*job, made_by)) for job in jobs]):
                out.write(json.dumps(result.result()) + "\n")
                out.flush()


def read(path):
    text = gzip.decompress(path.read_bytes()) if path.suffix == ".gz" else path.read_bytes()
    return [json.loads(line) for line in text.splitlines()]


def outcome(row):
    """(cold start within a minute of the second phone's, texts confirmed, 600 bytes, photo)"""
    cold = [m["confirmed"] for m in row["messages"] if m["kind"] == "cold"]
    begin = row["started"][1] if row["started"][1] is not None else np.inf
    ok = [m["confirmed"] is not None for m in row["messages"] if m["kind"] != "cold"]
    return (all(c is not None and c - begin <= 60 for c in cold), ok[0] and ok[1], ok[2], ok[3])


def table(rows):
    lines = []
    for hold in HOLDS:
        lines += ["", f"Second phone {hold}: first exchange / 600 bytes / 10,800 bytes confirmed, "
                  "and how far the noise lies below the sound (middle)", "",
                  "| Room | Noise over the garage's | " + " | ".join(f"{d:g} m" for d in DISTANCES) + " |",
                  "|---|---:|" + "---:|" * len(DISTANCES)]
        for kind, louder in itertools.product(ROOMS, LOUDER):
            cells = []
            for distance in DISTANCES:
                group = [r for r in rows if (r["place"], r["louder"], r["distance"], r["hold"])
                         == (kind, louder, distance, hold)]
                got = np.array([outcome(r) for r in group]).reshape(-1, 4).sum(axis=0)
                snr = np.median([r["room"]["snr_db"] for r in group]) if group else np.nan
                cells.append(f"{got[0]} / {got[2]} / {got[3]} of {len(group)}, {snr:.0f} dB")
            lines.append(f"| {kind} | {louder:+.0f} dB | " + " | ".join(cells) + " |")
    return "\n".join(lines[1:])


def by(rows, key, edges, unit):
    """Rows of a table: what was confirmed where key(row) lies between two neighbours of `edges`."""
    lines = []
    for low, high in itertools.pairwise(edges):
        cells = []
        for hold in HOLDS:
            group = [r for r in rows if r["hold"] == hold and low <= key(r) < high]
            got = np.array([outcome(r) for r in group]).reshape(-1, 4).sum(axis=0)
            cells.append(f"{got[0]} / {got[2]} / {got[3]} of {len(group)}")
        name = f"under {high:g}" if low == -np.inf else f"over {low:g}" if high == np.inf else f"{low:g} to {high:g}"
        lines.append(f"| {name} {unit} | " + " | ".join(cells) + " |")
    return lines


def causes(rows):
    """What was confirmed by how far the sound lies above the noise and, with little noise, above its echoes."""
    head = ["| still | held |", "|---|---:|---:|"]
    quiet = [r for r in rows if r["room"]["snr_db"] >= 12]
    lines = ["First exchange / 600 bytes / 10,800 bytes confirmed", "", "| Sound above noise " + head[0], head[1]]
    lines += by(rows, lambda r: r["room"]["snr_db"], (-np.inf, 3, 6, 9, 12, 20, np.inf), "dB")
    lines += ["", "The same where the sound is at least 12 dB above the noise", "",
              "| Direct sound above echoes " + head[0], head[1]]
    lines += by(quiet, lambda r: r["direct_to_reverberant_db"], (-np.inf, -8, -4, 0, np.inf), "dB")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("what", choices=("run", "table"))
    parser.add_argument("rows", type=Path)
    parser.add_argument("--commit", help="use the C core of this commit, not this checkout's")
    parser.add_argument("--rooms", type=int, default=3, help="places tried for each room, distance and noise")
    parser.add_argument("--workers", type=int, default=os.cpu_count())
    args = parser.parse_args()
    if args.what == "run":
        run(args)
    rows = read(args.rows)
    print(table(rows), causes(rows), sep="\n\n")


if __name__ == "__main__":
    main()
