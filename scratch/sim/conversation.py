"""Two phones holding a conversation in a simulated room: how long from pressing send to confirmed?

Two copies of the live link (cyrinx_link.h) run as they do in the apps. What one plays reaches the other through
a random room from rooms.py, and its own microphone too, much louder. The second phone may be held in a hand
while the first lies still. SIMULATED: a slow case here is a lead, and a fast one is not evidence about a room.

Decoding takes no time and nothing sudden is heard unless `--decode` and `--knocks` say so. Left out: echo
cancelling and loudness-dependent speakers.

  conversation.py run rows.jsonl [--rooms 0 100] [--commit HASH]     one row per room and way of holding
  conversation.py table rows.jsonl                           or rows.jsonl.gz
"""
import argparse
import ctypes as C
import gzip
import hashlib
import json
import os
import tempfile
from concurrent.futures import ProcessPoolExecutor, as_completed
from dataclasses import dataclass, field, replace
from pathlib import Path as File

import numpy as np
from scipy.signal import fftconvolve

import rooms
from channel import SR, oversampled, sample_at
from core import CORE, HERE, Core, at_commit, build
from study import EVIDENCE, room_for

STEP = 960             # samples between services of a link: 20 ms
CHUNK = 9600           # samples of sound worked out at once; must be under PLAYBACK
PLAYBACK = 12000       # samples from hand-over to sound: 0.25 s, between the 0.2 and 0.3 measured on two phones
OWN = 0.12             # metres from a phone's speaker to its own microphone, about a phone's length
LOUDEST = 0.8          # a phone's own sound peaks here in its microphone, and everything else follows from distance
NOISE = 1 << 21        # samples of noise before it repeats, 44 s
KNOCK = (0.03, 3.0)    # seconds a sudden sound lasts: from a tap on the table to a slammed door or a shout
KNOCK_DB = (0.0, 20.0)  # how far above a data frame it starts, between 2 and 20 kHz
MARGIN = 64            # extra samples around a chunk, for interpolation
DATA_SOUND = 1.2       # seconds: only data frames sound this long without a break
LONGEST = 400.0        # seconds a conversation may last; clocks 60 parts per million apart drift 24 ms by then
MFSK, COMPACT, FULL = 2, 4, -6  # as cyrinx_link.h, cyrinx_control.h and cyrinx_base.h number them
CONNECTION, TRANSFER, REJECTED = 4, 5, 6
PATIENCE = 120.0       # seconds after pressing send, or after the second phone starts, when a person gives up
ACTIVE, OUTBOUND, TERMINAL, CONFIRMED = 2, 1, 6, 2
# Pairs of devices whose speakers and microphones were measured. The first is the phone that starts first.
MEASURED = {"mac-pixel": ("mac", "pixel"), "pixel-moto": ("pixel", "moto"), "moto-pixel": ("moto", "pixel")}
SIZES = (600, 2000, 10800)  # bytes; the last is a small picture


class Config(C.Structure):
    _fields_ = ([(n, C.c_uint32) for n in (
        "struct_size", "abi_version", "bearer", "tx_profile_id", "rx_profile_id", "channel_count",
        "control_geometry", "service_id")] + [("random_seed", C.c_uint64)] + [(n, C.c_uint32) for n in (
            "max_message_bytes", "outbound_capacity", "mailbox_capacity", "event_capacity", "command_capacity",
            "connect_attempts")] + [(n, C.c_uint64) for n in (
                "beacon_interval_ticks", "beacon_jitter_ticks", "peer_expiry_ticks", "connect_timeout_ticks",
                "establish_timeout_ticks", "receipt_timeout_ticks", "reassembly_timeout_ticks",
                "turn_guard_ticks", "responder_holdoff_ticks")] + [(n, C.c_uint32) for n in (
                    "self_gate_margin_samples", "lead_in_samples", "gap_samples", "tail_samples")]
                + [("allocator", C.c_void_p), ("second_rx_profile_id", C.c_uint32), ("reserved0", C.c_uint32),
                   ("reserved1", C.c_uint64)])


