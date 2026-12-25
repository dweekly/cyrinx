#!/usr/bin/env python3
"""Cyrinx, ggwave and aicodix/modem in real sound between the two garage phones. `record` PLAYS SOUND.

    AICODIX=folder side_by_side.py build FOLDER [--speech a.wav --music b.wav]   makes the sounds, plays nothing
    side_by_side.py record FOLDER                                               plays and records, about 45 minutes
    AICODIX=folder side_by_side.py score FOLDER [--codecs none,mp3-64]          decodes, prints the tables
    side_by_side.py report ROWS                                                 prints the tables of a finished test
    side_by_side.py rehearse FOLDER                                             fakes the recordings, plays nothing

Every signal is made equally loud: the K-weighted level of ITU-R BS.1770, applied to the 20 ms
pieces in which the signal sounds. It is not the full broadcast measurement. All are then turned down together, in LEVELS steps, to find where each stops working. The phones
stay at full media volume, and both microphones of the other phone record without processing.

With --codecs each recording is first compressed and decompressed as a whole, as a voice memo would be, with the
settings named in scratch/sim/codec_study.py. Needs ffmpeg. A microphone that is only a copy is left out.

A label test plays short messages mixed into speech or music from the same phone, RATIOS dB louder than it.

Sounds go in pieces of about 16 s, the most the phone app plays at once. Each piece starts with a short chirp at a
fixed level, which only tells `score` where the messages are: every decoder gets the same stretch of the recording,
from 0.3 s before its message to 0.4 s after it, from each microphone alone. Messages and order are drawn from a
fixed seed. (In the test of 2026-12-25 the order within a piece was still the same every time.) It needs a Python environment with ggwave.
"""
import argparse
import gzip
import json
import os
import sys
import time
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import numpy as np
from scipy.io import wavfile
from scipy.signal import chirp, fftconvolve, lfilter, resample_poly

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent / "sim"), str(HERE.parent / "hw20k")]
import packages

