"""Random box-shaped rooms with a receiver that may move, and noise that is not only white.

Early reflections come from the image-source method: mirror copies of the speaker, each with its
own changing distance to the microphone. Later ones are too many to track, so they are random
arrivals with the energy and decay that a diffuse sound field has in a room of that size, each
from its own random direction. Both follow the microphone, so movement changes every echo at its
own rate, as it would in a room.

SIMULATED, and not a model of any particular room: walls absorb all frequencies equally, the
speaker has one directivity figure for the whole band. By default speaker and microphone treat all
frequencies alike, and nothing distorts; `devices` applies a measured pair's response, and
`speaker_error_db` adds sound the speaker makes that was not in the signal.
"""
import json
from dataclasses import asdict, dataclass, replace
from functools import lru_cache
from pathlib import Path

import numpy as np
from scipy.signal import fftconvolve, istft, stft

from channel import LEAD, SPEED, SR, TAIL, resample

EARLY = 0.025          # seconds of reflections taken from the image sources
TAIL_RATE = 4000       # later arrivals per second
STEP = 0.0004          # metres the microphone may move between impulse responses
ARC = 0.3              # metres: radius of the `arc` movement
# A phone held at a viewfinder by ten people: Chugunov et al., arXiv 2111.13738, and its supplement, table 1.
# In-plane, by length of recording (s): median furthest distance (mm), and the share over 5 mm and over 3 mm.
HELD_MEASURED = {2.0: (5.75, 0.59, 0.84), 1.0: (4.02, 0.37, 0.66), 0.5: (2.62, 0.18, 0.43), 0.25: (1.50, 0.06, 0.19)}
# These reproduce it: root-mean-square speed (m/s), seconds over which the direction is gradually forgotten, and the
# spread between people (standard deviation of the log of their speed), kept between SPREAD_ENDS deviations.
HELD_SPEED, HELD_MEMORY, HELD_SPREAD, SPREAD_ENDS = 0.0165, 0.04, 0.8, (-2.0, 1.0)
TAPS, PHASES = 48, 512
PHONE = 0.14           # metres between the two microphones, about a phone's length
BAND = (2000.0, 20000.0)  # Hz: where signal and noise power are compared
# Speaker and microphone together, from sweeps with the phone against the laptop in one session (2026-06-11).
DEVICES = {name: f"{name}_palmrest_stand_fan.json" for name in ("mac2pixel", "pixel2mac")}
PHONES = Path(__file__).with_name("phones.json")
PHONES_APART = json.loads(PHONES.read_text())["metres"]
SOUNDINGS = Path(__file__).resolve().parents[1] / "hw20k/data/freqresp"
SOURCE_SEED = 1 << 32  # added to a room's seed for the speaker's own movement
NOISES = ("white", "pink", "babble", "clicks", "fan")


@dataclass(frozen=True)
class Room:
    size: tuple            # metres
    rt60: float            # seconds
    source: tuple
    mic: tuple             # where the microphone is as the frame starts
    motion: str = "still"  # still, line, arc (steady speed on a 30 cm circle), hand (smooth wandering) or held
    speed: float = 0.0     # m/s root mean square for `hand`, and for `held` before each person's own factor
    directivity_db: float = 0.0  # how much weaker the speaker drives the reflections than the direct sound
    blocked_db: float = 0.0      # loss on the direct sound from something in the way
    noise: str = "white"
    snr_db: float = 30.0
    ppm: float = 0.0
    seed: int = 0
    devices: str = "flat"  # or a key of DEVICES
    mics: int = 1          # 2 adds one PHONE away in a random direction, moving with the first
    speaker_error_db: float | None = None  # how far below the signal the speaker's own error is
    both: bool = False     # the speaker moves too, the same way as the microphone but on a path of its own

    def still(self):
        return replace(self, motion="still", speed=0.0)

    def describe(self):
        return asdict(self)


def _rng(room, purpose):
    return np.random.default_rng([purpose, room.seed])


def source_track(room, t):
    """The same for the speaker, which moves only if both do."""
    if not room.both:
        return np.zeros((len(t), 3))
    return track(replace(room, seed=room.seed + SOURCE_SEED, source=room.mic, mic=room.source), t)


