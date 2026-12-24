#!/usr/bin/env python3
"""C3-11 bootstrap bearer spike: legacy D-CSS against the RS(15,11) MFSK floor.

Offline only. Every result is simulated or retained replay (simulation through
impulse responses deconvolved from retained recordings, with retained room
tone); none is over-the-air evidence. The contract is preregistration.json,
committed before this harness ran on the channel set.

    spike.py smoke                # clean-channel round trip, no deciding data
    spike.py run [--workers N]    # the frozen campaign -> results/run-<stamp>/
    spike.py report --results D   # re-derive decision.json and REPORT.md in run directory D
"""

import argparse
import gzip
import hashlib
import json
import math
import os
import platform
import sys
import time
from fractions import Fraction
from multiprocessing import get_context

import numpy as np
from scipy import signal

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(ROOT, "scratch", "hw20k"))
sys.path.insert(0, os.path.join(ROOT, "scratch", "garage"))

import dcss  # noqa: E402
import mfsk_stream as ms  # noqa: E402

SR = 48000
PEAK = 0.5
GAP_S = 0.1
PPM_SET = (-60, -30, -8, 0, 8, 30, 60)
MASTER_SEED = 2026113011
ARTIFACTS = os.environ.get("CYRINX_GARAGE_ARTIFACTS", os.path.expanduser("~/dev/cyrinx-artifacts/garage"))
RESULTS = os.path.join(HERE, "results")
CACHE = os.environ.get("CYRINX_C3_11_CACHE", os.path.join("/tmp", "cyrinx-c3-11-channels-pre50.npz"))
IR_HORIZON_MS = 500.0

CONFIGS = ("dcss-legacy-band", "dcss-in-band", "mfsk")
BANDS = {"dcss-legacy-band": dcss.LEGACY_BAND, "dcss-in-band": (2000.0, 15000.0)}
CLASSES = {"beacon": 16, "ack": 8, "capability": 64}
TRIALS = {"beacon": 100, "ack": 40, "capability": 40}

CROSSCAL = [
    "crosscal-desk-2p5ft-after-level-drop-20261110T185549",
    "crosscal-desk-2p5ft-run1-20261110T173516",
    "crosscal-desk-2p5ft-run2-20261110T173626",
    "crosscal-desk-evening-run1-20261110T214407",
    "crosscal-desk-rotated-run1-20261111T102735",
]
SYNTH = {
    "synth-desk-m2p": {"t10_ms": 68.7, "drr_db": -5.7, "bandlimit": False},
    "synth-desk-p2m": {"t10_ms": 109.6, "drr_db": -3.9, "bandlimit": True},
    "synth-near-m2p": {"t10_ms": 68.7, "drr_db": 6.0, "bandlimit": False},
}

SELFCAL = "selfcal-retention-check-20261110T172114"
FA_ROOM_TONE_ARRAYS = 16    # preregistered: every non-empty retained room-tone array (5 x 3 crosscal + selfcal)
FA_BULK_ARRAYS = 371
# The retained ladder recordings that existed when the preregistration was committed (84e9b7f,
# 2026-12-01T07:38:53Z), pinned by name so a later recording in the archive does not join the corpus.
LADDERS = ["ladder-desk-2p5ft-" + x for x in (
    "amp0.06-down-20261110T184627", "amp0.06-up-20261110T184803", "amp0.125-down-20261110T184346",
    "amp0.125-up-20261110T184526", "amp0.25-down-20261110T184104", "amp0.25-up-20261110T184245",
    "chirpguard341ms-down-20261110T175044", "chirpguard341ms-up-20261110T175242", "down-20261110T174246",
    "pass2-down-20261110T175739", "pass2-up-20261110T180424", "pass3-down-20261110T182348",
    "pass3-up-20261110T182800", "quiet-amp0.125-down-20261110T185249", "quiet-amp0.25-down-20261110T185112",
    "quiet-amp0.5-down-20261110T184935", "repeat-down-20261110T180727", "repeat-up-20261110T181820",
    "repeat3-down-20261110T183024", "repeat3-up-20261110T183550", "up-20261110T174746")] + [
    "ladder-desk-evening-" + x for x in (
        "pass4-down-20261110T214416", "pass4-up-20261110T214859", "pass5-down-20261110T221440",
        "pass6-down-20261110T222230", "repeat4-down-20261110T215057", "repeat4-up-20261110T215818",
        "repeat6-down-20261110T223143", "speakers-down-20261110T231118", "speakers2-down-20261110T233205")] + [
    "ladder-desk-rotated-repeat6-down-20261111T102846", "ladder-moto-20cm-20261130-down-20261130T230508",
    "ladder-moto-20cm-20261130-up-20261130T231553", "ladder-moto-20cm-speakers-20261130-down-20261130T231953",
    "ladder-pixel-63cm-20261130-down-20261130T230901", "ladder-pixel-63cm-20261130-up-20261130T231701",
    "ladder-pixel-63cm-speakers-20261130-down-20261130T233041"]

_CFG = {}
_CH = None


def npz(stem):
    return os.path.join(ARTIFACTS, stem + ".npz")


def missing_inputs():
    """Named retained inputs that are absent; a run without them is incomplete, not a crash."""
    return [s + ".npz" for s in CROSSCAL + [SELFCAL] + LADDERS if not os.path.exists(npz(s))]


# ------------------------------------------------------------------ seeds
def trial_seed(cell, cls, i):
    h = hashlib.sha256(f"cyrinx-c3-11-v1\0{MASTER_SEED}\0{cell}\0{cls}\0{i}".encode()).digest()
    return int.from_bytes(h[:8], "big")


# ------------------------------------------------------------------ candidates
def cfg(name):
    if name not in _CFG and name in BANDS:
        _CFG[name] = dcss.DCSSConfig(BANDS[name])
    return _CFG.get(name)


def tx_frame(name, msg):
    w = ms.modulate(msg) if name == "mfsk" else dcss.modulate(cfg(name), msg)
    return w * (PEAK / np.max(np.abs(w)))


