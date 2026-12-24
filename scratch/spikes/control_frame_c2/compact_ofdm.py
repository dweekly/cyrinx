"""Candidate (a): a compact coded OFDM control frame, transmitter and blind receiver.

Frame: a 2 to 10 kHz linear chirp (4096 samples, raised-cosine ends), a silent gap, two known
training symbols, then one data symbol for a 16-byte slot, two for a 64-byte slot and four for
the 140- and 248-byte text slots (added on 2026-12-24, after the comparison). Every
symbol is a 4096-point OFDM symbol with a cyclic prefix, using the bins from 2 to 10 kHz; every
eighth used bin is a known pilot.

Body: type (1 byte), length (1 byte), payload zero-padded to the slot, CRC-32 (zlib) of those
bytes. Bits are scrambled by a fixed pseudorandom sequence, coded by the K=7 (133, 171)
convolutional code with six tail bits, repeated cyclically to fill every data carrier, and
interleaved by a fixed pseudorandom permutation across all carriers of all data symbols.
QPSK, Gray mapped.

Receiver: normalized correlation with the chirp over the whole input; at each crossing of the
threshold the frame start is the strongest correlation within the refinement window, backed
off by BACKOFF samples. Channel per bin from the two training symbols; noise per bin from
their difference, smoothed over frequency; each data symbol's timing slope and common phase
from its pilots; soft QPSK bits; repetitions summed; soft Viterbi; the slot whose CRC, type
and length check is accepted (16-byte slot tried first).

Nothing here reads a payload except the encoder; the receiver returns what it decoded.
"""
import zlib
from dataclasses import dataclass

import numpy as np
from scipy.fft import irfft, next_fast_len, rfft

SR = 48000
MSG_TYPE = 0xC2
SLOTS = (16, 64)
TEXT_SLOTS = (140, 248)
LONG_TEXT_SYMBOLS = 4  # the 248-byte slot: 1.17 copies of each coded bit, where two would need 7 symbols


