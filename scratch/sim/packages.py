"""Other open source sound modems through the same rooms and compression as compression.py. SIMULATED: no sound.

    .venv/bin/python scratch/sim/packages.py run /tmp/packages.jsonl [--signals x,y] [--rooms 24] [--payloads 3]
    .venv/bin/python scratch/sim/packages.py report /tmp/packages.jsonl

Uses whichever of these are present, and says which are not: `minimodem` on the path, AMODEM=path of the
`amodem` program (1.16.0 fails with numpy 2.3 and later, so give it its own environment), AICODIX=folder holding the built `encode` and `decode` of github.com/aicodix/modem, and
QUIET=folder holding `quiet_encode_file` and `quiet_decode_file` of github.com/quiet/quiet.

Each room is tried with two noise levels. "room": every signal arrives equally strong in the same noise, whose
level is set between 2 and 20 kHz as in rooms.render. Most of the noises are stronger below 2 kHz, where aicodix,
minimodem and amodem play. "own band": the noise is set so that the signal to noise ratio within the band that
holds 98% of the signal's power is the room's. That favours narrow signals. Only uncompressed.
"""
import argparse
import json
import os
import shutil
import subprocess
import tempfile
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import compression as codecs
import numpy as np
import rooms
from core import core
from scipy.io import wavfile
from scipy.signal import resample_poly, welch
from study import room_for

SR = codecs.SR
CODEC_NAMES = ("none", "mp3-64", "opus-16v", "opus-64")
AICODIX, QUIET = os.environ.get("AICODIX"), os.environ.get("QUIET")
AMODEM = os.environ.get("AMODEM")
# name: (package, setting, message bytes)
SIGNALS = {
    "aicodix QPSK 1/2 short": ("aicodix", ("QPSK", "1/2", "short"), 128),
    "aicodix QPSK 2/3 short": ("aicodix", ("QPSK", "2/3", "short"), 171),
    "aicodix QAM16 1/2 normal": ("aicodix", ("QAM16", "1/2", "normal"), 1024),
    "aicodix QAM64 1/2 normal": ("aicodix", ("QAM64", "1/2", "normal"), 2048),
    "aicodix QAM1024 2/3 normal": ("aicodix", ("QAM1024", "2/3", "normal"), 5472),
    "quiet audible 16": ("quiet", "audible", 16),
    "quiet audible 140": ("quiet", "audible", 140),
    "quiet audible-7k 16": ("quiet", "audible-7k-channel-0", 16),
    "quiet audible-7k 140": ("quiet", "audible-7k-channel-0", 140),
    "quiet audible-7k 5000": ("quiet", "audible-7k-channel-0", 5000),
    "minimodem 300 16": ("minimodem", "300", 16),
    "minimodem 300 140": ("minimodem", "300", 140),
    "minimodem 1200 16": ("minimodem", "1200", 16),
    "minimodem 1200 140": ("minimodem", "1200", 140),
    "minimodem 1200 5000": ("minimodem", "1200", 5000),
    "minimodem 300 -c 0.5 16": ("minimodem", "300 -c 0.5", 16),  # hears weaker signals than by default
    "minimodem 300 -c 0.5 140": ("minimodem", "300 -c 0.5", 140),
    "amodem 16": ("amodem", None, 16),
    "amodem 140": ("amodem", None, 140),
    "amodem 5000": ("amodem", None, 5000),
    **{f"cyrinx {s}": ("own", s, 0) for s in ("c16", "c140", "c248", "p17", "p14", "p11", "p16")},
    **{f"ggwave {s}": ("own", s, 0) for s in ("g0x16", "g1x16", "g1x140")},
}
FRAME = {"audible": 25, "audible-7k-channel-0": 600}  # quiet-profiles.json


def present(package):
    return bool({"aicodix": AICODIX, "quiet": QUIET, "minimodem": shutil.which("minimodem"), "amodem": AMODEM,
                 "own": True}[package])


def call(*command, folder, data=None):
    return subprocess.run([str(c) for c in command], cwd=folder, input=data, capture_output=True, timeout=300, check=False)


