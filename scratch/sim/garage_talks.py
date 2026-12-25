"""Repeat the garage trial of 2026-12-25 in simulation: does the simulator give the times that two real phones gave?

    garage_talks.py run rows.jsonl [--rooms N] [--workers N]
    garage_talks.py table rows.jsonl

Every attempt of docs/research/garage-quick-turns-2026-12-25.md is held again between two simulated phones, with the
same version of the link, the same data sound, the same difference between the two starts, and the same messages.
A message that was sent at a set time is sent at that time, one that followed another follows it here.

The room is a guess at the garage. What was measured there: the phones lay 36 to 37 cm apart, a sound was 29 to 33 dB
louder than the noise, and the strongest sound of the first millisecond was 4 to 12 times as strong as the strongest
echo later than 2 ms (docs/research/garage-short-sounds-2026-12-24.md and pull request 259). Its size and
reverberation time were not measured. SIMULATED.
"""
import argparse
import csv
import json
import os
import tempfile
from collections import defaultdict
from concurrent.futures import ProcessPoolExecutor, as_completed
from pathlib import Path

import numpy as np
from scipy.signal import hilbert

import conversation
import rooms
from channel import SR
from core import Core, at_commit, build
from study import EVIDENCE

TRIAL = Path(__file__).resolve().parents[2] / "docs/research/results/garage-quick-turns-2026-12-25"
SETTINGS = dict(tx_profile_id=14, rx_profile_id=14, second_rx_profile_id=0)  # the phones listened for one data sound
APART = 0.365  # metres
ECHO = (4.0, 12.0)  # early_over_echo, as measured
PIXEL_FIRST = ("HQ-1", "HQ-3", "HQ-5")
REAL_STARTS = (6, 10)  # Pixel, Moto: starts without a readable block in the recordings of HQ-1 to HQ-6
CORES = {}


def garage(seed):
    """A room like the garage as far as it is known, and drawn at random otherwise."""
    rng = np.random.default_rng([71, seed])
    while True:
        room = _garage(rng, seed)
        if ECHO[0] <= early_over_echo(room) <= ECHO[1]:
            return room


def _garage(rng, seed):
    size = tuple(float(rng.uniform(*ends)) for ends in ((5, 7), (5, 7), (2.4, 3.0)))
    turn, height = rng.uniform(0, 2 * np.pi), float(rng.uniform(0.7, 1.0))
    source = (float(rng.uniform(0.8, size[0] - 0.8)), float(rng.uniform(0.6, 1.2)), height)
    mic = (source[0] + APART * float(np.cos(turn)), source[1] + APART * float(np.sin(turn)), height)
    return rooms.Room(
        size, float(rng.uniform(0.3, 0.8)), source, mic, directivity_db=float(rng.uniform(0, 10)), noise="pink",
        snr_db=float(rng.uniform(29, 33)), ppm=float(rng.uniform(-30, 30)), seed=seed, mics=2)