@dataclass(frozen=True)
class Geometry:
    nfft: int = 4096
    cp: int = 4096
    f_lo: float = 2000.0
    f_hi: float = 10000.0
    chirp: int = 4096
    gap: int = 2048
    pilot_every: int = 8
    clip_sigma: float = 3.0
    threshold: float = 0.12
    backoff: int = 512
    refine_before: int = 480
    refine_after: int = 2400
    # The comparison ran with a rising chirp. The C core sends a falling one, which the bulk receiver
    # (whose own chirp rises) mistakes for its preamble less often. Nothing else differs.
    falling: bool = False

    @property
    def bins(self):
        k0 = int(np.ceil(self.f_lo * self.nfft / SR))
        k1 = int(np.floor(self.f_hi * self.nfft / SR))
        return np.arange(k0, k1 + 1)

    @property
    def pilot_mask(self):
        return (np.arange(len(self.bins)) % self.pilot_every) == 0

    def data_symbols(self, slot):
        bits = 8 * (2 + slot + 4)
        coded = 2 * (bits + 6)
        per = 2 * int((~self.pilot_mask).sum())
        if slot == TEXT_SLOTS[1]:
            return LONG_TEXT_SYMBOLS
        return max(1, -(-2 * coded // per))  # at least two copies of every coded bit

    def frame_samples(self, slot):
        return self.chirp + self.gap + (2 + self.data_symbols(slot)) * (self.nfft + self.cp)


G = Geometry()


def _qpsk(bits):
    b = np.asarray(bits, dtype=np.int64).reshape(-1, 2)  # never uint8 (NEGATIVE_FINDINGS entry 12)
    return ((1 - 2 * b[:, 0]) + 1j * (1 - 2 * b[:, 1])) / np.sqrt(2)


def _rng_bits(seed, n):
    return np.random.default_rng(seed).integers(0, 2, n)


def chirp(g=G):
    t = np.arange(g.chirp) / SR
    dur = g.chirp / SR
    f0, f1 = (g.f_hi, g.f_lo) if g.falling else (g.f_lo, g.f_hi)
    ph = 2 * np.pi * (f0 * t + 0.5 * (f1 - f0) / dur * t ** 2)
    x = np.sin(ph)
    ramp = int(0.008 * SR)
    w = 0.5 - 0.5 * np.cos(np.pi * np.arange(ramp) / ramp)
    x[:ramp] *= w
    x[-ramp:] *= w[::-1]
    return x


def training(g=G):
    n = len(g.bins)
    return [_qpsk(_rng_bits(9001 + i, 2 * n)) for i in range(2)]


def pilots(g=G):
    return _qpsk(_rng_bits(9100, 2 * int(g.pilot_mask.sum())))


def _symbol(values, g=G):
    spec = np.zeros(g.nfft // 2 + 1, dtype=complex)
    spec[g.bins] = values
    x = irfft(spec, g.nfft)
    return np.concatenate([x[-g.cp:], x])


def body(payload, slot):
    if len(payload) > slot:
        raise ValueError("payload longer than its slot")
    head = bytes([MSG_TYPE, len(payload)]) + payload + bytes(slot - len(payload))
    return head + zlib.crc32(head).to_bytes(4, "little")


G_POLY = (0o133, 0o171)


def conv_encode(bits):
    bits = np.concatenate([np.asarray(bits, dtype=np.uint8), np.zeros(6, dtype=np.uint8)])
    state = 0
    out = np.empty(2 * len(bits), dtype=np.uint8)
    for i, b in enumerate(bits):
        reg = (int(b) << 6) | state
        out[2 * i] = bin(reg & G_POLY[0]).count("1") & 1
        out[2 * i + 1] = bin(reg & G_POLY[1]).count("1") & 1
        state = reg >> 1
    return out


def _trellis():
    nxt = np.zeros((64, 2), dtype=np.int64)
    outs = np.zeros((64, 2, 2), dtype=np.float64)
    for s in range(64):
        for b in (0, 1):
            reg = (b << 6) | s
            nxt[s, b] = reg >> 1
            outs[s, b, 0] = bin(reg & G_POLY[0]).count("1") & 1
            outs[s, b, 1] = bin(reg & G_POLY[1]).count("1") & 1
    return nxt, outs


_NXT, _OUTS = _trellis()
# Predecessors of each state: state t is reached from p = ((t << 1) & 63) | low bit, input bit = t >> 5.
_PREV = np.array([[((t << 1) & 63) | lo for lo in (0, 1)] for t in range(64)])
_PBIT = np.array([t >> 5 for t in range(64)])


def viterbi(llr, nbits):
    """Soft Viterbi; llr > 0 means bit 0. Returns nbits decoded bits (tail dropped)."""
    llr = np.asarray(llr, dtype=float).reshape(-1, 2)
    steps = len(llr)
    metric = np.full(64, -1e18)
    metric[0] = 0.0
    back = np.zeros((steps, 64), dtype=np.int8)
    # branch gain for (state p, input b): sum over outputs of (+llr if out 0 else -llr)/2
    sgn = 1 - 2 * _OUTS  # (64, 2, 2)
    for i in range(steps):
        gains = (sgn * llr[i]).sum(axis=2)  # (64 p, 2 b)
        cand = np.empty((64, 2))
        for lo in (0, 1):
            p = _PREV[:, lo]
            cand[:, lo] = metric[p] + gains[p, _PBIT]
        choice = np.argmax(cand, axis=1)
        metric = cand[np.arange(64), choice]
        back[i] = choice
    state = 0
    bits = np.zeros(steps, dtype=np.uint8)
    for i in range(steps - 1, -1, -1):
        bits[i] = _PBIT[state]
        state = _PREV[state, back[i, state]]
    return bits[:nbits]


def _layout(slot, g=G):
    nsym = g.data_symbols(slot)
    ndata = int((~g.pilot_mask).sum())
    slots = 2 * ndata * nsym
    perm = np.random.default_rng(9200 + slot).permutation(slots)
    return nsym, ndata, slots, perm


def _scramble(nbits):
    return _rng_bits(9300, nbits).astype(np.uint8)


def encode(payload, g=G, slot=None):
    """Frame samples for payload, peak 1 before normalization. Without a slot, 16 bytes if it fits,
    else 64."""
    if slot is None:
        slot = 16 if len(payload) <= 16 else 64
    b = np.unpackbits(np.frombuffer(body(payload, slot), dtype=np.uint8))
    b = b ^ _scramble(len(b))
    coded = conv_encode(b)
    nsym, ndata, slots, perm = _layout(slot, g)
    stream = coded[np.arange(slots) % len(coded)]
    placed = np.empty(slots, dtype=np.uint8)
    placed[perm] = stream
    sym_bits = placed.reshape(nsym, 2 * ndata)
    tr = training(g)
    pil = pilots(g)
    parts = [chirp(g), np.zeros(g.gap)]
    body_parts = [_symbol(tr[0], g), _symbol(tr[1], g)]
    for s in range(nsym):
        v = np.empty(len(g.bins), dtype=complex)
        v[g.pilot_mask] = pil
        v[~g.pilot_mask] = _qpsk(sym_bits[s])
        body_parts.append(_symbol(v, g))
    ofdm = np.concatenate(body_parts)
    rms = np.sqrt(np.mean(ofdm ** 2))
    ofdm = np.clip(ofdm, -g.clip_sigma * rms, g.clip_sigma * rms) / (g.clip_sigma * rms)
    parts.append(ofdm)
    return np.concatenate(parts)


def correlation(x, g=G):
    """Normalized |correlation| of x with the chirp at every lag (len(x) - chirp + 1 values)."""
    t = chirp(g)
    n = len(x)
    if n < len(t):
        return np.zeros(0)
    size = next_fast_len(n + len(t))
    c = irfft(rfft(x, size) * np.conj(rfft(t, size)), size)[:n - len(t) + 1]
    e = np.concatenate([[0.0], np.cumsum(x ** 2)])
    win = e[len(t):] - e[:-len(t)]
    floor = 1e-9 * max(np.max(win), 1e-30)
    return np.abs(c) / (np.linalg.norm(t) * np.sqrt(np.maximum(win, floor)))


def _decode_at(x, start, slot, g=G):
    nsym, ndata, slots, perm = _layout(slot, g)
    L = g.nfft + g.cp
    s0 = start + g.chirp + g.gap
    if s0 + (2 + nsym) * L > len(x) or s0 < 0:
        return None
    def spec(i):
        a = s0 + i * L + g.cp
        return rfft(x[a:a + g.nfft])[g.bins]
    tr = training(g)
    Y1, Y2 = spec(0), spec(1)
    H1, H2 = Y1 / tr[0], Y2 / tr[1]
    H = 0.5 * (H1 + H2)
    nv = 0.5 * np.abs(H1 - H2) ** 2
    k = 31
    # Smoothed over frequency, and never below 25 dB under the bin's own channel power: the
    # transmitter's clipping alone puts distortion near that level, which two identical training
    # symbols cannot see.
    nv = np.maximum(np.convolve(nv, np.ones(k) / k, mode="same"), 10 ** (-2.5) * np.abs(H) ** 2)
    nv = np.maximum(nv, 1e-12 * np.mean(np.abs(H) ** 2))
    pil = pilots(g)
    kp = g.bins[g.pilot_mask]
    taus = np.arange(-8, 8.001, 0.125)
    llr_slots = np.empty(slots)
    per = 2 * ndata
    for s in range(nsym):
        Y = spec(2 + s)
        ref = H[g.pilot_mask] * pil
        z = Y[g.pilot_mask] * np.conj(ref)
        steer = np.exp(2j * np.pi * np.outer(taus, kp) / g.nfft)
        score = np.abs(steer @ z)
        tau = taus[int(np.argmax(score))]
        rot = np.exp(-2j * np.pi * g.bins * tau / g.nfft)
        Hs = H * rot
        phi = np.angle(np.sum(Y[g.pilot_mask] * np.conj(Hs[g.pilot_mask] * pil)))
        Hs = Hs * np.exp(1j * phi)
        resid = np.mean(np.abs(Y[g.pilot_mask] - Hs[g.pilot_mask] * pil) ** 2 / nv[g.pilot_mask])
        scale = max(1.0, resid / 2.0)  # inflate noise when pilots show more error than training did
        eq = Y[~g.pilot_mask] * np.conj(Hs[~g.pilot_mask])
        var = nv[~g.pilot_mask] * scale
        l0 = np.sqrt(2) * eq.real / var
        l1 = np.sqrt(2) * eq.imag / var
        llr_slots[s * per:(s + 1) * per] = np.column_stack([l0, l1]).reshape(-1)
    nbits = 8 * (2 + slot + 4)
    coded_len = 2 * (nbits + 6)
    stream = llr_slots[perm]
    acc = np.zeros(coded_len)
    np.add.at(acc, np.arange(slots) % coded_len, stream)
    bits = viterbi(acc, nbits)
    bits = bits ^ _scramble(nbits)
    data = np.packbits(bits).tobytes()
    head, crc = data[:-4], data[-4:]
    if zlib.crc32(head).to_bytes(4, "little") != crc or head[0] != MSG_TYPE or head[1] > slot:
        return None
    n = head[1]
    if any(head[2 + n:]):
        return None
    return head[2:2 + n]


class Receiver:
    """Blind receiver over a whole buffer; `receive` returns [(start, payload)]."""

    def __init__(self, g=G, threshold=None):
        self.g = g
        self.threshold = g.threshold if threshold is None else threshold
        self.detections = 0

    def receive(self, x):
        g = self.g
        x = np.asarray(x, dtype=float)
        c = correlation(x, g)
        out = []
        pos = 0
        while True:
            hits = np.nonzero(c[pos:] >= self.threshold)[0]
            if not len(hits):
                break
            d = pos + int(hits[0])
            self.detections += 1
            lo, hi = max(0, d - g.refine_before), min(len(c), d + g.refine_after + 1)
            peak = lo + int(np.argmax(c[lo:hi]))
            start = peak - g.backoff
            got = None
            for slot in SLOTS:
                p = _decode_at(x, start, slot, g)
                if p is not None:
                    got = (slot, p)
                    break
            if got:
                out.append((start, got[1]))
                pos = start + g.frame_samples(got[0]) - g.refine_before
            else:
                pos = d + g.refine_after
            if pos >= len(c):
                break
        return out
