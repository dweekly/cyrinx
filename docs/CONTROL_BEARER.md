# Control bearer (C3-12)

## In plain English

Before two devices can exchange data quickly over sound, they need a slow and
sturdy signal to find each other and agree on settings: a short "here I am"
message, acknowledgements, and descriptions of what each device can do. The
C3-11 spike compared two candidate signals in simulation and selected the
Reed-Solomon-coded multi-tone signal (the "MFSK floor") from the Python
research modem, as the stronger of two candidates that both fell short of the
bar set in advance. This document describes the C implementation of that
signal in the shipping C core.

Built so far: the error-correcting code, which lets the receiver repair a few
wrong tone decisions in each group of 15; the transmitter, which turns a
message into audio that matches the Python reference sample for sample; and a
streaming receiver that takes microphone audio in pieces of any size and
reports each message it finds, with the exact sample positions of where it
started and ended. Its answers are the same however the audio is cut into
pieces, which the older chirp-based receiver could not promise. Every check here
is digital, against the Python reference or in simulation; nothing in this
document is an over-the-air result.

A second signal, the **compact frame**, was added in December 2026: the same
messages in one burst of 0.64 s, for when the loud, slow tones are not needed.
Its section below says what it trades for that.

The tone signal is audible: it sweeps and steps through tones between 2 and 15 kHz.
A 16-byte beacon takes 1.13 s at the shortest symbol length and 3.05 s at the
longest.

## Wire format, version 1

`cyrinx/cyrinx_control.h` is the reference; in short:

- **Frame**: a 120 ms linear chirp from 2 to 15 kHz with 8 ms raised-cosine
  ramps, 50 ms of silence, then the symbols. Amplitude 0.6.
- **Symbol**: eight blocks; block b carries one 4-bit value v as tone
  v * 8 + b of 128 tones spaced evenly over 2 to 15 kHz, so each block's
  candidates are spread over the band. The symbol is the sum of its eight
  sines, normalized to its own peak, scaled to 0.6, with 6 ms raised-cosine
  ramps.
- **Body**: `[payload length, u16 LE][payload, zero-padded to the class slot]
  [CRC-32 of the preceding bytes, LE]`, split into nibbles low nibble first,
  coded as RS(15,11) codewords (the last one zero-padded), interleaved
  position-major so consecutive tones come from different codewords, and
  zero-padded to a multiple of eight nibbles.
- **Sample rate**: 48 kHz only.

### Message classes

| Class | Slot | Body | Codewords | Symbols |
|---|---:|---:|---:|---:|
| ACK / control | 8 bytes | 14 bytes | 3 | 6 |
| Discovery beacon | 16 bytes | 22 bytes | 4 | 8 |
| Capability fragment | 64 bytes | 70 bytes | 13 | 25 |

A payload may be shorter than its slot (0 bytes upward); it is zero-padded,
and the length field carries the true length. The 64-byte limit is the largest
payload any control message carries. The compact frame below has two more
classes, for whole short messages.

**Class signalling.** The class is not transmitted. Each class has its own
frame length, and a receiver tries each class, shortest frame first, accepting
the first decode whose CRC verifies, whose length field fits the slot and whose
padding is zero. This is what the C3-11 spike's streaming receiver did (it
tried the three lengths and let the CRC decide), and it costs no airtime. The
cost is receiver work: a frame that is not an ACK is decoded once or twice as
the wrong class first. A class field would remove that work but add symbols to
every frame. The wire version number exists so that a later version can make
the other choice visibly.

**CRC.** CRC-32 with the IEEE 802.3 polynomial, as zlib computes it
(`cyrinx_bulk_crc32`), not the CRC-32C the bulk frame check uses. The reason is
compatibility with the reference: the Python floor uses zlib's CRC-32, its
spike results and the over-the-air decodes recorded with it were made with
that check, and keeping it lets the C transmitter be compared with
`mfsk.modulate` sample for sample. For messages of at most 70 bytes neither
polynomial has an error-detection advantage that matters here: both detect all
burst errors up to 32 bits, and an RS miscorrection leaves an essentially
random body, which either CRC passes with probability 2^-32.

### Geometries

