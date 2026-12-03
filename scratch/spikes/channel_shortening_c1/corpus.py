"""Frames of retained recordings, each with the transmitted waveform the receiver may know.

Two archive kinds:

- screen: `scratch/garage/scrambler_air_screen.py` runs (registered profiles; eight or six
  frames per run, both phones recorded the same broadcast). The transmitted waveform is rebuilt
  from the checkout and must match the run's recorded SHA-256.
- ladder: `scratch/garage/ladder.py` sessions (research geometries; two frames per cell). The
  waveform is rebuilt from the row's configuration and seed; the match is checked by the
  chirp correlation peak, since ladder rows record no waveform hash.

A Frame carries everything a decode needs: the received window (channels x samples, the frame's
strongest chirp arrival at index LEAD), the known transmitted frame, how many of its samples
are the preamble and two training symbols, the decoder configuration, and the payload for
scoring only. The scoring payload never reaches teq.py.
"""

import hashlib
import json
import os
import re
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np
from scipy.signal import fftconvolve

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(ROOT / "scratch/hw20k"))
sys.path.insert(0, str(ROOT / "scratch/garage"))

import clib  # noqa: E402
import desk_receiver  # noqa: E402
import linkprobe  # noqa: E402
import resample_replay  # noqa: E402
import scrambler_air_screen as screen  # noqa: E402

SR = 48000
LEAD = 4096
TAIL = 8000
PREAMBLE = 4096 + 2048  # chirp and the fixed post-chirp guard (cyrinx_bulk.c)
ARCHIVE_ENV = "CYRINX_ARTIFACTS_GARAGE"
DEFAULT_ARCHIVE = Path.home() / "dev/cyrinx-artifacts/garage"


def archive_dir():
    return Path(os.environ.get(ARCHIVE_ENV, DEFAULT_ARCHIVE)).expanduser()


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


@dataclass
class Frame:
    key: str            # unique: archive/route/cell/slot
    archive: str
    route: str          # e.g. "mac>moto", "pixel>mac"
    device: str
    direction: str      # down (Mac speaker to phone) or up
    session_time: float  # seconds since 2026-11-01T00:00 local, approximate start of the capture
    offset_s: float     # this frame's start within its capture
    cell: str
    guard_samples: int
    nfft: int
    rx: np.ndarray      # channels x samples, frame arrival at LEAD
    tx: np.ndarray      # the transmitted frame, float
    known_prefix: int   # samples of tx a receiver knows without the payload
    cfg: object         # clib.Cfg
    scrambler: int
    expected: bytes     # scoring only
    blocks: int
    airtime_s: float
    payload_bits_per_block: int = 256 * 8
    extra: dict = field(default_factory=dict)
    ref_prefix: np.ndarray = None  # the known prefix from a fixed reference payload (what A1 may use)
    app_bytes: int = 0             # application bytes the frame carries (the rest is padding)
    order: tuple = ()              # acquisition order within a session file: (capture row, frame)

    @property
    def time(self):
        return self.session_time + self.offset_s


def _stamp(text):
    """Seconds since 2026-11-01 00:00 from a YYYYMMDDTHHMMSS or MM-DD HH:MM:SS stamp."""
    m = re.search(r"2026(\d\d)(\d\d)T(\d\d)(\d\d)(\d\d)", text)
    if m:
        mo, d, hh, mm, ss = map(int, m.groups())
    else:
        m = re.search(r"(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)", text)
        mo, d, hh, mm, ss = map(int, m.groups())
    days = d - 1 + (30 if mo == 12 else 0)
    return days * 86400 + hh * 3600 + mm * 60 + ss


def _arrivals(raw0, wave, step, nframes):
    room = len(raw0) - len(wave)
    chirp = wave[:4096].astype(float)
    matched = np.abs(fftconvolve(raw0, chirp[::-1], mode="valid"))
    start = int(np.argmax(sum(matched[s * step:s * step + room] for s in range(nframes))))
    out = []
    for s in range(nframes):
        at = start + s * step
        lo = max(0, at - 1200)
        out.append(lo + int(np.argmax(matched[lo:at + 1201])))
    return out


MODULATION_BITS = {0: 1, 1: 2, 2: 4, 3: 6, 4: 8}  # cyrinx_modulation_t
CODE_RATE = {0: "1/2", 1: "2/3", 2: "3/4", 3: "5/6"}  # cyrinx_code_rate_t


