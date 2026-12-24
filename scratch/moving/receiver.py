"""Research receiver that follows echoes as they change during a frame. See README.md.

    ok, payload, valid = decode(config(12), capture)

The shipped receiver measures the channel once, at the start of a frame of about four seconds. When
a device moves, the echoes change length by different amounts and that measurement goes stale. This
one works on the same frames, in three steps:

1. Steady: read the direct sound's delay in every symbol and re-time the capture so it stands still.
2. Room: treat the channel as that fixed arrival plus echoes that drift, with the drift's speed as
   the only unknown, and find the most likely channel for every symbol at once.
3. decode: swap information with the error-correcting code. Bits the code is sure of become extra
   pilots, which settle what the real pilots, eight bins apart, cannot tell apart.
"""
import ctypes as C
import subprocess
import tempfile
from pathlib import Path

import numpy as np
from scipy.fft import irfft, rfft
from scipy.interpolate import CubicSpline
from scipy.ndimage import map_coordinates

HERE = Path(__file__).resolve().parent
CORE = HERE.parents[1] / "Sources/CCyrinx"
SOUND = 343.0                              # m/s
SPEEDS = (0.0, .001, .003, .006, .01, .02, .04, .1)  # m/s, tried in turn
NOISES = (.1, .02, .004)                   # of the received power, likewise
STILL = .97                                # share of the direct sound taken to be fixed once re-timed
ITERATIONS = 10                            # of conjugate gradients in one solve
GROUP = 16                                 # bins that share one time correlation


class Config(C.Structure):
    _fields_ = [("f_lo", C.c_double), ("f_hi", C.c_double), ("pilot_every", C.c_int), ("bits", C.c_int),
                ("rate", C.c_char_p), ("n_sym", C.c_int), ("nfft", C.c_int), ("cp", C.c_int), ("sr", C.c_int),
                ("amp", C.c_double), ("clip_sigma", C.c_double), ("chirp_f0", C.c_double),
                ("chirp_f1", C.c_double)]


def config(profile):
    """The desk profiles, 11 to 15."""
    f_hi, bits, cp, n_sym = {11: (23000, 2, 4096, 13), 12: (23000, 4, 4096, 13), 13: (23000, 4, 8192, 10),
                             14: (17000, 2, 8192, 10), 15: (17000, 4, 8192, 10)}[profile]
    return Config(300, f_hi, 8, bits, b"1/2", n_sym, 8192, cp, 48000, 0.5, 3.3, 2000, 16000)


_LIB = None


def lib():
    global _LIB
    if _LIB is None:
        out = Path(tempfile.mkdtemp(prefix="cyrinx-moving-")) / "moving.so"
        subprocess.run(["clang", "-std=c11", "-O2", "-shared", "-fPIC", "-w", "-Dkiss_fft_scalar=double",
                        f"-I{CORE / 'include'}", f"-I{CORE / 'kissfft'}", f"-I{CORE}", str(HERE / "moving.c"),
                        str(CORE / "cyrinx_fft.c"), str(CORE / "kissfft/kiss_fft.c"),
                        str(CORE / "kissfft/kiss_fftr.c"), "-o", str(out), "-lm"], check=True)
        _LIB = C.CDLL(str(out))
    return _LIB


def _p(a):
    return a.ctypes.data_as(C.c_void_p)


def sizes(cfg):
    """Payload bytes and samples of one frame."""
    v = (C.c_int * 2)()
    lib().tr_sizes(C.byref(cfg), v)
    return tuple(v)


def transmit(cfg, payload, samples, scrambler=1):
    wave, payload = np.zeros(samples, np.float32), np.ascontiguousarray(payload, np.uint8)
    lib().tr_transmit(C.byref(cfg), scrambler, _p(payload), _p(wave))
    return wave


def _known_tones(seed, n):
    re, im = np.zeros(n), np.zeros(n)
    lib().tr_symbols(C.c_uint64(seed), n, _p(re), _p(im))
    return re + 1j * im