Symbol duration and the receiver's detector skip (the start of each symbol it
ignores while the previous symbol's echo decays) are not constants: they are a
small named set chosen when a context is created, and transmitter and receiver
must use the same one. `cyrinx_control_geometry_get` returns every parameter.

| Geometry | Symbol | Skip | ACK (8 B) | Beacon (16 B) | Capability (64 B) |
|---|---:|---:|---:|---:|---:|
| `S120_K45` | 120 ms | 45 ms | 0.89 s, 71.9 bit/s | 1.13 s, 113.3 bit/s | 3.17 s, 161.5 bit/s |
| `S240_K165` | 240 ms | 165 ms | 1.61 s, 39.8 bit/s | 2.09 s, 61.2 bit/s | 6.17 s, 83.0 bit/s |
| `S360_K285` | 360 ms | 285 ms | 2.33 s, 27.5 bit/s | 3.05 s, 42.0 bit/s | 9.17 s, 55.8 bit/s |

Airtime is chirp, gap and symbols, with no lead-in or tail silence; the rate is
a full slot's payload bits over that airtime. Why these three: the spike ran
120/45, and a post hoc exploration after it (not a decision) delivered 72 of
150 beacons Mac-to-phone and 0 of 120 phone-to-Mac at 120/45, 148/150 and
45/120 at 240/165, and 150/150 and 101/120 at 360/285, on measured room
responses with the true frame start supplied. Which geometry to use by default
is open; it needs a preregistered comparison.

## The compact frame, wire format version 2

`CYRINX_CONTROL_GEOMETRY_COMPACT` is chosen like a geometry but is a different
signal: one coded OFDM frame instead of a run of tones. It carries the same
classes through the same calls, and two text classes of its own.

| Class | Slot | Samples | Airtime | S240_K165 | One bulk frame (profile 14) |
|---|---:|---:|---:|---:|---:|
| ACK | 8 bytes | 30,720 | 0.64 s | 1.61 s | 4.22 s |
| Beacon | 16 bytes | 30,720 | 0.64 s | 2.09 s | 4.22 s |
| Capability | 64 bytes | 38,912 | 0.81 s | 6.17 s | 4.22 s |
| Text | 140 bytes | 55,296 | 1.15 s | none | 4.22 s |
| Long text | 248 bytes | 55,296 | 1.15 s | none | 4.22 s |

- **Frame**: an 85 ms chirp falling from 10 to 2 kHz, 43 ms of silence, two
  known training symbols, then one data symbol (two for the 64-byte slot, four
  for the text slots).
- **Symbol**: 85 ms after an equally long cyclic prefix, on 683 carriers from
  2 to 10 kHz, every eighth a known pilot, QPSK, amplitude 0.5, clipped at
  three times the RMS.
- **Body**: `[0xC2][length, 1 byte][payload, zero-padded][CRC-32, LE]`,
  scrambled, coded with the rate-1/2, constraint-length-7 convolutional code
  (133, 171), repeated until every data carrier is used and interleaved across
  all of them. Every bit is sent at least twice, except in the 248-byte slot:
  there each is sent once and about one in six a second time.
- **Receiver**: the search, timing and event rules are those below. The channel
  and noise on each carrier come from the training symbols, the remaining
  timing error and phase from the pilots; with two channels, each is tried
  alone and then their soft bits are added. A steady stretch or squeeze of the
  frame, from motion or a clock offset, shows as a delay between the two
  training symbols; one of a quarter sample or more (30 parts per million) is
  removed by resampling before the channel is estimated.
