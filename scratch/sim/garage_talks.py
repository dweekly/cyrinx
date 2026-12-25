"""Repeat the garage trial of 2026-12-25 in simulation: does the simulator give the times that two real phones gave?

    garage_talks.py run rows.jsonl [--rooms N] [--workers N]
    garage_talks.py table rows.jsonl

Every attempt of docs/research/garage-quick-turns-2026-12-25.md is held again between two simulated phones, with the
same version of the link, the same data sound, the same difference between the two starts, and the same messages.
A message that was sent at a set time is sent at that time, one that followed another follows it here.

The room is a guess at the garage. What was measured there: the phones lay 36 to 37 cm apart, a data sound was 46 to 50
dB louder than the quiet, and the strongest sound of the first millisecond was 4 to 12 times as strong as the strongest
echo later than 2 ms (the trial's recordings, and pull request 259). Its size and reverberation time were not measured.
SIMULATED.
"""
import argparse
import csv
import gzip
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
REAL_STARTS = (4, 9)  # Pixel, Moto: starts without a readable block in the recordings of HQ-1 to HQ-6. One more on
# each followed the closing sound, which is not simulated.
LATE = 0.8  # seconds above the usual time to the receipt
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
        snr_db=float(rng.uniform(46, 50)), ppm=float(rng.uniform(-30, 30)), seed=seed, mics=2)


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
        opened = max(float(r["sent_at_s"]) + float(r["arrived_s"]) for r in real_messages()
                     if r["attempt"] == name and r["message"] == "opening")
        for r in sorted(talks[name], key=lambda r: float(r["sent_at_s"])):
            if name.startswith("HQ"):  # 3 s after the other's text, but the first waited longer in some
                rule = ("arrival", 3.0 if script else round(float(r["sent_at_s"]) - opened, 2))
            else:
                rule = ("receipt", 0.0) if r["right_after_receipt"] == "yes" else ("at", float(r["sent_at_s"]))
            script.append((r["role"] == "opener", int(r["bytes"]), *rule))
        yield dict(attempt=name, build=start["build"], offset=float(start["start_difference_s"]), script=script,
                   devices="pixel-moto" if start["first_started"] == "pixel" else "moto-pixel")


def real_messages():
    with (TRIAL / "messages.csv").open() as f:
        return list(csv.DictReader(f))


def one(job):
    number, seed, talk = job
    room = garage(seed)
    if talk["build"] not in CORES:
        with tempfile.TemporaryDirectory(prefix="cyrinx-garage-") as folder:
            source = at_commit(talk["build"], folder)
            path = build(Path(folder) / "core", True, source)
            CORES[talk["build"]] = Core(str(path)), conversation.code_version(source)
    core, code = CORES[talk["build"]]
    heard = []
    result, _ = conversation.converse(core, room, number, settings=SETTINGS,
                                      script=talk["script"], offset=talk["offset"], devices=talk["devices"],
                                      heard=heard)
    starts = [sum(blocks == 0 for blocks in core.stream(14, np.concatenate(x), core.encode(14, 0)[1]).delivered)
              for x in zip(*heard, strict=True)]
    return dict(evidence_class=EVIDENCE, seed=seed, code=code, starts=starts, **talk, room=room.describe(),
                echo=early_over_echo(room), **result)


def simulated_messages(rows):
    phones = {talk["attempt"]: talk["devices"].split("-") for talk in attempts()}  # by who starts first
    for r in rows:
        sent = sorted((m for m in r["messages"] if m["pressed"] is not None and m["kind"] != "cold"),
                      key=lambda m: m["pressed"])
        rules = {id(m): entry[2] for m, entry in zip(sent, r["script"], strict=False)}
        for m in r["messages"]:
            if m["pressed"] is None:
                continue
            end = m["confirmed"] or np.inf
            meets = m["kind"] != "cold" and any(
                o["sender"] != m["sender"] and o["pressed"] is not None and o["pressed"] < end
                and (o["confirmed"] or np.inf) > m["pressed"] for o in r["messages"])
            key = (r["attempt"].split("-")[0], "opening" if m["kind"] == "cold" else "message",
                   "opener" if m["sender"] == r["opener"] else "second", m["size"],
                   rules.get(id(m)) == "receipt", meets)
            yield key, phones[r["attempt"]][m["sender"]], (m["arrived"] or np.inf) - m["pressed"], end - m["pressed"]