def _box(x, w):
    """Running mean over w along the last axis."""
    pad = np.pad(x, [(0, 0)] * (x.ndim - 1) + [(w // 2, w // 2)], mode="edge")
    c = np.cumsum(np.concatenate([np.zeros(x.shape[:-1] + (1,)), pad], -1), -1)
    return (c[..., w:] - c[..., :-w]) / w


def _levels(bits):
    k = np.arange(1 << bits // 2)
    gray = k ^ (k >> 1)
    return (2 * k - (len(k) - 1)) / np.sqrt({2: 2, 4: 10}[bits]), \
        np.array([(gray >> (bits // 2 - 1 - b)) & 1 for b in range(bits // 2)])


def _demap(z, noise, bits):
    """Log-likelihood ratios (positive for 0), shape z.shape + (bits,)."""
    level, bit = _levels(bits)
    out = []
    for y in (z.real, z.imag):
        d = (y[..., None] - level) ** 2
        out += [(d[..., b == 1].min(-1) - d[..., b == 0].min(-1)) / noise for b in bit]
    return np.stack(out, -1)


def _expect(llr, bits):
    """Mean and variance of the point sent, given its bits' log-likelihood ratios."""
    level, bit = _levels(bits)
    parts = []
    for a in range(2):
        logp = sum(np.where(b == 0, .5, -.5) * np.clip(llr[..., a * len(bit) + i], -60, 60)[..., None]
                   for i, b in enumerate(bit))
        p = np.exp(logp - logp.max(-1, keepdims=True))
        p /= p.sum(-1, keepdims=True)
        m = (p * level).sum(-1)
        parts.append((m, (p * level ** 2).sum(-1) - m ** 2))
    return parts[0][0] + 1j * parts[1][0], parts[0][1] + parts[1][1]


class Steady:
    """A capture's symbols, re-timed so the direct sound arrives at the same moment in each.

    Only a delay is fitted: sound that travels further gains no separate phase. Resampling along a
    smooth curve through the delays also undoes the movement within each symbol."""

    def __init__(self, cfg, capture, passes=2, width=10):
        g = (C.c_int * 7)()
        lib().tr_geometry(C.byref(cfg), g)
        self.cfg, self.scrambler = cfg, 1
        self.lo, self.n, _, self.cap, self.info, self.blocks, self.bytes = g
        x = np.ascontiguousarray(capture, np.float32)
        work, ppm = np.zeros(len(x), np.float32), C.c_double()
        self.base = lib().tr_front(C.byref(cfg), _p(x), C.c_size_t(len(x)), _p(work), C.byref(ppm))
        self.ppm, self.ok = ppm.value, self.base >= 0
        if not self.ok:
            return
        N, S, sym = cfg.nfft, cfg.n_sym + 2, cfg.nfft + cfg.cp
        self.pilots = np.arange(0, self.n, cfg.pilot_every)
        self.data = np.setdiff1d(np.arange(self.n), self.pilots)
        self.sent = np.zeros((S, self.n), complex)  # what is known of every symbol, 0 where nothing is
        self.sent[0], self.sent[1] = _known_tones(0x5EED, self.n), _known_tones(0x5EEE, self.n)
        self.sent[2:, self.pilots] = _known_tones(0xBEEF, len(self.pilots))
        self.owner = np.zeros(self.cap, np.int32)
        lib().tr_owner(C.byref(cfg), _p(self.owner))

        size = len(x) + 4096
        size += size % 2
        fine = irfft(rfft(x.astype(float), size), 8 * size) * 8
        first = self.base + cfg.cp
        centre = first + N / 2 + sym * np.arange(S)
        at = first + sym * np.arange(S)[:, None] + np.arange(N)
        self.slide = np.zeros(S)
        for r in range(passes + 1):
            path = CubicSpline(centre, self.slide, bc_type="natural")
            inside = np.clip(at, centre[0], centre[-1])
            raw = (at + path(inside) + (at - inside) * path(inside, 1)) * (1 + self.ppm * 1e-6)
            self.Y = rfft(map_coordinates(fine, [raw * 8], order=3, mode="nearest"), axis=1)[:, self.lo:self.lo + self.n]
            if r == passes:
                return
            self.slide = self.slide + self._moves(width, wide=r == 0)

    def _moves(self, width, wide):
        """Each symbol's delay against the first, in samples, by correlating around the direct sound."""
        N, S = self.cfg.nfft, len(self.Y)
        spectrum = np.zeros(N // 2 + 1, complex)
        spectrum[self.lo:self.lo + self.n] = self.Y[0] * self.sent[0].conj()
        h = irfft(spectrum, N)
        if wide:  # the first arrival at least half as strong as the strongest
            m = np.roll(np.abs(h), 64)
            top = int(np.argmax(m))
            a = max(0, top - 200)
            a += int(np.flatnonzero(m[a:top + 1] > .5 * m[top])[0])
            b = max(0, a - 2)
            self.top = (b + int(np.argmax(m[b:a + 2])) - 64) % N
        gap = np.abs((np.arange(N) - self.top + N // 2) % N - N // 2)
        self.near = gap <= width
        window = np.where(self.near, .5 + .5 * np.cos(np.pi * gap / (width + 1)), 0)
        direct = rfft(h * window)[self.lo:self.lo + self.n]
        move, reach = np.zeros(S), 12 if wide else 2
        for s in range(1, S):
            spectrum = np.zeros(8 * N + 1, complex)
            spectrum[self.lo:self.lo + self.n] = self.Y[s] * self.sent[s].conj() * direct.conj()
            g = irfft(spectrum, 16 * N)  # in steps of 1/16 sample
            guess = 0.0
            if wide:  # carry on from the last symbol, half trusting its speed
                guess = move[s - 1] + (.5 * (move[s - 1] - move[s - 2]) if s > 2 else 0.0)
            span = np.arange(int((guess - reach) * 16), int((guess + reach) * 16) + 1)
            v = g[span % (16 * N)]
            i, q = int(np.argmax(v)), 0.0
            if 0 < i < len(v) - 1:
                q = .5 * (v[i - 1] - v[i + 1]) / (v[i - 1] - 2 * v[i] + v[i + 1])
            move[s] = (span[i] + q) / 16
        return move

    def check(self, llr):
        """Decode; returns blocks valid, payload, validity by block and the bits as re-encoded."""
        payload, valid = np.zeros(self.bytes, np.uint8), np.zeros(self.blocks, np.uint8)
        info, again = np.zeros(self.info, np.uint8), np.zeros(self.cap, np.uint8)
        ok = lib().tr_decode(C.byref(self.cfg), self.scrambler, _p(llr), _p(payload), _p(valid), _p(info), _p(again))
        return ok, payload.reshape(-1, 256), valid, again

    def soften(self, llr):
        """Every coded bit's log-likelihood ratio given all the others."""
        out = np.zeros(self.cap)
        lib().tr_soft(C.byref(self.cfg), _p(llr), _p(out))
        return out


class Room:
    """The channel in every symbol, as a Gaussian guess to be corrected by what was heard.

    Taps have powers taken from the training symbols. `fixed` ones never change. `moving` ones are
    sound from all directions at a microphone travelling at v: the channel at frequency f, t seconds
    apart, then has correlation sinc(2 f v t / c). The channel is a linear function of independent
    unit normals u, and the most likely u is found by conjugate gradients."""

    def __init__(self, frame, fixed, moving):
        cfg = frame.cfg
        self.lo, self.n, self.N, self.S = frame.lo, frame.n, cfg.nfft, cfg.n_sym + 2
        self.fixed, self.moving = np.sqrt(fixed).astype(np.float32), np.sqrt(moving).astype(np.float32)
        self.lag = np.abs(np.subtract.outer(np.arange(self.S), np.arange(self.S))) * (cfg.nfft + cfg.cp) / cfg.sr
        groups = -(-self.n // GROUP)
        self.hz = (self.lo + np.minimum(np.arange(groups) * GROUP + GROUP // 2, self.n - 1)) * cfg.sr / cfg.nfft
        self.roots = {}

    def _root(self, v):
        if v not in self.roots:
            K = np.sinc(2 * self.hz[:, None, None] * v * self.lag / SOUND)
            self.roots[v] = np.linalg.cholesky(K + 1e-6 * np.eye(self.S)).astype(np.float32)
        return self.roots[v]

    def _groups(self, a):
        pad = np.zeros((self.S, len(self.hz) * GROUP), a.dtype)
        pad[:, :self.n] = a
        return pad.reshape(self.S, -1, GROUP).transpose(1, 0, 2)

    def _mix(self, R, a):
        g = self._groups(a)
        out = np.empty_like(g)
        out.real, out.imag = R @ g.real, R @ g.imag
        return out.transpose(1, 0, 2).reshape(self.S, -1)[:, :self.n]

    def _to_bins(self, h):
        return rfft(h, self.N, axis=-1)[..., self.lo:self.lo + self.n]

    def _to_taps(self, v):
        full = np.zeros(v.shape[:-1] + (self.N // 2 + 1,), v.dtype)
        full[..., self.lo:self.lo + self.n] = v
        return irfft(full, self.N, axis=-1) * (self.N / 2)

    def channel(self, v, u):
        """u: (symbols + 1) rows of unit normals, the first for the fixed taps."""
        return self._mix(self._root(v), self._to_bins(self.moving * u[1:])) + self._to_bins(self.fixed * u[0])

    def solve(self, v, seen, weight, start=None):
        """Most likely channel, and its u, given it was `seen` with these weights (1 / variance; 0: not
        seen). Starting from the last answer to a similar question saves most of the work."""
        R, w = self._root(v), weight.astype(np.float32)

        def back(r):
            return np.concatenate([2 * self.fixed * self._to_taps(r.sum(0))[None],
                                   2 * self.moving * self._to_taps(self._mix(R.transpose(0, 2, 1), r))]).astype(np.float32)

        # Preconditioner: the exact answer if the bins seen were evenly spread, which couples each
        # tap only to itself in other symbols, and fixed taps were apart from moving ones.
        W = self._groups(w).sum(-1)
        lam, V = np.linalg.eigh(2 * np.einsum("bsi,bs,bsj->ij", R, W, R, optimize=True))
        V = V.astype(np.float32)
        gain = (1 / (1 + self.moving ** 2 * np.maximum(lam, 0)[:, None])).astype(np.float32)
        gain0 = (1 / (1 + 2 * self.fixed ** 2 * float(w.sum()))).astype(np.float32)

        def pre(r):
            return np.concatenate([(gain0 * r[0])[None], V @ (gain * (V.T @ r[1:]))])

        r = back(w * seen)
        u, y = np.zeros_like(r), pre(r)
        first = float((r * y).sum())
        if start is not None:
            u = start.copy()
            r = r - u - back(w * self.channel(v, u))
            y = pre(r)
        d, rho = y.copy(), float((r * y).sum())
        for _ in range(ITERATIONS):
            a = d + back(w * self.channel(v, d))
            step = rho / float((d * a).sum())
            u += step * d
            r = r - step * a
            y = pre(r)
            new = float((r * y).sum())
            if new < 1e-4 * first:
                break
            d = y + new / rho * d
            rho = new
        return self.channel(v, u), u


def decode(cfg, capture, rounds=24, log=None):
    """Returns blocks valid, payload (blocks, 256) and validity by block."""
    f = capture if isinstance(capture, Steady) else Steady(cfg, capture)
    if not f.ok:
        return 0, None, None
    bits, D = cfg.bits, f.data
    S, n = f.Y.shape
    x, spread = f.sent.copy(), np.where(f.sent != 0, 0.0, 1.0)  # each point's mean and variance
    pilot = np.zeros((S, n), bool)
    pilot[2:, f.pilots] = True

    # Tap powers from the training symbols, less a floor of noise read where there is least.
    spectrum = np.zeros((2, cfg.nfft // 2 + 1), complex)
    spectrum[:, f.lo:f.lo + n] = f.Y[:2] * f.sent[:2].conj()
    power = (irfft(spectrum, cfg.nfft) ** 2).mean(0)
    floor = np.sort(_box(power, 257))[len(power) // 20]
    power = np.maximum(_box(power, 13) - floor, 0)
    power += 1e-6 * power.max()
    room = Room(f, np.where(f.near, STILL * power, 0), np.where(f.near, (1 - STILL) * power, power))

    level = (np.abs(f.Y[:2]) ** 2).mean()
    gain = np.tile(_box(np.abs(f.Y[:2]) ** 2, 33).mean(0), (S, 1))
    rng = np.random.default_rng(1)

    def fit(v, heard, noise, use=True, start=None):
        a2 = np.abs(x) ** 2
        ok = (a2 > 1e-3) & use
        a2 = np.maximum(a2, 1e-3)
        return room.solve(v, np.where(ok, heard * x.conj() / a2, 0), np.where(ok, a2 / (noise + gain * spread), 0),
                          start)

    # Speed and noise: whichever best predicts a fifth of the pilots from the rest. This only ranks
    # them. It is no measure of the error between pilots, which can be far larger.
    held = pilot & (rng.random((S, n)) < .2)

    def unseen(v, noise, hide):
        return (np.abs(f.Y - fit(v, f.Y, noise, ~hide)[0] * x) ** 2)[hide].mean()

    v, share = min(((v, q) for q in NOISES for v in SPEEDS[::2]), key=lambda o: unseen(o[0], o[1] * level, held))
    noise = np.full((S, n), share * level)

    known, value = np.zeros(f.cap, bool), np.zeros(f.cap, np.uint8)
    got, out = np.zeros(f.blocks, np.uint8), np.zeros((f.blocks, 256), np.uint8)
    # One made-up channel and noise, used throughout to see how far off an estimate lands.
    normal = rng.normal(size=(S + 1, cfg.nfft)).astype(np.float32)
    hiss = (rng.normal(size=(S, n)) + 1j * rng.normal(size=(S, n))) * np.sqrt(.5)
    ours = theirs = None
    doubt = [np.inf]
    for r in range(rounds):
        if r in (1, 3, 7, 13):  # choose the speed again, now that data bins can be predicted too
            hide = (spread < .1) & (rng.random((S, n)) < .15)
            hide[:2] = False
            i, score = SPEEDS.index(v), {}
            while True:
                near = [j for j in (i - 1, i, i + 1) if 0 <= j < len(SPEEDS)]
                score |= {j: unseen(SPEEDS[j], noise, hide) for j in near if j not in score}
                best = min(near, key=score.get)
                if best == i:
                    break
                i = best
            v = SPEEDS[i]
        for _ in range(3 if r == 0 else 1):
            H, ours = fit(v, f.Y, noise, start=ours)
            # The error to expect: hear the made-up channel the same way, and estimate it the same way.
            G = room.channel(v, normal)
            heard = G * x + hiss * np.sqrt(noise + gain * spread)
            guess, theirs = fit(v, heard, noise, start=theirs)
            miss = np.abs(guess - G) ** 2
            miss = .5 * _box(miss, 129) + .5 * _box(miss.mean(0), 129) * miss.mean(1)[:, None] / miss.mean()
            # Scale the noise by what is left at the pilots over what this model says should be: first
            # symbol by symbol, so that a click in one says nothing about the others, then by frequency.
            left = (np.abs(f.Y - H * x) ** 2)[2:, f.pilots]
            due = (np.abs(heard - guess * x) ** 2)[2:, f.pilots]
            by_symbol = np.clip(left.mean(1) / due.mean(1), .1, 100)
            left, due = left / (by_symbol * due.mean(1))[:, None], due / due.mean(1)[:, None]
            by_bin = np.interp(np.arange(n), f.pilots, np.clip(_box(left.mean(0), 31) / _box(due.mean(0), 31), .1, 10))
            noise = noise * np.outer(np.r_[1, 1, by_symbol], by_bin)
            noise = np.maximum(noise, 1e-6 * level)
        strength = np.abs(H[2:, D]) ** 2 + 1e-15
        llr = _demap(f.Y[2:, D] * H[2:, D].conj() / strength, (noise + miss)[2:, D] / strength, bits).reshape(-1)
        llr = np.ascontiguousarray(np.where(known, np.where(value == 0, 60., -60.), llr))
        ok, payload, valid, again = f.check(llr)
        new = (valid == 1) & (got == 0)
        out[new] = payload[new]
        got |= valid
        if log is not None:
            log.append(dict(round=r, ok=ok, speed=v, H=H, error=noise + miss))
        if got.all():
            break
        fresh = (f.owner >= 0) & (valid[np.maximum(f.owner, 0)] == 1)  # bits that a valid block fixes
        value = np.where(fresh, again, value)
        known |= fresh
        sure = np.where(known, np.where(value == 0, 60., -60.), f.soften(llr))
        x[2:, D], spread[2:, D] = _expect(sure.reshape(cfg.n_sym, len(D), bits), bits)
        gain = _box(np.abs(H) ** 2, 9)
        doubt.append(spread[2:, D].mean())
        if r > 8 and doubt[-1] > .995 * doubt[-4]:
            break  # no longer getting surer
    return int(got.sum()), out, got


class Report(C.Structure):
    _fields_ = [("found", C.c_int), ("rounds", C.c_int), ("solves", C.c_int), ("shipped", C.c_int), ("starts", C.c_int),
                ("speed", C.c_double), ("ppm", C.c_double)]


def decode_in_c(cfg, capture, scrambler=1):
    """The same receiver in moving.c, which also starts from the blocks the shipped receiver verified and,
    when some are missing at the end, starts again from other speeds.

    Returns blocks valid, payload (blocks, 256), validity by block and a Report."""
    size = (C.c_int * 7)()
    if lib().tr_geometry(C.byref(cfg), size) != 0:
        raise ValueError("unsupported frame")
    blocks, payload_bytes = size[5], size[6]
    payload, valid, report = np.zeros(payload_bytes, np.uint8), np.zeros(blocks, np.uint8), Report()
    x = np.ascontiguousarray(capture, np.float32)
    ok = lib().mv_decode(C.byref(cfg), C.c_uint32(scrambler), _p(x), C.c_size_t(len(x)), _p(payload), _p(valid),
                         C.byref(report))
    if ok < 0:
        raise ValueError("unsupported frame, or out of memory")
    return ok, payload.reshape(blocks, -1), valid.astype(bool), report