class Event(C.Structure):
    _fields_ = [("struct_size", C.c_uint32), ("abi_version", C.c_uint32), ("kind", C.c_uint32),
                ("status", C.c_int32)] + [(n, C.c_uint32) for n in (
                    "state", "reason", "outcome", "direction", "role", "peer_wire_id", "local_wire_id",
                    "fragments_total", "fragments_valid", "fragment_mask")] + [(n, C.c_uint64) for n in (
                        "sequence", "tick", "command", "transfer", "connection", "peer", "bytes",
                        "sample_first", "sample_end", "value")] + [("sha256", C.c_uint8 * 32)]


class Snapshot(C.Structure):
    _fields_ = [(n, C.c_uint32) for n in (
        "struct_size", "abi_version", "lifecycle", "connection_state", "role", "local_wire_id", "peer_wire_id",
        "mailbox_count")] + [(n, C.c_uint64) for n in (
            "tick", "captured_samples", "rendered_samples", "frames_received", "control_received",
            "self_frames_gated", "self_frames_by_id", "frames_unparsed", "fragments_damaged", "frames_ignored",
            "events_dropped", "receiver_overflows", "transmissions", "engine_control_rejected",
            "carrier_deferrals", "render_underruns", "transfers_started")] + [
                ("heard_least_cdb", C.c_int32), ("heard_most_cdb", C.c_int32)]


class Phone:
    """One live link and its microphone and speaker, on its own sample clock."""

    def __init__(self, lib, seed, mics=1, **settings):
        self.lib, self.mics, self.events, self.link = lib, mics, [], C.c_void_p()
        config = Config()
        lib.cyrinx_link_config_init(C.byref(config))
        if config.struct_size != C.sizeof(Config) or C.sizeof(Event) != 168 or C.sizeof(Snapshot) != 176:
            raise RuntimeError("cyrinx_link.h changed; update the structures here")
        wanted = dict(bearer=MFSK, control_geometry=COMPACT, tx_profile_id=14, rx_profile_id=12,
                      second_rx_profile_id=14, random_seed=seed, channel_count=mics, max_message_bytes=32768)
        wanted.update(settings)
        for name, value in wanted.items():
            if name not in dict(Config._fields_):
                raise ValueError(name)
            setattr(config, name, value)
        self._check(lib.cyrinx_link_create(C.byref(config), C.byref(self.link)), "create")

    def _check(self, status, what):
        if status != 0:
            raise RuntimeError(f"{what}: status {status}")

    def start(self):
        self._check(self.lib.cyrinx_link_start(self.link, None), "start")

    def send(self, message):
        command = C.c_uint64()
        self._check(self.lib.cyrinx_link_send(self.link, message, C.c_size_t(len(message)), 0, C.byref(command)),
                    "send")
        return command.value

    def render(self, out):
        self._check(self.lib.cyrinx_link_render(self.link, _p(out), C.c_size_t(len(out))), "render")

    def hear(self, sound, busy=False):
        """Push one step of sound, a column per microphone, do what is due, and return the new events. A `busy`
        phone is still decoding: it records, and does nothing else."""
        sound = np.ascontiguousarray(sound, np.float32)
        status = self.lib.cyrinx_link_push_capture(self.link, _p(sound), C.c_size_t(len(sound)))
        if status != FULL:  # after too long without service, sound is lost, and counted in receiver_overflows
            self._check(status, "capture")
        if busy:
            return []
        self._check(self.lib.cyrinx_link_service(self.link), "service")
        events = []
        while True:
            event = Event(struct_size=C.sizeof(Event), abi_version=1)
            if self.lib.cyrinx_link_poll_event(self.link, C.byref(event)) != 0:
                self.events += events
                return events
            events.append(event)

    def claim(self, transfer):
        out, size = (C.c_uint8 * 65536)(), C.c_size_t()
        self._check(self.lib.cyrinx_link_claim(self.link, C.c_uint64(transfer), out, C.c_size_t(len(out)),
                                               C.byref(size)), "claim")
        return bytes(out[:size.value])

    def counts(self):
        shot = Snapshot(struct_size=C.sizeof(Snapshot), abi_version=1)
        self._check(self.lib.cyrinx_link_snapshot(self.link, C.byref(shot)), "snapshot")
        return {n: getattr(shot, n) for n, _ in Snapshot._fields_[8:-1]}

    def close(self):
        self.lib.cyrinx_link_destroy(self.link)
        self.link = C.c_void_p()


