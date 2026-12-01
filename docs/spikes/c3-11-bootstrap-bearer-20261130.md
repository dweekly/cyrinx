# C3-11 bootstrap bearer — 2026-11-30

## In plain English

Before two devices can exchange data quickly they need a slow, sturdy way to
find each other and agree on settings: a short "here I am" message of about 16
bytes, acknowledgements of about 8 bytes, and capability descriptions of about
64 bytes. Cyrinx has two candidate waveforms for that job. One is an older
chirp-based signal (D-CSS) used by the legacy session code; the other is a slow
multi-tone signal with error correction (the MFSK floor) that has already
decoded over the air in an echoey desk position.

This spike compared them on a computer only: each message was sent through
simulated rooms and through rooms recorded at the desk on 2026-11-10 and -11,
with real recorded background noise, clock mismatch between devices, an
interfering tone, and data signals right before and after. No speaker,
microphone or phone was used, so none of the numbers below are over-the-air
results.

Neither waveform met the bar set in advance. The chirp signal decoded almost
nothing in the recorded rooms, even when the receiver was told exactly where
the message started, because each of its symbols lasts 5 ms while the desk
room echoes for 45 to 123 ms. The multi-tone signal decoded most Mac-to-phone
messages in three of the five recorded rooms and none in the phone-to-Mac
direction, where the room echoes longest. Neither ever accepted a corrupted or
invented message in 4.8 hours per configuration of noise, room tone and recorded data signals.

Following the rule written before the run, the multi-tone MFSK floor is the
selected bootstrap waveform, as the conservative choice: it was better in
every recorded room, its receiver gave the same answer however the audio was
cut into pieces, and it is the one with over-the-air evidence. It is not yet
good enough for the phone-to-Mac direction at 2.5 ft; a separate exploration
after the run (not part of the decision) suggests that longer symbols would
help, and that needs its own preregistered test.

## Outcome

- **Selected: RS(15,11) MFSK floor**, by decision step 4 of the
  [preregistration](../../scratch/spikes/bootstrap_bearer_c3_11/preregistration.json)
  ("neither meets the bar: select the incumbent explicitly").
- Neither configuration of either candidate met E1 (worst required-cell beacon
  airtime to 99% delivery, B99, at most 5.0 s): every configuration has
  required cells where B99 is unreachable.
- The legacy D-CSS bearer also failed E3 (p99 acquisition latency 900 ms and
  858 ms against 500 ms) and E4 (its decisions depend on how the input is
  chunked). The MFSK floor met E2 to E5.
- Nothing here changes a shipping default, `Sources/` or a public API.
- Evidence label: simulated and retained replay. Over-the-air confirmation is
  outstanding for every number in this document.

## Method

The contract was committed before the harness ran on any channel in the set
(commit `84e9b7f`, 2026-12-01T07:38:53Z; the `frozen_at_utc` field inside the
JSON was hand-written and is wrong, the commit time is authoritative). The
harness was committed separately (`eef42d1`). Runs 1 and 2 gave identical
rows and the same decision. Code review then found harness defects (the
genie-timing diagnostic for D-CSS skipped the receiver's header shift search,
frame positions used the requested rather than the realized resampling ratio,
false-acquisition corpora restarted the receiver every 6 minutes, and others,
listed in the run log); they were fixed and the campaign rerun as run 3, which
is the retained result. Run 3 changed no delivery outcome; it raised the D-CSS
genie-timing counts in synthetic and AWGN cells and left them at zero in every
measured cell. Run 2 is kept under `results/superseded/`. Run log:
[results/RUNS.md](../../scratch/spikes/bootstrap_bearer_c3_11/results/RUNS.md).

**Candidates as built.**

| | Legacy D-CSS (challenger) | MFSK floor (incumbent) |
|---|---|---|
| Source | `Sources/Cyrinx/AcousticPHY.swift`, `VDSPPHY.swift`; Kotlin peer in `Apps/HIL/android/.../AcousticPhyLink.kt` | `scratch/hw20k/mfsk.py`, `rs16.py` |
| Symbol | 256-sample (5.33 ms) chirp, circular shift = byte value | 120 ms, 8 blocks of 16-FSK over 128 tones, 75 ms detector window after a 45 ms skip |
| Coding | none (this spike adds a CRC32 to the body) | RS(15,11) over GF(16), errors-first then erasures; CRC32 |
| Preamble | Zadoff-Chu 127 on a carrier, 4 samples per chip, twice (21 ms) | 120 ms chirp 2–15 kHz plus 50 ms gap |
| Band | 18.5–23.5 kHz (shipping default) and 2–15 kHz (same code, band parameters) | 2–15 kHz |
| Beacon / ACK / capability airtime | 187 / 144 / 443 ms | 1130 / 890 / 3170 ms |
| Streaming receiver | yes in Swift and Kotlin: buffer, rescan from sample 0 every call, trim at 1.5 s | none; batch only, needs the payload length. This spike added a thresholded detector that tries the three message lengths |
| C | only a phase-mapping stub named DCSS in `cyrinx_phy.c`, no waveform; `cyrinx_zc_generate` | nothing |

