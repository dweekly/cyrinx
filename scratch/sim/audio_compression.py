"""Do the modem's signals survive MP3, AAC and Opus? SIMULATED: no sound is played.

Each signal is encoded, optionally sent through a random still room from rooms.py, compressed and
decompressed by ffmpeg, and decoded by the C core from this checkout. The question is whether data
could be left inside an ordinary recording and read later from a compressed copy. Every condition is
also run uncompressed ("none"), so a loss can be blamed on the compression or on the room.

    .venv/bin/python scratch/sim/audio_compression.py run /tmp/codecs.jsonl [--rooms 12] [--payloads 4] [--signals p14,c16]
    .venv/bin/python scratch/sim/audio_compression.py report /tmp/codecs.jsonl

Needs ffmpeg with libmp3lame and libopus. ggwave (`pip install ggwave`) is compared if it is installed.
"""
import argparse
import ctypes as C
import json
import os
import subprocess
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import numpy as np
import rooms
from core import core
from study import room_for

try:
    import ggwave
except ImportError:
    ggwave = None

SR = 48000
PEAK = 0.5
ROOM0 = 300  # rooms 0 to 111 are used by other studies
CODECS = {
    "none": None,
    "mp3-64": ("mp3", ["-c:a", "libmp3lame", "-b:a", "64k"]),
    "mp3-96": ("mp3", ["-c:a", "libmp3lame", "-b:a", "96k"]),
    "mp3-128": ("mp3", ["-c:a", "libmp3lame", "-b:a", "128k"]),
    "mp3-192": ("mp3", ["-c:a", "libmp3lame", "-b:a", "192k"]),
    "aac-32": ("adts", ["-c:a", "aac", "-b:a", "32k"]),
    "aac-64": ("adts", ["-c:a", "aac", "-b:a", "64k"]),
    "aac-128": ("adts", ["-c:a", "aac", "-b:a", "128k"]),
    "opus-16v": ("ogg", ["-c:a", "libopus", "-b:a", "16k", "-application", "voip"]),
    "opus-24v": ("ogg", ["-c:a", "libopus", "-b:a", "24k", "-application", "voip"]),
    "opus-32": ("ogg", ["-c:a", "libopus", "-b:a", "32k"]),
    "opus-64": ("ogg", ["-c:a", "libopus", "-b:a", "64k"]),
    "opus-96": ("ogg", ["-c:a", "libopus", "-b:a", "96k"]),
}
COMPACT, CLASS_BY_SIZE = 4, {8: 1, 16: 2, 64: 3, 140: 4, 248: 5}
MFSK = {"m120": 1, "m240": 2}


def signals():
    """p: bulk profile; c: compact control frame of that many bytes; m: tone control frame, 16 bytes, with that
    symbol length in ms; g: ggwave's audible protocol 0 (normal), 1 (fast) or 2 (fastest), x bytes."""
    names = [f"p{i}" for i in range(1, 19)] + ["c16", "c64", "c140", "c248", "m120", "m240"]
    return names + (["g0x16", "g1x16", "g2x16", "g1x64", "g1x140"] if ggwave else [])


class ControlConfig(C.Structure):
    _fields_ = [(n, C.c_uint32) for n in ("size", "abi", "geometry", "channels", "classes", "events")] + [
        ("ingress", C.c_uint64), ("threshold", C.c_double), ("r0", C.c_uint32), ("r1", C.c_uint32)]


class ControlEvent(C.Structure):
    _fields_ = [(n, C.c_uint32) for n in ("size", "abi", "kind", "cls", "length", "path", "gaps", "generation",
                                          "corrected", "erasures", "failed", "r0")] + [
        ("indices", C.c_uint64 * 8), ("peak", C.c_double), ("payload", C.c_uint8 * 248), ("snr", C.c_double)]


def check(status, what):
    if status != 0:
        raise RuntimeError(f"{what}: status {status}")


def control_encode(geometry, payload):
    lib, cls, n = core().lib, CLASS_BY_SIZE[len(payload)], C.c_uint64()
    check(lib.cyrinx_control_frame_samples(geometry, cls, C.byref(n)), "frame_samples")
    wave, wrote = np.zeros(n.value, np.float32), C.c_size_t()
    check(lib.cyrinx_control_encode(geometry, cls, payload, C.c_size_t(len(payload)),
                                    wave.ctypes.data_as(C.c_void_p), C.c_size_t(len(wave)), C.byref(wrote)), "encode")
    return wave


def control_decode(geometry, x):
    lib, rx = core().lib, C.c_void_p()
    config = ControlConfig(48, 1, geometry, 1, 0x3E if geometry == COMPACT else 0, 0, 1440000, 0.0, 0, 0)
    check(lib.cyrinx_control_rx_create(C.byref(config), C.byref(rx)), "rx_create")
    try:
        x = np.ascontiguousarray(np.concatenate([x, np.zeros(SR)]), np.float32)  # let the last frame complete
        check(lib.cyrinx_control_rx_push(rx, x.ctypes.data_as(C.c_void_p), C.c_size_t(len(x))), "push")
        check(lib.cyrinx_control_rx_process(rx), "process")
        got = []
        while True:
            event = ControlEvent(size=376, abi=1)
            if lib.cyrinx_control_rx_drain(rx, C.byref(event)) != 0:
                return got
            if event.kind == 1:
                got.append(bytes(event.payload[:event.length]))
    finally:
        lib.cyrinx_control_rx_destroy(rx)