def load(path):
    rate, x = wavfile.read(path)
    x = x.astype(float) / (1 if x.dtype.kind == "f" else np.iinfo(x.dtype).max)
    return x if rate == SR else resample_poly(x, SR, rate)


def trim(wave):
    loud = np.flatnonzero(np.abs(wave) > 1e-3 * np.abs(wave).max())
    return wave[loud[0]:loud[-1] + 1]


def make(signal, seed):
    package, setting, size = SIGNALS[signal]
    if package == "own":
        return codecs.make(setting, seed)
    rng = np.random.default_rng([93, seed])
    low, high = (97, 123) if package == "minimodem" else (0, 256)
    payload = bytes(rng.integers(low, high, size, dtype=np.uint8))
    with tempfile.TemporaryDirectory() as folder:
        folder = Path(folder)
        (folder / "in").write_bytes(payload)
        if package == "aicodix":
            call(Path(AICODIX) / "encode", "x.wav", SR, 32, "ANONYMOUS", *setting, "in", folder=folder)
            wave = load(folder / "x.wav")
        elif package == "quiet":
            call(Path(QUIET) / "quiet_encode_file", setting, "in", folder=folder)
            wave = load(folder / "encoded.wav")
        elif package == "minimodem":
            call("minimodem", "--tx", "-R", SR, "-f", "x.wav", setting.split()[0], folder=folder, data=payload)
            wave = load(folder / "x.wav")
        else:
            call(AMODEM, "send", "-i", "in", "-o", "x.pcm", folder=folder)
            wave = resample_poly(np.fromfile(folder / "x.pcm", "<i2") / 32768, 6, 1)
    return trim(wave), payload


def read(signal, x, payload):
    """(1 if the message was read whole, 1 if anything that was not sent was given out)"""
    package, setting, _ = SIGNALS[signal]
    if package == "own":
        ok, blocks, wrong = codecs.read(setting, x, payload)
        return int(ok == blocks), int(wrong > 0)
    with tempfile.TemporaryDirectory() as folder:
        folder = Path(folder)
        out = folder / "out"
        if package == "amodem":
            (np.clip(resample_poly(x, 1, 6), -1, 1) * 32000).astype("<i2").tofile(folder / "x.pcm")
            call(AMODEM, "recv", "-i", "x.pcm", "-o", "out", folder=folder)
        else:
            wavfile.write(folder / "encoded.wav", SR, x.astype(np.float32))
            if package == "aicodix":
                call(Path(AICODIX) / "decode", "encoded.wav", "out", folder=folder)
            elif package == "quiet":
                call(Path(QUIET) / "quiet_decode_file", setting, "out", folder=folder)
            else:
                rate, *more = setting.split()
                out.write_bytes(call("minimodem", "--rx", "-q", "-f", "encoded.wav", *more, rate, folder=folder).stdout)
        got = out.read_bytes() if out.exists() else b""
    if package == "minimodem":  # no check of its own: it prints what it hears
        return int(payload in got), int(bool(got) and payload not in got)
    if package == "aicodix":  # the frame is padded with zeros
        return int(got[:len(payload)] == payload), int(bool(got) and got[:len(payload)] != payload)
    if package == "amodem":
        return int(got == payload), int(not payload.startswith(got))
    rest = got
    for at in range(0, len(payload), FRAME[setting]):  # frames are checked one by one, and some may be missing
        rest = rest.removeprefix(payload[at:at + FRAME[setting]])
    return int(got == payload), int(bool(rest))


def loudness(x):
    """Root mean square over the 20 ms pieces in which the signal sounds."""
    n = len(x) // 960 * 960
    power = np.mean(x[:n].reshape(-1, 960) ** 2, axis=1)
    return np.sqrt(np.mean(power[power > 0.01 * power.max()]))


def in_band(x, low, high):
    """Power of x between two frequencies."""
    f, q = welch(x, SR, nperseg=4096)
    return q[(f >= low) & (f <= high)].sum() * (f[1] - f[0])