The D-CSS receiver was ported to NumPy with the Swift constants (coarse step 8,
coarse gate 0.26, lock at 0.52, fine ±8, peak +48, header shifts ±32). Tests
assert the port's table, CRC16 and geometry, and that its resumed scan gives
the same deliveries as the Swift-style full rescan.

**Channels.** Nine measured links (five Mac-to-phone microphone 0, four
phone-to-Mac) from the retained crosscal recordings, deconvolved with a 500 ms
horizon and kept at absolute gain, each with its own session's retained room
tone, at 0, 10 and 20 dB of extra attenuation. Their −10 dB Schroeder spreads
are 45–104 ms (Mac to phone) and 99–123 ms (phone to Mac). Three synthetic
exponential-tail profiles matched to the measured medians (and one assumed
near-field profile with a +6 dB direct path), at 20, 10 and 0 dB; AWGN; clock
offsets of 0, ±8, ±30, ±60 ppm on every trial; 0 dB tone interferers at 7.3 and
20.1 kHz; back-to-back bulk OFDM, control frame, bulk OFDM with no gaps. Each
trial was streamed in chunks of 256–4096 samples. 7,600 paired trials (22,800
decodes).

## Results

### Bar

| Configuration | worst B99 | false deliveries (4.8 h) | p99 latency | chunk-invariant | wrong payloads | meets bar |
|---|---|---|---|---|---|---|
| D-CSS legacy band | unreachable | 0 | 900 ms | no | 0 | no |
| D-CSS 2–15 kHz | unreachable | 0 | 858 ms | no | 0 | no |
| MFSK floor | unreachable | 0 | 73 ms | yes | 0 | no |

### Beacon (16 B) delivery, required cells

Delivered out of 100, with the count the same demodulator achieves when told
the true frame start in brackets (genie timing, a diagnostic that separates
acquisition from demodulation).

| Cell | D-CSS legacy band | D-CSS 2–15 kHz | MFSK floor |
|---|---|---|---|
| measured Mac→phone, five rooms, 0 dB | 0 [0] in all five | 0 [0] in all five | 0 [6], 69 [69], 43 [52], 0 [54], 78 [81] |
| measured Mac→phone, five rooms, −10 dB | 0 [0] in all five | 0 [0] in all five | 0 [11], 73 [68], 32 [53], 0 [57], 76 [79] |
| measured phone→Mac, four rooms, 0 and −10 dB | 0 [0] in all eight | 0 [0] in all eight | 0 [0] in all eight |
| synthetic desk Mac→phone, 20 / 10 dB | 0 [0] / 0 [0] | 19 [38] / 5 [37] | 95 [95] / 90 [90] |
| synthetic desk phone→Mac, 20 / 10 dB | 0 [0] / 0 [0] | 27 [42] / 19 [46] | 62 [62] / 56 [56] |
| synthetic near Mac→phone, 20 / 10 dB | 7 [16] / 11 [22] | 52 [80] / 40 [80] | 100 [100] / 100 [100] |
| tone at 7.3 kHz / 20.1 kHz, SIR 0 dB | 0 [0] / 0 [0] | 0 [2] / 0 [36] | 73 [73] / 96 [96] |
| clock −60 / +60 ppm (near profile) | 0 [0] / 0 [0] | 43 [70] / 54 [78] | 100 [100] / 100 [100] |
| back-to-back with bulk OFDM, Mac→phone / phone→Mac | 0 [0] / 0 [0] | 0 [0] / 0 [0] | 67 [62] / 0 [0] |

Pooled over the 30 required beacon cells: D-CSS legacy band 18/3000, D-CSS
2–15 kHz 259/3000, MFSK 1310/3000. Required cells where B99 ≤ 5 s: 0, 4 and 8
of 30. For 8-byte ACKs the counts are 0, 2 and 10 of 26; for 64-byte capability
fragments 0, 0 and 0 of 26 (MFSK's 3.17 s frame needs at least two attempts,
so 6.5 s). Median net control goodput at 99% over required cells, MFSK:
10.8 bit/s for beacons. All cells, ACK and capability tables and per-cell B99:
[results/REPORT.md](../../scratch/spikes/bootstrap_bearer_c3_11/results/REPORT.md).

### False acquisition

Zero integrity-valid deliveries and zero acquisition events for every
configuration on: 1 h synthesized white noise, 1 h synthesized pink noise, 1 h
of retained room tone (only 120 s unique, from 15 arrays, tiled with random
offsets; not an independent hour), and 107 min of retained over-the-air bulk
OFDM recordings (371 arrays from the ladder sessions). The OFDM preamble chirp
(2–16 kHz, 85 ms) did not trigger the MFSK chirp detector.

