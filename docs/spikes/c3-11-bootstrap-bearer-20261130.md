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
room echoes for 45 to 123 ms. The multi-tone signal delivered 32 to 78 of 100
beacons (16-byte messages) on three of the five recorded Mac-to-phone links at
0 or 10 dB of extra attenuation, fewer of the longer messages, and nothing on
the other two links or in the phone-to-Mac direction, where the room echoes
longest. Neither ever accepted a corrupted or
invented message in 4.8 hours per configuration of noise, room tone and recorded data signals.

Following the rule written before the run, the multi-tone MFSK floor is the
selected bootstrap waveform because neither candidate passed and the rule then
keeps the incumbent. It delivered beacons on three of the five recorded
Mac-to-phone links, where the chirp signal delivered none; on the other two,
and on every phone-to-Mac link, both delivered nothing. Its receiver gave the
same answer however the audio was cut into pieces, and it is the candidate with
over-the-air evidence. It is not yet
good enough for the phone-to-Mac direction at 2.5 ft; a separate exploration
after the run (not part of the decision) suggests that longer symbols would
help, and that needs its own preregistered test.

The numbers here come from the fourth run of the comparison, made on the test
bench exactly as merged after review found and fixed mistakes in how the bench
simulated clock mismatch, the interfering tone and room noise. Against the
third run, some individual messages and a few headline numbers changed; the
choice did not.

## Outcome

- **Selected: RS(15,11) MFSK floor**, by decision step 4 of the
  [preregistration](../../scratch/spikes/bootstrap_bearer_c3_11/preregistration.json)
  ("neither meets the bar: select the incumbent explicitly").
- Neither configuration of either candidate met E1 (worst required-cell beacon
  airtime to 99% delivery, B99, at most 5.0 s): every configuration has
  required cells where B99 is unreachable.
- The legacy D-CSS bearer also failed E3 in both bands (p99 acquisition
  latency 697 ms and 858 ms against 500 ms), and in its shipping band E4 (its
  decisions depend on how the input is chunked). The MFSK floor met E2 to E5.
- This is run 4, on the harness as merged (`891a662`, identical harness files
  at `adb7019`), on the Linux server trogdor. Run 3, the result first
  attached, selected the same bearer by the same step; the differences are in
  [Run 4 against run 3](#run-4-against-run-3).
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
false-acquisition corpora restarted the receiver every 6 minutes, and others,
listed in the run log); they were fixed and the campaign rerun as run 3. The
landing review of the harness found more, four of which change what is
measured: clock offsets were realized only to the nearest whole sample of
stream length, the interfering tone and the retained room tone were not on the
receiver's clock, and the room-tone corpus left out one all-zero array. With
those and the reporting defects fixed, the whole campaign was rerun as run 4
on the harness as merged; run 4 is the result. Runs 2 and 3 are kept under
`results/superseded/` (run 2 packed as a tarball), and the control runs made
alongside run 4 in `results/checks-20261202.tar.gz`. Run log:
[results/RUNS.md](../../scratch/spikes/bootstrap_bearer_c3_11/results/RUNS.md).

**Candidates as built** (inventory as of the preregistration commit `84e9b7f`; a C control-frame encoder and streaming receiver landed on `main` later, see `docs/CONTROL_BEARER.md`, and are not what this spike tested).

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

**Run 4.** Harness `891a662`; Linux server trogdor (x86_64, Python 3.12.3,
NumPy 2.5.4, SciPy 1.18.1), 22 worker processes, 532 s; master seed
2026113011 with the preregistered per-trial seeds; the same 43 retained input
files, by SHA-256, as run 3. The same campaign on 6 workers gave identical
rows, and run 3's code on trogdor reproduced run 3 (made on macOS) exactly, so
neither the worker count nor the machine changes a result.

## Results

### Bar

| Configuration | worst B99 | false deliveries (4.8 h) | p99 latency | chunk-invariant | wrong payloads | meets bar |
|---|---|---|---|---|---|---|
| D-CSS legacy band | unreachable | 0 | 697 ms | no | 0 | no |
| D-CSS 2–15 kHz | unreachable | 0 | 858 ms | yes | 0 | no |
| MFSK floor | unreachable | 0 | 74 ms | yes | 0 | no |

### Beacon (16 B) delivery, required cells

Delivered out of 100, with the count the same demodulator achieves when told
the true frame start in brackets (genie timing, a diagnostic that separates
acquisition from demodulation).