- **How good the path is**: a MESSAGE event's `effective_snr_db` is the
  signal-to-noise ratio of a flat channel that could carry as much between 2
  and 10 kHz. Whatever differs between the two training symbols counts as
  noise: noise itself, echoes longer than the guard, and movement; a steady
  stretch does not. Two microphones count together, because the bulk
  receiver combines them: noise that each has for itself averages out, noise
  that they share does not, and the reading is never below the better one's
  alone. It reads at most 25 dB, or 28 with two microphones.
  `cyrinx_bulk_choice` (internal, nothing calls it yet) uses it to choose
  between a sturdy signal (desk profiles 14 and 17) and a dense one (16 and 18)
  for the next bulk frame, and corrects itself from how many blocks arrive; the
  sender then picks the short or the long one from what it has left. Two
  dense frames in a row that mostly fail lead back to the sturdy signal, however
  good the measurement and whatever arrived before. Below a measured 3 dB the
  dense signal is never started, though a run of good frames can keep it a
  little longer. A second channel that only repeats the first, at any level,
  adds nothing. The thresholds come from an exploratory simulation (SIMULATED,
  400 rooms, whose script and results are not in this repository): 44 blocks took 17.9 s
  on average with profiles 14 and 16 to choose from, and 23.9 s with 14 alone.
  The measure has been compared with only a few real recordings.

**Where it comes from.** A comparison of short control signals on recorded
rooms selected it (`scratch/spikes/control_frame_c2`); the C code is a port of
that Python and is checked against it. In the signal two things differ: the
chirp falls instead of rising, and the 8-byte slot is new, so no Python frame
checks the 8-byte slot. The C receiver differs from the Python one by removing
the stretch above and by averaging the noise estimate correctly at the edges
of the band. The bulk frames' own chirp rises
from 2 to 16 kHz, and in simulation the bulk receiver mistook a rising control
chirp for its own in 46 of 200 frames and a falling one in 4 of 200.

**What it gives up: noise.** It puts less energy into each message, so in
white noise it stops working sooner than the tones. Frames delivered of 12, at
each signal's own transmitted level, by white-noise RMS (full scale is 1; no
echo, simulated):

| Signal | 0.04 | 0.10 | 0.13 | 0.25 | 0.30 | 0.40 |
|---|---:|---:|---:|---:|---:|---:|
| Bulk frame, profile 12 | 12 | 0 | 0 | 0 | 0 | 0 |
| Bulk frame, profile 14 | 12 | 12 | 0 | 0 | 0 | 0 |
| Compact frame, beacon | 12 | 12 | 12 | 12 | 11 | 0 |
| `S120_K45`, beacon | 12 | 12 | 12 | 12 | 12 | 12 |

So it still works in more than twice the noise that stops the more robust of
the two bulk frames, and a link needs those to move a message at all. The
tones' extra margin would only help two devices that can find each other but
not exchange data. White noise is not room noise, which is mostly low-pitched;
this ranks the signals and does not predict a range.

**What it gains: motion.** A bulk frame holds one channel estimate for four
seconds, and an echo whose length changes meanwhile breaks it. A shorter frame
sees less change. Frames delivered of 10, with one echo beside a steady direct
sound, the echo's path changing at a constant speed, almost no noise
(simulated):

| Signal | Echo strength | 0 mm/s | 3 | 10 | 30 | 100 | 300 |
|---|---:|---:|---:|---:|---:|---:|---:|
| Bulk frame, profile 14 | 0.4 | 10 | 10 | 3 | 9 | 10 | 10 |
| Bulk frame, profile 14 | 0.8 | 10 | 0 | 0 | 0 | 0 | 0 |
| Compact frame, beacon | 0.4 | 10 | 10 | 10 | 10 | 10 | 10 |
| Compact frame, beacon | 0.8 | 10 | 10 | 10 | 10 | 9 | 10 |
| `S240_K165`, beacon | 0.8 | 10 | 10 | 10 | 10 | 10 | 10 |

This is one echo and a device that itself stands still; it is not a moving
phone. The bulk frames that carry the messages keep their weakness.

When the device itself approaches or recedes steadily, the whole frame is
squeezed or stretched, by 1,000 parts per million at 0.34 m/s. Beacons
delivered of 12, no echo, the same in both directions unless a range is given
(simulated):

| SNR | 300 ppm (0.1 m/s) | 600 | 1,000 | 2,000 (0.7 m/s) | 2,900 (1 m/s) |
|---|---:|---:|---:|---:|---:|
| 20 dB | 12 | 12 | 12 | 12 | 0 |
| 0 dB | 12 | 12 | 12 | 9 to 11 | 2 |

