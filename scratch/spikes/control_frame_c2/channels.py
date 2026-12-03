"""Measured links for comparison 2: impulse responses at absolute gain plus retained room tone.

Development links: the nine C3-11 links (crosscal sweeps of 2026-11-10 and -11, Pixel 7a at
2.5 ft, microphone 0), through the C3-11 harness's own channel cache, unchanged.

Scoring links: the 2026-11-30 placements (Moto G at about 20 cm, Pixel 7a at about 63 cm),
which no earlier comparison used. No sweep was recorded there, so each response is estimated
by ridge least squares from one retained ladder frame whose transmitted waveform is rebuilt
from its row's configuration and seed (a 171 ms-guard frame, 4.2 s of known signal), after
removing the clock offset measured from the spacing of the capture's two frames. Microphone 0
only, as on the development links. Room tone is the capture after the last frame.

Every input file is hashed into the caller's inventory.
"""
import hashlib
import json
import os
import sys
from pathlib import Path

import numpy as np
from scipy.fft import irfft, next_fast_len, rfft
from scipy.sparse.linalg import LinearOperator, cg

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(ROOT / "scratch/hw20k"))
sys.path.insert(0, str(ROOT / "scratch/garage"))
C3_11 = ROOT / "scratch/spikes/bootstrap_bearer_c3_11"


def c311():
    """The merged C3-11 harness, loaded under its own module name: this spike also has a
    `spike.py`, and putting C3-11's directory first on sys.path would shadow it in worker
    processes, which inherit the parent's path."""
    import importlib.util
    if "c3_11_spike" not in sys.modules:
        if str(C3_11) not in sys.path:
            sys.path.append(str(C3_11))
        spec = importlib.util.spec_from_file_location("c3_11_spike", C3_11 / "spike.py")
        mod = importlib.util.module_from_spec(spec)
        sys.modules["c3_11_spike"] = mod
        spec.loader.exec_module(mod)
    return sys.modules["c3_11_spike"]

SR = 48000
ARCHIVE = Path(os.environ.get("CYRINX_GARAGE_ARTIFACTS", Path.home() / "dev/cyrinx-artifacts/garage")).expanduser()
HORIZON = 24000  # 500 ms, as C3-11
PRECURSOR = 1000

DEV_LINKS = ("2p5ft-after-level-drop-m2p", "2p5ft-run1-m2p", "2p5ft-run1-p2m", "2p5ft-run2-m2p",
             "2p5ft-run2-p2m", "evening-run1-m2p", "evening-run1-p2m", "rotated-run1-m2p", "rotated-run1-p2m")
SCORE_SOURCES = {
    "moto20-m2p": ("ladder-moto-20cm-20261130-down-20261130T230508", "16qam-full-g171"),
    "moto20-p2m": ("ladder-moto-20cm-20261130-up-20261130T231553", "qpsk-full-g171"),
    "pixel63-m2p": ("ladder-pixel-63cm-20261130-down-20261130T230901", "16qam-full-g171"),
    "pixel63-p2m": ("ladder-pixel-63cm-20261130-up-20261130T231701", "qpsk-full-g171"),
}
# Pairs of links that make one two-way session (initiator side, responder side).
DEV_SESSIONS = {"2p5ft-run1": ("2p5ft-run1-m2p", "2p5ft-run1-p2m"), "2p5ft-run2": ("2p5ft-run2-m2p", "2p5ft-run2-p2m"),
                "evening-run1": ("evening-run1-m2p", "evening-run1-p2m"),
                "rotated-run1": ("rotated-run1-m2p", "rotated-run1-p2m")}
SCORE_SESSIONS = {"moto20": ("moto20-m2p", "moto20-p2m"), "pixel63": ("pixel63-m2p", "pixel63-p2m")}


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def dev_links(inventory):
    c311 = globals()["c311"]()  # the merged C3-11 harness
    for stem in c311.CROSSCAL:
        p = Path(c311.npz(stem))
        inventory[p.name] = sha256(p)
    ch = c311.channels()
    return {k: dict(ir=np.asarray(ch[k]["ir"], float), tone=np.asarray(ch[k]["tone"], float),
                    main_tap=int(ch[k]["main_tap"]), source=ch[k]["source"]) for k in DEV_LINKS}


def _ls(x, y, precursor, taps, ridge_rel=1e-4, maxiter=120):
    count = precursor + taps
    size = next_fast_len(len(x) + count + 16)
    X = rfft(x, size)
    mask = np.zeros(size)
    mask[precursor:len(x)] = 1.0
    obs = np.zeros(size)
    obs[precursor:len(x)] = y[:len(x) - precursor]
    power = np.abs(X) ** 2
    smooth = np.convolve(power, np.ones(51) / 51, mode="same")
    ridge = ridge_rel * float(np.median(smooth))
    adj = lambda z: irfft(rfft(z) * X.conj(), size)[:count]  # noqa: E731
    op = LinearOperator((count, count), dtype=float,
                        matvec=lambda h: adj(mask * irfft(rfft(h, size) * X, size)) + ridge * h)
    pre = LinearOperator((count, count), dtype=float,
                         matvec=lambda h: irfft(rfft(h, size) / (smooth + ridge), size)[:count])
    h, _ = cg(op, adj(mask * obs), M=pre, maxiter=maxiter, rtol=1e-8)
    fit = mask * irfft(rfft(h, size) * X, size)
    snr = 10 * np.log10(np.sum((mask * obs) ** 2) / max(np.sum((fit - mask * obs) ** 2), 1e-30))
    return h, float(snr)