def _p(a):
    return a.ctypes.data_as(C.c_void_p)


class Path:
    """Sound on its way from a speaker to one microphone, worked out a stretch at a time."""

    def __init__(self, room, place=(0.0, 0.0, 0.0), back=False):
        """To the microphone `place` metres from the second phone's first or, if `back`, from the first phone's.
        Sound takes the same way back, so one response serves both directions."""
        self.room, self.response = room, rooms.Response(room)
        self.places = (np.zeros(3), np.array(place)) if back else (np.array(place), np.zeros(3))
        self.length = self.response.length
        self.still = None
        if room.motion == "still":
            self.still = self.response.at(*self.places)

    def heard(self, played, start, count):
        """Samples start .. start + count at the microphone; sample 0 of `played` left the speaker at time 0."""
        first = start + rooms.TAPS // 2 - 1  # Response.at is that many samples late
        window = _span(played, first - self.length + 1, first + count)
        if not window.any():
            return np.zeros(count)
        if self.still is not None:
            return rooms._filter(window, self.still, self.length - 1, count)
        moved = rooms.path_length(self.room, (start + np.arange(0, count + 1, 48)) / SR)
        knots = max(1, int(np.ceil(moved[-1] / rooms.STEP)))
        edges = np.unique(np.rint(np.interp(np.linspace(0, moved[-1], knots + 1), moved,
                                            np.arange(len(moved)) * 48.0)).astype(int))
        edges[0], edges[-1] = 0, count
        out = np.zeros(count)
        times = (start + edges) / SR
        spots = zip(edges, rooms.track(self.room, times), rooms.source_track(self.room, times), strict=True)
        for j, (at, spot, source) in enumerate(spots):  # crossfade between knots, as rooms does
            a, b = edges[max(j - 1, 0)], edges[min(j + 1, len(edges) - 1)]
            fade = np.concatenate([(np.arange(a, at) - a) / max(at - a, 1),
                                   1 - (np.arange(at, b) - at) / max(b - at, 1)])
            h = self.response.at(spot + self.places[0], source + self.places[1])
            out[a:b] += fade * rooms._filter(window, h, self.length - 1 + a, b - a)
        return out


def _span(x, a, b):
    """x[a:b] with silence before its start."""
    return x[a:b] if a >= 0 else np.concatenate([np.zeros(-a), x[:max(b, 0)]])