Before the stretch was removed, frames were already lost at 600 ppm. Each
carrier's say in measuring it is bounded, because a steady tone as strong as the
signal otherwise passed for motion: 23 of 60 frames were then delivered, and 60
of 60 now (simulated, 20 dB).

The same bound applies to the pilots that time the data symbols. Without it, a
tone on one of the 86 pilot carriers decided their timing and nearly every such
frame was lost. Of 1,056 frames under tones from 1 to 14 kHz, 37 Hz apart (three
frames each, 20 dB), 1,011 were delivered before and all of them now; with a
tone four times the signal's level, 943 before and all of them now (simulated).
In white noise and with a clock offset the bound changes nothing measurable.

**The text classes** carry a whole short message in one burst, so a text needs no
announcement followed by a four-second bulk frame. A receiver tries them only
when its `class_mask` names them (`CYRINX_CONTROL_CLASS_MASK_TEXT`); the live
link sends and hears them with the compact frame.
Both last the same time. The shorter one has more protection, so a message of up
to 140 bytes should use it.

The alternative was the shortest bulk frame, one data symbol of profile 14
(QPSK, 300 to 17,000 Hz): 0.90 s for 256 bytes, plus 0.79 s to announce it.
Whole messages of 40, in random simulated rooms through a measured
phone-to-Mac response, every signal at the same level against the room's noise,
by the phone's speed; and of 24 in white noise in simulated rooms, the phone
still (SIMULATED; the compact frames through the streaming receiver with every
class on and before the second attempt below was added, no wrong message accepted):

| Frame | Time | still | 3 cm/s | 10 cm/s | 0 dB | 3 dB | 6 dB |
|---|---:|---:|---:|---:|---:|---:|---:|
| Beacon, 16 bytes | 0.64 s | 40 | 40 | 39 | 24 | 24 | 24 |
| Capability, 64 bytes | 0.81 s | 40 | 40 | 32 | 18 | 24 | 24 |
| Text, 140 bytes | 1.15 s | 40 | 40 | 25 | 18 | 24 | 24 |
| Long text, 248 bytes | 1.15 s | 40 | 37 | 15 | 0 | 17 | 23 |
| One-symbol bulk frame, announced | 1.69 s | 35 | 16 | 3 | 0 | 0 | 7 |

**A second attempt for a phone that moves fast.** The first attempt takes the
channel from the training symbols and lets it change by one delay and one phase
per symbol. At 10 cm/s each echo changes at its own rate, and by the last symbols
little of that channel is left. When every class has failed, the receiver works
the channel out anew for each data symbol. It uses that symbol's own pilots, and
the delays at which the training symbols heard sound tell it how to fill in the
carriers between them (a Wiener filter). Then it decides each enabled class once
more. With two microphones it does so on both together, and then on each alone,
because a knock on one can spoil the sum. Sound is looked for from 8.3 ms before
the located start, because the loudest path that sets the start can be an echo.
The frame itself did not change. Texts and other full slots read, in random
simulated rooms, through the streaming receiver with every class on, one
microphone / two (SIMULATED, no wrong message accepted):

| Slot | Phone's speed | Sounds | First attempt only | With the second |
|---|---|---:|---:|---:|
| 140 bytes | still, held or 3 cm/s | 160 | 160 / 160 | 160 / 160 |
| 140 bytes | 10 cm/s | 240 | 181 / 209 | 220 / 236 |
| 140 bytes | 20 cm/s | 80 | 27 / 37 | 60 / 75 |
| 16 bytes | 10 cm/s | 80 | 76 / 80 | 79 / 80 |
| 64 bytes | 10 cm/s | 80 | 62 / 75 | 77 / 79 |
| 248 bytes | 10 cm/s | 80 | 33 / 52 | 56 / 73 |

In whole conversations at 10 cm/s with one microphone it matters more, because a
lost sound costs seconds. In 40 rooms that the method was not tuned on, 39 cold
starts succeeded instead of 35; no room got worse. Of 320 planned texts, 23 were
lost, late (over 5 seconds) or never sent instead of 95. A text is never sent
when the phones have not connected or an earlier step stalled: that was 53 of the
95 and 8 of the 23. Of the texts that were sent, 15 of 312 were lost or late
instead of 42 of 267 (SIMULATED, rows
`conversation-fast-before` and `-after` in `scratch/sim/results/`). Messages of 600
bytes and more did not gain, because the data sounds that carry them break first.

