"""Candidate (c): frequency-hopped MFSK, transmitter and blind receiver.

Same body, code and interleaving as the C control bearer (docs/CONTROL_BEARER.md): length
(u16 LE), payload zero-padded to the class slot (16 or 64 bytes), CRC-32 (zlib); nibbles low
first; RS(15,11) over GF(16) (scratch/hw20k/rs16.py), position-major interleaving; the same
2 to 15 kHz, 120 ms chirp and 50 ms gap. What differs is the symbol plan:

- 256 tones, 50 Hz apart from 2,000 Hz, in four banks; symbol s uses bank s mod 4 only, so the
  room's tail from the previous three symbols falls on tones this symbol does not use.
- Each symbol carries four nibbles (four blocks of 16 tones, interleaved across the bank).
- Symbols last 60 ms; the detector integrates the last 40 ms (25 Hz resolution, so tones 50 Hz
  apart are orthogonal in the window) after skipping 20 ms.

Soft decisions: each block's tone energies give a decision and a confidence (best over
second). A codeword is decoded errors-only, then with its least confident 2 and then 4 positions
erased (generalized minimum-distance decoding); the frame CRC accepts or rejects.
"""
import sys
import zlib
from pathlib import Path

import numpy as np
from scipy.fft import irfft, next_fast_len, rfft

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "hw20k"))
import rs16  # noqa: E402

SR = 48000
F0 = 2000.0
SPACING = 50.0
BANKS = 4
BLOCKS = 4
TONES = 16
SYMBOL = 2880
SKIP = 960
WINDOW = SYMBOL - SKIP
CHIRP = 5760
CHIRP_F0, CHIRP_F1 = 2000.0, 15000.0
GAP = 2400
AMP = 0.6
SLOTS = (16, 64)
RS_N, RS_K, NSYM = 15, 11, 4
THRESHOLD = 0.12
REFINE_BEFORE, REFINE_AFTER = 480, 2400


def tone_index(bank, block, value):
    return (value * BLOCKS + block) * BANKS + bank


def tone_hz(idx):
    return F0 + SPACING * np.asarray(idx)


def chirp():
    t = np.arange(CHIRP) / SR
    dur = CHIRP / SR
    w = AMP * np.sin(2 * np.pi * (CHIRP_F0 * t + 0.5 * (CHIRP_F1 - CHIRP_F0) * t * t / dur))
    r = int(0.008 * SR)
    env = np.ones(CHIRP)
    env[:r] = 0.5 - 0.5 * np.cos(np.pi * np.arange(r) / r)
    env[-r:] = env[:r][::-1]
    return w * env


def _body(payload, slot):
    if len(payload) > slot:
        raise ValueError("payload longer than its slot")
    body = len(payload).to_bytes(2, "little") + payload + bytes(slot - len(payload))
    return body + zlib.crc32(body).to_bytes(4, "little")


