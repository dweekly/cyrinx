"""A synthetic acoustic channel: a few paths whose lengths may change, clock offset, noise.

Nothing here is a model of a real room. Each path is a gain, a delay and a rate of change of its
length. Doppler is not added: it follows from a delay that changes while the frame plays.
"""
from dataclasses import asdict, dataclass

import numpy as np

SR = 48000
SPEED = 343.0  # m/s
LEAD = 12000   # samples of noise before the frame
TAIL = 24000   # and after its nominal end
OVERSAMPLE = 8


@dataclass(frozen=True)
class Path:
    delay: float            # samples, when the frame starts
    gain: float = 1.0       # negative reverses polarity
    speed: float = 0.0      # m/s at which the path lengthens
    sway: float = 0.0       # peak speed, m/s, of an added sinusoidal movement
    sway_hz: float = 1.0

    def delay_at(self, t):
        """Delay in samples at `t` seconds after the frame starts."""
        metres = self.speed * t
        if self.sway:
            w = 2 * np.pi * self.sway_hz
            metres = metres + self.sway / w * np.sin(w * t)
        return self.delay + metres / SPEED * SR


@dataclass(frozen=True)
class Channel:
    paths: tuple
    snr_db: float = 30.0    # received frame power over white noise power, whole band
    ppm: float = 0.0        # receiver clock fast by this much
    seed: int = 0

    def still(self):
        """The same channel with every path frozen as the frame starts."""
        return Channel(tuple(Path(p.delay, p.gain) for p in self.paths), self.snr_db, self.ppm, self.seed)

    def describe(self):
        return asdict(self)


def oversampled(wave):
    n = len(wave) + 4096
    n += n % 2
    spectrum = np.fft.rfft(wave, n)
    spectrum[-1] = 0.0
    return np.fft.irfft(spectrum, n * OVERSAMPLE) * OVERSAMPLE


def sample_at(fine, position):
    """`fine` (OVERSAMPLE times the audio rate) at fractional audio-rate positions, by cubic
    Lagrange interpolation; zero outside it."""
    q = position * OVERSAMPLE
    i = np.floor(q).astype(np.int64)
    f = q - i
    inside = (i >= 1) & (i + 2 < len(fine))
    i, f = i[inside], f[inside]
    out = np.zeros(len(position))
    out[inside] = (fine[i - 1] * (-f * (f - 1) * (f - 2) / 6) + fine[i] * ((f + 1) * (f - 1) * (f - 2) / 2)
                   + fine[i + 1] * (-(f + 1) * f * (f - 2) / 2) + fine[i + 2] * ((f + 1) * f * (f - 1) / 6))
    return out


def resample(x, ppm):
    """x as recorded by a clock that runs fast by `ppm`, starting together."""
    return sample_at(oversampled(x), np.arange(len(x)) / (1.0 + ppm * 1e-6))


def render(wave, channel):
    """The capture a receiver would hold. The frame's transmission starts at sample LEAD."""
    longest = max(p.delay for p in channel.paths)
    n = LEAD + len(wave) + int(np.ceil(longest)) + TAIL
    since = (np.arange(n) - LEAD) / (1.0 + channel.ppm * 1e-6)  # transmitter-clock samples
    fine = oversampled(wave)
    out = np.zeros(n)
    for path in channel.paths:
        out += path.gain * sample_at(fine, since - path.delay_at(np.maximum(since, 0.0) / SR))
    first = int(round(min(p.delay for p in channel.paths)))
    power = np.mean(out[LEAD + first:LEAD + first + len(wave)] ** 2)
    if power <= 1e-12 * np.mean(np.square(wave, dtype=float)):
        raise ValueError("the paths cancel: nothing arrives")
    noise = np.random.default_rng([17, channel.seed]).normal(size=n)
    out += noise * np.sqrt(power) * 10 ** (-channel.snr_db / 20)
    return (out * (0.5 / np.max(np.abs(out)))).astype(np.float32)


def arrivals(channel, at=0):
    """Where each path puts the transmission's start, in capture samples, earliest first, judged
    `at` transmitted samples into it: with movement or a clock offset the answer drifts."""
    fast = 1.0 + channel.ppm * 1e-6
    return sorted(LEAD + int(round((at + p.delay_at(at / SR)) * fast - at)) for p in channel.paths)