def denoise(h, floor_ms=150.0, env_ms=5.0, margin_db=6.0, taper_ms=10.0):
    """Cut an estimated response where its envelope meets the estimate's own noise floor.

    The floor is the median 5 ms RMS envelope over the last 150 ms of the estimate; the cut is
    the first point after the strongest tap where the envelope stays below the floor plus 6 dB
    for 20 ms; a 10 ms half-cosine taper follows the cut. Without this the least-squares noise
    in late taps would act as extra reverberation in every simulated frame.
    """
    h = np.asarray(h, dtype=float)
    w = int(env_ms * SR / 1000)
    env = np.sqrt(np.convolve(h ** 2, np.ones(w) / w, mode="same"))
    floor = np.median(env[-int(floor_ms * SR / 1000):])
    peak = int(np.argmax(np.abs(h)))
    below = env < floor * 10 ** (margin_db / 20)
    hold = int(0.02 * SR)
    run = np.convolve(below.astype(int), np.ones(hold, dtype=int), mode="valid")
    idx = np.nonzero(run[peak:] == hold)[0]
    cut = len(h) if not len(idx) else peak + int(idx[0])
    taper = int(taper_ms * SR / 1000)
    out = h.copy()
    end = min(len(h), cut + taper)
    out[cut:end] *= 0.5 + 0.5 * np.cos(np.pi * np.arange(end - cut) / taper)
    out[end:] = 0.0
    return out, int(cut)


def _to_receiver_clock(x, ppm):
    n = len(x)
    t = np.arange(n) / (1.0 + ppm * 1e-6)
    base = np.floor(t).astype(np.int64)
    frac = t - base
    out = np.zeros(n)
    for k in range(-15, 17):
        idx = base + k
        ok = (idx >= 0) & (idx < n)
        u = frac - k
        out[ok] += x[idx[ok]] * (np.sinc(u) * (0.5 + 0.5 * np.cos(np.pi * u / 16)))[ok]
    return out


def score_links(inventory):
    # clib rebuilds the ladder frames; point it at this checkout's core (built by clib_core) so a
    # standalone run needs no separately built codec library.
    import clib_core
    os.environ.setdefault("CYRINX_BULK_CODEC_PATH", clib_core.lib()._name)
    import clib
    import linkprobe
    import resample_replay
    from scipy.signal import fftconvolve
    out = {}
    for key, (stem, cell) in SCORE_SOURCES.items():
        for ext in (".jsonl", ".npz"):
            inventory[stem + ext] = sha256(ARCHIVE / (stem + ext))
        rows = [json.loads(line) for line in open(ARCHIVE / f"{stem}.jsonl")]
        row = next(r for r in rows if r["name"] == cell and "error" not in r)
        cfg = clib.make_cfg(bits_per_bin=row["bits_per_bin"], rate=row["rate"], n_sym=row["n_sym"],
                            f_lo=row["f_lo"], f_hi=row["f_hi"], nfft=row["nfft"], cp=row["cp"], amp=row["amp"],
                            pilot_every=row["pilot_every"])
        wave, payloads, geom = linkprobe.build(cfg, seed=row["seed"])
        caps = np.load(ARCHIVE / f"{stem}.npz")
        rx = np.asarray(caps[resample_replay.capture_key(row)], dtype=float)
        step = geom.frame_samples + int(linkprobe.GAP_S * SR)
        mf = np.abs(fftconvolve(rx, wave[:4096][::-1], mode="valid"))
        room = len(rx) - len(wave)
        start = int(np.argmax(mf[:room] + mf[step:step + room]))
        a0 = start - 1200 + int(np.argmax(mf[start - 1200:start + 1200]))
        a1 = start + step - 1200 + int(np.argmax(mf[start + step - 1200:start + step + 1200]))
        # Clock offset from the two frames' spacing (received audio, nominal schedule only).
        seg = geom.frame_samples
        xa, xb = rx[a0 - 2048:a0 + 12000], rx[a1 - 2048:a1 + 12000]
        size = next_fast_len(2 * len(xa))
        xc = irfft(rfft(xb, size) * np.conj(rfft(xa, size)), size)
        lags = np.r_[np.arange(0, 300), np.arange(size - 300, size)]
        k = int(lags[int(np.argmax(xc[lags]))])
        y0, y1, y2 = xc[(k - 1) % size], xc[k], xc[(k + 1) % size]
        frac = 0.5 * (y0 - y2) / (y0 - 2 * y1 + y2)
        shift = (k if k < size // 2 else k - size) + frac
        ppm = ((a1 - a0 + shift) / step - 1.0) * 1e6
        x = _to_receiver_clock(wave[:seg], ppm)
        h, snr = _ls(x, rx[a0:], PRECURSOR, HORIZON)
        h, cut = denoise(h)
        tail_start = a1 + seg + int(0.6 * SR)
        tone = rx[tail_start:]
        out[key] = dict(ir=h, tone=tone, main_tap=int(np.argmax(np.abs(h))), source=stem, cell=cell, cut_tap=cut,
                        fit_snr_db=snr, ppm=float(ppm), tone_s=len(tone) / SR, gain_db=float(10 * np.log10(np.sum(h ** 2))))
    return out