def airtime_s(name, n):
    s = ms.frame_samples(n) if name == "mfsk" else dcss.frame_samples(cfg(name), n)
    return s / SR


def receiver(name):
    return ms.MFSKReceiver() if name == "mfsk" else dcss.DCSSReceiver(cfg(name))


def genie(name, rx, start, n):
    if name == "mfsk":
        return ms.genie_decode(rx, start, n)
    return dcss.genie_decode(cfg(name), rx, start)


def acq_events(rcv):
    return rcv.detections if isinstance(rcv, ms.MFSKReceiver) else rcv.locks


# ------------------------------------------------------------------ channels
def build_channel_cache(path=None, pre_tap_ms=None):
    """Deconvolve the retained crosscal recordings once (measured responses + room tone)."""
    path = path or CACHE                      # run() moves CACHE into its staging directory
    import acquire
    import freqresp as F
    _, inv = F.make_ess(amp=F.AMP)
    arrays, meta = {}, {}
    for stem in [s for s in CROSSCAL if os.path.exists(npz(s))]:
        z = np.load(npz(stem))
        short = stem.replace("crosscal-desk-", "").rsplit("-", 1)[0]
        for link, cap, tone in [
            ("m2p", z["mac_to_phone_capture_all_mics"][:, 0], z["mac_to_phone_tone_all_mics"][:, 0]),
            ("p2m", z["phone_to_mac_capture"], z["phone_to_mac_tone"]),
        ]:
            cap = np.asarray(cap, float)
            if not np.any(cap):
                continue
            acq = acquire.deconvolve(cap, inv, SR, horizon_ms=IR_HORIZON_MS,
                                     pre_tap_ms=acquire.CHANNEL_PRE_TAP_MS if pre_tap_ms is None else pre_tap_ms)
            key = f"{short}-{link}"
            arrays[f"ir:{key}"] = acq.ir
            arrays[f"tone:{key}"] = np.asarray(tone, float)
            meta[key] = {"source": stem, "link": link, "main_tap": int(acq.peak_idx),
                         "support": acq.support}
    arrays["meta"] = np.array(json.dumps(meta))
    np.savez(path, **arrays)
    return path


def channels():
    global _CH
    if _CH is None:
        if not os.path.exists(CACHE):
            build_channel_cache()
        z = np.load(CACHE)
        meta = json.loads(str(z["meta"]))
        _CH = {k: {"ir": z[f"ir:{k}"], "tone": z[f"tone:{k}"], **v} for k, v in meta.items()}
    return _CH


def synth_ir(profile, rng):
    p = SYNTH[profile]
    n = int(IR_HORIZON_MS * SR / 1000)
    h = np.zeros(n)
    h[0] = 1.0
    start = int(0.001 * SR)
    t = np.arange(n - start) / SR
    tau_e = (p["t10_ms"] / 1000.0) / math.log(10.0)
    tail = rng.standard_normal(n - start) * np.exp(-t / (2 * tau_e))
    tail *= math.sqrt((1.0 / 10 ** (p["drr_db"] / 10)) / np.sum(tail ** 2))
    h[start:] = tail
    if p["bandlimit"]:
        sos = signal.butter(4, [300, 17000], btype="bandpass", fs=SR, output="sos")
        h = signal.sosfilt(sos, h)
    return h / math.sqrt(np.sum(h ** 2))


# The nine measured links of the preregistered campaign (the after-level-drop crosscal is
# phone-to-Mac-excluded by the preregistration, so it contributes Mac-to-phone only).
FROZEN_LINKS = ("2p5ft-after-level-drop-m2p", "2p5ft-run1-m2p", "2p5ft-run1-p2m", "2p5ft-run2-m2p",
                "2p5ft-run2-p2m", "evening-run1-m2p", "evening-run1-p2m", "rotated-run1-m2p",
                "rotated-run1-p2m")


def cell_list(links=None):
    """The schedule over `links` (default: the links whose captures loaded)."""
    cells = []
    links = sorted(channels().keys() if links is None else links)
    for att in (0, 10, 20):
        for link in links:
            cells.append({"id": f"measured-{link}-att{att}", "kind": "measured", "link": link,
                          "att_db": att, "required": att < 20})
    for prof in ("synth-desk-m2p", "synth-desk-p2m", "synth-near-m2p"):
        for snr in (20, 10, 0):
            cells.append({"id": f"{prof}-snr{snr}", "kind": "synth", "profile": prof,
                          "snr_db": snr, "required": snr > 0})
    for f in (7300, 20100):
        cells.append({"id": f"interferer-{f}-synth-desk-m2p-snr20", "kind": "synth",
                      "profile": "synth-desk-m2p", "snr_db": 20, "interferer_hz": f, "required": True})
    for tag, ppm in (("m60", -60), ("p60", 60)):
        cells.append({"id": f"clock-{tag}-synth-near-m2p-snr20", "kind": "synth",
                      "profile": "synth-near-m2p", "snr_db": 20, "ppm": ppm, "required": True,
                      "classes": ["beacon"]})
    for link in [lk for lk in ("2p5ft-run1-m2p", "2p5ft-run1-p2m") if lk in links]:
        cells.append({"id": f"b2b-{link.replace('2p5ft-', '')}", "kind": "measured", "link": link,
                      "att_db": 0, "b2b": True, "required": True, "classes": ["beacon"]})
    for snr in (10, 0):
        cells.append({"id": f"awgn-snr{snr}", "kind": "awgn", "snr_db": snr, "required": False})
    return cells


_BULK = None


def bulk_frame():
    global _BULK
    if _BULK is None:
        import modem
        c = modem.Config(f_lo=1100.0, f_hi=17000.0, nfft=2048, cp=768, n_sym=8)
        payload = np.random.default_rng(11).integers(0, 256, c.payload_bytes, dtype=np.uint8).tobytes()
        w = np.asarray(modem.modulate_frame(c, payload), float)
        _BULK = w * (PEAK / np.max(np.abs(w)))
    return _BULK