def profile_cfg(profile):
    """The bulk configuration of a registered profile (the test checks it encodes identically)."""
    if (profile.chirp_f0, profile.chirp_f1) != (2000.0, 16000.0):
        raise ValueError("clib.make_cfg fixes the chirp at 2 to 16 kHz")
    return clib.make_cfg(bits_per_bin=MODULATION_BITS[profile.modulation], rate=CODE_RATE[profile.code_rate],
                         n_sym=profile.symbol_count, f_lo=profile.low_frequency_hz,
                         f_hi=profile.high_frequency_hz, nfft=profile.fft_size, cp=profile.cyclic_prefix,
                         amp=profile.amplitude, pilot_every=profile.pilot_every,
                         clip_sigma=profile.clip_sigma)


_CODEC = {}


def codec():
    if "c" not in _CODEC:
        folder = tempfile.mkdtemp(prefix="c1-codec-")
        _CODEC["c"] = screen.Codec(folder)
    return _CODEC["c"]


REFERENCE_SEED = 4242


def reference_prefix(encode, capacity, known_prefix):
    """The preamble and two training symbols as a receiver can know them: the encoder clips and
    scales the whole frame by its own statistics, so the prefix of the transmitted frame depends
    slightly on its payload. A1 is given the prefix of a frame with a fixed dense reference
    payload instead (Codex review of run 2)."""
    ref = np.random.default_rng(REFERENCE_SEED).integers(0, 256, capacity, dtype=np.uint8).tobytes()
    return np.asarray(encode(ref), dtype=float)[:known_prefix]


def screen_frames(name, inventory):
    """Frames of one scrambler_air_screen run, both phones."""
    folder = archive_dir() / name
    inventory[f"{name}/trial.json"] = sha256_file(folder / "trial.json")
    trial = json.loads((folder / "trial.json").read_text())
    c = codec()
    profiles, data, wave, facts = screen.transmission(c, trial["candidate_profile"], trial["schedule"])
    if facts["tx_float32_sha256"] != trial["tx_float32_sha256"]:
        raise ValueError(f"{name}: rebuilt transmission does not match the recorded SHA-256")
    wave = wave.astype(float)
    frame, step = facts["frame_samples"], facts["frame_samples"] + facts["gap"]
    models = {s: p["model"] for s, p in trial["phones"].items()}
    frames = []
    for serial, model in models.items():
        pcm = folder / f"{serial}.pcm"
        inventory[str(pcm.relative_to(archive_dir()))] = sha256_file(pcm)
        inventory[f"{name}/{serial}.record.txt"] = sha256_file(folder / f"{serial}.record.txt")
        device = "moto" if "moto" in model.lower() else "pixel"
        raw = np.fromfile(pcm, "<i2").reshape(-1, 2).T.astype(float) / 32768
        mono = np.array_equal(raw[0], raw[1])
        chans = raw[:1] if mono else raw
        record = (folder / f"{serial}.record.txt").read_text()
        t_end = _stamp(record)
        t0 = t_end - raw.shape[1] / SR
        starts = _arrivals(chans[0], wave, step, len(facts["schedule"]))
        for slot, (label, pid, pname) in enumerate(facts["schedule"]):
            prof = profiles[pid]
            cfg = profile_cfg(prof)
            at = starts[slot]
            win = chans[:, max(0, at - LEAD):at + frame + TAIL]
            if at - LEAD < 0:
                win = np.pad(win, ((0, 0), (LEAD - at, 0)))
            tx = wave[slot * step:slot * step + frame]
            expected = data[pname] + bytes(facts["blocks"] * 256 - len(data[pname]))
            kp = PREAMBLE + 2 * (prof.fft_size + prof.cyclic_prefix)
            ref = reference_prefix(lambda p, prof=prof: c.encode(prof, p), facts["blocks"] * 256, kp)
            frames.append(Frame(
                ref_prefix=ref, app_bytes=len(data[pname]), order=(0, slot),
                key=f"{name}/{device}/{slot}", archive=name, route=f"mac>{device}", device=device,
                direction="down", session_time=t0, offset_s=at / SR, cell=f"profile{pid}:{pname}",
                guard_samples=prof.cyclic_prefix, nfft=prof.fft_size, rx=win, tx=tx,
                known_prefix=PREAMBLE + 2 * (prof.fft_size + prof.cyclic_prefix), cfg=cfg,
                scrambler=int(prof.payload_scrambler), expected=expected, blocks=facts["blocks"],
                airtime_s=frame / SR, extra=dict(profile=pid, payload=pname, mono=mono,
                                                 dense=pname.startswith("dense"), schedule_index=slot, step=step,
                                                 capture=f"{name}/{device}")))
    return frames


