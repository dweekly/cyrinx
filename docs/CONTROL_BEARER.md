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

It is being built in parts. Built so far: the error-correcting code, which lets
the receiver repair a few wrong tone decisions in each group of 15, and the
transmitter, which turns a message into audio that matches the Python
reference sample for sample. The streaming receiver is the next part. Every
check here is digital, against the Python reference or in simulation; nothing
in this document is an over-the-air result.

The signal is audible: it sweeps and steps through tones between 2 and 15 kHz.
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
payload any control message carries.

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

## What is and is not established

- Established, digitally: the C transmitter reproduces the Python reference's
  frames; the C code reproduces the Python code's encodings and decodes.
- Not established: anything about this C implementation over the air. The
  only acoustic evidence for this waveform is the Python floor's earlier
  decodes and the spike's simulated and measured-room results, which used the
  Python code.
- Not built yet: the streaming receiver, and integration with the queued
  transmitter (`cyrinx_stream_tx.h`), which today renders bulk frames only.