class Air:
    """Everything between two phones. The second one's clock runs fast by room.ppm, and it is the one that moves."""

    def __init__(self, room, reference, seconds, knocks=0.0, devices=None):
        """`devices` is a key of MEASURED: what was measured between the two then colours each one's sound."""
        self.room, self.position = room, 0
        self.played = np.zeros((2, int(seconds * SR) + 2 * CHUNK))
        # What reaches the air, for each microphone it goes to: the other phone's, then the phone's own
        self.sent, self.own_sound = ([[sound] * room.mics for sound in self.played] for _ in range(2))
        self.filtered = []  # (whose sound, filter, where the result goes)
        way = rooms._rng(room, 34).normal(size=3)
        self.places = [np.zeros(3), rooms.PHONE * way / np.linalg.norm(way)][:room.mics]
        self.between = [[Path(room, place, back) for place in self.places] for back in (True, False)]
        down = np.array([0.0, 0.0, OWN])
        self.own, self.voices = [], [[None] * room.mics] * 2  # filters for a phone's own sound
        for spot in (room.source, room.mic):
            speaker = np.array(spot) - down if spot[2] > 2 * OWN else np.array(spot) + down
            near = replace(room, source=tuple(speaker), mic=tuple(spot), motion="still", blocked_db=0.0)
            self.own.append([Path(near, place) for place in self.places])
        # What a data frame sounds like at the other phone sets the noise, and at the phone itself the scale.
        still = replace(room, motion="still", ppm=0.0)
        path = Path(still)
        first = int(self.between[1][0].response.arrivals(np.zeros(3))[0].min())
        self.single = [False, False]  # phones with one microphone, which they deliver twice if two are asked for
        if devices:
            self._colour(reference, *MEASURED[devices])
        loud = []  # at the second phone, then at the first; the same without devices, as the room is
        for end in (0, 1) if devices else (0,):
            sound = fftconvolve(reference, self.pairs[end])[:len(reference)] if devices else reference
            loud.append(np.sqrt(rooms.band_power(path.heard(sound, 0, len(reference))[first:])))
        loud = [loud[-1], loud[0]]  # by the phone that hears it
        level = [at * 10 ** (-room.snr_db / 20) for at in loud]
        self.knocks = _knocks(room, loud, seconds, knocks) if knocks else []
        self.scale = [LOUDEST / max(np.max(np.abs(path.heard(
            fftconvolve(reference, tone)[:len(reference)] if tone is not None else reference, 0, len(reference))))
            for path, tone in zip(own, tones, strict=True)) for own, tones in zip(self.own, self.voices, strict=True)]
        self.noise = [np.stack([level[end] * rooms.noise(room.noise, NOISE, _noise_rng(room, end, mic))
                                for mic in range(room.mics)], axis=1) for end in (0, 1)]
        for end in (0, 1):
            if self.single[end]:
                for sound in (self.noise[end], *(sounds[end] for _, sounds in self.knocks)):
                    sound[:] = sound[:, :1]

    def _colour(self, reference, *names):
        """Filters for each phone's sound: `pairs` for what the other's first microphone hears. A data frame stays as
        loud there between 2 and 20 kHz as it was without them, and the rest follows as measured."""
        self.pairs = []
        for end, (name, other) in enumerate(zip(names, reversed(names), strict=True)):
            if "mac" in names:  # no levels, and nothing about a device's own microphones, were kept
                far = [rooms.device_filter(f"{name}2{other}")] * self.room.mics
            else:
                far = (rooms.phone_filters(f"{name}2{other}") * 2)[:self.room.mics]
            through = fftconvolve(reference, far[0])[:len(reference)]
            gain = np.sqrt(rooms.band_power(reference) / rooms.band_power(through))
            self.pairs.append(far[0] * gain)
            self.sent[end] = self._through(end, [f * gain for f in far])
            if "mac" not in names:
                self._own_voice(1 - end, f"{other}2{other}", gain * OWN / rooms.PHONES_APART)

    def _own_voice(self, end, path, gain):
        """What a phone hears of itself: as much louder than the other phone as it was, with the distance taken out.
        A microphone that heard more than the first is put nearer to the speaker, so that the echoes stay as loud."""
        louder = rooms.phone_loudness(path) - rooms.phone_loudness(path)[0]
        voices = [f * gain * 10 ** (-more / 20) for f, more in zip(rooms.phone_filters(path), louder, strict=True)]
        if len(voices) < self.room.mics:
            self.single[end], voices = True, voices * 2
            self.between[end], self.own[end] = self.between[end][:1] * 2, self.own[end][:1] * 2
        for mic in range(1, 1 if self.single[end] else self.room.mics):
            near = self.own[end][0].room
            to = np.array(near.mic) - np.array(near.source)
            spot = np.array(near.source) + to * 10 ** (-louder[mic] / 20)
            self.own[end][mic] = Path(replace(near, mic=tuple(map(float, spot))))
        self.voices[end] = voices[:self.room.mics]
        self.own_sound[end] = self._through(end, self.voices[end])

    def _through(self, end, filters):
        """What `played` of a phone becomes in each filter, worked out as it is played."""
        made = []
        for k, f in enumerate(filters):
            same = next((made[j] for j in range(k) if np.array_equal(filters[j], f)), None)
            made.append(np.zeros(self.played.shape[1], np.float32) if same is None else same)
            if same is None:
                self.filtered.append((end, f, made[k]))
        return made

    def next(self):
        """The next CHUNK samples at each phone's microphones."""
        start = self.position
        for end, f, out in self.filtered if start else ():  # nothing was played later than `start` yet
            window = _span(self.played[end], start - CHUNK - len(f) + 1, start)
            out[start - CHUNK:start] = rooms._filter(window, f, len(f) - 1, CHUNK)
        heard = []
        for end in (0, 1):
            rate = 1 + (self.room.ppm if end == 0 else -self.room.ppm) * 1e-6  # the far clock against this one
            at = (start + np.arange(CHUNK)) * rate - PLAYBACK
            a = int(np.floor(at[0])) - MARGIN
            count = int(np.ceil(at[-1])) + MARGIN - a
            if a + count + rooms.TAPS > start:
                raise RuntimeError("the clocks have drifted too far apart for this chunk size")
            column = []
            for mic in range(self.room.mics):
                far = self.between[end][mic].heard(self.sent[1 - end][mic], a, count)
                if self.room.ppm and far.any():
                    far = sample_at(oversampled(far), at - a)
                else:
                    far = far[MARGIN:MARGIN + CHUNK]
                own = self.own[end][mic].heard(self.own_sound[end][mic], start - PLAYBACK, CHUNK)
                column.append(far + own)
            x = np.stack(column, axis=1) + self.noise[end][(start + np.arange(CHUNK)) % NOISE]
            for first, sounds in self.knocks:
                a, b = max(first, start), min(first + len(sounds[end]), start + CHUNK)
                if a < b:
                    x[a - start:b - start] += sounds[end][a - first:b - first]
            heard.append(np.clip(x * self.scale[end], -1, 1).astype(np.float32))
        return heard