def early_over_echo(room):
    """The strongest sound of the first millisecond over the strongest later than 2 ms, between 2 and 16 kHz."""
    h = rooms.Response(room).at(np.zeros(3))
    spectrum = np.fft.rfft(h, 1 << 16)
    f = np.fft.rfftfreq(1 << 16, 1 / SR)
    inside = (f >= 2000) & (f <= 16000)
    window = np.zeros_like(f)
    window[inside] = np.hanning(inside.sum())
    strength = np.abs(hilbert(np.fft.irfft(spectrum * window)))[:len(h)]
    first = int(np.argmax(strength > 0.1 * strength.max()))
    return float(strength[first:first + SR // 1000].max() / strength[first + SR // 500:].max())


def attempts():
    """What was sent in each attempt, as a script for conversation.converse."""
    with (TRIAL / "attempts.csv").open() as f:
        starts = {r["attempt"]: r for r in csv.DictReader(f)}
    talks = defaultdict(list)
    for r in real_messages():
        if r["message"] != "opening":
            talks[r["attempt"]].append(r)
    for name, start in starts.items():
        script = []
        for r in sorted(talks[name], key=lambda r: float(r["sent_at_s"])):
            rule = ("arrival", 3.0) if r["part"].startswith("1 ") else ("receipt", 0.0) \
                if r["right_after_receipt"] == "yes" else ("at", float(r["sent_at_s"]))
            script.append((r["role"] == "opener", int(r["bytes"]), *rule))
        yield dict(attempt=name, build=start["build"], offset=float(start["start_difference_s"]), script=script,
                   devices="pixel-moto" if start["first_started"] == "pixel" else "moto-pixel")


def real_messages():
    with (TRIAL / "messages.csv").open() as f:
        return list(csv.DictReader(f))


def one(job):
    seed, talk = job
    room = garage(seed)
    if talk["build"] not in CORES:
        with tempfile.TemporaryDirectory(prefix="cyrinx-garage-") as folder:
            source = at_commit(talk["build"], folder)
            path = build(Path(folder) / "core", True, source)
            CORES[talk["build"]] = Core(str(path)), conversation.code_version(source)
    core, code = CORES[talk["build"]]
    number = sum(map(ord, talk["attempt"])) + 1000 * seed
    heard = []
    result, _ = conversation.converse(core, room, number, settings=SETTINGS,
                                      script=talk["script"], offset=talk["offset"], devices=talk["devices"],
                                      heard=heard)
    starts = [sum(blocks == 0 for blocks in core.stream(14, np.concatenate(x), core.encode(14, 0)[1]).delivered)
              for x in zip(*heard, strict=True)]
    return dict(evidence_class=EVIDENCE, seed=seed, code=code, starts=starts, **talk, room=room.describe(),
                echo=early_over_echo(room), **result)


def simulated_messages(rows):
    for r in rows:
        for m in r["messages"]:
            if m["pressed"] is None:
                continue
            end = m["confirmed"] or np.inf
            meets = any(o["sender"] != m["sender"] and o["pressed"] is not None and o["pressed"] < end
                        and (o["confirmed"] or np.inf) > m["pressed"] for o in r["messages"])
            yield dict(part=r["attempt"].split("-")[0], role="opener" if m["sender"] == r["opener"] else "second",
                       kind=m["kind"] if m["kind"] == "cold" else "message", bytes=m["size"], meets=meets,
                       arrived=(m["arrived"] or np.inf) - m["pressed"], receipt=end - m["pressed"], tries=m["tries"])


def table(rows):
    """Real and simulated times side by side."""
    groups = defaultdict(lambda: ([], []))
    for r in real_messages():
        kind = "cold" if r["message"] == "opening" else "message"
        key = r["attempt"].split("-")[0], kind, r["role"], int(r["bytes"]), kind == "message" and \
            r["other_message_under_way"] == "yes"
        groups[key][0].append((float(r["arrived_s"]), float(r["receipt_s"])))
    for m in simulated_messages(rows):
        key = m["part"], m["kind"], m["role"], m["bytes"], m["kind"] == "message" and m["meets"]
        groups[key][1].append((m["arrived"], m["receipt"]))

    def text(x):
        if not x:
            return "- | - | -"
        got, sure = np.array(x).T
        return f"{np.median(got):.2f} | {np.median(sure):.2f} ({np.min(sure):.2f} to {np.max(sure):.2f}) | {len(x)}"

    print("| Part | What | From | Bytes | Meets another | Real: arrived | receipt | n "
          "| Simulated: arrived | receipt | n |")
    print("|---|---|---|---:|---|---:|---:|---:|---:|---:|---:|")
    for key, (real, made) in sorted(groups.items(), key=lambda g: tuple(map(str, g[0]))):
        print(f"| {' | '.join(map(str, key))} | {text(real)} | {text(made)} |")
    with (TRIAL / "attempts.csv").open() as f:
        real = [float(r["both_receipts_s"]) for r in csv.DictReader(f)]
    made = [max(m["confirmed"] or np.inf for m in r["messages"] if m["kind"] == "cold") - r["offset"] for r in rows]
    texts = [r for r in rows if r["attempt"].startswith("HQ")]
    for k, phone in enumerate(("Pixel", "Moto")):  # `starts` is by who started first
        count = sum(r["starts"][k if r["attempt"] in PIXEL_FIRST else 1 - k] for r in texts)
        print(f"data sounds the {phone} wrongly began to read: {REAL_STARTS[k]} in the 6 real conversations with texts "
              f"only, {count} in {len(texts)} simulated ones")
    for name, x in (("real", real), ("simulated", made)):
        print(f"cold start, {name}:", *np.round(np.quantile(x, (0, 0.25, 0.5, 0.75, 1)), 1), f"({len(x)})")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("what", choices=("run", "table"))
    parser.add_argument("rows", type=Path)
    parser.add_argument("--rooms", type=int, default=4)
    parser.add_argument("--flat", action="store_true", help="speakers and microphones that treat all pitches alike")
    parser.add_argument("--workers", type=int, default=os.cpu_count())
    args = parser.parse_args()
    if args.what == "table":
        return table([json.loads(line) for line in args.rows.read_text().splitlines()])
    jobs = [(seed, talk) for seed in range(args.rooms) for talk in attempts()]
    if args.flat:
        jobs = [(seed, talk | dict(devices=None)) for seed, talk in jobs]
    with ProcessPoolExecutor(args.workers) as pool, args.rows.open("a") as out:
        for done in as_completed([pool.submit(one, job) for job in jobs]):
            out.write(json.dumps(done.result()) + "\n")
            out.flush()


if __name__ == "__main__":
    main()