def track(room, t):
    """Microphone displacement from its start, metres, shape (len(t), 3)."""
    t = np.asarray(t, float)
    rng = _rng(room, 31)
    if room.motion == "still" or room.speed == 0:
        return np.zeros((len(t), 3))
    if room.motion == "line":
        way = rng.normal(size=3)
        return room.speed * np.outer(np.maximum(t, 0.0), way / np.linalg.norm(way))
    if room.motion == "arc":  # starts by turning around a point 30 cm towards the middle, so stays inside
        inward = np.array(room.size[:2]) / 2 - np.array(room.mic[:2])
        begin = np.arctan2(*(-inward)[::-1])
        turn = begin + rng.choice((-1.0, 1.0)) * room.speed / ARC * np.maximum(t, 0.0)
        return ARC * np.stack([np.cos(turn) - np.cos(begin), np.sin(turn) - np.sin(begin), 0 * t], axis=1)
    speed = room.speed
    if room.motion == "held":
        people = _rng(room, 36).normal(size=100)
        speed *= np.exp(HELD_SPREAD * people[(people > SPREAD_ENDS[0]) & (people < SPREAD_ENDS[1])][0])
        # Drawn from the spectrum of a velocity that is forgotten exponentially, up to 12 Hz
        corner = 1 / (2 * np.pi * HELD_MEMORY)
        hz = corner * np.tan(rng.uniform(0, np.arctan(12 / corner), (64, 3)))
    elif room.motion == "hand":
        hz = rng.uniform(0.2, 3.0, (8, 3))  # smooth wandering, slower than about three cycles a second
    else:
        raise ValueError(room.motion)
    phase = rng.uniform(0, 2 * np.pi, hz.shape)
    weight = speed * np.sqrt(2.0 / hz.size)  # each sinusoid's peak speed
    w = 2 * np.pi * hz
    swing = np.sin(w * np.maximum(t, 0.0)[:, None, None] + phase) - np.sin(phase)
    return np.sum(weight / w * swing, axis=1)


def _images(room):
    """Positions and gains of the image sources whose sound arrives within EARLY of the direct, and the signs with
    which each follows the speaker's movement along the three axes."""
    size, src, mic = (np.array(v, float) for v in (room.size, room.source, room.mic))
    volume, area = np.prod(size), 2 * (size[0] * size[1] + size[1] * size[2] + size[0] * size[2])
    keep = np.exp(-24 * np.log(10) * volume / (SPEED * area * room.rt60))  # Eyring: energy kept per bounce
    direct = np.linalg.norm(src - mic)
    reach = direct + EARLY * SPEED
    span = [np.arange(-n, n + 1) for n in np.ceil(reach / (2 * size)).astype(int) + 1]
    grid = np.stack(np.meshgrid(*span, indexing="ij"), -1).reshape(-1, 3)
    spots, gains, mirror = [], [], []
    for flip in np.ndindex(2, 2, 2):
        flip = np.array(flip)
        where = 2 * grid * size + np.where(flip, -src, src)
        bounces = np.abs(2 * grid - flip).sum(axis=1)
        distance = np.linalg.norm(where - mic, axis=1)
        near = distance < reach
        gain = keep ** (bounces[near] / 2) / distance[near]
        first = bounces[near] == 0
        gain[first] *= 10 ** (-room.blocked_db / 20)
        gain[~first] *= 10 ** (-room.directivity_db / 20)
        spots.append(where[near])
        mirror.append(np.broadcast_to(np.where(flip, -1.0, 1.0), where[near].shape))
        gains.append(gain)
    return np.concatenate(spots), np.concatenate(gains), np.concatenate(mirror), reach


def _late(room, reach):
    """Delays (seconds), directions and gains of the arrivals after the image sources end."""
    rng = _rng(room, 32)
    start, stop = reach / SPEED, reach / SPEED + 0.75 * room.rt60  # down 45 dB
    count = max(1, int(TAIL_RATE * (stop - start)))
    delay = rng.uniform(start, stop, count)
    energy = 4 * np.pi * SPEED / np.prod(room.size) * np.exp(-6 * np.log(10) * delay / room.rt60)
    gain = rng.choice((-1.0, 1.0), count) * np.sqrt(energy / TAIL_RATE) * 10 ** (-room.directivity_db / 20)
    way = rng.normal(size=(count, 3))
    return delay, way / np.linalg.norm(way, axis=1)[:, None], gain