class Decoding:
    """When a phone is busy, if every data frame it hears takes it `seconds` to decode. It stops serving
    its link up to EARLY before the frame's last sound arrives, so that the link cannot read the frame before."""

    EARLY = 4 * STEP / SR

    def __init__(self, seconds):
        self.seconds, self.sounding, self.frames, self.until = seconds, 0, [], 0.0

    def busy(self, now, far):
        """In the step that ends at `now`, with `far` what the other phone handed over in the step before."""
        if np.any(far):
            self.sounding += len(far)
        else:
            if self.sounding >= DATA_SOUND * SR and self.seconds:
                # `far` is a step old, and the last sound was in the step before it
                self.frames.append(now + (PLAYBACK - 2 * STEP) / SR)
            self.sounding = 0
        while self.frames and now >= self.frames[0] - self.EARLY:
            self.until = max(self.until, self.frames.pop(0)) + self.seconds
        return now < self.until


def _knocks(room, loud, seconds, every):
    """Sudden sounds at random moments, one in `every` seconds on average: where each starts, and what each phone's
    microphones hear of it. Both phones hear it at once, up to 6 dB louder or softer than one another, and it
    dies away by 40 dB over its length. `loud` is a data frame's strength at each phone."""
    rng = np.random.default_rng([39, room.seed])
    found, at = [], rng.exponential(every)
    while at < seconds:
        n = int(SR * np.exp(rng.uniform(*np.log(KNOCK))))
        kind = ("white", "pink")[rng.integers(2)]
        top = 10 ** (rng.uniform(*KNOCK_DB) / 20)
        fade = 10 ** (-2 * np.arange(n) / n)
        found.append((int(at * SR), [
            np.stack([at_end * top * 10 ** (side / 20) * fade * rooms.noise(kind, n, rng)
                      for _ in range(room.mics)], axis=1)
            for side, at_end in zip(rng.uniform(-3, 3, 2), loud, strict=True)]))
        at += rng.exponential(every)
    return found


def _noise_rng(room, end, mic):
    return np.random.default_rng([37, room.seed, end, mic])


@dataclass
class Message:
    kind: str              # cold, text or long
    sender: int
    size: int
    pressed: float | None = None  # seconds: when the person pressed send
    tries: int = 0
    arrived: float | None = None
    confirmed: float | None = None
    failures: list = field(default_factory=list)  # (outcome, reason) of each try that ended without a receipt
    body: bytes = b""
    command: int | None = None

    def row(self):
        return dict(kind=self.kind, sender=self.sender, size=self.size, pressed=self.pressed, tries=self.tries,
                    arrived=self.arrived, confirmed=self.confirmed, failures=self.failures)