def _geometry(slot):
    base = 2 * (2 + slot + 4)
    n_cw = -(-base // RS_K)
    total = n_cw * RS_N
    n_sym = -(-total // BLOCKS)
    return n_cw, base, total, n_sym


def frame_samples(slot):
    return CHIRP + GAP + _geometry(slot)[3] * SYMBOL


def encode(payload):
    slot = 16 if len(payload) <= 16 else 64
    body = _body(payload, slot)
    nibs = []
    for byte in body:
        nibs += [byte & 0xF, byte >> 4]
    n_cw, base, total, n_sym = _geometry(slot)
    cws = []
    for c in range(n_cw):
        chunk = nibs[c * RS_K:(c + 1) * RS_K]
        cws.append(rs16.encode(chunk + [0] * (RS_K - len(chunk)), NSYM))
    stream = [cws[c][p] for p in range(RS_N) for c in range(n_cw)]
    stream += [0] * (n_sym * BLOCKS - len(stream))
    t = np.arange(SYMBOL) / SR
    r = int(0.006 * SR)
    env = np.ones(SYMBOL)
    env[:r] = 0.5 - 0.5 * np.cos(np.pi * np.arange(r) / r)
    env[-r:] = env[:r][::-1]
    parts = [chirp(), np.zeros(GAP)]
    for s in range(n_sym):
        bank = s % BANKS
        sig = np.zeros(SYMBOL)
        for b in range(BLOCKS):
            sig += np.sin(2 * np.pi * tone_hz(tone_index(bank, b, stream[s * BLOCKS + b])) * t)
        parts.append(sig / (np.max(np.abs(sig)) + 1e-12) * AMP * env)
    return np.concatenate(parts)


def correlation(x):
    t = chirp()
    n = len(x)
    if n < len(t):
        return np.zeros(0)
    size = next_fast_len(n + len(t))
    c = irfft(rfft(x, size) * np.conj(rfft(t, size)), size)[:n - len(t) + 1]
    e = np.concatenate([[0.0], np.cumsum(x ** 2)])
    win = e[len(t):] - e[:-len(t)]
    floor = 1e-9 * max(np.max(win), 1e-30)
    return np.abs(c) / (np.linalg.norm(t) * np.sqrt(np.maximum(win, floor)))


_BASIS = {}


def _basis(bank):
    if bank not in _BASIS:
        idx = np.array([[tone_index(bank, b, v) for v in range(TONES)] for b in range(BLOCKS)])
        f = tone_hz(idx)
        _BASIS[bank] = np.exp(-2j * np.pi * f[..., None] * np.arange(WINDOW) / SR)  # (blocks, tones, window)
    return _BASIS[bank]


def _decode_at(x, start, slot):
    n_cw, base, total, n_sym = _geometry(slot)
    s0 = start + CHIRP + GAP
    if s0 < 0 or s0 + n_sym * SYMBOL > len(x):
        return None
    nibs = np.empty(n_sym * BLOCKS, dtype=int)
    conf = np.empty(n_sym * BLOCKS)
    for s in range(n_sym):
        a = s0 + s * SYMBOL + SKIP
        win = x[a:a + WINDOW]
        e = np.abs(_basis(s % BANKS) @ win) ** 2  # (blocks, tones)
        order = np.argsort(e, axis=1)
        best = order[:, -1]
        nibs[s * BLOCKS:(s + 1) * BLOCKS] = best
        conf[s * BLOCKS:(s + 1) * BLOCKS] = e[np.arange(BLOCKS), best] / (e[np.arange(BLOCKS), order[:, -2]] + 1e-30)
    voted = []
    for c in range(n_cw):
        cw = [int(nibs[p * n_cw + c]) for p in range(RS_N)]
        cf = [conf[p * n_cw + c] for p in range(RS_N)]
        least = sorted(range(RS_N), key=lambda p: cf[p])
        dec = rs16.decode(cw, NSYM)
        for k in (2, 4):
            if dec is not None:
                break
            dec = rs16.decode(cw, NSYM, erase_pos=least[:k])
        voted.extend((dec if dec is not None else cw)[:RS_K])
    out = bytearray()
    for i in range(0, base - 1, 2):
        out.append((voted[i] & 0xF) | (voted[i + 1] << 4))
    body = bytes(out[:2 + slot + 4])
    if zlib.crc32(body[:-4]).to_bytes(4, "little") != body[-4:]:
        return None
    n = int.from_bytes(body[:2], "little")
    if n > slot or any(body[2 + n:2 + slot]):
        return None
    return body[2:2 + n]


class Receiver:
    def __init__(self, threshold=THRESHOLD):
        self.threshold = threshold
        self.detections = 0

    def receive(self, x):
        x = np.asarray(x, dtype=float)
        c = correlation(x)
        out = []
        pos = 0
        while True:
            hits = np.nonzero(c[pos:] >= self.threshold)[0]
            if not len(hits):
                break
            d = pos + int(hits[0])
            self.detections += 1
            lo, hi = max(0, d - REFINE_BEFORE), min(len(c), d + REFINE_AFTER + 1)
            start = lo + int(np.argmax(c[lo:hi]))
            got = None
            for slot in SLOTS:
                p = _decode_at(x, start, slot)
                if p is not None:
                    got = (slot, p)
                    break
            if got:
                out.append((start, got[1]))
                pos = start + frame_samples(got[0]) - REFINE_BEFORE
            else:
                pos = d + REFINE_AFTER
            if pos >= len(c):
                break
        return out