SR = 48000
LEVELS = (0, -12, -24, -36)
RATIOS = (0, -10, -20)
PROGRAMME = -12  # dB: speech and music, against the loudest level of the bare signals
AIR = {  # pieces of the first test, and how often each is played at each level in each direction
    "a": (("cyrinx c16", "ggwave g1x16", "cyrinx c140", "aicodix QPSK 1/2 short", "cyrinx p14",
           "aicodix QAM16 1/2 normal"), 4),
    "b": (("ggwave g1x140", "cyrinx p11"), 4),
    "c": (("aicodix QAM1024 2/3 normal", "ggwave g0x16", "cyrinx p17"), 2),
}
LABELS = ("cyrinx c16", "ggwave g1x16", "cyrinx c140", "aicodix QPSK 1/2 short") * 2
GAP, BEFORE, AFTER = SR // 2, int(0.3 * SR), int(0.4 * SR)
BLOCK = 8  # pieces in one recording
MARKER = 0.3 * chirp(np.arange(SR // 4) / SR, 1500, 0.25, 7000) * np.hanning(SR // 4) ** 0.25
CLEAR = 500  # a marker stands out from the middle value by more than this; false ones have reached 88
PHONES = ("pixel", "moto")
FAKE = "REHEARSAL"  # this file marks a folder whose recordings are made up


def weighted(x):
    """x through the K weighting of ITU-R BS.1770 at 48 kHz."""
    x = lfilter([1.53512485958697, -2.69169618940638, 1.19839281085285], [1, -1.69065929318241, 0.73248077421585], x)
    return lfilter([1, -2, 1], [1, -1.99004745483398, 0.99007225036621], x)


def loudness(x):
    """K-weighted level in dB over the 20 ms pieces in which x sounds."""
    x = weighted(np.asarray(x, float))
    return 10 * np.log10(np.mean(packages.pieces(x, packages.sounding(x)) ** 2))


def make(signal, seed):
    wave, payload = packages.make(signal, seed)
    wave = np.asarray(wave, float)
    return wave * 10 ** (-loudness(wave) / 20), payload


def lay(waves):
    """The marker and the waves with gaps between them, and where each wave starts."""
    parts, starts, at = [MARKER, np.zeros(GAP)], [], len(MARKER) + GAP
    for wave in waves:
        starts.append(at)
        parts += [wave, np.zeros(GAP)]
        at += len(wave) + GAP
    return np.concatenate(parts), starts


def programme(path, seconds):
    rate, x = wavfile.read(path)
    x = x.astype(float) / (1 if x.dtype.kind == "f" else np.iinfo(x.dtype).max)
    x = x.mean(axis=1) if x.ndim > 1 else x
    x = x if rate == SR else resample_poly(x, SR, rate)
    if len(x) < seconds * SR:
        raise SystemExit(f"{path} is shorter than {seconds} s")
    return x


def build(folder, sources):
    folder.mkdir(parents=True, exist_ok=False)
    rng = np.random.default_rng(20261225)
    seed, todo, made = 7000, [], {}
    for sender in PHONES:
        for name, (signals, repeats) in AIR.items():
            for repeat in range(repeats):
                for level in LEVELS:
                    todo.append(dict(sender=sender, test="air", piece=name, repeat=repeat, level=level, signals=signals))
        for kind in sources:
            for repeat in range(2):
                for ratio in RATIOS:
                    todo.append(dict(sender=sender, test=kind, piece="label", repeat=repeat, level=ratio, signals=LABELS))
    for item in todo:
        item["signals"] = [item["signals"][j] for j in rng.permutation(len(item["signals"]))]
        item["seeds"] = list(range(seed, seed + len(item["signals"])))
        seed += len(item["signals"])
        made[id(item)] = [make(s, k) for s, k in zip(item["signals"], item["seeds"], strict=True)]
    # The loudest level is as loud as every signal can be without clipping; the least peaky ones could go louder.
    top = min(20 * np.log10(0.8 / np.abs(w).max()) for i in todo if i["test"] == "air" for w, _ in made[id(i)])
    long = {kind: programme(path, 60) for kind, path in sources.items()}
    order = []
    for sender in PHONES:  # in random order within a phone, then the phones take turns
        mine = [i for i in todo if i["sender"] == sender]
        order.append([mine[j] for j in rng.permutation(len(mine))])
    blocks = [half[at:at + BLOCK] for at in range(0, len(order[0]), BLOCK) for half in order]
    for b, block in enumerate(blocks):
        for i, item in enumerate(block):
            waves = [w * 10 ** ((top + item["level"]) / 20) for w, _ in made[id(item)]]
            if item["test"] != "air":
                waves = [w * 10 ** (PROGRAMME / 20) for w in waves]
            piece, starts = lay(waves)
            if item["test"] != "air":
                whole = long[item["test"]]
                at = int(rng.integers(0, len(whole) - len(piece)))
                bed = whole[at:at + len(piece)].copy()
                bed *= 10 ** ((top + PROGRAMME - loudness(bed)) / 20)
                bed[:len(MARKER) + GAP // 2] = 0
                piece += bed
            peak = float(np.abs(piece).max())
            item |= dict(file=f"{b:02d}-{i}.wav", starts=starts, lengths=[len(w) for w in waves], peak=round(peak, 3),
                         clipped=int((np.abs(piece) > 1).sum()))
            wavfile.write(folder / item["file"], SR, np.rint(np.clip(piece, -1, 1) * 32767).astype("<i2"))
    seconds = [sum(wavfile.read(folder / i["file"])[1].size for i in b) / SR for b in blocks]
    (folder / "plan.json").write_text(json.dumps(dict(top_db=top, blocks=blocks), indent=1) + "\n")
    print(f"{len(blocks)} blocks, {len(todo)} pieces, {sum(seconds) / 60:.1f} min of sound; peak at most "
          f"{max(i['peak'] for i in todo):.2f}, samples over full scale {sum(i['clipped'] for i in todo)}")


def record(folder):
    import harness
    import pair_matrix as pm

    def volume(phone):
        return pm.adb(pm.SERIALS[phone], "shell", "cmd", "media_session", "volume", "--stream", "3", "--get").stdout

    if (folder / FAKE).exists():
        raise SystemExit(f"{folder} holds rehearsed recordings: build a new folder")
    plan = json.loads((folder / "plan.json").read_text())
    facts = dict(began=time.time(), volume={p: volume(p) for p in PHONES}, blocks=[])
    print(facts["volume"])
    with harness.exclusive_android_audio_lock("side-by-side"):
        for b, block in enumerate(plan["blocks"]):
            if (folder / f"rx-{b:02d}.pcm").exists():
                continue
            sender = block[0]["sender"]
            listener = PHONES[1 - PHONES.index(sender)]
            sounds = [wavfile.read(folder / i["file"])[1] / 32767 for i in block]
            seconds = sum(len(s) for s in sounds) / SR + 10 * len(block) + 10
            name = f"sbs-{b:02d}-{time.time_ns()}.pcm"
            fact = dict(block=b, sender=sender, begin=pm.rec_start(pm.SERIALS[listener], name, seconds), plays=[])
            time.sleep(3)
            for i, sound in enumerate(sounds):
                own = folder / f"own-{b:02d}-{i}.pcm"
                fact["plays"].append(pm.playrec(pm.SERIALS[sender], np.stack([sound, sound], 1),
                                                f"sbs-own-{b:02d}-{i}-{time.time_ns()}.pcm", own))
                own.unlink()  # the sender's own recording is not used
            part = folder / f"rx-{b:02d}.part"
            fact["done"] = pm.rec_finish(pm.SERIALS[listener], name, seconds, part)
            part.rename(folder / f"rx-{b:02d}.pcm")
            facts["blocks"].append(fact)
            (folder / f"record-{int(facts['began'])}.json").write_text(json.dumps(facts, indent=1) + "\n")
            print(f"block {b + 1} of {len(plan['blocks'])} recorded", flush=True)
    print(volume("pixel"), volume("moto"))


def rehearse(folder, noise_db):
    """Recordings as they might be: an echo that dies away in 0.3 s, and hiss. Not a model of the garage."""
    if list(folder.glob("rx-*")) and not (folder / FAKE).exists():
        raise SystemExit(f"{folder} holds real recordings: rehearse in a copy without them")
    (folder / FAKE).touch()
    rng = np.random.default_rng(5)
    n = int(0.3 * SR)
    echo = 0.02 * rng.normal(size=n) * 10 ** (-3 * np.arange(n) / n)
    echo[0] = 1
    for b, block in enumerate(json.loads((folder / "plan.json").read_text())["blocks"]):
        x = [np.zeros(3 * SR)]
        for item in block:
            sound = wavfile.read(folder / item["file"])[1] / 32767
            x += [0.1 * fftconvolve(sound, echo), np.zeros(int(rng.integers(4 * SR, 8 * SR)))]
        x = np.concatenate(x)
        both = np.stack([x + 10 ** (noise_db / 20) * rng.normal(size=len(x)) for _ in range(2)], 1)
        (np.clip(both, -1, 1) * 32767).astype("<i2").tofile(folder / f"rx-{b:02d}.pcm")


def markers(x, count, apart):
    """Where the count strongest markers start, at least `apart` samples from each other."""
    m = np.abs(fftconvolve(x, MARKER[::-1], mode="valid"))
    found = []
    middle = np.median(m)
    for _ in range(count):
        k = int(np.argmax(m))
        found.append((k, round(float(m[k] / middle), 1)))
        m[max(0, k - apart):k + apart] = 0
    return sorted(found)


def score_block(job):
    folder, b, block, codec = job
    x = np.fromfile(folder / f"rx-{b:02d}.pcm", "<i2").reshape(-1, 2) / 32768
    found = markers(x.sum(axis=1), len(block), int(8 * SR))
    if min(sharp for _, sharp in found) < CLEAR:  # then nothing says which piece is which
        print(f"block {b}: NOT SCORED, a marker was not heard: {found}", flush=True)
        return []
    if found[-1][0] + block[-1]["starts"][-1] + block[-1]["lengths"][-1] + AFTER > len(x):
        print(f"block {b}: NOT SCORED, the recording ends too early", flush=True)
        return []
    ambient = [10 * np.log10(np.mean(weighted(x[SR:2 * SR + SR // 2, m]) ** 2)) for m in range(2)]
    mics = [0] if codec != "none" and np.array_equal(x[:, 0], x[:, 1]) else [0, 1]
    if codec != "none":
        y = np.zeros_like(x)
        for mic in mics:
            squeezed = packages.codecs.squeeze(x[:, mic], codec)[0][:len(x)]
            y[:len(squeezed), mic] = squeezed
        x = y
    rows = []
    for item, (start, sharp) in zip(block, found, strict=True):
        for signal, seed, at, length in zip(item["signals"], item["seeds"], item["starts"], item["lengths"], strict=True):
            payload = packages.make(signal, seed)[1]
            for mic in mics:
                piece = x[max(0, start + at - BEFORE):start + at + length + AFTER, mic]
                got = packages.read(signal, piece.astype(np.float32), payload)
                got.pop("output", None)
                rows.append(dict(evidence_class="rehearsal" if (folder / FAKE).exists() else "real_air", sender=item["sender"], test=item["test"], block=b,
                                 file=item["file"], level=item["level"], signal=signal, mic=mic, codec=codec,
                                 bytes=len(payload),
                                 seconds=round(length / SR, 2), marker=sharp,
                                 heard_db=round(loudness(x[start + at:start + at + length, mic]), 1),
                                 ambient_db=round(ambient[mic], 1)) | got)
    return rows


def score(folder, codecs):
    blocks = json.loads((folder / "plan.json").read_text())["blocks"]
    jobs = [(folder, b, block, codec) for codec in codecs for b, block in enumerate(blocks)
            if (folder / f"rx-{b:02d}.pcm").exists()]
    packages.core()
    with ProcessPoolExecutor(min(8, os.cpu_count())) as pool:
        rows = [r for part in pool.map(score_block, jobs) for r in part]
    name = "rows.jsonl" if codecs == ["none"] else f"rows-{'-'.join(codecs)}.jsonl"
    (folder / name).write_text("".join(json.dumps(r) + "\n" for r in rows))
    report(rows)
    print(f"\nweakest marker of the scored blocks {min(r['marker'] for r in rows)} times the middle value; "
          f"{len({r['block'] for r in rows})} of {len(blocks)} blocks scored")


def report(rows):
    kinds = dict.fromkeys((r.get("codec", "none"), r["test"]) for r in rows)
    for codec, test in kinds:
        for sender in PHONES:
            here = [r for r in rows if (r.get("codec", "none"), r["test"], r["sender"]) == (codec, test, sender)]
            if not here:
                continue
            steps = sorted({r["level"] for r in here}, reverse=True)
            print(f"\n{test}, {sender} plays, compression {codec}: messages read whole at each microphone / sent, by level in dB\n")
            print("| Signal | Bytes | Sound | " + " | ".join(map(str, steps)) + " |\n|---|---:|---:|" + "---:|" * len(steps))
            for signal in dict.fromkeys(r["signal"] for r in here):
                cells = []
                for step in steps:
                    r = [r for r in here if r["signal"] == signal and r["level"] == step]
                    if not r:
                        cells.append("")
                        continue
                    ok = [sum(q["ok"] for q in r if q["mic"] == mic) for mic in sorted({q["mic"] for q in r})]
                    extra = sum(q["extra"] for q in r)
                    cells.append(f"{', '.join(map(str, ok))} / {len(r) // len(ok)}" + (f" ({extra} wrong)" if extra else ""))
                one = next(r for r in here if r["signal"] == signal)
                print(f"| {signal} | {one['bytes']} | {one['seconds']} s | " + " | ".join(cells) + " |")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("what", choices=("build", "record", "score", "rehearse", "report"))
    parser.add_argument("folder", type=Path, help="report: a rows file, plain or .gz")
    parser.add_argument("--speech", help="a sound file with at least a minute of speech")
    parser.add_argument("--music", help="a sound file with at least a minute of music")
    parser.add_argument("--codecs", type=lambda v: v.split(","), default=["none"])
    parser.add_argument("--noise", type=float, default=-65, help="rehearse: hiss in dB below full scale")
    args = parser.parse_args()
    if args.what == "build":
        build(args.folder, {k: v for k, v in (("speech", args.speech), ("music", args.music)) if v})
    elif args.what == "record":
        record(args.folder)
    elif args.what == "report":
        with (gzip.open if args.folder.suffix == ".gz" else open)(args.folder, "rt") as rows:
            report([json.loads(line) for line in rows])
    elif args.what == "rehearse":
        rehearse(args.folder, args.noise)
    else:
        score(args.folder, args.codecs)


if __name__ == "__main__":
    main()