def _fractional():
    shift = np.arange(PHASES + 1)[:, None] / PHASES
    x = np.arange(TAPS)[None, :] - (TAPS // 2 - 1) - shift
    return np.sinc(x) * np.i0(9.0 * np.sqrt(np.maximum(0, 1 - (x / (TAPS / 2)) ** 2))) / np.i0(9.0)


_TABLE = _fractional()


@lru_cache
def device_filter(name, taps=1024):
    """Minimum-phase filter with the pair's measured strength, averaged over 1 kHz.

    The averaging removes most of the room's own ripple, and any narrow notch of the devices with it.
    The measured phase is not used, because it holds the room and the flight time.
    """
    sounding = json.loads((SOUNDINGS / DEVICES[name]).read_text())
    f, power = np.array(sounding["freqs_hz"]), 10 ** (np.array(sounding["H_mag_db"]) / 10)
    running = np.concatenate([[0.0], np.cumsum(power)])
    low, high = np.searchsorted(f, f - 500), np.searchsorted(f, f + 500)
    return _minimum_phase(f, (running[high] - running[low]) / (high - low), taps)


@lru_cache
def phone_filters(path, taps=1024):
    """The same for a path of phones.json, a filter for each microphone. They keep how loud it was."""
    phones = json.loads(PHONES.read_text())
    f = 1000 * np.array(phones["bands_khz"])
    fine = np.arange(f[0], f[-1], 25.0)
    return [_minimum_phase(fine, 10 ** ((np.interp(fine, f, mic["db"]) + mic["loudness_db"]) / 10), taps)
            for mic in phones[path]]


def phone_loudness(path):
    """How loud each microphone of a path of phones.json heard it, in dB."""
    return np.array([mic["loudness_db"] for mic in json.loads(PHONES.read_text())[path]])


def _minimum_phase(f, power, taps):
    size = 1 << 16
    smooth = np.interp(np.fft.rfftfreq(size, 1 / SR), f, power)
    cepstrum = np.fft.irfft(0.5 * np.log(np.maximum(smooth, smooth.max() * 1e-9)), size)
    cepstrum[1:size // 2] *= 2
    cepstrum[size // 2 + 1:] = 0
    return np.fft.irfft(np.exp(np.fft.rfft(cepstrum)), size)[:taps]


class Response:
    """The room's impulse response with the microphone displaced by any small amount."""

    def __init__(self, room):
        self.room = room
        self.spots, self.gains, self.mirror, reach = _images(room)
        self.reach = np.linalg.norm(self.spots - np.array(room.mic), axis=1)
        self.late, self.ways, self.late_gains = _late(room, reach)
        leave = _rng(room, 38).normal(size=self.ways.shape)
        self.leaves = leave / np.linalg.norm(leave, axis=1)[:, None]  # directions late arrivals leave the speaker in
        self.length = int(np.ceil((self.late.max() + 0.02) * SR)) + 2 * TAPS

    def arrivals(self, offset, source=(0.0, 0.0, 0.0)):
        """Delays in samples and gains, with the microphone displaced by `offset` and the speaker by `source`."""
        source = np.asarray(source)
        distance = np.linalg.norm(self.spots + self.mirror * source - (np.array(self.room.mic) + offset), axis=1)
        delay = np.concatenate([distance / SPEED, self.late - (self.ways @ offset + self.leaves @ source) / SPEED])
        return delay * SR, np.concatenate([self.gains * self.reach / distance, self.late_gains])

    def at(self, offset, source=(0.0, 0.0, 0.0)):
        delay, gain = self.arrivals(offset, source)
        whole = np.floor(delay).astype(int)
        phase = np.rint((delay - whole) * PHASES).astype(int)
        where = whole[:, None] + np.arange(TAPS)[None, :]  # TAPS // 2 - 1 samples late; render() allows for it
        return np.bincount(where.ravel(), (gain[:, None] * _TABLE[phase]).ravel(), minlength=self.length)[:self.length]


def noise(kind, n, rng):
    """Noise with unit power in BAND."""
    if kind == "clicks":  # short decaying bursts, about six a second, over a quiet white floor
        x = 0.05 * rng.normal(size=n)
        for at in rng.integers(0, n, rng.poisson(6 * n / SR)):
            m = min(n - at, 480)
            x[at:at + m] += rng.exponential() * rng.normal(size=m) * np.exp(-np.arange(m) / 96)
    else:
        spectrum = np.fft.rfft(rng.normal(size=n))
        f = np.maximum(np.fft.rfftfreq(n, 1 / SR), 20.0)
        shape = {"white": np.ones_like(f), "pink": f ** -0.5, "babble": 1 / (1 + (f / 1000) ** 2),
                 "fan": f ** -1.0}[kind]
        x = np.fft.irfft(spectrum * shape, n)
        if kind == "babble":  # speech-like: loudness changing a few times a second
            knots = np.arange(0, n + SR // 4, SR // 4)
            slow = np.interp(np.arange(n), knots, np.exp(0.8 * rng.normal(size=len(knots))))
            x = x * slow
    return x / np.sqrt(band_power(x))


def speaker_error(wave, below_db, rng):
    """What a speaker adds: sound with the signal's strength in each 10 ms and at each frequency, `below_db`
    weaker in all and unrelated to it. A stand-in for whatever a real speaker does, not a model of a cause."""
    _, _, parts = stft(wave, SR, nperseg=SR // 100)
    parts = np.abs(parts) * np.exp(2j * np.pi * rng.random(parts.shape))
    error = istft(parts, SR, nperseg=SR // 100)[1][:len(wave)]
    return error * np.sqrt(np.sum(np.square(wave, dtype=float)) / np.sum(error ** 2)) * 10 ** (-below_db / 20)


def band_power(x):
    spectrum = np.abs(np.fft.rfft(x)) ** 2
    f = np.fft.rfftfreq(len(x), 1 / SR)
    return 2 * spectrum[(f >= BAND[0]) & (f <= BAND[1])].sum() / len(x) ** 2


def render(wave, room, response=None):
    """The capture, one column per microphone if there are two. Transmission starts at sample LEAD; the
    direct sound follows by its flight time. Both microphones hear the same loudness of separate noise."""
    response = response or Response(room)
    if room.speaker_error_db is not None:
        wave = wave + speaker_error(wave, room.speaker_error_db, _rng(room, 36))
    if room.devices != "flat":
        wave = fftconvolve(np.asarray(wave, float), device_filter(room.devices))[:len(wave)]
    longest, early = response.length, TAPS // 2 - 1
    n = LEAD + len(wave) + longest + TAIL
    padded = np.concatenate([np.zeros(longest + LEAD), np.asarray(wave, float), np.zeros(longest + TAIL + TAPS)])
    way = _rng(room, 34).normal(size=3)
    places = [np.zeros(3), PHONE * way / np.linalg.norm(way)][:room.mics]
    dry = np.stack([_dry(room, response, padded, place, longest + early, n) for place in places], axis=1)
    first = LEAD + int(response.arrivals(places[0])[0].min())
    level = np.sqrt(band_power(dry[first:first + len(wave), 0])) * 10 ** (-room.snr_db / 20)
    for m in range(room.mics):
        dry[:, m] += level * noise(room.noise, n, _rng(room, 33 if m == 0 else 35))
    out = (dry * (0.5 / np.max(np.abs(dry)))).astype(np.float32)
    return out if room.mics > 1 else out[:, 0]


def _dry(room, response, padded, place, start, n):
    """What a microphone displaced by `place` hears, without noise. Sample 0 is `start` into `padded`."""
    dry = np.zeros(n)
    # Knots close enough together that the microphone moves under STEP between them.
    moved = path_length(room, (np.arange(0, n + 1, 48) - LEAD) / SR)
    knots = max(1, int(np.ceil(moved[-1] / STEP)))
    if moved[-1] == 0:
        dry = _filter(padded, response.at(place), start, n)
    else:
        edges = np.unique(np.rint(np.interp(np.linspace(0, moved[-1], knots + 1), moved,
                                            np.arange(len(moved)) * 48.0)).astype(int))
        edges[0], edges[-1] = 0, n
        times = (edges - LEAD) / SR
        spots = zip(edges, track(room, times), source_track(room, times), strict=True)
        for j, (at, spot, source) in enumerate(spots):  # crossfade from each knot to the next
            a = edges[j - 1] if j else at
            b = edges[j + 1] if j + 1 < len(edges) else at
            fade = np.concatenate([(np.arange(a, at) - a) / max(at - a, 1), 1 - (np.arange(at, b) - at) / max(b - at, 1)])
            if b > a:
                dry[a:b] += fade * _filter(padded, response.at(spot + place, source), start + a, b - a)
    if room.ppm:
        dry = resample(dry, room.ppm)
    return dry


def path_length(room, t):
    """Metres both ends have travelled by each of the times `t`."""
    steps = sum(np.linalg.norm(np.diff(way(room, t), axis=0), axis=1) for way in (track, source_track))
    return np.concatenate([[0.0], np.cumsum(steps)])


def _filter(x, h, start, count):
    """Samples start .. start + count of x convolved with h."""
    piece = x[start - len(h) + 1:start + count]
    if count < 64:
        return np.convolve(piece, h, mode="valid")
    size = 1 << int(np.ceil(np.log2(len(piece))))
    return np.fft.irfft(np.fft.rfft(piece, size) * np.fft.rfft(h, size), size)[len(h) - 1:len(h) - 1 + count]


def direct_to_reverberant_db(room, response=None):
    """Direct sound's energy over everything else's."""
    response = response or Response(room)
    delay, gain = response.arrivals(np.zeros(3))
    first = np.argmin(delay)
    return 10 * np.log10(gain[first] ** 2 / (np.sum(gain ** 2) - gain[first] ** 2))