def trial_messages():
    for r in real_messages():
        opening = r["message"] == "opening"
        key = (r["attempt"].split("-")[0], "opening" if opening else "message", r["role"], int(r["bytes"]),
               r["right_after_receipt"] == "yes", not opening and r["other_message_under_way"] == "yes")
        yield key, r["sender"].split()[0].lower(), float(r["arrived_s"]), float(r["receipt_s"])


def late_receipts(messages, phone):
    """Of the longer messages of part RR that `phone` sent while the channel was free: how many arrived as soon as
    usual and were confirmed over LATE seconds later than usual, and how many there were."""
    groups = defaultdict(list)
    for key, sender, arrived, receipt in messages:
        if key[0] == "RR" and key[2] == "second" and key[3] > 40 and not key[5]:
            groups[key].append((sender, arrived, receipt))
    late = count = 0
    for group in groups.values():
        usual = np.median([x[1:] for x in group], axis=0)
        mine = [x for x in group if x[0] == phone]
        count += len(mine)
        late += sum(a < usual[0] + 0.3 and r > usual[1] + LATE for _, a, r in mine)
    return late, count


def table(rows):
    """Real and simulated times side by side."""
    groups = defaultdict(lambda: ([], []))
    for side, messages in enumerate((trial_messages(), simulated_messages(rows))):
        for key, _, arrived, receipt in messages:
            groups[key][side].append((arrived, receipt))

    def text(x):
        if not x:
            return "- | - | -"
        got, sure = np.array(x).T
        return f"{np.median(got):.2f} | {np.median(sure):.2f} ({np.min(sure):.2f} to {np.max(sure):.2f}) | {len(x)}"

    print("| Part | What | From | Bytes | Right after a receipt | Meets another | Real: arrived | receipt | n "
          "| Simulated: arrived | receipt | n |")
    print("|---|---|---|---:|---|---|---:|---:|---:|---:|---:|---:|")
    for key, (real, made) in sorted(groups.items(), key=lambda g: tuple(map(str, g[0]))):
        print(f"| {' | '.join(map(str, key))} | {text(real)} | {text(made)} |")
    with (TRIAL / "attempts.csv").open() as f:
        real = [float(r["both_receipts_s"]) for r in csv.DictReader(f)]
    texts = [r for r in rows if r["attempt"].startswith("HQ")]
    phones = {talk["attempt"]: talk["devices"].split("-") for talk in attempts()}
    for k, phone in enumerate(("Pixel", "Moto")):
        count = sum(r["starts"][phones[r["attempt"]].index(phone.lower())] for r in texts)
        print(f"data sounds the {phone} wrongly began to read: {REAL_STARTS[k]} in the 6 real conversations with texts "
              f"only, {count} in {len(texts)} simulated ones")
    print("longer messages from the Moto, version 77296a0f, that arrived on time and were confirmed late: real",
          late_receipts(trial_messages(), "moto"), "simulated", late_receipts(simulated_messages(rows), "moto"))
    made = [max(m["confirmed"] or np.inf for m in r["messages"] if m["kind"] == "cold") - r["offset"] for r in rows]
    for name, x in (("real", real), ("simulated", made)):
        print(f"cold start, {name}:", *np.round(np.quantile(x, (0, 0.25, 0.5, 0.75, 1)), 1), f"({len(x)})")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("what", choices=("run", "table"))
    parser.add_argument("rows", type=Path, help="table also reads .gz")
    parser.add_argument("--rooms", type=int, default=4)
    parser.add_argument("--flat", action="store_true", help="speakers and microphones that treat all pitches alike")
    parser.add_argument("--workers", type=int, default=os.cpu_count())
    args = parser.parse_args()
    if args.what == "table":
        opener = gzip.open if args.rows.suffix == ".gz" else open
        with opener(args.rows, "rt") as lines:
            return table([json.loads(line) for line in lines])
    jobs = [(100 * seed + k, seed, talk | dict(devices=None) if args.flat else talk)
            for seed in range(args.rooms) for k, talk in enumerate(attempts())]
    with ProcessPoolExecutor(args.workers) as pool, args.rows.open("x") as out:
        for done in as_completed([pool.submit(one, job) for job in jobs]):
            out.write(json.dumps(done.result()) + "\n")
            out.flush()


if __name__ == "__main__":
    main()