It costs about 4 ms of processor time for each microphone, in a cloud container
and on an M4 Mac, about 6 ms on a Moto G and usually 3 to 6 ms on a Pixel 7a, and
only after a chirp whose frame could not be read. With two microphones the extra
decisions add up to about 4 ms more on the Mac. With sound arriving at its normal
pace, the longest single processing call was 162 ms on the Moto and 143 ms on the
Pixel, against 94 and 117 ms without a second attempt. That was before each
microphone was also tried alone, with sounds made up like those of the tests and
not played. It does not help while a steady tone inside the band is as loud as the
signal: of 40 texts at 10 cm/s with a tone at 3 kHz, 23 were read with it and
without (SIMULATED). A short frame is read later this way, because the receiver
first waits for the longest class it tries: up to 0.5 s for a beacon with the text
classes on. If the recording has a gap before that length has passed, there is no
second attempt. A sound that starts within up to 40 ms of the end of one read this
way can be missed if the first sound's loudest path was an echo more than 10 ms
late. The receiver has the same fault after a sound the first attempt reads
(SIMULATED). How far a phone is taken to have moved by each symbol was measured on
the simulator's own 10 cm/s movement, so the numbers may flatter it.

**What was sent through air.** Beacons, capabilities and 140-byte texts, between
two still phones in one quiet garage: 12 of 12 cold starts passed on 2026-12-24
([LIVE_LINK.md](LIVE_LINK.md#what-has-and-has-not-been-shown)). The same frame
with a rising chirp, earlier: 116 of 116 decoded, offline, from one night's
recordings at one desk ([study](research/cold-start-matrix-2026-12-02.md)).

**What is not established.** The 248-byte text has not been sent through air, nor
has any of these between a Mac and a phone. Moving devices have not been tested
through air. The detection threshold is the tones' 0.12; it has not been set for the
falling chirp.

## Streaming receiver

`cyrinx_control_rx_create` makes a receiver for one geometry, mono or two
interleaved channels. Its calls fall in three roles:

- **producer**, real-time safe: `cyrinx_control_rx_push` copies PCM into a
  bounded ring and `cyrinx_control_rx_declare_gap` records samples the
  platform lost. Neither allocates, locks, waits, logs, runs an FFT or a
  correlation, or calls back; the work is a copy proportional to the samples
  given. A push the ring cannot hold keeps its prefix and records the rest as
  an overflow gap with its exact range.
- **worker**: `cyrinx_control_rx_process` moves samples into history, detects
  preambles, decodes and queues events; `cyrinx_control_rx_drain` hands out
  one event (a MESSAGE with class, payload and sample range, or a GAP);
  `cyrinx_control_rx_snapshot` reports state and counters. A worker call may
  run while a producer call runs.
- **exclusive**: create, reset (back to the state after create, with the
  generation incremented) and destroy.

How it decides, all on absolute sample positions:

1. **Detect.** The normalized correlation of the input with the unit chirp is
   computed in blocks of 10,625 lags (12,289 for the compact frame's shorter
   chirp; one 16,384-point FFT each) on a grid
   anchored at the start of the current continuous segment. A block is
   computed only when all of its samples have arrived. The first lag where
   either channel's |correlation| reaches the threshold is the detection, so
   an inverted polarity detects alike. A window far
   quieter (90 dB) than the loudest in its block is floored so FFT rounding
   cannot fake a correlation.
2. **Refine.** Each channel's frame start is the lag of its largest
   |correlation| from 480 lags before to 2,400 after the detection among lags
   that pass the threshold; a channel with none is untimed (not decoded, not
   awaited, and reporting the timed channel's start).
3. **Decode.** Once every sample of a timed channel's frame has arrived, each class
   is tried, shortest frame first: tone energies by Goertzel over each symbol
   after the skip, the strongest of 16 tones per block, the best/second ratio
   below 1.3 marking an erasure (at most four per codeword, least confident
   first), RS errors-only then with erasures, then the CRC, length and padding
   checks. Two channels try channel 0, channel 1, then the sum of both energy
   matrices each normalized to unit total, as `mfsk.demodulate` does. If a
   gap ends the segment first, a channel whose own frame lies wholly before
   it is still decoded alone; the combined path needs both. Only a channel
   whose own correlation reaches the threshold near the detection is decoded
   (alone or combined), so a reported start is always a located chirp. The compact
   frame's own steps, and its second attempt after every class has failed, are
   described [above](#the-compact-frame-wire-format-version-2).
4. **Resume.** After a delivery the search resumes 480 samples before the
   frame's end, so a frame sent back to back is not stepped over; after a
   detection that decodes as nothing, 2,400 samples after the detection.

Since no value depends on when samples arrived or how they were divided, the
decisions are a function of the samples, their indices and the positions of
discontinuities only. A frame whose samples span a gap is abandoned (counted)
and a GAP event reports the gap; the next segment starts a new grid.

### Limits

| Limit | Value |
|---|---|
| Channels | 1, or 2 interleaved |
| Ingress ring | default 2 s (96,000 frames), at most 30 s |
| Gap records | 16; beyond that, input joins one waiting gap |
| Event queue | default 16, at most 64; `process` returns BUSY when full, nothing lost |
| History | longest enabled frame + 29,889 frames per channel (31,553 for the compact frame), fixed at create |
| Memory (`context_bytes`) | 2.0 MB (`S120_K45`, mono, default ring) to 16.4 MB (`S360_K285`, stereo, 30 s ring), plus two FFT plans (three for the compact frame) |
| Detection threshold | default 0.12, any value in (0, 1] at create |
| Absolute sample index | at most 2^62; a push or gap past it is refused (INVALID_ARGUMENT), so no index can wrap |

**Threshold.** The default, 0.12, sits below the lowest true-chirp correlation
the C3-11 spike measured in its rooms (0.15; the spike's own 0.20 missed real
frames there). In this receiver's tests it produced no detection at all in
five minutes each of white and pink noise and in 71 s of every bulk OFDM
profile's frames. It is provisional: it rests on one desk's rooms and
synthetic noise, and a held-out comparison should set it. A false detection
costs worker time and delays the search, never a false message: the CRC, length
and padding checks still apply.

## Error-correcting code

`cyrinx/cyrinx_rs16.h` declares an RS(15,11) Reed-Solomon code over GF(16),
the code of `scratch/hw20k/rs16.py`:

- field GF(2^4) with primitive polynomial x^4 + x + 1, generator element 2,
  first consecutive root 0, four parity nibbles;
- one code symbol is one nibble, which is one 16-FSK tone decision, so a wrong
  tone costs exactly one symbol;
- shortened codes (n = k + 4, k = 1..11) use the same parity;
- the decoder corrects e errors and f erasures whenever 2e + f <= 4. In that
  budget the answer is unique. Beyond it the decoder refuses or returns a
  different codeword, which the frame CRC above it must catch (measured on
  3,000 random overloads of three to six errors in `CyrinxRS16Tests`: both
  outcomes occur).

The decoder solves the syndrome equations for the erasures plus each candidate
set of error positions, smallest first (at most 121 small solves at n = 15),
rather than running Berlekamp-Massey; the header explains why the result is the
same. Neither function allocates or keeps state.

## Verification

Transmitter (`Tests/CyrinxTests/CyrinxControlEncodeTests.swift`):

- every class at every geometry, plus a 23-byte capability fragment, against
  `mfsk.modulate` run at the geometry's symbol duration (trailing pad removed),
  committed as `Tests/Fixtures/control/pcm_*.f32` with
  `pcm_manifest.json` and regenerated by
  `.venv/bin/python scripts/gen-control-fixtures.py pcm`. Geometry `S120_K45`
  frames are stored whole; the others every eighth sample. The declared
  tolerance is 1e-6; on macOS every compared sample is bit-identical
  (measured 2026-12-01);
- a negative control: one changed payload bit moves samples by more than 0.1;
- the geometry table, frame lengths and argument checks (unknown class or
  geometry, payload longer than its slot, short buffer, size query).

Receiver (`CyrinxControlRxTests.swift`, `CyrinxControlRxGapTests.swift`):

- every class at every geometry, full and short payloads, after silence in
  light noise: delivered once, with its class, payload and exact start and
  end sample;
- **chunk independence**: a stream of four deliverable frames (two back to
  back), noise, a tone that forces an RS correction (asserted), a declared gap and a frame cut by
  it, mono and stereo, pushed as one sample at a time, as four seeded random
  chunk sequences (1 to 50,000 frames) with `process` called after a random
  third of the pushes, and with pushes ending one before, at and one after
  every chirp start, chirp end and frame end: every event is byte-identical to
  a single-push run;
- a producer thread pushing random chunks while the test thread processes and
  drains gives the single-threaded events (run under ThreadSanitizer by
  `./scripts/test-sanitizers.sh`);
- `push` and `declare_gap` make no allocator call, in 48,000+ calls of 1 to
  4,096 frames, counted by the `CRealtimeProbe` allocator hook, whose negative
  control (one malloc and free) is counted; `process` made none either;
- a gap that cuts only the later channel's copy of a frame still delivers it
  from the earlier channel;
- the worker never consumes past the producer position a snapshot reports;
- a start comes only from a lag passing the threshold (a tone in a weak frame's
  gap does not move it 564 samples late), and a channel with no chirp does not
  hold up a complete frame on the other;
- a stereo frame whose channel 0 lost its chirp is timed by channel 1; an
  inverted copy of a weak frame under a 1 kHz hum gives byte-identical events;
  a crossing whose candidate is abandoned still counts as a detection;
- configuration, NULL and index-ceiling checks (a gap declared to just below
  2^62 is reported, a frame there is delivered, pushes past it are refused,
  run under AddressSanitizer), class masks, and reset;
- overflow keeps the prefix and reports the dropped range exactly; a frame cut
  by it is abandoned and the next frame is delivered at its true index;
  exhausted gap records merge input into one waiting gap without losing any of
  the range; declared and zero-length gaps; a full event queue makes `process`
  return BUSY and lose nothing; NaN and infinite samples are zeroed and
  counted.

Error-correcting code (`Tests/CyrinxTests/CyrinxRS16Tests.swift`):

- agreement with `rs16.py` on 220 encodings (every length 5..15) and 910
  decodes, in budget and beyond it, committed as
  `Tests/Fixtures/control/rs16_vectors.json` and regenerated by
  `.venv/bin/python scripts/gen-control-fixtures.py rs16`;
- every single error (15 positions x 15 values) and every double error
  (105 position pairs x 225 value pairs) on sampled codewords of lengths 15,
  11 and 5;
- every erasure set of sizes 0 to 4 at n = 15, each with seeded hard errors
  filling the rest of the budget;
- argument checks: NULL buffers, bad lengths, nibbles above 15, duplicate or
  out-of-range erasures, more than four erasures; no output is written on
  refusal.

## Simulated channels

`CyrinxControlChannelTests` and `CyrinxControlCoexistenceTests` print these
counts (`control-channel:` and `control-false:` lines in `swift test`
output); seeds are fixed, so the default FFT backend reproduces them. Each
trial is one 16-byte beacon at a random offset in silence, streamed in
4,800-sample pushes through the receiver. "Delivered" means exactly one
message, the right class and payload, starting within the stated tolerance;
"detected" counts trials where a preamble was found at all. All channels are
synthetic.

**White noise** (Gaussian, full band; SNR against the symbols' RMS), 12
trials per cell:

| SNR | `S120_K45` | `S240_K165` | `S360_K285` | `COMPACT` |
|---|---:|---:|---:|---:|
| 0 dB | 12 | 12 | 12 | 12 |
| -3 dB | 12 | 12 | 12 | 12 |
| -6 dB | 12 | 12 | 12 | 0 |
| -10 dB | 12 | 12 | 12 | 0 |
| -14 dB | 11 | 9 | 10 | 0 |

Every tone geometry integrates the same 75 ms window per symbol (symbol minus
skip), so white noise affects them alike; the -14 dB differences are trial
noise, not a geometry effect. Every failure at -14 dB was detected and failed
to decode.

**Clock offset** (windowed-sinc resampling by 1 + ppm/10^6, 20 dB SNR), 4
trials per cell: 0, ±8, ±30 and ±60 ppm all delivered 4 of 4 at every
geometry, starts within 2 samples of the resampled position. At 60 ppm a
9.17 s frame drifts 26 samples and the tones move under 1 Hz against a
102 Hz spacing, so this was expected.

**Exponential echo** (a unit direct path plus a Gaussian tail whose energy
decays 10 dB in T10, scaled to a direct-to-reverberant ratio, cut at -26 dB;
20 dB SNR; a start within 2,400 samples of the direct path counts), 8 trials
per cell:

| T10 | DRR | `S120_K45` | `S240_K165` | `S360_K285` | `COMPACT` |
|---|---|---:|---:|---:|---:|
| 45 ms | -6 dB | 8 | 8 | 8 | 8 |
| 80 ms | -6 dB | 8 | 8 | 8 | 8 |
| 123 ms | -6 dB | 5 | 8 | 8 | 8 |
| 123 ms | -12 dB | 3 | 8 | 8 | 8 |
| 250 ms | -12 dB | 0 | 4 | 8 | 7 |

Every trial was detected. As the tail lengthens, the previous symbol's echo
reaches each geometry's 75 ms window after its skip: the 120 ms geometry
degrades at 123 ms and decodes nothing at 250 ms, the 240 ms geometry loses
half at 250 ms, and the 360 ms geometry decodes every trial. That is the
direction the spike's post hoc exploration pointed. The spike's measured
rooms were harsher still for the 120 ms geometry, which decoded no
phone-to-Mac beacon there (-10 dB spreads 99 to 123 ms) even with the true
frame start supplied: the measured responses are not exponential Gaussian
tails, and they carry room tone.

**False detections** at the default threshold (0.12):

| Input | Geometry | Detections | Messages delivered |
|---|---|---:|---:|
| White noise, 5 min | `S120_K45`, `S360_K285` | 0, 0 | 0, 0 |
| Pink noise, 5 min | `S120_K45`, `S360_K285` | 0, 0 | 0, 0 |
| Every bulk OFDM profile's frames back to back, 71 s | all three | 0, 0, 0 | 0, 0, 0 |

**Back to back with bulk frames.** ACK, a bulk frame (profile 8), beacon,
bulk frame, with no silence between them, at every geometry: both control
messages are delivered; the ACK's `frame_end_sample` and the beacon's
`frame_start_sample` bracket exactly the bulk frame's samples (compared
sample for sample), which the batch decoder decodes.

## What is and is not established

- Established, digitally: the C transmitter reproduces the Python reference's
  frames; the C code reproduces the Python code's encodings and decodes; the
  streaming receiver's decisions do not depend on chunking or threading, and
  its producer path does not allocate; the delivery and false-detection counts
  above, on synthetic channels only.
- Established over air, in one quiet garage: the compact frame between two still
  phones ("What was sent through air" above). The live link
  ([LIVE_LINK.md](LIVE_LINK.md)) connects this bearer to the session engine and
  uses the compact frame by default.
- Not established: the tones through this C implementation. Twenty attempts at
  a cold start over them failed on 2026-12-02
  ([study](research/cold-start-matrix-2026-12-02.md)). Which threshold should be
  the default is open too.
- Not built: Swift and JNI bindings of their own; the queued transmitter
  (`cyrinx_stream_tx.h`) still renders bulk frames only.

## What a session engine calls

Transmit: `cyrinx_control_frame_samples` to size a buffer, then
`cyrinx_control_encode(geometry, class, payload, ...)`; the PCM is mono 48 kHz
and needs whatever lead-in and tail silence the output path wants. Receive:
create one receiver per input route with the same geometry; the audio callback
calls `push` (and `declare_gap` on a route glitch); a worker loop calls
`process`, then `drain` until NOT_FOUND, handling BUSY by draining and calling
`process` again. A MESSAGE event's `frame_end_sample` is the first sample
after the control frame on the receiver's index, which is where a bulk
receiver fed the same stream can start looking.