def ladder_frames(stem, cells, inventory, mics="all"):
    """Frames of the named cells of one ladder session (every run of each cell)."""
    folder = archive_dir()
    rows = [json.loads(line) for line in open(folder / f"{stem}.jsonl")]
    npz_path = folder / f"{stem}.npz"
    inventory[f"{stem}.jsonl"] = sha256_file(folder / f"{stem}.jsonl")
    inventory[f"{stem}.npz"] = sha256_file(npz_path)
    caps = np.load(npz_path)
    device = "pixel"
    for d in ("moto", "pixel"):
        if d in stem:
            device = d
    frames = []
    t0 = _stamp(stem)
    for row_index, row in enumerate(rows):
        if row["name"] not in cells or "error" in row:
            continue
        cfg = clib.make_cfg(bits_per_bin=row["bits_per_bin"], rate=row["rate"], n_sym=row["n_sym"],
                            f_lo=row["f_lo"], f_hi=row["f_hi"], nfft=row["nfft"], cp=row["cp"],
                            amp=row["amp"], pilot_every=row["pilot_every"])
        wave, payloads, geom = linkprobe.build(cfg, seed=row["seed"])
        key = resample_replay.capture_key(row)
        if key + "@all-mics" in caps.files and mics == "all":
            raw = np.asarray(caps[key + "@all-mics"], dtype=float).T
        else:
            raw = np.asarray(caps[key], dtype=float)[None, :]
        # The encoder's output can be shorter than geom.frame_samples (16,384-point cells), and
        # linkprobe.build places frames at the encoded length plus the gap, so the spacing and
        # each frame's transmitted samples come from the encoder, not the geometry.
        encoded = [np.asarray(clib.encode(cfg, p), dtype=float) for p in payloads]
        step = len(encoded[0]) + int(linkprobe.GAP_S * SR)
        if any(len(e) != len(encoded[0]) for e in encoded) or not np.allclose(
                np.concatenate([encoded[0], np.zeros(step - len(encoded[0]))]), wave[:step]):
            raise ValueError(f"{stem}/{row['name']}: rebuilt frames do not tile the transmission")
        starts = _arrivals(raw[0], wave, step, len(payloads))
        direction = row["direction"]
        kp = PREAMBLE + 2 * (row["nfft"] + row["cp"])
        ref = reference_prefix(lambda p: clib.encode(cfg, p), geom.payload_bytes, kp)
        for i, payload in enumerate(payloads):
            at = starts[i]
            win = raw[:, max(0, at - LEAD):at + len(encoded[i]) + TAIL]
            if at - LEAD < 0:
                win = np.pad(win, ((0, 0), (LEAD - at, 0)))
            tx = encoded[i]
            frames.append(Frame(
                ref_prefix=ref, app_bytes=len(payload), order=(row_index, i),
                key=f"{stem}/{row['name']}#{row.get('run', 0)}/{i}", archive=stem,
                route=f"mac>{device}" if direction == "down" else f"{device}>mac", device=device,
                direction=direction, session_time=t0, offset_s=at / SR, cell=row["name"],
                guard_samples=row["cp"], nfft=row["nfft"], rx=win, tx=tx,
                known_prefix=PREAMBLE + 2 * (row["nfft"] + row["cp"]), cfg=cfg, scrambler=0,
                expected=payload, blocks=geom.n_blocks, airtime_s=len(encoded[i]) / SR,
                extra=dict(run=row.get("run", 0), seed=row["seed"], index=i, schedule_index=i, step=step,
                                capture=f"{stem}/{key}")))
    return frames


def delivered_bits(mask, app_bytes):
    """Application bits in verified blocks (padding after the application bytes counts nothing)."""
    return 8 * sum(min(256, max(0, app_bytes - 256 * i)) for i, ok in enumerate(mask) if ok)


def verified_blocks(decoded, expected):
    """Ordered byte-verified blocks: CRC-valid and equal to the transmitted block at its position."""
    if decoded is None:
        return 0, []
    payload = decoded["payload"]
    out = []
    for i, ok in enumerate(decoded["block_valid"]):
        out.append(bool(ok) and payload[i * 256:(i + 1) * 256] == expected[i * 256:(i + 1) * 256])
    return sum(out), out


def decode(frame, rx, receiver):
    """Decode the frame window rx (channels x samples) with `receiver`; two channels use the
    decoder's automatic selection with channel 0 for synchronization."""
    rx2 = rx[1] if rx.shape[0] > 1 else None
    d = desk_receiver.decode(frame.cfg, rx[0], rx2, receiver=receiver, scrambler=frame.scrambler)
    n, mask = verified_blocks(d, frame.expected)
    return n, (None if d is None or not np.isfinite(d["evm"]) else float(d["evm"])), mask
