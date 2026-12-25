"""Are messages between two phones still as fast and as sure as they were? SIMULATED.

Plays the same conversations in the same made-up rooms with this checkout's C core and compares what a person
would notice, from pressing send to confirmed, with the times in speed_check.json. It fails when messages got
clearly slower or were lost. When they got clearly faster it says that the stored times are out of date. It says
nothing about real rooms, or about how long a phone needs to decode: here that takes no time.

  speed_check.py run FOLDER      into a new folder, in about three minutes on four cores; --commit HASH takes that
                                 commit's core
  speed_check.py judge FOLDER    judges rows that `run` left there, again
  speed_check.py store FOLDER    keeps the times of those rows as the ones to compare with

A change to the link shifts when every sound is played, so one room can turn out differently by chance. All limits
are therefore on the rooms together. Eight runs in which only the pauses differed by up to 0.3 seconds, with the C
core from before and after #328, all passed: against the times of the first, texts took at most 3% longer on average
and longer messages 1%. The cold start comes before any pause, so those runs don't show how much it varies. In 400
draws of 12 from 40 rooms its middle one changed by up to 26%. Even the wide limit is passed by chance in about 3 of
1,000 draws.

One run plays 276 messages that must arrive, so it notices when one in twenty is lost, and mostly misses it when one
in a thousand is.

After a change that makes messages faster, or slower for a good reason, run it, store the new times and commit
speed_check.json with the change.
"""
import argparse
import json
import os
import subprocess
import sys
from pathlib import Path as File

import numpy as np

import conversation

HERE = File(__file__).resolve().parent
STORED = HERE / "speed_check.json"
FIRST, END = 100, 112
PAUSE = ("0.5", "20")  # seconds before the next message: sometimes both phones speak at once
TEXTS = 8
SLOWER = {"cold": 1.35, "text": 1.05, "long": 1.05}  # times the stored time
SLOWER_ONE_PHONE = 1.2  # long messages of one of the two phones: only 3 to 9 of a size, so a wider limit
# A text counts as at most this many seconds in the average. So a few that had to be repeated cannot fail the check,
# and many can.
LONGEST_TEXT = 3.5
SLOW_TEXT, SLOW_TEXTS = 5.0, 15  # at most 15 of 192 texts over 5 seconds, when a sound or its receipt was lost or late
# At most 2 more of the 12 long messages of a size over 1.5 times the stored time than when it was stored. Some are
# then too: in some rooms the phones choose the sturdy sound, which takes 20 seconds and not 6.
FAR_SLOWER, FAR_SLOWER_LONG = 1.5, 2
# A phone held in a hand still loses many long messages. So those are not timed yet, and only this many rooms of 12
# must get both through.
HELD_LONG = 4
RUNS = {"still": (600, 2000, 10800), "held": (600, 2000)}


def play(folder, commit, workers):
    """conversation.py adds to a file that exists, and would leave old conversations in it."""
    if folder.exists() and any(folder.iterdir()):
        raise SystemExit(f"{folder} is not empty: give a new folder")
    folder.mkdir(parents=True, exist_ok=True)
    for hold, sizes in RUNS.items():
        command = [sys.executable, str(HERE / "conversation.py"), "run", str(folder / f"{hold}.jsonl"), "--rooms",
                   str(FIRST), str(END), "--holds", hold, "--texts", str(TEXTS), "--pause", *PAUSE, "--sizes",
                   *map(str, sizes)]
        command += ["--commit", commit] if commit else []
        command += ["--workers", str(workers)] if workers else []
        subprocess.run(command, check=True)


def read(folder):
    rows = {hold: [json.loads(line) for line in (folder / f"{hold}.jsonl").read_text().splitlines()]
            for hold in RUNS}
    for hold, group in rows.items():
        if sorted(r["seed"] for r in group) != list(range(FIRST, END)):
            raise SystemExit(f"{hold}: not one conversation for each of the rooms {FIRST} to {END - 1}")
        expected = sorted([("cold", 40)] * 2 + [("text", 40)] * TEXTS + [("long", size) for size in RUNS[hold]])
        settings = dict(sound=14, texts=TEXTS, sizes=list(RUNS[hold]), pause=[float(p) for p in PAUSE], decode=0.0)
        for r in group:
            if r["hold"] != hold or {k: r["made_by"][k] for k in settings} != settings or \
                    sorted((m["kind"], m["size"]) for m in r["messages"]) != expected:
                raise SystemExit(f"{hold}: room {r['seed']} holds another conversation than this check plays")
    if len({(r["made_by"]["core"], r["made_by"]["code"]) for group in rows.values() for r in group}) != 1:
        raise SystemExit("these conversations were made by different code, or by --commit and a checkout")
    return rows


def times(group):
    """Seconds each message took, by what it was. The phone that opened the connection and the other one take
    different times, so the two are kept apart."""
    found = {"cold start": conversation.cold_waits(group)}
    for kind, size in sorted({(m["kind"], m["size"]) for r in group for m in r["messages"] if m["kind"] != "cold"}):
        for side in ("opener", "other"):
            found[f"{kind} {size} {side}"] = conversation.waits(group, size, kind, side)
    return found


def typical(what, waits):
    """The average of texts, so that a delay of some of them counts, and the middle one of the rest."""
    return float(np.mean(np.minimum(waits, LONGEST_TEXT)) if what.startswith("text") else np.median(waits))


def stored_times(rows):
    return {what: round(typical(what, waits), 3) for what, waits in times(rows["still"]).items()}