def through(wave, room, own_band=False):
    """rooms.render for one still microphone, with the noise level set from the whole signal's loudness."""
    response = rooms.Response(room)
    longest = response.length
    n = rooms.LEAD + len(wave) + longest + rooms.TAIL
    padded = np.concatenate([np.zeros(longest + rooms.LEAD), wave, np.zeros(longest + rooms.TAIL + rooms.TAPS)])
    dry = rooms._dry(room, response, padded, np.zeros(3), longest + rooms.TAPS // 2 - 1, n)
    level = loudness(dry) * 10 ** (-room.snr_db / 20)
    noise = rooms.noise(room.noise, n, rooms._rng(room, 33))
    if own_band:
        f, q = welch(wave, SR, nperseg=4096)
        share = np.cumsum(q) / q.sum()
        noise /= np.sqrt(in_band(noise, f[np.searchsorted(share, 0.01)], f[np.searchsorted(share, 0.99)]))
    x = dry + level * noise
    return x * (codecs.PEAK / np.abs(x).max())


def run(cell):
    signal, place, seed = cell
    wave, payload = make(signal, seed)
    wave = np.asarray(wave, float)
    if place == "clean":
        x = np.concatenate([np.zeros(SR // 2), wave, np.zeros(SR // 2)])
        x = x * (codecs.PEAK / np.abs(x).max())
    else:
        x = through(wave, room_for(seed), place == "own band")
    rows = []
    for codec in CODEC_NAMES if place != "own band" else ("none",):
        ok, wrong = read(signal, codecs.squeeze(x, codec)[0], payload)
        rows.append(dict(evidence_class="simulated", signal=signal, place=place, seed=seed, codec=codec, ok=ok,
                         wrong=wrong, bytes=len(payload), seconds=round(len(wave) / SR, 2)))
    return rows


def report(path):
    rows = [json.loads(line) for line in Path(path).read_text().splitlines()]
    for place in ("clean", "room", "own band"):
        print(f"\n{place}: messages read whole / sent (wrong ones given out)\n")
        print("| Signal | Bytes | Seconds | " + " | ".join(CODEC_NAMES) + " |")
        print("|---|---:|---:|" + "---:|" * len(CODEC_NAMES))
        for signal in dict.fromkeys(r["signal"] for r in rows if r["place"] == place):
            here = [r for r in rows if r["signal"] == signal and r["place"] == place]
            cells = []
            for codec in CODEC_NAMES:
                r = [r for r in here if r["codec"] == codec]
                wrong = sum(q["wrong"] for q in r)
                cells.append(f"{sum(q['ok'] for q in r)}/{len(r)}" + (f" ({wrong})" if wrong else "") if r else "")
            print(f"| {signal} | {here[0]['bytes']} | {here[0]['seconds']} | " + " | ".join(cells) + " |")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("what", choices=("run", "report"))
    parser.add_argument("path")
    parser.add_argument("--signals", type=lambda v: v.split(","))
    parser.add_argument("--places", type=lambda v: v.split(","), default=["room", "own band"])
    parser.add_argument("--rooms", type=int, default=24)
    parser.add_argument("--payloads", type=int, default=3)
    args = parser.parse_args()
    if args.what == "report":
        return report(args.path)
    names = [s for s in SIGNALS if not args.signals or any(s.startswith(a) for a in args.signals)]
    for package in dict.fromkeys(SIGNALS[s][0] for s in names):
        if not present(package):
            print("not found, so not measured:", package)
    names = [s for s in names if present(SIGNALS[s][0])]
    core()
    cells = [(s, "clean", i) for s in names for i in range(args.payloads)]
    cells += [(s, place, codecs.ROOM0 + i) for place in args.places for s in names for i in range(args.rooms)]
    with ProcessPoolExecutor(os.cpu_count()) as pool, Path(args.path).open("a") as out:
        for rows in pool.map(run, cells):
            out.writelines(json.dumps(r) + "\n" for r in rows)
            out.flush()


if __name__ == "__main__":
    main()