def converse(core, room, seed, texts=8, sizes=SIZES, pause=(3.0, 3.0), settings=None, decode=0.0,
             knocks=0.0, devices=None, script=None, offset=None, heard=None):
    """A cold start with a text each way, `texts` more taken in turns, then one message of each of `sizes` bytes, from
    either phone. After each receipt a time between the two of `pause`, in seconds, passes before the next. The
    second phone starts up to 10 seconds after the first. An application sends as soon as it may, and sends again
    when a message ends without a receipt. The conversation ends when one takes longer than PATIENCE. Decoding a
    data frame takes a phone `decode` seconds. A sudden loud sound comes every `knocks` seconds on average, or
    never if that is 0. The second phone starts `offset` seconds after the first, if given.
    A `script` takes the place of `texts` and `sizes`: a list of (opener, size, rule, seconds), where `opener` says
    whether the phone that opened the connection sends it. By rule "at" it is sent that long after the second phone's
    start, by "arrival" that long after the message before it in the list, or the later text of the cold start,
    arrived, and by "receipt" that long after the message before it from the same phone was confirmed. None is sent
    before the cold start is over.
    What each phone's first microphone hears is added to the list `heard`, if given, a pair of arrays at a time.
    Returns times in seconds from the first phone's start."""
    rng = np.random.default_rng([53, seed])
    reference, _ = core.encode(14, seed)
    air = Air(room, reference, LONGEST, knocks, devices)
    lib = core.lib
    drawn = float(rng.uniform(0, 10))
    offset = drawn if offset is None else offset
    give_up = offset + PATIENCE
    phones = [Phone(lib, int(rng.integers(1, 1 << 62)), room.mics, **(settings or {})) for _ in (0, 1)]
    up, opener, decoding = [None, None], None, [Decoding(decode), Decoding(decode)]
    todo = [Message("cold", end, 40) for end in (0, 1)]
    first = int(rng.integers(2))
    later = [Message("text", (first + k) % 2, 40) for k in range(texts)]
    later += [Message("long", int(rng.integers(2)), size) for size in sizes]
    if script is not None:
        later = []
    waiting, sent = list(script or ()), []
    connected, open_now, done, due, wrong, extra = [None, None], [False, False], [], None, 0, 0
    log = []
    try:
        while (todo or later or waiting) and air.position < min(give_up, LONGEST) * SR:
            chunk = air.next()
            if heard is not None:
                heard.append([x[:, 0] for x in chunk])
            for at, sounds in zip(range(air.position, air.position + CHUNK, STEP), _steps(chunk), strict=True):
                now = (at + STEP) / SR
                busy = [d.busy(now, air.played[1 - end, at - STEP:at]) for end, d in enumerate(decoding)]
                for end, phone in enumerate(phones):
                    if up[end] is None and now >= offset * end:
                        phone.start()
                        up[end] = now
                    out = np.zeros(STEP, np.float32)
                    phone.render(out)
                    air.played[end, at:at + STEP] = out
                    for e in phone.hear(sounds[end], busy[end]):
                        log.append((round(now, 2), end, e.kind, e.state, e.outcome, e.reason, e.direction))
                        if e.kind == CONNECTION:
                            open_now[end] = e.state == ACTIVE
                            if e.state == ACTIVE and connected[end] is None:
                                connected[end] = now
                                if e.role == 1:
                                    opener = end
                        elif e.kind == TRANSFER and e.state == TERMINAL and e.direction != OUTBOUND:
                            if e.outcome != 3:
                                continue
                            body = phone.claim(e.transfer)
                            match = [m for m in todo + done if m.sender != end and m.body and m.body == body]
                            if not match:
                                wrong += 1
                            elif match[0].arrived is None:
                                match[0].arrived = now
                            else:
                                extra += 1
                        elif (e.kind == TRANSFER and e.state == TERMINAL) or e.kind == REJECTED:
                            for m in [m for m in todo if m.sender == end and m.command == e.command]:
                                m.command = None
                                if e.kind == TRANSFER and e.outcome == CONFIRMED:
                                    m.confirmed = now
                                    todo.remove(m)
                                    done.append(m)
                                    due = None if todo else now + float(rng.uniform(*pause))
                                else:
                                    m.failures.append((e.outcome, e.reason, round(now, 2)))
                if due is not None and now >= due and later:
                    todo, due = [later.pop(0)], None
                    todo[0].pressed, give_up = now, now + PATIENCE
                if waiting and not todo:
                    give_up = now + PATIENCE
                while waiting and len(done) >= 2 and _is_due(
                        waiting[0], sent, opener, offset, max(m.arrived for m in done[:2]), now):
                    from_opener, size, *_ = waiting.pop(0)
                    sent.append(Message("text" if size == 40 else "long", opener if from_opener else 1 - opener, size))
                    sent[-1].pressed = now
                    todo.append(sent[-1])
                for m in todo:
                    if m.command is None and open_now[m.sender]:
                        if not m.body:
                            m.body = rng.bytes(m.size)
                        m.pressed = now if m.pressed is None else m.pressed
                        m.command, m.tries = phones[m.sender].send(m.body), m.tries + 1
            air.position += CHUNK
        return dict(started=up, connected=connected, opener=opener, ended=air.position / SR, wrong=wrong, extra=extra,
                    messages=[m.row() for m in done + todo + later], counts=[p.counts() for p in phones]), log
    finally:
        for phone in phones:
            phone.close()


