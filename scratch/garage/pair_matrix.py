#!/usr/bin/env python3
"""Device-pair measurement matrix on the bench: ranging, sweeps, room tone and known frames.

One round, under the bench audio lock:

  ranging   For each pair of devices, both play chirp trains at once while both record
            (rangefind.py's two-way method, BeepBeep): one distance per pair and microphone pair.
  segments  For each transmitting device T in turn (Mac, Pixel, Moto): every other device starts
            recording; 60 s pass with nothing played (room tone, and a cold speaker for T); then T
            plays, in order,
              frames: profile 14 first (the frame after a minute of idle), then 1, 2, 7, 11, 12,
                      13, 14 again and 15, each with a fresh random payload, the same signal on
                      both output channels;
              sweeps: an exponential sine sweep (40 Hz to 22 kHz, 3 s) on output channel 0 alone,
                      channel 1 alone, and both.
            T records itself while it plays. A phone plays through the HIL app's `playrec_pcm`, in
            chunks of at most about 16 s (it opens one static track per call), so the frames are
            split across calls: [14, 1, 2, 7], [11, 12, 13], [14, 15], [sweeps].

Every transmitted sample is kept beside the recordings (`tx-<T>.npz`), with every payload.

  score     Decodes every frame in every recording with the batch decoder of this checkout
            (`cyrinx_batch_decode_v2` with the profile it was sent with, hence that profile's
            receiver), once per microphone and once with both, and counts blocks whose bytes
            equal what was sent. Deconvolves each sweep into an impulse response per output
            arrangement and microphone. Measures room tone from each receiver's idle stretch.

Usage:
  pair_matrix.py record --label NAME [--devices mac,pixel,moto] [--idle 60] [--no-ranging]
  pair_matrix.py score DIRECTORY
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import threading
import time

import numpy as np

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "scratch/hw20k"))
sys.path.insert(0, str(HERE))
import harness  # noqa: E402
import retain  # noqa: E402

SR = 48000
SERIALS = {"pixel": "38291JEHN00306", "moto": "ZT4226T9HB"}
FRAME_CHUNKS = [[14, 1, 2, 7], [11, 12, 13], [14, 15]]
GAP = 12000          # silence after each frame, samples
SWEEP = dict(f0=40.0, f1=22000.0, seconds=3.0, amp=0.4, gap=1.5)
LEAD, TAIL = 3072, 8000
GUARDS_MS = (2.0, 5.0, 16.0, 85.3, 170.7)
OCTAVES = (125, 250, 500, 1000, 2000, 4000, 8000, 16000)


# ---------------- devices ----------------

def adb(serial, *args, text=True, **kw):
    return subprocess.run(["adb", "-s", serial, *args], capture_output=True, text=text, **kw)


def am(serial, request, cmd, **extras):
    remote = ["am", "start", "-n", harness.ACT, "--es", "cmd", cmd, "--es", "request_id", request]
    for key, value in extras.items():
        flag = "--ei" if isinstance(value, int) else "--ef" if isinstance(value, float) else "--es"
        remote += [flag, key, str(value)]
    r = adb(serial, "shell", shlex.join(remote))
    if r.returncode != 0:
        raise RuntimeError(f"{serial}: am start {cmd} failed: {r.stderr}")


def logline(serial, request, prefix, timeout):
    deadline = time.time() + timeout
    marker = f"request={request} "
    while time.time() < deadline:
        out = adb(serial, "logcat", "-d", "-s", harness.TAG).stdout
        for line in out.splitlines():
            if marker in line and prefix in line:
                return line
            if marker in line and " failed:" in line:
                raise RuntimeError(f"{serial}: {line}")
        time.sleep(0.5)
    raise TimeoutError(f"{serial}: no '{prefix}' for {request} within {timeout}s")


def pull(serial, name, dest):
    r = adb(serial, "exec-out", "run-as", harness.PKG, "cat", f"files/{name}", text=False)
    if r.returncode != 0 or not r.stdout:
        raise RuntimeError(f"{serial}: pull {name} failed")
    Path(dest).write_bytes(r.stdout)


def prepare(serial):
    for cmd in (["shell", "input", "keyevent", "KEYCODE_WAKEUP"], ["shell", "wm", "dismiss-keyguard"],
                ["shell", "cmd", "statusbar", "collapse"], ["shell", "am", "start", "-n", harness.ACT]):
        adb(serial, *cmd)
    time.sleep(0.8)
    if "mWakefulness=Awake" not in adb(serial, "shell", "dumpsys", "power").stdout:
        raise RuntimeError(f"{serial}: not awake")


def rec_start(serial, name, seconds):
    prepare(serial)
    am(serial, name, "rec_pcm", duration_sec=float(seconds), sample_rate_hz=SR, channels=2,
       source="unprocessed", out_name=name)
    return logline(serial, name, "rec_pcm begin:", 15)


def rec_finish(serial, name, seconds, dest):
    line = logline(serial, name, "rec_pcm done:", seconds + 40)
    pull(serial, name, dest)
    return line


def playrec(serial, wave, name, dest):
    """Play stereo float PCM on the phone while it records both microphones; returns the log lines."""
    pcm = (np.clip(wave, -1, 1) * 32767).astype("<i2")
    local = f"/tmp/csm-{name}.pcm"
    pcm.tofile(local)
    remote = f"/data/local/tmp/csm-{name}.pcm"
    if adb(serial, "push", local, remote).returncode != 0:
        raise RuntimeError(f"{serial}: push failed")
    os.remove(local)
    prepare(serial)
    am(serial, name, "playrec_pcm", path=remote, out_name=name, sample_rate_hz=SR, input_channels=2,
       output_channels=2, pre_roll_ms=500, post_roll_ms=1500, source="unprocessed")
    begin = logline(serial, name, "playrec_pcm begin:", 15)
    done = logline(serial, name, "playrec_pcm done:", len(wave) / SR + 30)
    pull(serial, name, dest)
    adb(serial, "shell", "rm", "-f", remote)
    return begin, done


def mac_playrec(wave):
    return harness.mac_play_and_record(np.asarray(wave, np.float32), extra_s=1.5)


# ---------------- signals ----------------

def sweep():
    """Exponential sine sweep and its inverse filter (Farina)."""
    n = int(SWEEP["seconds"] * SR)
    t = np.arange(n) / SR
    k = np.log(SWEEP["f1"] / SWEEP["f0"])
    s = np.sin(2 * np.pi * SWEEP["f0"] * SWEEP["seconds"] / k * (np.exp(t * k / SWEEP["seconds"]) - 1))
    ramp = int(0.01 * SR)
    env = np.ones(n)
    env[:ramp] = 0.5 - 0.5 * np.cos(np.pi * np.arange(ramp) / ramp)
    env[-ramp:] = env[:ramp][::-1]
    s = s * env * SWEEP["amp"]
    inverse = s[::-1] * np.exp(-t * k / SWEEP["seconds"])
    return s.astype(np.float32), inverse


def sweep_chunk():
    s, _ = sweep()
    gap = np.zeros(int(SWEEP["gap"] * SR), np.float32)
    z = np.zeros_like(s)
    parts = [(s, z), (z, s), (s, s)]
    wave = np.concatenate([np.concatenate([np.stack(p, 1), np.stack([gap, gap], 1)]) for p in parts])
    offsets = [i * (len(s) + len(gap)) for i in range(3)]
    return wave, offsets, ["ch0", "ch1", "both"]


def build_tx(codec, rng):
    """Frames (in chunks) with fresh payloads, and the sweep chunk."""
    chunks = []
    for c, profiles in enumerate(FRAME_CHUNKS):
        waves, frames, at = [], [], 0
        for i, pid in enumerate(profiles):
            prof = codec.profile(pid)
            _, capacity, blocks = codec.sizes(prof)
            payload = rng.bytes(capacity)
            w = codec.encode(prof, payload)
            frames.append(dict(profile=pid, offset=at, samples=len(w), blocks=blocks,
                               payload_hex=payload.hex(), first_after_idle=(c == 0 and i == 0)))
            waves.append(np.pad(w, (0, GAP)))
            at += len(w) + GAP
        mono = np.concatenate(waves).astype(np.float32)
        chunks.append(dict(kind="frames", wave=np.stack([mono, mono], 1), frames=frames))
    wave, offsets, names = sweep_chunk()
    chunks.append(dict(kind="sweeps", wave=wave, offsets=offsets, names=names))
    return chunks


# ---------------- recording ----------------

def ranging(folder, devices):
    import rangefind as rf
    import acquire
    out = {}
    pairs = [(a, b) for i, a in enumerate(devices) for b in devices[i + 1:]]
    for a, b in pairs:
        rising = rf.train(True, rf.MAC_CHIRPS, 0.5, 0.25).astype(np.float32)
        falling = rf.train(False, rf.PHONE_CHIRPS, rf.PHONE_LEAD_S, 0.25).astype(np.float32)
        box = {}

        def run(dev, wave, key):
            if dev == "mac":
                box[key] = acquire.play_and_record(wave, SR, acquire.MAC_SPEAKERS, acquire.MAC_MICROPHONE,
                                                   tail_s=1.0)[:, :1].astype(np.float32)
            else:
                name = f"rng-{dev}-{time.time_ns()}.pcm"
                dest = folder / f"ranging-{a}-{b}-{dev}.pcm"
                playrec(SERIALS[dev], np.stack([wave, wave], 1), name, dest)
                box[key] = harness.load_pcm16(str(dest), channels=2)

        # The device with the longer chirp train (rising) starts first, as rangefind.py does.
        t1 = threading.Thread(target=run, args=(a, rising, "a"))
        t1.start()
        time.sleep(1.5)
        try:
            run(b, falling, "b")
        finally:
            t1.join()
        np.save(folder / f"ranging-{a}-{b}.a.npy", box["a"])
        np.save(folder / f"ranging-{a}-{b}.b.npy", box["b"])
        rows = {}
        for ma in range(box["a"].shape[1]):
            for mb in range(box["b"].shape[1]):
                d, detail = rf.estimate(box["a"][:, ma].astype(float), box["b"][:, mb].astype(float), 20.0)
                rows[f"{a}{ma}-{b}{mb}"] = {"distance_m": d, "pairs": detail.get("pairs"),
                                            "spread_m": detail.get("spread_m"),
                                            "weak_first_arrival_m": detail.get("weak_first_arrival_m")}
        out[f"{a}-{b}"] = rows
        shown = ", ".join(f"{k} " + ("-" if v["distance_m"] is None else rf.shown(v["distance_m"], v))
                          for k, v in rows.items())
        print(f"ranging {a}-{b}: {shown}", flush=True)
    return out


def segment(folder, codec, tx, devices, idle, rng):
    from cold_start import wait_for_load
    gate = wait_for_load()
    print(f"load gate before segment {tx}: waited {gate['waited_s']} s, last {gate['checks'][-1][1]:.0f}"
          f"{' UNDER LOAD' if gate['under_load'] else ''}", flush=True)
    receivers = [d for d in devices if d != tx]
    chunks = build_tx(codec, rng)
    total = sum(len(c["wave"]) for c in chunks) / SR + 6 * len(chunks)
    rec_seconds = idle + total + 25
    names = {r: f"mx-{r}-{tx}-{time.time_ns()}.pcm" for r in receivers if r != "mac"}
    facts = {"tx": tx, "load_gate": gate, "receivers": receivers, "idle_s": idle, "chunks": []}
    for r, name in names.items():
        facts[f"{r}_rec_begin"] = rec_start(SERIALS[r], name, rec_seconds)
    mac_rec = None
    if "mac" in receivers:
        from cold_start import MacRecorder
        mac_rec = MacRecorder().__enter__()
    try:
        facts["idle_begin"] = time.time()
        time.sleep(idle)
        for c, chunk in enumerate(chunks):
            facts["chunks"].append({"index": c, "kind": chunk["kind"], "host_start": time.time(),
                                    "frames": chunk.get("frames"), "offsets": chunk.get("offsets"),
                                    "names": chunk.get("names"), "samples": len(chunk["wave"]),
                                    "tx_sha256": hashlib.sha256(chunk["wave"].astype("<f4").tobytes()).hexdigest()})
            if tx == "mac":
                own = mac_playrec(chunk["wave"])
                np.save(folder / f"seg-{tx}.self-{c}.npy", np.asarray(own, np.float32))
            else:
                name = f"mxs-{tx}-{c}-{time.time_ns()}.pcm"
                b, d = playrec(SERIALS[tx], chunk["wave"], name, folder / f"seg-{tx}.self-{c}.pcm")
                facts["chunks"][-1].update(begin=b, done=d)
            time.sleep(1.0)
        facts["tx_end"] = time.time()
    finally:
        if mac_rec is not None:
            mac_rec.__exit__(None, None, None)
            np.save(folder / f"seg-{tx}.rx-mac.npy", mac_rec.samples())
            facts["mac_rec_first_host"] = mac_rec.first_host
    for r, name in names.items():
        facts[f"{r}_rec_done"] = rec_finish(SERIALS[r], name, rec_seconds, folder / f"seg-{tx}.rx-{r}.pcm")
    np.savez_compressed(folder / f"tx-{tx}.npz", **{f"chunk{c}": ch["wave"] for c, ch in enumerate(chunks)})
    facts["load_start"], facts["load_end"] = gate["checks"][-1][1], os.getloadavg()[0]
    return facts


def record(args):
    from scrambler_air_screen import Codec
    devices = args.devices.split(",")
    stamp = time.strftime("%Y%m%d-%H%M%S")
    folder = Path(retain.session_dir(args.outdir)) / "matrix-20261202" / f"{args.label}-{stamp}"
    folder.mkdir(parents=True, exist_ok=False)
    import tempfile
    codec = Codec(tempfile.mkdtemp(prefix="pair-matrix-codec-"))
    seed = time.time_ns() & 0xFFFFFFFF
    rng = np.random.default_rng(seed)
    facts = {"label": args.label, "devices": devices, "seed": seed, "idle_s": args.idle,
             "revision": subprocess.run(["git", "-C", str(ROOT), "rev-parse", "HEAD"], capture_output=True,
                                        text=True).stdout.strip(),
             "mac_output": harness.mac_get_output_state(), "host_start": time.time(), "segments": []}
    for d in devices:
        if d != "mac":
            v = adb(SERIALS[d], "shell", "cmd", "media_session", "volume", "--stream", "3", "--get").stdout
            facts[f"{d}_media_volume"] = (re.search(r"volume is (\d+ in range \S+)", v) or [None, None])[1]
    with harness.exclusive_android_audio_lock(f"pair-matrix {args.label}"):
        if not args.no_ranging:
            facts["ranging"] = ranging(folder, devices)
        for tx in devices:
            facts["segments"].append(segment(folder, codec, tx, devices, args.idle, rng))
            (folder / "record.json").write_text(json.dumps(facts, indent=1, default=str) + "\n")
            print(f"segment {tx} recorded", flush=True)
    facts["host_end"] = time.time()
    (folder / "record.json").write_text(json.dumps(facts, indent=1, default=str) + "\n")
    import shutil
    shutil.copyfile(__file__, folder / Path(__file__).name)
    print(f"retained: {folder}")
    return folder


# ---------------- scoring ----------------

def load_rx(path):
    p = Path(path)
    if p.suffix == ".npy":
        x = np.load(p).astype(np.float32)
        return x.reshape(len(x), -1)
    return harness.load_pcm16(str(p), channels=2).astype(np.float32)


def locate(rx, ref, start=0, stop=None):
    """Sample in rx[start:stop] where ref (mono) best aligns, by FFT cross-correlation of channel sum."""
    from scipy.signal import fftconvolve
    seg = rx[start:stop].sum(axis=1).astype(np.float64)
    if len(seg) < len(ref):
        return None, 0.0
    m = np.abs(fftconvolve(seg, ref[::-1].astype(np.float64), mode="valid"))
    k = int(np.argmax(m))
    return start + k, float(m[k] / (np.median(m) + 1e-12))


def chirp_peaks(rx, head, own=False):
    """(sample, peak over median) of every frame preamble in rx; every profile shares the chirp.

    A receiver's recording is mostly idle, so a peak is anything over 20 times the median. A
    transmitter's own recording is almost all loud frames, which lifts the median; there a peak is
    anything within 26 dB of the loudest (profiles 2 and 7 play 12 dB below the others)."""
    from scipy.signal import fftconvolve
    m = np.abs(fftconvolve(rx.sum(axis=1).astype(np.float64), head[::-1].astype(np.float64), mode="valid"))
    med = np.median(m) + 1e-12
    floor = m.max() / 20 if own else 20 * med
    work = m.copy()
    out = []
    while True:
        k = int(np.argmax(work))
        if work[k] < floor:
            break
        out.append((k, float(m[k] / med)))
        work[max(0, k - 2 * SR):k + 2 * SR] = 0
    return sorted(out)


def place_chunk(peaks, chunk, search_from, tolerance=int(0.05 * SR)):
    """Start of each frame of a chunk: the chirp peaks after search_from that best fit the chunk's
    known frame spacing (each frame takes its own peak, which absorbs clock drift between devices;
    a frame with no peak in place takes the spacing). A whole-chunk correlation fails here: over
    12 s a clock offset of tens of ppm smears a coherent match at the upper band."""
    offsets = [f["offset"] for f in chunk["frames"]]
    best = None
    # Any peak may stand for any frame of the chunk (the first frame's own peak may be missing).
    anchors = sorted({k - o for k, _ in peaks for o in offsets if k - o >= search_from})
    for anchor in anchors:
        hits = []
        for o in offsets:
            near = [k for k, _ in peaks if abs(k - (anchor + o)) <= tolerance]
            hits.append(near[0] if near else None)
        score = sum(h is not None for h in hits)
        if best is None or score > best[0]:
            best = (score, anchor, hits)
        if score == len(offsets):
            break
    if best is None:
        return None, 0
    _, anchor, hits = best
    return [h if h is not None else anchor + o for h, o in zip(hits, offsets)], best[0]


def score_frames(codec, rx, chunk, wave, search_from, peaks):
    """Decode every frame of one chunk found in rx; one row per frame and microphone selection."""
    starts, matched = place_chunk(peaks, chunk, search_from)
    rows = []
    if starts is None:
        return rows, search_from
    quality = matched / len(starts)
    at = starts[0]
    for f, start in zip(chunk["frames"], starts):
        prof = codec.profile(f["profile"])
        lo = max(0, start - LEAD)
        window = rx[lo:start + f["samples"] + TAIL]
        expected = bytes.fromhex(f["payload_hex"])
        selections = {"mic0": (window[:, 0], 1)} if rx.shape[1] == 1 else {
            "mic0": (window[:, 0], 1), "mic1": (window[:, 1], 1), "both": (window.reshape(-1), 2)}
        for sel, (cap, ch) in selections.items():
            d = codec.decode(prof, np.ascontiguousarray(cap, np.float32), ch)
            valid = list(d["mask"]) if d["status"] == 0 else []
            right = sum(1 for i, v in enumerate(valid)
                        if v and d["payload"][i * 256:(i + 1) * 256] == expected[i * 256:(i + 1) * 256])
            rows.append(dict(profile=f["profile"], first_after_idle=f["first_after_idle"], selection=sel,
                             status=d["status"], blocks=f["blocks"], valid=sum(1 for v in valid if v),
                             verified=right, receiver=d["receiver"], reason=d["reason"],
                             evm=None if not np.isfinite(d["evm_rms"]) else round(d["evm_rms"], 4),
                             clipping=d["clipping"], align_quality=round(quality, 1),
                             level_dbfs=round(20 * np.log10(np.sqrt(np.mean(cap.astype(np.float64) ** 2)) + 1e-12), 1)))
    return rows, starts[-1] + chunk["frames"][-1]["samples"]


def score_sweeps(rx, chunk, wave, search_from):
    s, inverse = sweep()
    at, quality = locate(rx, wave[:, 0] + wave[:, 1], search_from)
    out = {}
    if at is None:
        return out, None
    from scipy.signal import fftconvolve
    for name, off in zip(chunk["names"], chunk["offsets"]):
        seg = rx[at + off - 4800: at + off + len(s) + int(1.2 * SR)]
        for m in range(rx.shape[1]):
            ir = fftconvolve(seg[:, m].astype(np.float64), inverse)
            peak = int(np.argmax(np.abs(ir)))
            env = ir ** 2
            noise = np.mean(env[max(0, peak - int(0.5 * SR)):max(1, peak - int(0.1 * SR))]) + 1e-30
            # direct arrival: first sample within 20 ms before the peak reaching -12 dB of it
            lo = max(0, peak - int(0.02 * SR))
            above = np.nonzero(env[lo:peak + 1] >= env[peak] / 16)[0]
            direct = lo + int(above[0]) if len(above) else peak
            tail = env[direct:direct + int(0.5 * SR)]
            total = tail.sum() + 1e-30
            late = {f"{g}": round(float(tail[int(g / 1000 * SR):].sum() / total), 4) for g in GUARDS_MS}
            spec = np.abs(np.fft.rfft(ir[direct - 240:direct + int(0.2 * SR)], 1 << 15)) ** 2
            freqs = np.fft.rfftfreq(1 << 15, 1 / SR)
            bands = {}
            for fc in OCTAVES:
                sel = (freqs >= fc / np.sqrt(2)) & (freqs < fc * np.sqrt(2))
                bands[str(fc)] = round(float(10 * np.log10(spec[sel].mean() + 1e-30)), 1)
            ref = bands.get("2000", 0.0)
            out[f"{name}/mic{m}"] = dict(peak_snr_db=round(float(10 * np.log10(env[peak] / noise)), 1),
                                         peak_minus_direct_ms=round((peak - direct) / SR * 1000, 2),
                                         late_energy_fraction_after_ms=late,
                                         octave_db_re_2k={k: round(v - ref, 1) for k, v in bands.items()},
                                         align_quality=round(quality, 1))
    return out, at + len(wave)


def room_tone(rx, seconds):
    seg = rx[int(2 * SR):int((seconds - 2) * SR)].astype(np.float64)
    out = {}
    for m in range(seg.shape[1]):
        x = seg[:, m]
        spec = np.abs(np.fft.rfft(x[:len(x) // 8192 * 8192].reshape(-1, 8192) * np.hanning(8192), axis=1)) ** 2
        p = spec.mean(axis=0)
        freqs = np.fft.rfftfreq(8192, 1 / SR)
        bands = {str(fc): round(float(10 * np.log10(p[(freqs >= fc / np.sqrt(2)) & (freqs < fc * np.sqrt(2))].mean()
                                                    + 1e-30)), 1) for fc in OCTAVES}
        out[f"mic{m}"] = dict(rms_dbfs=round(float(20 * np.log10(np.sqrt(np.mean(x ** 2)) + 1e-12)), 1),
                              octave_power_db=bands)
    return out


def score(folder):
    from scrambler_air_screen import Codec
    folder = Path(folder)
    facts = json.loads((folder / "record.json").read_text())
    import tempfile
    codec = Codec(tempfile.mkdtemp(prefix="pair-matrix-codec-"))
    result = {"label": facts["label"], "ranging": facts.get("ranging"), "segments": []}
    for seg in facts["segments"]:
        tx = seg["tx"]
        txw = np.load(folder / f"tx-{tx}.npz")
        recordings = {r: folder / f"seg-{tx}.rx-{r}.{'npy' if r == 'mac' else 'pcm'}" for r in seg["receivers"]}
        out = {"tx": tx, "rx": {}}
        for r, path in recordings.items():
            if not path.exists():
                out["rx"][r] = {"missing": str(path.name)}
                continue
            rx = load_rx(path)
            peaks = chirp_peaks(rx, txw["chunk0"][:4096, 0])
            entry = {"room_tone": room_tone(rx, seg["idle_s"]), "frames": [], "sweeps": {}}
            pos = int((seg["idle_s"] - 5) * SR)
            for c, chunk in enumerate(seg["chunks"]):
                wave = txw[f"chunk{c}"]
                if chunk["kind"] == "frames":
                    rows, pos = score_frames(codec, rx, chunk, wave, pos, peaks)
                    for row in rows:
                        row["chunk"] = c
                    entry["frames"] += rows
                else:
                    sw, p = score_sweeps(rx, chunk, wave, pos)
                    entry["sweeps"] = sw
            out["rx"][r] = entry
        # The transmitter's own recordings: one per chunk.
        own = {"frames": [], "sweeps": {}}
        for c, chunk in enumerate(seg["chunks"]):
            p = folder / f"seg-{tx}.self-{c}.{'npy' if tx == 'mac' else 'pcm'}"
            if not p.exists():
                continue
            rx = load_rx(p)
            wave = txw[f"chunk{c}"]
            if chunk["kind"] == "frames":
                rows, _ = score_frames(codec, rx, chunk, wave, 0, chirp_peaks(rx, txw["chunk0"][:4096, 0], own=True))
                for row in rows:
                    row["chunk"] = c
                own["frames"] += rows
            else:
                own["sweeps"], _ = score_sweeps(rx, chunk, wave, 0)
        out["rx"][f"{tx} (self)"] = own
        result["segments"].append(out)
        print(f"scored segment {tx}", flush=True)
    (folder / "score.json").write_text(json.dumps(result, indent=1) + "\n")
    print_summary(result)
    return result


def print_summary(result):
    print(f"\n== {result['label']}")
    for pair, rows in (result.get("ranging") or {}).items():
        print("ranging", pair, {k: None if v["distance_m"] is None else round(v["distance_m"] * 100, 1)
                                for k, v in rows.items()})
    for seg in result["segments"]:
        for r, e in seg["rx"].items():
            if "frames" not in e:
                print(seg["tx"], "->", r, e)
                continue
            by = {}
            for row in e["frames"]:
                key = (row["profile"], "first" if row["first_after_idle"] else "later", row["selection"])
                v = by.setdefault(key, [0, 0])
                v[0] += row["verified"]
                v[1] += row["blocks"]
            cells = " ".join(f"p{p}{'*' if w == 'first' else ''}/{s}:{a}/{b}" for (p, w, s), (a, b) in sorted(by.items()))
            print(f"{seg['tx']:>5} -> {r:12} {cells}")


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("record")
    r.add_argument("--label", required=True)
    r.add_argument("--devices", default="mac,pixel,moto")
    r.add_argument("--idle", type=float, default=60.0)
    r.add_argument("--no-ranging", action="store_true")
    r.add_argument("--outdir", default=None)
    s = sub.add_parser("score")
    s.add_argument("folder")
    args = ap.parse_args()
    if args.cmd == "record":
        folder = record(args)
        score(folder)
    else:
        score(args.folder)


if __name__ == "__main__":
    main()