| Cell | D-CSS legacy band | D-CSS 2–15 kHz | MFSK floor |
|---|---|---|---|
| measured Mac→phone, five rooms, 0 dB | 0 [0] in all five | 0 [0] in all five | 0 [8], 69 [69], 41 [52], 0 [55], 77 [81] |
| measured Mac→phone, five rooms, −10 dB | 0 [0] in all five | 0 [0] in all five | 0 [11], 72 [69], 32 [53], 0 [56], 78 [80] |
| measured phone→Mac, four rooms, 0 and −10 dB | 0 [0] in all eight | 0 [0] in all eight | 0 [0] in all eight |
| synthetic desk Mac→phone, 20 / 10 dB | 0 [0] / 0 [0] | 26 [54] / 10 [48] | 95 [95] / 90 [90] |
| synthetic desk phone→Mac, 20 / 10 dB | 0 [0] / 0 [0] | 26 [41] / 17 [44] | 62 [62] / 56 [56] |
| synthetic near Mac→phone, 20 / 10 dB | 8 [18] / 18 [27] | 54 [83] / 39 [81] | 100 [100] / 99 [99] |
| tone at 7.3 kHz / 20.1 kHz, SIR 0 dB | 0 [0] / 0 [0] | 0 [3] / 0 [55] | 69 [69] / 96 [96] |
| clock −60 / +60 ppm (near profile) | 0 [0] / 0 [0] | 27 [49] / 40 [56] | 100 [100] / 100 [100] |
| back-to-back with bulk OFDM, Mac→phone / phone→Mac | 0 [0] / 0 [0] | 0 [0] / 0 [0] | 69 [63] / 0 [0] |

The five measured Mac→phone rooms are, in order: 2.5 ft after the level drop,
2.5 ft run 1, 2.5 ft run 2, evening, rotated.

Pooled over the 30 required beacon cells: D-CSS legacy band 26/3000, D-CSS
2–15 kHz 239/3000, MFSK 1305/3000. Required cells where B99 ≤ 5 s: 0, 3 and 8
of 30. For 8-byte ACKs the counts are 0, 3 and 9 of 26; for 64-byte capability
fragments 0, 0 and 0 of 26 (MFSK's 3.17 s frame needs at least two attempts,
so 6.5 s). Median net control goodput at 99% over required cells, MFSK:
10.5 bit/s for beacons. Per-cell beacon tables:
[REPORT.md](../../scratch/spikes/bootstrap_bearer_c3_11/results/run-20261202T135525Z/REPORT.md);
per-cell B99 for all three message classes:
[cells.json](../../scratch/spikes/bootstrap_bearer_c3_11/results/run-20261202T135525Z/cells.json).

### False acquisition

Zero integrity-valid deliveries and zero acquisition events for every
configuration on: 1 h synthesized white noise, 1 h synthesized pink noise, 1 h
of retained room tone (only 128 s unique, from 16 arrays, one of them
all-zero, tiled with random offsets; not an independent hour), and 107 min of retained over-the-air bulk
OFDM recordings (371 arrays from the ladder sessions). The OFDM preamble chirp
(2–16 kHz, 85 ms) did not trigger the MFSK chirp detector.

### Why each candidate failed

- **D-CSS cannot demodulate in this room.** With genie timing it decoded 0 of
  1,800 beacons across the eighteen measured required cells in both bands. A
  5.33 ms symbol inside a 45–123 ms echo is mostly interference from earlier
  symbols, and there is no error correction to absorb it.
- **The legacy D-CSS acquisition misses most preambles even in a clean
  channel.** The main peak of the preamble's correlation is at or above the
  0.26 coarse gate only within about ±1–2 samples of the true start, but the
  coarse scan steps by 8 samples, so a frame is found at once only when a grid
  point lands in that window. Otherwise the grid can still move onto it: the
  preamble is one block sent twice, and a lock 508 samples early on the first
  block fails its header check and drops samples past that lock, which can put
  the true start on the new grid; a buffer trim shifts the grid too. Later
  acquisitions of this kind are consistent with the 0.7–0.9 s latency tail
  (not traced trial by trial), and the grid's dependence on drops is why the same audio cut into different chunk sizes yields different
  deliveries (in run 4, 1 of the 23 legacy-band invariance trials differed and
  none of the 23 in 2–15 kHz; in run 3, 4 of 46, three of them in 2–15 kHz; the
  Swift-style full rescan reproduces the same differences, so this is the
  legacy logic, not the port). The 2–15 kHz configuration passing E4 in run 4
  means none of its 23 checks happened to differ, not that the mechanism is
  absent there. A test in the harness pins the coarse-grid property.
- **In its shipping band the legacy D-CSS symbol set is ambiguous.** The
  demodulator takes the largest absolute correlation over 256 one-sample
  shifts; at a 21 kHz centre a one-sample shift moves the carrier phase by
  about 158°, so neighbouring shifts correlate at about 0.9 in magnitude. With
  genie timing it decoded 31 of 100 beacons in AWGN at 10 dB.
