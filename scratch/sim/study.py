#!/usr/bin/env python3
"""Run a grid of simulated conditions and write one JSON row per condition. SIMULATED: a failure
here is a lead to check on hardware, and a pass is not evidence that the modem works in a room.

  python study.py timing results/timing.jsonl     which timing rule finds the first arrival
  python study.py motion results/motion.jsonl     which movements lose frames, and which receiver
  python study.py report results/                 the tables in README.md

An interrupted run resumes: rows already in the file are not repeated.
"""
import argparse
import hashlib
import itertools
import json
import os
import subprocess
import sys
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path as File

from attribute import RULES, best_timing, stage, two_candidate
from channel import Channel, Path, arrivals, render
from core import HERE, SHIPPED, core

EVIDENCE = "simulated:synthetic"
DELAYS = (24, 60, 120, 230, 256, 300, 400, 450, 490, 512, 600, 1000, 2000, 4000)
RATIOS = (0.15, 0.2, 0.25, 0.3, 0.35, 0.5, 0.7, 1.2)
SPEEDS = (0.0, 0.001, 0.003, 0.01, 0.03, 0.1, 0.3)
ECHOES = (0.1, 0.2, 0.4, 0.6, 0.8)
RELEASED, CLOCK_CORRECTED = 0, 1  # cyrinx_receiver_t
ON_TIME = 24  # samples: the decoder's own back-off, so an arrival this close costs nothing


def timing_cells():
    """An early arrival `ratio` times as strong as a later one, at every delay and noise level."""
    for profile, ratio, delay, snr, seed in itertools.product((11, 12, 14), RATIOS, DELAYS, (10, 25), (1, 2)):
        yield dict(study="timing", profile=profile, ratio=ratio, delay=delay, snr=snr, seed=seed)


def motion_cells():
    """echo: the direct sound is still and one echo lengthens. apart: they change at opposite
    rates, as when a phone moves from the speaker towards a wall. sway: the echo's length
    oscillates once a second. together: both lengthen equally, which is Doppler alone."""
    for profile, kind, gain, speed, seed in itertools.product(
            (2, 11, 12, 13, 14), ("echo", "apart", "sway", "together"), ECHOES, SPEEDS, (1, 2, 3)):
        yield dict(study="motion", profile=profile, kind=kind, gain=gain, speed=speed, seed=seed)


def channel_for(cell):
    polarity = -1.0 if cell["seed"] % 2 == 0 else 1.0
    if cell["study"] == "timing":
        return Channel((Path(0.0, cell["ratio"]), Path(float(cell["delay"]), polarity)), cell["snr"], 0.0,
                       cell["seed"])
    v, gain = cell["speed"], cell["gain"] * polarity
    delay = 120.0 if cell["profile"] == 2 else 480.0  # inside each profile's guard
    direct, echo = {
        "echo": (Path(0.0), Path(delay, gain, v)),
        "apart": (Path(0.0, speed=v), Path(delay, gain, -v)),
        "sway": (Path(0.0), Path(delay, gain, sway=v)),
        "together": (Path(0.0, speed=v), Path(delay, gain, v)),
    }[cell["kind"]]
    return Channel((direct, echo), 30.0, 0.0, cell["seed"])


def run(cell):
    profile, channel = cell["profile"], channel_for(cell)
    wave, payload = core().encode(profile, cell["seed"])
    x = render(wave, channel)
    row = dict(evidence_class=EVIDENCE, cell=cell, blocks=core().sizes(profile)[2])
    shipped = core().batch(profile, x, payload)
    if cell["study"] == "timing":
        first = arrivals(channel)[0]
        rules = {name: shipped if f == SHIPPED else core().batch(profile, x, payload, fraction=f)
                 for name, f in RULES.items()}
        row["lock_error"] = {name: None if d.lock() is None else d.lock() - first for name, d in rules.items()}
        rules["two-candidate"] = two_candidate(rules["strongest"], rules["0.15"])
        rules["best arrival"] = best_timing(profile, x, payload, channel)
        streamed = core().stream(profile, x, payload)
        rules["streaming 0.35"] = streamed
        row["stream_frames"] = streamed.delivered
        row["ok"] = {name: d.ok for name, d in rules.items()}
        row["evm"] = {name: d.evm for name, d in rules.items()}
    else:
        own = core().sizes(profile)[4]
        other = core().batch(profile, x, payload, receiver=CLOCK_CORRECTED if own == RELEASED else RELEASED)
        by_receiver = {own: shipped, 1 - own: other}
        row["ok"] = {"released": by_receiver[RELEASED].ok, "clock-corrected": by_receiver[CLOCK_CORRECTED].ok,
                     "shipped": shipped.ok}
        row["stage"] = stage(profile, channel, cell["seed"], x, shipped)
    return row


def key(cell):
    return json.dumps(cell, sort_keys=True)


def source_hash():
    """The C core and the tester together: rows from different code must not share a file."""
    digest = hashlib.sha256()
    for path in sorted((HERE.parents[1] / "Sources/CCyrinx").rglob("*.[ch]")) + [
            HERE / n for n in ("attribute.py", "channel.py", "core.py", "probe.c", "study.py")]:
        digest.update(path.name.encode() + b"\0" + path.read_bytes())
    return digest.hexdigest()


def sweep(cells, path, workers):
    path = File(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    header = dict(evidence_class=EVIDENCE, source_sha256=source_hash(), commit=subprocess.run(
        ["git", "rev-parse", "HEAD"], cwd=HERE, capture_output=True, text=True).stdout.strip())
    done = set()
    if path.exists():
        lines = path.read_text().splitlines()
        if json.loads(lines[0])["source_sha256"] != header["source_sha256"]:
            sys.exit(f"{path} was written by different code; move it aside or choose another file")
        done = {key(json.loads(line)["cell"]) for line in lines[1:]}
    else:
        path.write_text(json.dumps(header) + "\n")
    todo = [c for c in cells if key(c) not in done]
    core()  # build before the workers start, so they share it
    with ProcessPoolExecutor(workers) as pool, path.open("a") as out:
        for n, row in enumerate(pool.map(run, todo, chunksize=4), 1):
            out.write(json.dumps(row) + "\n")
            out.flush()
            if n % 200 == 0 or n == len(todo):
                print(f"{n}/{len(todo)}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("study", choices=("timing", "motion", "report"))
    parser.add_argument("path")
    parser.add_argument("--workers", type=int, default=os.cpu_count())
    args = parser.parse_args()
    if args.study == "report":
        import report
        report.main(File(args.path))
    else:
        sweep(list(timing_cells() if args.study == "timing" else motion_cells()), args.path, args.workers)


if __name__ == "__main__":
    main()