### Why each candidate failed

- **D-CSS cannot demodulate in this room.** With genie timing it decoded 0 of
  1,800 beacons across the eighteen measured required cells in both bands. A
  5.33 ms symbol inside a 45–123 ms echo is mostly interference from earlier
  symbols, and there is no error correction to absorb it.
- **The legacy D-CSS acquisition misses most preambles even in a clean
  channel.** The preamble's correlation is at or above the 0.26 coarse gate
  only within about ±1–2 samples of the true start, but the coarse scan steps
  by 8 samples, so a frame is found only when a grid point happens to land in
  that window, or later, after a buffer trim shifts the grid. That later
  rescue is the 0.7–0.9 s latency tail, and the grid's dependence on buffer
  drops is why the same audio cut into different chunk sizes yields different
  deliveries (4 of 46 D-CSS invariance trials differed; the Swift-style full
  rescan reproduces the same differences, so this is the legacy logic, not the
  port). A test in the harness now pins this property.
- **In its shipping band the legacy D-CSS symbol set is ambiguous.** The
  demodulator takes the largest absolute correlation over 256 one-sample
  shifts; at a 21 kHz centre a one-sample shift moves the carrier phase by
  about 158°, so neighbouring shifts correlate at about 0.9 in magnitude. With
  genie timing it decoded 29 of 100 beacons in AWGN at 10 dB.
- **The MFSK symbol is too short for the phone-to-Mac echo.** With no noise at
  all, the measured run1 phone-to-Mac response alone gives a tone-decision
  error rate of 20%, above the 13% (2 of 15) the RS code corrects without
  erasures. The Mac-to-phone links have shorter echoes and mostly decode.
- **The MFSK streaming detector threshold is too high for the weakest direct
  paths.** In the evening and after-level-drop rooms the true chirp's
  normalized correlation peaks at 0.15–0.19 against the preregistered 0.20
  threshold, so frames the demodulator could decode (54 of 100 in the evening
  room) were never detected.

### Post hoc exploration (not part of the decision)

Run after the result was seen, to size the next question; it is not evidence
for any geometry
([explore_post_hoc.py](../../scratch/spikes/bootstrap_bearer_c3_11/explore_post_hoc.py),
[post_hoc_exploration.json](../../scratch/spikes/bootstrap_bearer_c3_11/results/post_hoc_exploration.json)).
The unchanged MFSK tone plan and code with longer symbols, genie timing, each
measured response and its room tone, 30 beacons per link:

| Symbol / detector skip | beacon airtime | Mac→phone (5 links) | phone→Mac (4 links) |
|---|---|---|---|
| 120 ms / 45 ms (current) | 1.13 s | 72 of 150 | 0 of 120 |
| 240 ms / 165 ms | 2.09 s | 148 of 150 | 45 of 120 |
| 360 ms / 285 ms | 3.05 s | 150 of 150 | 101 of 120 |

The measured chirp correlation peaks were 0.16–0.31 across the nine links.

## What C3-12 inherits

The selected bearer is the MFSK floor as preregistered here. The evidence above
says that C3-12's C implementation should not freeze the 120 ms symbol or the
0.20 normalized-correlation detector as final, and that the bootstrap
geometry still needs a preregistered Rank 12 comparison of symbol duration
(sized by the post hoc table) before the phone-to-Mac direction can be
claimed. The decoder, interleaver, erasure policy and CRC framing carry over
unchanged.

## Limits

- No impulse response was retained for the 20 cm and 63 cm placements of
  2026-11-30; the near-field profile is an assumption. All measured rooms are
  one desk at about 2.5 ft on 2026-11-10 and -11.
- Only phone microphone 0 was used; MFSK's two-microphone combining was not
  exercised.
- The retained room tone is two minutes of unique audio tiled to an hour.
- The D-CSS port was checked against the Swift source by tests, not by running
  the Swift code side by side.
- Synthetic tails are white Gaussian with exponential decay, not modelled on
  any measured spectrum; the near-field DRR is assumed.
- Repeats are treated as independent; in a static room they are not, which is
  why rooms where the waveform fails give unreachable B99 rather than a long one.
- Python timings are prototype timings, not mobile real-time estimates.

## Reproduction

```sh
ln -s /path/to/main/checkout/.venv .venv     # in a worktree
cd scratch/spikes/bootstrap_bearer_c3_11
../../../.venv/bin/python -m pytest -q        # 19 tests, synthetic channels only
../../../.venv/bin/python spike.py run         # needs ~/dev/cyrinx-artifacts/garage; ~4 min on 14 workers
../../../.venv/bin/python spike.py report      # re-derives decision.json and REPORT.md
../../../.venv/bin/python explore_post_hoc.py  # post hoc table above
```