def make_stream(cell, name, msg, seed):
    """Received stream for one configuration, plus the frame's position in it."""
    rng = np.random.default_rng(seed)
    lead = int(rng.integers(int(0.25 * SR), int(0.75 * SR)))
    ppm = cell.get("ppm", int(rng.choice(PPM_SET)))
    phase = float(rng.uniform(0, 2 * np.pi))
    tail_rng = np.random.default_rng([seed, 1])
    noise_rng = np.random.default_rng([seed, 2])
    tx = tx_frame(name, msg)
    pre = [np.zeros(lead)]
    if cell.get("b2b"):
        pre.append(bulk_frame())
    s0 = sum(len(p) for p in pre)
    post = [bulk_frame()] if cell.get("b2b") else []
    x = np.concatenate(pre + [tx] + post + [np.zeros(SR)])
    if cell["kind"] == "measured":
        ch = channels()[cell["link"]]
        h, tap = ch["ir"], ch["main_tap"]
    elif cell["kind"] == "synth":
        h, tap = synth_ir(cell["profile"], tail_rng), 0
    else:
        h, tap = np.array([1.0]), 0
    y = signal.fftconvolve(x, h)[:len(x)]
    room = None
    if cell["kind"] == "measured":
        # The retained room tone is in the room with the frame, so the receiver clock offset applies
        # to both: form the received segment at the nominal rate, then resample it once.
        y = y * 10 ** (-cell["att_db"] / 20)
        tone = ch["tone"]
        off = int(noise_rng.integers(len(tone)))
        room = np.tile(tone, -(-(len(y) + off) // len(tone)))[off:off + len(y)]
        y = y + room
    ratio = 1.0
    if ppm:
        # Resample by exactly 1 + ppm/1e6 whatever the stream length, so both candidates see the
        # same offset: zero-pad to a multiple of the ratio's denominator, FFT-resample, crop.
        exact = Fraction(1_000_000 + int(ppm), 1_000_000)
        padded = -(-len(y) // exact.denominator) * exact.denominator
        y = signal.resample(np.concatenate([y, np.zeros(padded - len(y))]),
                            padded * exact.numerator // exact.denominator)[:int(round(len(x) * exact))]
        ratio = float(exact)
    n_frame = len(tx) if name != "mfsk" else ms.frame_samples(len(msg))
    t_start = (s0 + tap) * ratio
    t_end = (s0 + n_frame + tap) * ratio
    a, b = int(t_start), int(t_end)
    if room is not None:
        noise = 0.0                                # already in y
    else:
        sigma = math.sqrt(0.125 / 10 ** (cell["snr_db"] / 10))
        noise = noise_rng.standard_normal(len(y)) * sigma
    rx = y + noise
    if cell.get("interferer_hz"):
        p_sig = float(np.mean(y[a:b] ** 2))
        t = np.arange(len(rx)) / (SR * ratio)     # a tone in the room, sampled on the receiver's clock
        rx = rx + math.sqrt(2 * p_sig) * np.sin(2 * np.pi * cell["interferer_hz"] * t + phase)
    return rx, t_start, t_end, ppm


def chunk_sizes(n, seed, lo=256, hi=4096):
    rng = np.random.default_rng([seed, 3])
    out, total = [], 0
    while total < n:
        c = int(round(math.exp(rng.uniform(math.log(lo), math.log(hi)))))
        c = max(1, min(c, n - total))
        out.append(c)
        total += c
    return out


def run_receiver(name, rx, sizes):
    rcv = receiver(name)
    pos = 0
    for c in sizes:
        rcv.ingest(rx[pos:pos + c])
        pos += c
    return rcv


def run_trial(task):
    cell, cls, i = task
    n = CLASSES[cls]
    seed = trial_seed(cell["id"], cls, i)
    msg = np.random.default_rng([seed, 0]).integers(0, 256, n, dtype=np.uint8).tobytes()
    rows = []
    for name in CONFIGS:
        t0 = time.perf_counter()
        rx, t_start, t_end, ppm = make_stream(cell, name, msg, seed)
        sizes = chunk_sizes(len(rx), seed)
        rcv = run_receiver(name, rx, sizes)
        good = [d for d in rcv.deliveries if d[0] == msg]
        wrong = [d for d in rcv.deliveries if d[0] != msg]
        ok = len(good) == 1 and not wrong
        g = genie(name, rx, int(round(t_start)), n)
        rows.append({
            "cell": cell["id"], "class": cls, "trial": i, "seed": seed, "config": name,
            "ppm": ppm, "ok": ok, "n_deliveries": len(rcv.deliveries), "wrong": len(wrong),
            "start_err": (int(good[0][1] - round(t_start)) if good else None),
            "latency_ms": (round(1000 * (good[0][2] - t_end) / SR, 2) if good else None),
            "genie_ok": g == msg, "acq_events": acq_events(rcv),
            "sec": round(time.perf_counter() - t0, 3),
        })
    return rows


# ------------------------------------------------------------------ false acquisition
FA_SEG_S = 360


def fa_corpus_info():
    tones, ladders = [], []
    for stem in [s for s in CROSSCAL if os.path.exists(npz(s))]:
        z = np.load(npz(stem))
        for k in ("mac_to_phone_tone_all_mics", "phone_to_mac_tone"):
            a = np.asarray(z[k], float)
            cols = [a] if a.ndim == 1 else [a[:, j] for j in range(a.shape[1])]
            tones += [(stem, k, j) for j, c in enumerate(cols) if c.size]   # an all-zero array is an input too
    if os.path.exists(npz(SELFCAL)):
        tones.append((SELFCAL, "room_tone", 0))
    for f in [f for f in LADDERS if os.path.exists(npz(f))]:
        z = np.load(npz(f))
        ladders += [(f, k) for k in z.files if z[k].ndim == 1]
    return tones, ladders


def _load_tone(entry):
    stem, k, j = entry
    a = np.asarray(np.load(os.path.join(ARTIFACTS, stem + ".npz"))[k], float)
    return a if a.ndim == 1 else a[:, j]


def fa_segments(corpus):
    """Yield the corpus as consecutive FA_SEG_S-second arrays (deterministic)."""
    n = FA_SEG_S * SR
    tones, ladders = fa_corpus_info() if corpus.startswith("retained") else ([], [])
    if corpus == "retained-bulk-ofdm":
        for f, k in ladders:            # one retained array at a time
            yield np.asarray(np.load(os.path.join(ARTIFACTS, f + ".npz"))[k], float)
        return
    uniq = np.concatenate([_load_tone(t) for t in tones]) if corpus == "retained-room-tone" else None
    for seg in range(FA_HOURS_SYNTH * 3600 // FA_SEG_S):
        rng = np.random.default_rng([MASTER_SEED, hash_str(corpus), seg])
        if corpus == "synthesized-white":
            yield rng.standard_normal(n) * 0.01
        elif corpus == "synthesized-pink":
            w = np.fft.rfft(rng.standard_normal(n))
            f = np.fft.rfftfreq(n, 1 / SR)
            w[1:] /= np.sqrt(f[1:])
            w[0] = 0
            x = np.fft.irfft(w, n)
            yield x * (0.01 / np.std(x))
        elif corpus == "retained-room-tone":
            parts, total = [], 0
            while total < n:
                off = int(rng.integers(len(uniq)))
                parts.append(np.roll(uniq, -off))
                total += len(uniq)
            yield np.concatenate(parts)[:n]
        else:
            raise ValueError(corpus)


def hash_str(s):
    return int.from_bytes(hashlib.sha256(s.encode()).digest()[:4], "big")


def fa_task(task):
    """One receiver fed the whole corpus continuously, in random chunks."""
    corpus, name = task
    t0 = time.perf_counter()
    rcv = receiver(name)
    total = 0
    for seg, x in enumerate(fa_segments(corpus)):
        pos = 0
        for c in chunk_sizes(len(x), hash_str(f"{corpus}/{seg}/{name}")):
            rcv.ingest(x[pos:pos + c])
            pos += c
        total += len(x)
    extra = {"header_ok": rcv.header_ok} if hasattr(rcv, "header_ok") else {}
    return {"corpus": corpus, "config": name, "seconds": total / SR,
            "deliveries": len(rcv.deliveries), "acq_events": acq_events(rcv),
            "sec": round(time.perf_counter() - t0, 2), **extra}


FA_CORPORA = ("synthesized-white", "synthesized-pink", "retained-room-tone", "retained-bulk-ofdm")
# Expected audio per corpus. The bulk figure is the retained ladder inventory (371 single-channel
# arrays in 37 files, hashed in manifest.json); a run that sees less is incomplete.
FA_EXPECTED_S = {"synthesized-white": 3600.0, "synthesized-pink": 3600.0, "retained-room-tone": 3600.0,
                 "retained-bulk-ofdm": 308344288 / 48000}
FA_HOURS_SYNTH = 1


def fa_tasks():
    tones, ladders = fa_corpus_info()
    ladder_s = sum(np.load(os.path.join(ARTIFACTS, f + ".npz"))[k].shape[0] for f, k in ladders) / SR
    tasks = [(c, name) for c in FA_CORPORA for name in CONFIGS
             if c != "retained-room-tone" or tones]      # no tones: the corpus stays missing evidence
    unique_tone_s = sum(len(_load_tone(t)) for t in tones) / SR
    return tasks, {"retained_room_tone_unique_s": unique_tone_s, "retained_room_tone_arrays": len(tones),
                   "retained_bulk_ofdm_s": ladder_s, "retained_bulk_ofdm_arrays": len(ladders)}


# ------------------------------------------------------------------ chunk invariance
def ci_task(task):
    cell, i, name, mode = task
    n = CLASSES["beacon"]
    seed = trial_seed(cell["id"], "beacon", i)
    msg = np.random.default_rng([seed, 0]).integers(0, 256, n, dtype=np.uint8).tobytes()
    rx, *_ = make_stream(cell, name, msg, seed)
    whole = run_receiver(name, rx, [len(rx)])
    sizes = [1] * len(rx) if mode == "single" else chunk_sizes(len(rx), seed, 1, 64)
    chunked = run_receiver(name, rx, sizes)
    a = [(d[0].hex(), int(d[1])) for d in whole.deliveries]
    b = [(d[0].hex(), int(d[1])) for d in chunked.deliveries]
    return {"cell": cell["id"], "trial": i, "config": name, "mode": mode, "whole": a, "chunked": b,
            "equal": a == b, "n_chunks": len(sizes)}


def ci_tasks(cells):
    """The preregistered chunk-invariance schedule (cells absent from `cells` are skipped)."""
    by = {c["id"]: c for c in cells}
    out = []
    for cid in [c for c in ("synth-desk-m2p-snr20", "synth-near-m2p-snr20") if c in by]:
        for name in CONFIGS:
            for i in range(10):
                out.append((by[cid], i, name, "small"))
    # three one-sample-at-a-time trials per configuration (preregistered)
    for name in CONFIGS if "synth-near-m2p-snr20" in by else ():
        for i in range(3):
            out.append((by["synth-near-m2p-snr20"], i, name, "single"))
    return out


# ------------------------------------------------------------------ aggregation
def wilson_lower(k, n, z=1.959963984540054):
    if n == 0 or k == 0:
        return 0.0
    p = k / n
    d = 1 + z * z / n
    c = p + z * z / (2 * n)
    r = z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n))
    return max(0.0, (c - r) / d)


def n99(p):
    if p <= 0:
        return math.inf
    if p >= 1:
        return 1
    n = math.ceil(math.log(0.01) / math.log(1 - p))
    return n if n <= 1000 else math.inf


def aggregate(rows, cells):
    req = {c["id"]: c["required"] for c in cells}
    per = {}
    for r in rows:
        per.setdefault((r["config"], r["cell"], r["class"]), []).append(r)
    table = {}
    for (name, cell, cls), rs in per.items():
        k = sum(r["ok"] for r in rs)
        n = len(rs)
        p_lo = wilson_lower(k, n)
        nn = n99(p_lo)
        t = airtime_s(name, CLASSES[cls]) + GAP_S
        b99 = nn * t
        table[(name, cell, cls)] = {
            "config": name, "cell": cell, "class": cls, "required": req[cell], "k": k, "n": n,
            "p_lo": round(p_lo, 4), "n99": (nn if math.isfinite(nn) else None), "frame_s": round(t - GAP_S, 4),
            "b99_s": (round(b99, 3) if math.isfinite(b99) else None),
            "g99_bps": (round(CLASSES[cls] * 8 / b99, 2) if math.isfinite(b99) else 0.0),
            "genie_k": sum(r["genie_ok"] for r in rs),
            "wrong": sum(r["wrong"] for r in rs),
            "extra": sum(max(0, r["n_deliveries"] - 1) for r in rs if r["ok"] is False),
        }
    return table


def worst_b99(table, name, cls="beacon"):
    vals = [v for (n_, _c, c_), v in table.items() if n_ == name and c_ == cls and v["required"]]
    if not vals:
        return math.inf, None
    vals = sorted(vals, key=lambda v: v["cell"])          # deterministic tie-break by cell id
    worst = max(vals, key=lambda v: math.inf if v["b99_s"] is None else v["b99_s"])
    return (math.inf if worst["b99_s"] is None else worst["b99_s"]), worst["cell"]


def completeness(rows, fa, ci, cells, fa_meta=None, missing_files=None):
    """What the frozen campaign requires but the evidence lacks (empty list = complete). A published
    run passes the absent inputs its manifest recorded, so a report does not depend on this machine."""
    files = missing_inputs() if missing_files is None else missing_files
    missing = [f"input file {f} absent" for f in files] + fa_inventory_gaps(fa_meta)
    # The measured links are frozen independently of which captures loaded: a capture that is
    # absent or silent drops its cells from the schedule, and must not drop them from this check.
    ids = {c["id"] for c in cells}
    missing += [f"measured link {link}: attenuation cell {att} dB not scheduled (capture absent or silent)"
                for link in FROZEN_LINKS for att in (0, 10, 20) if f"measured-{link}-att{att}" not in ids]
    have = {(r["cell"], r["class"], r["trial"], r["config"]) for r in rows}
    for c in cells:
        for cls in c.get("classes", list(CLASSES)):
            for i in range(TRIALS[cls]):
                for name in CONFIGS:
                    if (c["id"], cls, i, name) not in have:
                        missing.append(f"trial {c['id']}/{cls}/{i}/{name}")
    want_ci = {(c["id"], i, name, mode) for c, i, name, mode in ci_tasks(cells)}
    have_ci = [(c["cell"], c["trial"], c["config"], c["mode"]) for c in ci]
    if set(have_ci) != want_ci or len(have_ci) != len(want_ci):
        missing.append(f"chunk-invariance records do not match the {len(want_ci)} scheduled checks")
    for corpus in FA_CORPORA:
        for name in CONFIGS:
            secs = sum(f["seconds"] for f in fa if f["corpus"] == corpus and f["config"] == name)
            if abs(secs - FA_EXPECTED_S[corpus]) > 1.0 / SR:
                missing.append(f"false-acquisition corpus {corpus}/{name}: {secs:.3f} s of "
                               f"{FA_EXPECTED_S[corpus]:.3f} s")
    return missing


def fa_inventory_gaps(fa_meta):
    want = {"retained_room_tone_arrays": FA_ROOM_TONE_ARRAYS, "retained_bulk_ofdm_arrays": FA_BULK_ARRAYS}
    return [f"false-acquisition {k}: {fa_meta.get(k)} of {v}" for k, v in want.items()
            if fa_meta is not None and fa_meta.get(k) != v]


def coverage(rows, fa, ci, cells, name, fa_meta=None):
    """Which constraints have their required observations for one configuration, judged against the
    frozen schedule (all nine links), so a link that never loaded cannot make a constraint look passed."""
    frozen = cell_list(FROZEN_LINKS)
    want_rows = {(c["id"], cls, i) for c in frozen for cls in c.get("classes", list(CLASSES)) for i in range(TRIALS[cls])}
    rows_ok = {(r["cell"], r["class"], r["trial"]) for r in rows if r["config"] == name} >= want_rows
    want_ci = {(c["id"], i, n, mode) for c, i, n, mode in ci_tasks(frozen) if n == name}
    ci_ok = {(c["cell"], c["trial"], c["config"], c["mode"]) for c in ci if c["config"] == name} == want_ci
    fa_ok = all(abs(sum(f["seconds"] for f in fa if f["corpus"] == corpus and f["config"] == name)
                    - FA_EXPECTED_S[corpus]) <= 1.0 / SR for corpus in FA_CORPORA) and not fa_inventory_gaps(fa_meta)
    return {"E1": rows_ok, "E2": fa_ok, "E3": rows_ok, "E4": ci_ok, "E5": rows_ok}


def decide(table, rows, fa, ci, cells, stop_reason=None, fa_meta=None, missing_files=None):
    """The preregistered decision. Only a complete run decides anything: an incomplete one selects
    the incumbent with a stop reason, and its per-check labels are a progress note, not results
    (a check can read `untested` although the completed trials already settle it; see #208)."""
    req = {c["id"] for c in cells if c["required"]}
    missing = completeness(rows, fa, ci, cells, fa_meta, missing_files)
    summary = {}
    for name in CONFIGS:
        wb, wcell = worst_b99(table, name)
        lats = sorted(r["latency_ms"] for r in rows
                      if r["config"] == name and r["ok"] and r["cell"] in req)
        p99 = lats[min(len(lats) - 1, int(math.ceil(0.99 * len(lats))) - 1)] if lats else None
        fa_del = sum(f["deliveries"] for f in fa if f["config"] == name)
        ci_ok = all(c["equal"] for c in ci if c["config"] == name)
        wrong = sum(r["wrong"] for r in rows if r["config"] == name)
        e = {
            "E1_worst_b99_s": (None if not math.isfinite(wb) else wb), "E1_worst_cell": wcell,
            "E1": math.isfinite(wb) and wb <= 5.0,
            "E2_false_deliveries": fa_del, "E2": fa_del == 0,
            "E3_p99_latency_ms": p99, "E3": p99 is not None and p99 <= 500.0,
            "E4_chunk_invariant": ci_ok, "E4": ci_ok,
            "E5_wrong_payload_deliveries": wrong, "E5": wrong == 0,
        }
        cov = coverage(rows, fa, ci, cells, name, fa_meta)
        for k in ("E1", "E2", "E3", "E4", "E5"):
            # An observed violation of E2, E4 or E5 stands however incomplete the run; only a
            # check whose observations are missing and that has not failed is untested.
            if not cov[k] and not (k in ("E2", "E4", "E5") and e[k] is False):
                e[k] = "untested"
        e["meets_bar"] = not missing and all(e[k] is True for k in ("E1", "E2", "E3", "E4", "E5"))
        summary[name] = e
    wl = summary["dcss-legacy-band"]["E1_worst_b99_s"]
    wi = summary["dcss-in-band"]["E1_worst_b99_s"]
    inf = math.inf
    rep = "dcss-in-band" if (wi if wi is not None else inf) < (wl if wl is not None else inf) else "dcss-legacy-band"
    ch, inc = summary[rep], summary["mfsk"]
    if missing or stop_reason:
        choice, step = "mfsk", "4"
        stop_reason = stop_reason or "incomplete"
    elif ch["meets_bar"] and inc["meets_bar"]:
        choice = rep if ch["E1_worst_b99_s"] <= 0.8 * inc["E1_worst_b99_s"] else "mfsk"
        step = "2"
    elif ch["meets_bar"]:
        choice, step = rep, "3"
    elif inc["meets_bar"]:
        choice, step = "mfsk", "3"
    else:
        choice, step = "mfsk", "4"
    return {"challenger_representative": rep, "per_config": summary, "decision_step": step,
            "selected": choice, "stop_reason": stop_reason, "missing_evidence": missing[:50],
            "missing_evidence_count": len(missing),
            "selected_bearer": "RS(15,11) MFSK floor" if choice == "mfsk" else f"legacy D-CSS ({choice})"}


# ------------------------------------------------------------------ commands
def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for blk in iter(lambda: fh.read(1 << 20), b""):
            h.update(blk)
    return h.hexdigest()


def smoke():
    """Clean identity channel, no noise: every configuration must deliver every class."""
    cell = {"id": "smoke", "kind": "awgn", "snr_db": 60, "required": False}
    bad = 0
    for cls, n in CLASSES.items():
        msg = bytes(range(n))
        for name in CONFIGS:
            rx, t_start, t_end, _ = make_stream(dict(cell, ppm=0), name, msg, 1)
            rcv = run_receiver(name, rx, chunk_sizes(len(rx), 1))
            ok = [d[0] for d in rcv.deliveries] == [msg]
            bad += not ok
            print(f"  {name:17s} {cls:10s} {n:3d} B  airtime {airtime_s(name, n)*1000:7.1f} ms  "
                  f"{'OK' if ok else 'FAIL'}")
    return 1 if bad else 0


DEADLINE_S = 6 * 3600
STAGE_ONLY = ("records.jsonl", "progress.json", "progress.json.tmp", "channels.npz")


def fingerprint():
    import acquire
    """Code and input hashes of a run, recorded in its manifest."""
    paths = [npz(s) for s in CROSSCAL + [SELFCAL] + LADDERS]
    code = ("preregistration.json", "spike.py", "dcss.py", "mfsk_stream.py")
    code = [f"scratch/spikes/bootstrap_bearer_c3_11/{p}" for p in code] + [
        "scratch/hw20k/mfsk.py", "scratch/hw20k/rs16.py", "scratch/hw20k/modem.py",
        "scratch/garage/acquire.py", "scratch/hw20k/freqresp.py"]
    return {"code_sha256": {p: sha256_file(os.path.join(ROOT, p)) for p in code},
            "input_sha256": {os.path.basename(p): sha256_file(p) for p in paths if os.path.exists(p)},
            "missing_inputs": missing_inputs(),
            "channel_pre_tap_ms": acquire.CHANNEL_PRE_TAP_MS}


def read_records(stage):
    """Finished task records of a staged run, {(kind, key): result}, for inspecting a run in progress."""
    out = {}
    with open(os.path.join(stage, "records.jsonl")) as fh:
        for line in fh:
            if not line.endswith("\n"):   # a line still being written
                break
            r = json.loads(line)
            out[(r["kind"], json.dumps(r["key"]))] = r["out"]
    return out


def _timed(job):
    fn, arg = job
    out = fn(arg)
    return time.time(), out


def _drain(pool, jobs, deadline, on_done):
    """Run (kind, key, fn, arg) jobs on the pool until done or the deadline; True if it expired.
    Every task whose worker finished by the deadline is recorded, however long recording takes."""
    pending = {pool.apply_async(_timed, ((fn, arg),)): (kind, key) for kind, key, fn, arg in jobs}
    while True:
        expired = time.time() >= deadline
        for res in [r for r in pending if r.ready()]:
            t_done, out = res.get()
            if t_done <= deadline:
                on_done(*pending.pop(res), out)
        if not pending:
            return False
        if expired:
            print(f"deadline reached with {len(pending)} tasks unfinished", flush=True)
            return True
        time.sleep(max(0.0, min(0.2, deadline - time.time())))


def run(workers, deadline_s=DEADLINE_S, results=RESULTS):
    """Run the campaign into a fresh staging directory, one record per finished task so a run can be
    watched and inspected while it runs; when it has finished, publish it by renaming the staging
    directory to run-<stamp>, never replacing an earlier run. An interrupted run is rerun from the
    start. Every task is fixed by its seed, so results do not depend on worker count."""
    t0 = time.time()                     # the six hours count from here, setup included
    deadline = t0 + deadline_s
    stamp = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime())
    stage = os.path.join(results, "staging-" + stamp)
    os.makedirs(stage)
    global CACHE
    CACHE = os.environ["CYRINX_C3_11_CACHE"] = os.path.join(stage, "channels.npz")
    progress = os.path.join(stage, "progress.json")
    fp = fingerprint()
    build_channel_cache()
    cells = cell_list()
    _dump(os.path.join(stage, "cell_list.json"), cells)
    fat, fa_meta = fa_tasks()
    jobs = [("fa", list(t), fa_task, t) for t in fat]
    jobs += [("ci", [t[0]["id"], *t[1:]], ci_task, t) for t in ci_tasks(cells)]
    jobs += [("trial", [c["id"], cls, i], run_trial, (c, cls, i)) for c in cells
             for cls in c.get("classes", list(CLASSES)) for i in range(TRIALS[cls])]
    left, beacons, state = {}, {}, {"n": 0}       # unfinished trial tasks per cell; beacon outcomes
    for kind, key, *_ in jobs:
        if kind == "trial":
            left[key[0]] = left.get(key[0], 0) + 1
    print(f"{len(jobs)} tasks on {workers} workers"
          + (f"; missing inputs {fp['missing_inputs']}" if fp["missing_inputs"] else ""), flush=True)
    with open(os.path.join(stage, "records.jsonl"), "w") as fh:
        def on_done(kind, key, out):
            fh.write(json.dumps({"kind": kind, "key": key, "out": out}) + "\n")
            fh.flush()
            state["n"] += 1
            el = time.time() - t0
            eta = el / state["n"] * (len(jobs) - state["n"])
            msg = f"{kind} {key} done" if kind != "trial" else None
            if kind == "trial":
                if key[1] == "beacon":
                    for r in out:
                        beacons.setdefault(key[0], {}).setdefault(r["config"], []).append(r["ok"])
                left[key[0]] -= 1
                if not left[key[0]]:
                    b = beacons.get(key[0], {})
                    msg = f"cell {key[0]} done; beacons " + " ".join(f"{n}={sum(v)}/{len(v)}" for n, v in b.items())
            if msg:
                print(f"[{el:7.0f}s] {state['n']}/{len(jobs)} tasks, ETA {eta:6.0f}s  {msg}", flush=True)
                _dump(progress + ".tmp", {"elapsed_s": round(el), "done": state["n"], "total": len(jobs),
                                          "eta_s": round(eta)})
                os.replace(progress + ".tmp", progress)
        pool = get_context("spawn").Pool(workers)
        try:
            late = _drain(pool, jobs, deadline, on_done)
        finally:
            pool.terminate()
            pool.join()
    elapsed = time.time() - t0
    rec = read_records(stage)
    stop = "incomplete" if late or fp["missing_inputs"] or elapsed > deadline_s else None
    rows = sorted((r for (k, _), out in rec.items() if k == "trial" for r in out),
                  key=lambda r: (r["cell"], r["class"], r["trial"], CONFIGS.index(r["config"])))
    with gzip.open(os.path.join(stage, "trials.jsonl.gz"), "wt") as fh:
        fh.writelines(json.dumps(r) + "\n" for r in rows)
    _dump(os.path.join(stage, "chunk_invariance.json"),
          sorted((out for (k, _), out in rec.items() if k == "ci"),
                 key=lambda c: (c["cell"], c["trial"], CONFIGS.index(c["config"]), c["mode"])))
    _dump(os.path.join(stage, "false_acquisition.json"),
          {"meta": fa_meta, "segments": sorted((out for (k, _), out in rec.items() if k == "fa"),
                                               key=lambda f: (f["corpus"], f["config"]))})
    manifest = {"utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "wall_s": round(elapsed, 1),
                "workers": workers, "python": sys.version.split()[0],
                "numpy": np.__version__, "scipy": __import__("scipy").__version__,
                "platform": platform.platform(), "host": platform.node(),
                "evidence_label": "simulated and retained replay; not over-the-air evidence",
                "master_seed": MASTER_SEED, "trials": sum(1 for k, _ in rec if k == "trial"),
                "scheduled_trials": sum(1 for j in jobs if j[0] == "trial"), "stop_reason": stop, **fp,
                "preregistration_commit": "84e9b7f", "preregistration_committed_utc": "2026-12-01T07:38:53Z",
                "channels": {k: {kk: vv for kk, vv in v.items() if kk not in ("ir", "tone")}
                             for k, v in channels().items()}}
    _dump(os.path.join(stage, "manifest.json"), manifest)
    report(stage)
    for name in STAGE_ONLY:
        if os.path.exists(os.path.join(stage, name)):
            os.remove(os.path.join(stage, name))
    os.rename(stage, os.path.join(results, "run-" + stamp))
    print(f"published {os.path.join(results, 'run-' + stamp)}", flush=True)


def _dump(path, obj):
    with open(path, "w") as fh:
        json.dump(obj, fh, indent=1, allow_nan=False)


def load_rows(where):
    with gzip.open(os.path.join(where, "trials.jsonl.gz"), "rt") as fh:
        return [json.loads(line) for line in fh]


def report(where):
    """Re-derive cells, failures, decision and REPORT.md from retained results only."""
    os.makedirs(os.path.join(where, "failures"), exist_ok=True)
    with open(os.path.join(where, "cell_list.json")) as fh:
        cells = json.load(fh)
    with open(os.path.join(where, "manifest.json")) as fh:
        man = json.load(fh)
    stop_reason = man.get("stop_reason")
    rows = load_rows(where)
    with open(os.path.join(where, "chunk_invariance.json")) as fh:
        ci = json.load(fh)
    with open(os.path.join(where, "false_acquisition.json")) as fh:
        fa_doc = json.load(fh)
    fa = fa_doc["segments"]
    table = aggregate(rows, cells)
    # runs before missing_inputs was recorded: what the run hashed is what it had
    absent = man.get("missing_inputs", [f for f in (s + ".npz" for s in CROSSCAL + [SELFCAL] + LADDERS)
                                         if f not in man.get("input_sha256", {})])
    decision = decide(table, rows, fa, ci, cells, stop_reason, fa_doc["meta"], absent)
    cells_out = sorted(table.values(), key=lambda v: (v["config"], v["class"], v["cell"]))
    _dump(os.path.join(where, "cells.json"), cells_out)
    for name in CONFIGS:
        fails = [{k: r[k] for k in ("cell", "class", "trial", "seed", "ppm", "n_deliveries", "wrong", "genie_ok")}
                 for r in rows if r["config"] == name and not r["ok"]]
        with gzip.open(os.path.join(where, "failures", f"{name}.jsonl.gz"), "wt") as fh:
            fh.writelines(json.dumps(f) + "\n" for f in fails)
    fa_sum = {}
    for f in fa:
        d = fa_sum.setdefault((f["corpus"], f["config"]), {"seconds": 0, "deliveries": 0, "acq_events": 0})
        for k in ("seconds", "deliveries", "acq_events"):
            d[k] += f[k]
    decision["false_acquisition"] = [{"corpus": c, "config": n, "hours": round(d["seconds"] / 3600, 3),
                                      "deliveries": d["deliveries"],
                                      "acq_events_per_hour": (round(d["acq_events"] / (d["seconds"] / 3600), 1)
                                                              if d["seconds"] > 0 else None)}
                                     for (c, n), d in sorted(fa_sum.items())]
    decision["false_acquisition_meta"] = fa_doc["meta"]
    decision["evidence_label"] = "simulated and retained replay; not over-the-air evidence"
    _dump(os.path.join(where, "decision.json"), decision)
    write_report(table, decision, rows, cells, where)
    print(json.dumps({k: decision[k] for k in ("selected", "decision_step", "challenger_representative",
                                               "stop_reason")}))


def write_report(table, decision, rows, cells, where):
    L = ["# C3-11 bootstrap bearer spike: results", "",
         "Simulated and retained-replay results only; none of this is over-the-air evidence.", "",
         f"Selected: **{decision['selected_bearer']}** (decision step {decision['decision_step']}; "
         f"challenger representative `{decision['challenger_representative']}`; "
         f"stop reason: {decision['stop_reason'] or 'none'}; "
         f"missing evidence items: {decision['missing_evidence_count']}).", "",
         "## Bar per configuration", "",
         "| Config | worst B99 (s) | worst cell | false deliveries | p99 latency (ms) | chunk-invariant | wrong payloads | meets bar |",
         "|---|---|---|---|---|---|---|---|"]
    for name, e in decision["per_config"].items():
        wb = e["E1_worst_b99_s"]

        def shown(flag, value):
            return "untested" if e[flag] == "untested" else value
        L.append(f"| {name} | {shown('E1', 'inf' if wb is None else wb)} | {e['E1_worst_cell']} | "
                 f"{shown('E2', e['E2_false_deliveries'])} | {shown('E3', e['E3_p99_latency_ms'])} | "
                 f"{shown('E4', e['E4_chunk_invariant'])} | {shown('E5', e['E5_wrong_payload_deliveries'])} | "
                 f"{e['meets_bar']} |")
    L += ["", "## Beacon (16 B) delivery per cell", "",
          "Delivered / trials, with the genie-timing decode count in brackets; B99 in seconds (inf = not reachable).", "",
          "| Cell | req | " + " | ".join(CONFIGS) + " |", "|---|---|" + "---|" * len(CONFIGS)]
    for c in cells:
        if ("beacon" not in c.get("classes", list(CLASSES))):
            continue
        parts = []
        for name in CONFIGS:
            v = table.get((name, c["id"], "beacon"))
            if v is None:
                parts.append("-")
                continue
            b = "inf" if v["b99_s"] is None else f"{v['b99_s']:.2f}"
            parts.append(f"{v['k']}/{v['n']} [{v['genie_k']}] B99 {b}")
        L.append(f"| {c['id']} | {'yes' if c['required'] else 'no'} | " + " | ".join(parts) + " |")
    L += ["", "## Net control goodput at 99% (G99, bit/s), required cells", "",
          "| Config | class | frame airtime (ms) | worst G99 | median G99 | cells with G99 = 0 |", "|---|---|---|---|---|---|"]
    for name in CONFIGS:
        for cls in CLASSES:
            vs = [v for (n_, _c, c_), v in table.items() if n_ == name and c_ == cls and v["required"]]
            if not vs:
                continue
            g = sorted(v["g99_bps"] for v in vs)
            L.append(f"| {name} | {cls} ({CLASSES[cls]} B) | {vs[0]['frame_s'] * 1000:.1f} | {g[0]:.1f} | "
                     f"{float(np.median(g)):.1f} | {sum(x == 0 for x in g)}/{len(g)} |")
    L += ["", "## False acquisition", "", "| Corpus | Config | hours | integrity-valid deliveries | acquisition events / h |",
          "|---|---|---|---|---|"]
    for f in decision["false_acquisition"]:
        L.append(f"| {f['corpus']} | {f['config']} | {f['hours']} | {f['deliveries']} | {f['acq_events_per_hour']} |")
    m = decision["false_acquisition_meta"]
    L += ["", f"Inventory available to the run: retained room tone {m['retained_room_tone_unique_s']:.0f} s "
          f"unique from {m['retained_room_tone_arrays']} arrays (tiled to 1 h when present); retained bulk OFDM "
          f"recordings {m['retained_bulk_ofdm_s'] / 60:.1f} min from {m['retained_bulk_ofdm_arrays']} arrays. "
          "The hours each receiver processed are in the table above.", ""]
    with open(os.path.join(where, "REPORT.md"), "w") as fh:
        fh.write("\n".join(L) + "\n")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["smoke", "run", "report", "cache"])
    ap.add_argument("--workers", type=int, default=max(1, (os.cpu_count() or 2) - 2))
    ap.add_argument("--results", default=RESULTS,
                    help="run: directory to publish run-<stamp> into (default results/); report: a run directory")
    a = ap.parse_args()
    if a.cmd == "smoke":
        sys.exit(smoke())
    if a.cmd == "cache":
        print(build_channel_cache())
    elif a.cmd == "run":
        run(a.workers, results=a.results)
    else:
        report(a.results)


if __name__ == "__main__":
    main()