def _is_due(entry, sent, opener, offset, opened, now):
    from_opener, _, rule, seconds = entry
    if rule == "at":
        return now >= offset + seconds
    if rule == "arrival":
        last = sent[-1].arrived if sent else opened
        return last is not None and now >= last + seconds
    own = [m for m in sent if m.sender == (opener if from_opener else 1 - opener)]
    return not own or own[-1].confirmed is not None and now >= own[-1].confirmed + seconds


def _steps(heard):
    return [[x[k:k + STEP] for x in heard] for k in range(0, CHUNK, STEP)]


HOLDS = {"still": ("still", 0.0, 1), "held": ("held", rooms.HELD_SPEED, 1),
         "held, 2 mics": ("held", rooms.HELD_SPEED, 2), "moved 3 cm/s": ("hand", 0.03, 1),
         "moved 10 cm/s": ("hand", 0.1, 1),
         "both held": ("held", rooms.HELD_SPEED, 1)}
CORES = []


def open_core(path):
    CORES[:] = [Core(path)]


def one(job):
    seed, hold, made_by = job
    names = ("sound", "texts", "sizes", "pause", "decode", "knocks", "noise", "devices")
    sound, texts, sizes, pause, decode, knocks, noise, devices = (made_by[k] for k in names)
    motion, speed, mics = HOLDS[hold]
    room = replace(room_for(seed), motion=motion, speed=speed, mics=mics, both=hold.startswith("both"))
    if noise is not None:
        room = replace(room, snr_db=noise)
    settings = {} if sound == 14 else dict(tx_profile_id=sound, rx_profile_id=sound)
    result, _ = converse(CORES[0], room, seed, texts, sizes, pause, settings, decode, knocks,
                         devices or None)
    return dict(evidence_class=EVIDENCE, seed=seed, hold=hold, made_by=made_by, room=room.describe(),
                direct_to_reverberant_db=rooms.direct_to_reverberant_db(room), **result)


def code_version(source):
    """What the rows depend on, as a short hash: the sources of the C core and simulator, and the measured devices."""
    digest = hashlib.sha256()
    for path in [*sorted(p for p in source.rglob("*") if p.suffix in (".c", ".h")),
                 *(HERE / name for name in ("channel.py", "conversation.py", "core.py", "rooms.py", "study.py")),
                 rooms.PHONES, *(rooms.SOUNDINGS / name for name in rooms.DEVICES.values())]:
        digest.update(path.read_bytes())
    return digest.hexdigest()[:16]


def run(args):
    done = set()
    made_by = dict(core=args.commit or "checkout", sound=args.sound, texts=args.texts, sizes=list(args.sizes),
                   pause=list(args.pause), decode=args.decode, knocks=args.knocks, noise=args.noise,
                   devices=args.devices)
    with tempfile.TemporaryDirectory(prefix="cyrinx-conversation-") as folder:
        source = at_commit(args.commit, folder) if args.commit else CORE
        made_by["code"] = code_version(source)
        path = str(build(File(folder) / "core", True, source))
        if args.rows.exists():
            before = [json.loads(line) for line in args.rows.read_text().splitlines()]
            if any(r.get("made_by") != made_by for r in before):
                raise SystemExit(f"{args.rows} was made by other code or settings; use a new file")
            done = {(r["seed"], r["hold"]) for r in before}
        jobs = [(seed, hold, made_by)
                for seed in range(*args.rooms) for hold in args.holds if (seed, hold) not in done]
        with ProcessPoolExecutor(args.workers, initializer=open_core, initargs=(path,)) as pool, \
                args.rows.open("a") as out:
            for result in as_completed([pool.submit(one, job) for job in jobs]):
                out.write(json.dumps(result.result()) + "\n")
                out.flush()


