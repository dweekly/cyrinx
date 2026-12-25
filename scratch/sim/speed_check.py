"""Are messages between two phones still as fast and as sure as they were? SIMULATED.

Plays the same conversations in the same made-up rooms with this checkout's C core and compares what a person
would notice, from pressing send to confirmed, with the times in speed_check.json. It fails when messages got
clearly slower or were lost. It says nothing about real rooms.

  speed_check.py run FOLDER      about three minutes on four cores; --commit HASH takes that commit's core
  speed_check.py judge FOLDER    judges rows that `run` left there, again
  speed_check.py store FOLDER    keeps the times of those rows as the ones to compare with

A change to the link shifts when every sound is played, so one room can turn out differently by chance. All limits
are therefore on the rooms together. In 400 draws of 12 from 40 rooms with still phones, the typical time of a text
never changed by 1%, that of a longer message by at most 1.3%, and that of a cold start by at most 26%.

After a change that makes messages faster, or slower for a good reason, run it, store the new times and commit
speed_check.json with the change.
"""
import argparse
import json
import subprocess
import sys
from pathlib import Path as File

import numpy as np

import conversation

HERE = File(__file__).resolve().parent
STORED = HERE / "speed_check.json"
FIRST, END = 100, 112  # rooms that no study uses
PAUSE = ("0.5", "20")  # seconds before the next message: sometimes both phones speak at once
SLOWER = {"cold": 1.35, "text": 1.05, "long": 1.05}  # times the stored time
SLOW_TEXT = 5.0        # seconds; it takes that long when the first try was lost
SLOW_TEXTS = 15        # of 192. 9 to 17 of 320 in the studies, so about 6 are expected here
# A phone held in a hand still loses many long messages, so those are reported and do not fail the check yet.
RUNS = {"still": ("600", "2000", "10800"), "held": ("600", "2000")}


def play(folder, commit, workers):
    folder.mkdir(parents=True, exist_ok=True)
    for hold, sizes in RUNS.items():
        command = [sys.executable, str(HERE / "conversation.py"), "run", str(folder / f"{hold}.jsonl"), "--rooms",
                   str(FIRST), str(END), "--holds", hold, "--pause", *PAUSE, "--sizes", *sizes]
        command += ["--commit", commit] if commit else []
        command += ["--workers", str(workers)] if workers else []
        subprocess.run(command, check=True)


def read(folder):
    rows = {hold: [json.loads(line) for line in (folder / f"{hold}.jsonl").read_text().splitlines()]
            for hold in RUNS}
    for hold, group in rows.items():
        if sorted(r["seed"] for r in group) != list(range(FIRST, END)):
            raise SystemExit(f"{hold}: not one conversation for each of the rooms {FIRST} to {END - 1}")
    return rows


def times(group):
    """Seconds each message took, by what it was. The phone that opened the connection is always quicker, so the two
    are kept apart."""
    found = {"cold start": conversation.cold_waits(group)}
    for kind, size in sorted({(m["kind"], m["size"]) for r in group for m in r["messages"] if m["kind"] != "cold"}):
        for side in ("opener", "other"):
            found[f"{kind} {size} {side}"] = conversation.waits(group, size, kind, side)
    return found


def stored_times(rows):
    return {what: round(float(np.median(waits)), 2) for what, waits in times(rows["still"]).items()}


def judge(rows, stored):
    """(lines to print, reasons to fail)"""
    lines, reasons = [], []

    def compare(hold, found, kinds):
        """The middle one of all messages of a kind and size, each against the stored time for its sender."""
        for what in sorted({name.rsplit(" ", 1)[0] if name != "cold start" else name for name in found}):
            kind = what.split()[0]
            if kind not in kinds:
                continue
            names = [name for name in found if name.startswith(what)]
            ratios = [wait / stored[name] for name in names for wait in found[name]]
            lost = int(np.sum(np.isinf(ratios)))
            ratio = float(np.median(ratios))
            lines.append(f"{hold}: {what}: {len(ratios) - lost} of {len(ratios)} confirmed, "
                         f"typically {ratio:.2f} times the stored time (limit {SLOWER[kind]:.2f})")
            if lost:
                reasons.append(f"{hold}: {what}: {lost} of {len(ratios)} not confirmed in two minutes")
            if ratio > SLOWER[kind]:
                reasons.append(f"{hold}: {what}: {ratio:.2f} times as long as the stored time")

    found = {hold: times(group) for hold, group in rows.items()}
    compare("still", found["still"], ("cold", "text", "long"))
    compare("held", found["held"], ("cold", "text"))
    for size in RUNS["held"]:
        waits = conversation.waits(rows["held"], int(size), "long")
        lines.append(f"held: long {size}: {int(np.isfinite(waits).sum())} of {len(waits)} confirmed (not judged)")
    texts = np.array([w for f in found.values() for what, waits in f.items() if what.startswith("text")
                      for w in waits])
    slow = int(np.sum(texts > SLOW_TEXT))
    lines.append(f"texts that took over {SLOW_TEXT:.0f} seconds: {slow} of {len(texts)} (limit {SLOW_TEXTS})")
    if slow > SLOW_TEXTS:
        reasons.append(f"{slow} of {len(texts)} texts took over {SLOW_TEXT:.0f} seconds")
    wrong = sum(r["wrong"] for group in rows.values() for r in group)
    if wrong:
        reasons.append(f"{wrong} messages arrived with bytes that nobody sent")
    return lines, reasons


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("what", choices=("run", "judge", "store"))
    parser.add_argument("folder", type=File)
    parser.add_argument("--commit", help="use the C core of this commit, not this checkout's")
    parser.add_argument("--workers", type=int)
    args = parser.parse_args()
    if args.what == "run":
        play(args.folder, args.commit, args.workers)
    rows = read(args.folder)
    if args.what == "store":
        STORED.write_text(json.dumps(stored_times(rows), indent=2) + "\n")
        return
    lines, reasons = judge(rows, json.loads(STORED.read_text()))
    print("\n".join(["", *lines, ""]))
    if reasons:
        raise SystemExit("Messages got worse (SIMULATED):\n" + "\n".join(reasons))
    print("Messages are as fast and as sure as the stored times say (SIMULATED).")


if __name__ == "__main__":
    main()