def make(signal, seed):
    """(waveform, payload)"""
    if signal[0] == "p":
        wave, payload = core().encode(int(signal[1:]), seed)
        return wave, payload
    rng = np.random.default_rng([92, seed])
    if signal[0] == "g":  # ggwave's Python call takes text, so printable characters
        protocol, size = map(int, signal[1:].split("x"))
        payload = bytes(rng.integers(97, 123, size, dtype=np.uint8))
        wave = np.frombuffer(ggwave.encode(payload.decode(), protocolId=protocol, volume=50), np.float32)
        return wave, payload
    payload = bytes(rng.integers(0, 256, int(signal[1:]) if signal[0] == "c" else 16, dtype=np.uint8))
    return control_encode(MFSK.get(signal, COMPACT), payload), payload


def read(signal, x, payload):
    """(pieces read correctly, pieces sent, wrong pieces)"""
    if signal[0] == "p":
        got = core().batch(int(signal[1:]), x, payload)
        return got.ok, got.blocks, got.crc - got.ok
    if signal[0] == "g":
        ggwave.disableLog()
        instance = ggwave.init()
        got = []
        x = np.concatenate([x, np.zeros(SR)]).astype(np.float32)
        try:
            for at in range(0, len(x) - 1023, 1024):
                piece = ggwave.decode(instance, x[at:at + 1024].tobytes())
                if piece:
                    got.append(bytes(piece))
        finally:
            ggwave.free(instance)
    else:
        got = control_decode(MFSK.get(signal, COMPACT), x)
    return int(payload in got), 1, sum(g != payload for g in got)


def squeeze(x, codec):
    """(x after compression, bits per second actually used)"""
    if CODECS[codec] is None:
        return x, 32 * SR
    kind, options = CODECS[codec]
    raw = ["-f", "f32le", "-ar", str(SR), "-ac", "1"]
    quiet = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-threads", "1"]
    packed = subprocess.run([*quiet, *raw, "-i", "-", *options, "-f", kind, "-"], check=True, capture_output=True,
                            input=x.astype("<f4").tobytes()).stdout
    out = subprocess.run([*quiet, "-f", {"adts": "aac"}.get(kind, kind), "-i", "-", *raw, "-"], check=True,
                         capture_output=True, input=packed).stdout
    return np.frombuffer(out, "<f4").copy(), 8 * len(packed) * SR / len(x)


def run(cell):
    """One signal in one place, through every codec."""
    signal, place, seed = cell
    wave, payload = make(signal, seed)
    if place == "clean":
        x = np.concatenate([np.zeros(SR // 2), wave, np.zeros(SR // 2)])
        x = x * (PEAK / np.abs(x).max())
    else:
        x = rooms.render(wave, room_for(seed))
    rows = []
    for codec in CODECS:
        y, rate = squeeze(x, codec)
        ok, blocks, wrong = read(signal, y, payload)
        rows.append(dict(evidence_class="simulated", signal=signal, place=place, seed=seed, codec=codec, ok=ok,
                         blocks=blocks, wrong=wrong, bytes=len(payload), seconds=len(wave) / SR, bitrate=round(rate)))
    return rows


def sweep(path, names, payloads, room_count):
    core()  # build once, before the workers start
    os.environ.setdefault("OPENBLAS_NUM_THREADS", "1")
    cells = [(s, "clean", i) for s in names for i in range(payloads)]
    cells += [(s, "room", ROOM0 + i) for s in names for i in range(room_count)]
    with ProcessPoolExecutor(os.cpu_count()) as pool, Path(path).open("a") as out:
        for rows in pool.map(run, cells):
            out.writelines(json.dumps(r) + "\n" for r in rows)
            out.flush()


def report(path):
    rows = [json.loads(line) for line in Path(path).read_text().splitlines()]
    order = list(dict.fromkeys(r["signal"] for r in rows))
    for place in ("clean", "room"):
        here = [r for r in rows if r["place"] == place]
        if not here:
            continue
        print(f"\n{place}: messages whole / sent, and for frames of many blocks the share of blocks read\n")
        print("| Signal | Bytes | Seconds | " + " | ".join(CODECS) + " |")
        print("|---|---:|---:|" + "---:|" * len(CODECS))
        for s in order:
            if not any(r["signal"] == s for r in here):
                continue
            line = []
            for codec in CODECS:
                r = [r for r in here if r["signal"] == s and r["codec"] == codec]
                cell = f"{sum(q['ok'] == q['blocks'] for q in r)}/{len(r)}"
                if r and r[0]["blocks"] > 1:
                    cell += f" ({100 * sum(q['ok'] for q in r) / sum(q['blocks'] for q in r):.0f}%)"
                line.append(cell)
            one = next(r for r in here if r["signal"] == s)
            print(f"| {s} | {one['bytes']} | {one['seconds']:.2f} | " + " | ".join(line) + " |")
    print("\nwrong pieces accepted:", sum(r["wrong"] for r in rows))
    for codec in CODECS:
        rates = [r["bitrate"] for r in rows if r["codec"] == codec]
        print(codec, "mean kbit/s", round(np.mean(rates) / 1000, 1), end="; ")
    print()


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("what", choices=("run", "report"))
    parser.add_argument("path")
    parser.add_argument("--signals", type=lambda v: v.split(","), default=signals())
    parser.add_argument("--payloads", type=int, default=4)
    parser.add_argument("--rooms", type=int, default=12)
    args = parser.parse_args()
    if args.what == "run":
        sweep(args.path, args.signals, args.payloads, args.rooms)
    else:
        report(args.path)


if __name__ == "__main__":
    main()