def cold_waits(rows):
    """Seconds from the second phone's start to both receipts, infinite if either never came."""
    return [max(_end(m) for m in r["messages"] if m["kind"] == "cold") - max(r["started"]) for r in rows]


def waits(rows, size, kind="text", side=None):
    """Seconds from send to receipt, infinite if never: a conversation ends at the first message that takes longer
    than PATIENCE, and those it never came to count as failed too. `side` is 'opener', the phone that opened the
    connection, or 'other'."""
    return [_end(m) - (m["pressed"] or 0.0) for r in rows for m in r["messages"]
            if m["kind"] == kind and m["size"] == size
            and (side is None or (side == "opener") == (m["sender"] == r["opener"]))]


def _end(message):
    return np.inf if message["confirmed"] is None else message["confirmed"]


def _line(hold, what, side, wait):
    wait = np.sort(wait)
    at = [wait[max(int(np.ceil(share * len(wait))) - 1, 0)] for share in (0.5, 0.9, 1.0)]
    cells = ["never" if np.isinf(w) else f"{w:.1f}" for w in at]
    return f"| {hold} | {what} | {side} | {' | '.join(cells)} | {np.isfinite(wait).sum()} of {len(wait)} |"


def table(rows):
    lines = ["| Second phone | What | Sent by | Median (s) | 9 in 10 within | Slowest | Confirmed |",
             "| --- " * 7 + "|"]
    for hold in HOLDS:
        group = [r for r in rows if r["hold"] == hold]
        if not group:
            continue
        lines.append(_line(hold, "cold start, a text each way", "both", cold_waits(group)))
        later = {(m["size"], m["kind"]) for r in group for m in r["messages"] if m["kind"] != "cold"}
        for size, kind in sorted(later):
            for side in ("opener", "other"):
                wait = waits(group, size, kind, side)
                if wait:
                    lines.append(_line(hold, f"{size:,} bytes", side, wait))
        failed = {r["seed"]: next(m["size"] for m in r["messages"] if m["confirmed"] is None)
                  for r in group if any(m["confirmed"] is None for m in r["messages"])}
        if failed:
            lines.append(f"| {hold} | rooms that failed, and at how many bytes | | | | | "
                         + ", ".join(f"{seed}: {size:,}" for seed, size in sorted(failed.items())) + " |")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("what", choices=("run", "table"))
    parser.add_argument("rows", type=File)
    parser.add_argument("--rooms", type=int, nargs=2, default=(0, 100), metavar=("FIRST", "END"))
    parser.add_argument("--holds", nargs="+", choices=HOLDS, default=list(HOLDS))
    parser.add_argument("--commit", help="use the C core of this commit, not this checkout's")
    parser.add_argument("--sound", type=int, default=14, help="profile the phones send data frames in")
    parser.add_argument("--texts", type=int, default=8, help="texts after the cold start")
    parser.add_argument("--sizes", type=int, nargs="*", default=SIZES, help="bytes of the longer messages")
    parser.add_argument("--pause", type=float, nargs=2, default=(3.0, 3.0), metavar=("LEAST", "MOST"),
                        help="seconds between a receipt and the next message")
    parser.add_argument("--decode", type=float, default=0.0, help="seconds a phone needs to decode a data frame")
    parser.add_argument("--knocks", type=float, default=0.0,
                        help="seconds between sudden loud sounds on average, 0 for none")
    parser.add_argument("--noise", type=float, metavar="DB",
                        help="how far the steady noise lies below a data frame; without it each room has its own")
    parser.add_argument("--devices", choices=MEASURED,
                        help="send through the measured speakers and microphones of these two; the first starts first")
    parser.add_argument("--workers", type=int, default=os.cpu_count())
    args = parser.parse_args()
    if args.what == "run":
        run(args)
    opener = gzip.open if args.rows.suffix == ".gz" else open
    with opener(args.rows, "rt") as lines:
        print(table([json.loads(line) for line in lines]))


if __name__ == "__main__":
    main()