def long_ratios(found, stored, size):
    """How many times the stored time each long message of this size took"""
    return np.array([wait / stored[what] for side in ("opener", "other")
                     for what in [f"long {size} {side}"] for wait in found[what]])


def far_slower(found, stored, size):
    return int(np.sum(long_ratios(found, stored, size) > FAR_SLOWER))


def delivery(rows):
    """(lines to print, reasons to fail) about what arrived, whatever time it took"""
    lines, reasons = [], []
    for hold, group in rows.items():
        messages = [m for r in group for m in r["messages"]]
        must = [m for m in messages if hold == "still" or m["kind"] != "long"]
        confirmed = [m for m in messages if m["confirmed"] is not None]
        lost = sum(m["confirmed"] is None for m in must)
        lines.append(f"{hold}: {len(must) - lost} of {len(must)} messages that must arrive were confirmed")
        counts = {f"of {len(must)} messages not confirmed": lost,
                  "messages confirmed that had not arrived": sum(
                      m["arrived"] is None or not m["pressed"] <= m["arrived"] <= m["confirmed"] for m in confirmed),
                  "messages that the application had to send again": sum(
                      m["tries"] > 1 or bool(m["failures"]) for m in must),
                  "more second copies than messages sent again": max(0, sum(r["extra"] for r in group) - sum(
                      max(0, m["tries"] - 1) for m in messages)),
                  "messages with bytes that nobody sent": sum(r["wrong"] for r in group)}
        reasons += [f"{hold}: {count} {what}" for what, count in counts.items() if count]
    through = sum(all(m["confirmed"] is not None for m in r["messages"] if m["kind"] == "long") for r in rows["held"])
    lines.append(f"held: both long messages confirmed in {through} of {len(rows['held'])} rooms (at least {HELD_LONG})")
    if through < HELD_LONG:
        reasons.append(f"held: both long messages confirmed in only {through} of {len(rows['held'])} rooms")
    return lines, reasons


def judge(rows, stored):
    """(lines to print, reasons to fail)"""
    lines, reasons = delivery(rows)
    found = {hold: times(group) for hold, group in rows.items()}

    def limit(line, value, most, form=".2f"):
        lines.append(f"{line}: {value:{form}} (at most {most:{form}})")
        if not value <= most:  # also when there was nothing to measure
            reasons.append(lines[-1])

    for hold in RUNS:
        for side in ("opener", "other"):
            what = f"text 40 {side}"
            limit(f"{hold}: {what}: average seconds", typical(what, found[hold][what]), SLOWER["text"] * stored[what])
    # Of a held phone the cold start came out the same in every room of the studies, so it is one measurement.
    limit("still: cold start: seconds", typical("cold start", found["still"]["cold start"]),
          SLOWER["cold"] * stored["cold start"])
    for size in RUNS["still"]:
        limit(f"still: {size} bytes: times as long as stored",
              float(np.median(long_ratios(found["still"], stored, size))), SLOWER["long"])
        for side in ("opener", "other"):
            what = f"long {size} {side}"
            limit(f"still: {what}: seconds", typical(what, found["still"][what]), SLOWER_ONE_PHONE * stored[what])
        limit(f"still: {size} bytes: messages that took {FAR_SLOWER} times as long",
              far_slower(found["still"], stored, size), stored[f"far slower {size}"] + FAR_SLOWER_LONG, "d")
    texts = [w for f in found.values() for what, waits in f.items() if what.startswith("text") for w in waits]
    limit(f"texts of {len(texts)} that took over {SLOW_TEXT:.0f} seconds", sum(w > SLOW_TEXT for w in texts),
          SLOW_TEXTS, "d")
    return lines, reasons


def faster(rows, stored):
    """The times that are clearly shorter than the stored ones, as lines to print. A later change could use up this
    gain unnoticed until they are stored."""
    limits = {"cold start": SLOWER["cold"], "text": SLOWER["text"], "long": SLOWER["long"]}
    found = stored_times(rows)
    return [f"{what}: {found[what]} seconds, stored {stored[what]}" for what in found
            if found[what] * next(limits[start] for start in limits if what.startswith(start)) < stored[what]]


def store(rows):
    reasons = delivery(rows)[1]
    if reasons:
        raise SystemExit("Not stored, because messages went wrong (SIMULATED):\n" + "\n".join(reasons))
    old = json.loads(STORED.read_text()) if STORED.exists() else {}
    new = stored_times(rows)
    new |= {f"far slower {size}": far_slower(times(rows["still"]), new, size) for size in RUNS["still"]}
    for what, value in new.items():
        print(f"{what}: {old.get(what, 'nothing')} -> {value}")
    STORED.write_text(json.dumps(new, indent=2, allow_nan=False) + "\n")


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
        store(rows)
        return
    stored = json.loads(STORED.read_text())
    lines, reasons = judge(rows, stored)
    print("\n".join(["", *lines, ""]))
    if reasons:
        raise SystemExit("Messages got worse (SIMULATED):\n" + "\n".join(reasons))
    print("Messages are within the limits of this check, if decoding takes no time (SIMULATED).")
    gains = faster(rows, stored)
    if gains:
        print("\n".join(["", "Clearly faster than the stored times. Store these, or a later change can lose the gain "
                         "unnoticed:", *gains]))
        if os.environ.get("GITHUB_ACTIONS"):  # shown on the run's page
            print("::notice title=Messages got faster (SIMULATED)::Store the new ones with speed_check.py store FOLDER. "
                  + "; ".join(gains))


if __name__ == "__main__":
    main()