- **The MFSK symbol is too short for the phone-to-Mac echo.** With no noise at
  all, the measured run1 phone-to-Mac response alone gives a tone-decision
  error rate of 20%, above the 13% (2 of 15) the RS code corrects without
  erasures. The Mac-to-phone links have shorter echoes and mostly decode.
- **The MFSK streaming detector threshold is too high for the weakest direct
  paths.** In the evening and after-level-drop rooms the true chirp's
  normalized correlation peaks at 0.15–0.19 against the preregistered 0.20
  threshold, so frames the demodulator could decode (55 of 100 in the evening
  room) were never detected.

### Run 4 against run 3

| | run 3 | run 4 |
|---|---|---|
| Selected | MFSK floor, step 4 | MFSK floor, step 4 |
| Required-cell beacons delivered (legacy / 2–15 kHz / MFSK) | 18 / 259 / 1310 of 3000 | 26 / 239 / 1305 of 3000 |
| Required cells with beacon B99 ≤ 5 s | 0 / 4 / 8 of 30 | 0 / 3 / 8 of 30 |
| p99 latency (legacy / 2–15 kHz / MFSK) | 900 / 858 / 73 ms | 697 / 858 / 74 ms |
| Chunk-invariant (legacy / 2–15 kHz / MFSK) | no / no / yes | no / yes / yes |
| MFSK median beacon G99 | 10.8 bit/s | 10.5 bit/s |
| False deliveries, all corpora | 0 | 0 |
| Retained room tone | 120 s from 15 arrays | 128 s from 16 arrays |

Every change to a D-CSS outcome, the two E3 changes and the E4 change
reproduce with the harness before this landing's last four fixes (`58f21b8`),
which also changes 60 MFSK delivery outcomes against run 3 (and 795 MFSK
trial rows in some field, mostly latency and start position); those
differences come from applying the clock offset exactly (run 3
rounded it to whole samples, off by up to about 7 ppm and differently for the
two candidates) and from the MFSK detector no longer reading roundoff in
silent windows. Putting the interfering tone on the receiver clock changed 9
MFSK delivery outcomes, all in the 7.3 kHz cell (beacons 73 → 69 of 100;
all three classes 130 → 127 of 180).
Resampling the room tone with the frame changed 31 MFSK delivery outcomes in
measured Mac→phone and back-to-back cells (required-cell beacons 1300 → 1305),
and 100 MFSK trial rows in some field. The sixteenth
room-tone array changed no false-acquisition count. Run 3's own code rerun on
trogdor reproduced run 3 exactly. Details:
[results/RUNS.md](../../scratch/spikes/bootstrap_bearer_c3_11/results/RUNS.md).

### Post hoc exploration (not part of the decision)

Run after the result was seen, to size the next question; it is not evidence
for any geometry
([explore_post_hoc.py](../../scratch/spikes/bootstrap_bearer_c3_11/explore_post_hoc.py),
[post_hoc_exploration.json](../../scratch/spikes/bootstrap_bearer_c3_11/results/run-20261202T135525Z/post_hoc_exploration.json);
rerun beside run 4 with byte-identical output, since it applies no clock offset).
The unchanged MFSK tone plan and code with longer symbols, genie timing, each
measured response and its room tone, 30 beacons per link:

| Symbol / detector skip | beacon airtime | Mac→phone (5 links) | phone→Mac (4 links) |
|---|---|---|---|
| 120 ms / 45 ms (current) | 1.13 s | 72 of 150 | 0 of 120 |
| 240 ms / 165 ms | 2.09 s | 148 of 150 | 45 of 120 |
| 360 ms / 285 ms | 3.05 s | 150 of 150 | 101 of 120 |

The measured chirp correlation peaks were 0.16–0.31 across the nine links.

## What this means

Neither candidate is good enough for control at 2.5 ft in this simulation, and
the MFSK floor is kept because the rule written in advance says to keep the
incumbent when neither meets the bar, not because it met it. Long-guard OFDM
frames crossed a desk in both directions over the air on 2026-12-01 (see
[Across desk air](../research/desk-distance-2026-11-30.md)), while this
comparison's rules did not allow a third candidate. Whether a short OFDM frame
should be considered for control is an open question for the owner, not a
finding of this spike.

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
- The retained room tone is about two minutes of unique audio tiled to an hour.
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
../../../.venv/bin/python -m pytest -q        # 31 tests, synthetic channels only
../../../.venv/bin/python spike.py run --workers 22   # needs ~/dev/cyrinx-artifacts/garage; publishes results/run-<stamp>/; ~9 min on trogdor
../../../.venv/bin/python spike.py report --results results/run-20261202T135525Z   # re-derives decision.json and REPORT.md
../../../.venv/bin/python explore_post_hoc.py results/run-20261202T135525Z          # post hoc table above
../../../.venv/bin/python compare_runs.py results/superseded/20261201T084038Z results/run-20261202T135525Z
```
