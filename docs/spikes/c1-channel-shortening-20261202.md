# Comparison 1: receive-side channel shortening against long guards — 2026-12-02

## In plain English

The desk's echo keeps arriving for 50 to 120 ms, so frames with a short pause (guard)
between symbols lose most of their data, and the desk profiles use 85 to 171 ms guards
instead. A receiver can instead try to cancel the late echo before decoding, with a
"shortening" filter learned from sound it already knows. This comparison replayed retained
desk recordings (no new sound was played) and asked whether such a filter makes short-guard
frames decode, and what it costs against a long guard.

The answer on these recordings is **partly, and not reliably enough to replace a long guard**.
A filter trained on a known frame a few seconds earlier in the same recording recovered most
blocks of short-guard frames that recovered almost nothing as they were, on the Pixel 7a with
both of its microphones at 16 and 21 ms guards (on 2026-11-10 and 2026-11-22). It recovered
almost nothing for the Moto G on 2026-11-22 (9 of 600 blocks) and nothing for either phone at
the 5 ms guard that day (0 of 450). Charging the training frame to each tested frame, as the
recordings actually did, the filter delivered about 15 kbit/s against about 19 kbit/s for the
long-guard frame of the same evening; only if one training frame served eight frames, which no
recording tested, would it reach about 26 kbit/s. A filter trained only on the frame's own
preamble and two training symbols helped only on the 21 ms, 8,192-point frames. A filter
trained on a frame from another recording, even minutes earlier in the same session, recovered
little or nothing: the measured response changed between recordings. Under the rule written
before the run, the result is "no": 46% of scored blocks pooled, against 90% required.

Everything here is retained-replay evidence: recorded audio decoded again offline. None of it
is an over-the-air result for the filter.

## What was asked

On this desk's recordings, can a regularized channel-shortening filter before the FFT,
trained only on what a receiver would legitimately have (the frame's own preamble and
training symbols, or an earlier frame at the same placement), make short-guard frames decode,
and what does it cost against a long guard? Report blocks recovered, noise enhancement,
sensitivity to the regularization and target window, the filter length needed, delivered
bits per second counting training time, and how the benefit decays with the age of the
training.

## Method

Preregistered in
[PREREGISTRATION.md](../../scratch/spikes/channel_shortening_c1/PREREGISTRATION.md)
(commit `f0115d1`, before any scored run); run log, including two superseded runs, in
[results/RUNS.md](../../scratch/spikes/channel_shortening_c1/results/RUNS.md).

**Arms, all on the same recorded samples except A3.** The decoder is the C batch demodulator
from this checkout with the clock-corrected receiver on `main` (the released receiver is
reported beside it).

| Arm | Given |
|---|---|
| A0 As decoded | The short-guard frame's recorded audio, all microphones (decoder's automatic two-input selection) |
| A1 Own training | The same audio after a filter trained on the frame's received preamble and two training symbols against a reference copy of those symbols made with a fixed payload (the transmitted copy depends slightly on the payload through the transmitter's clip) |
| A2 Earlier probe | The same audio after a filter trained on the nearest earlier frame of the same recording, used as a known probe (its whole transmitted waveform and recorded audio), with the recording's clock offset measured from the received known prefixes of frames that had arrived by the time the tested frame is decoded |
| A3 Long guard as recorded | A long-guard frame of the same evening, decoded as it is: a different recording (`evening-repeat4`, microphone 0 only, 16-QAM rate 1/2 like the tested frames, about 30 min earlier) |

**Filter** (`teq.py`): ridge least-squares estimate of the room response (delays -1,000 to
+12,000 samples for A2; -800 to +8,000 for A1); target response = the 200-sample window of
the strongest microphone's response holding most energy; per-microphone frequency-domain
filters W_m = C conj(H_m)/s_m / (sum |H_m|^2/s_m + lam mean), summed into one channel (so two
microphones are combined by the filter); 65,536 taps, cut where they hold most energy.
Parameters were chosen on the development recordings only.

**Split.** Development: `scrambler-air-20261130-a` (already examined by the 2026-11-30 Codex
analysis) and the first two 2026-11-10 ladder sessions. Scoring: S1 a later 2026-11-10 pair of
sessions in both directions, S2 the evening and next-morning rotated sessions (Pixel, pose
change), S3 three 2026-11-22 screen runs (both phones, registered profiles with 5 ms and 16 ms
guards).

## Results (run 3, `results/run-20261203T034302Z`)

Run 3 is the result. Run 1 had a clock-estimate defect; run 2 was repeated after the Codex
review found that the clock estimate used frames that had not yet arrived and samples past the
training symbols, that own training used the transmitted (payload-dependent) prefix, and four
scoring and labelling faults (run log). Pooled A2 went from 1,150 (run 2) to 1,071 of 2,328
blocks, mostly on the Pixel's 2026-11-22 frames, where the causal clock estimate is less exact.

**S1 was excluded by its preregistered integrity check.** Those two sessions were sent with a
341 ms post-chirp guard that this checkout's encoder does not produce, so the rebuilt known
waveform does not match the recording. With S1 gone, no scored session pairs short and long
guards in both directions; the only like-for-like long-guard arm left is the S2 evening.

### Blocks recovered, short-guard frames (clock-corrected receiver)

| Session | Phone | Guard | A0 as decoded | A1 own training | A2 earlier probe |
|---|---|---|---:|---:|---:|
| S2 evening | Pixel, 2 mics | 16 ms (4096/768) | 0/110 | 0/110 | 55/55 |
| S2 evening | Pixel, 2 mics | 21 ms (8192/1024) | 36/116 | 58/116 | 58/58 |
| S2 rotated | Pixel, 2 mics | 16 ms | 0/550 | 5/550 | 161/275 |
| S2 rotated | Pixel, 2 mics | 21 ms | 6/580 | 448/580 | 266/290 |
| S3 11-22 (a) | Moto / Pixel | 5 ms (profiles 7, 2) | 0/300, 0/300 | 0/300, 0/300 | 0/225, 0/225 |
| S3 11-22 (c) | Moto / Pixel | 16 ms (profiles 6, 1) | 0/300, 0/300 | 0/300, 0/300 | 0/225, 224/225 |
| S3 11-22 (d) | Moto / Pixel | 16 ms | 0/450, 0/450 | 0/450, 0/450 | 9/375, 298/375 |
| **Pooled, all frames** | | | 42/3456 (1.2%) | 511/3456 (14.8%) | 1071/2328 (46.0%) |
| **Pooled, the 34 frames with an A2 result** | | | **24/2328 (1.0%)** | **284/2328 (12.2%)** | **1071/2328 (46.0%)** |

A2 has no result for the first frame of each recording (18 frames: nothing earlier to train
on). A frame with no earlier frame of its own geometry in the recording has no clock estimate
(`-d`, slot 1: profile 1 after a profile 6 frame) and recovered nothing on either phone. The released receiver recovered 0, 12 and 682 blocks in the three arms over all frames.

### Goodput against the long guard (application kbit/s of frame airtime)

Delivered application bits: a zero-padded 128-byte record counts 1,024 bits when its first
block verifies, however many padding blocks also verify.

| Session | Arm | Frames | Median | Minimum |
|---|---|---:|---:|---:|
| S2 evening | A3 long guard, 16-QAM r1/2, 16,384 / 8,192, `evening-repeat4`, 1 mic (384/390 blocks) | 10 | 18.91 | 17.45 |
| S2 evening | A2, 16 or 21 ms guard, probe charged to the frame (as recorded) | 2 | 14.92 to 14.97 | |
| S2 evening | A2, same, probe charged once per 8 frames (projection) | 2 | 26.52 to 26.61 | |
| S2 rotated | A2, 21 ms guard, probe charged to the frame | 5 | 14.71 | 9.81 |
| S2 rotated | A1, 21 ms guard (no extra airtime) | 10 | 26.32 | 15.48 |
| S3, Pixel dense frames, 16 ms guard, 16-QAM r3/4 | A2, probe charged to the frame (once per 8 frames) | 4 | 18.8 (33.5) | 0.0 (0.0) |

On the S2 evening, the preregistered rule ("A2's minimum at K = 8 at least 1.05 times A3's
median") is met by the projection (26.5 against 19.9), with one frame per cell; the measured
case (K = 1) is below the long guard. A microphone-0-only replay of the same two evening frames
(the age analysis's "same recording" row) also recovered them, so the two-microphone filter is
not what separates them from the one-microphone A3. The rotated session recorded long guards only
at 64-QAM r3/4 and 256-QAM (15 of 780 to 119 of 870 blocks): context, not a comparator. For S3
the long-guard arm is quoted, not decoded: the same day, about 9.5 hours earlier and at a
placement not recorded as the same, 4.224 s QPSK rate-1/2 frames with an 8,192-sample guard
recovered every dense control block on both phones
([2026-11-22 note](../research/receiver-tracking-and-acoustic-acks-2026-11-22.md)).

### Age of the training (microphone 0 only)

Ladder recordings carry no timestamp of their own, so ages within a session are given by
relation; between sessions by the sessions' start times. Distinct tested frames and
probe-frame pairs are both shown.

| Probe relation to the tested frame | Distinct frames | Pairs | Recovered |
|---|---:|---:|---:|
| Same recording, about 4 s earlier | 12 | 12 | 283/678 (41.7%) |
| Same session, an earlier recording (minutes) | 24 | 24 | 76/1356 (5.6%) |
| Earlier session at the same placement (2 min to 6 h) | 4 | 12 | 0/678 |
| Afternoon 2.5 ft session to evening or rotated, same band | 24 | 96 | 0/5424 |
| Evening to rotated (pose change, about 12 h) | 20 | 100 | 0/5650 |

Excluded from those rows and listed apart in the report: 24 pairs whose probe was the first
frame of an excluded 341 ms-guard session (its whole frame cannot be rebuilt; fit about
0.3 dB), and 24 pairs whose probe covered only 8 to 23 kHz (from `2p5ft-pass3`), which removes
the tested frame's lower carriers whatever the room does; all of them recovered nothing. Every
other probe fitted its own recording at 13 to 24 dB, so the failures are not a bad estimate. A
post hoc check (`diag_stationarity.py`, not part of the decision) compared estimated
responses directly: two frames of one rotated-session recording were 0.87 to 0.96 alike
(normalized cross-correlation peak), consecutive recordings of the same cell 0.17 to 0.88;
within a 2.5 ft session both figures were about 0.6 to 0.7. The response the receiver sees
changed between recordings. Whether the room, the phone's capture path (each recording reopens
it) or the Mac's output changed was not separated.

### Filter figures and sensitivity

- **Length.** A2 on S2 recovered 540 of 678 blocks at 65,536 taps, 502 at 16,384, 80 at 4,096
  and 0 at 1,024. The 80 at 4,096 taps include 54 of 58 on one evening 21 ms frame (19 as it
  was), so shorter filters are not useless everywhere; pooled, recovery falls steeply below
  16,384. The useful filters are mostly anticipatory: their first tap sat 31,982 to 35,843
  samples (0.67 to 0.75 s) before the main path, so a receiver would buffer that much audio.
- **Target window.** A single-tap target (full equalization) recovered 624 of 678, more than
  the preregistered 200-sample window (540); windows nearly as long as the guard (728 and 984
  samples) recovered 55 of 330 and 63 of 348. Seen after the run; not used to choose anything.
- **Regularization.** lam from 1e-3 to 1e-1 gave 535 to 540; the estimator ridge at 3e-3 gave
  544. A shorter response estimate (4,800 samples) gave 329.
- **Shortening and noise enhancement.** With the Pixel's two microphones the filter put 22 to
  32 dB more of the combined response inside the target window than outside, with a
  noise-enhancement factor of -3.3 to +0.2 dB relative to the better single microphone. On the
  Moto (one microphone) it was 16 to 19 dB of shortening and +2.5 to +4.3 dB of noise
  enhancement, and the frames did not decode.
- **Own training.** A1's fit on its own known samples was 4 to 26 dB. On the scoring split it
  helped only the 21 ms, 8,192-point frames (448 of 580 rotated, 58 of 116 evening), whose
  preamble and training symbols span 24,576 samples; it did not help the 16 ms 4,096-point
  frames or the registered profiles. FFT size, guard and recording varied together, so this does
  not isolate training length; on the development split it recovered 12 of 24 blocks of one 16 ms
  frame with about 0.25 s of training.

## What this does and does not show

- It shows that on this desk a pre-FFT filter trained on a known frame seconds earlier in the
  same recording can turn short-guard frames that decode almost nothing into frames that mostly
  decode, on retained recordings, for the Pixel 7a with two microphones.
- It shows that this is not reliable: it failed for the Moto G on 2026-11-22, failed at 5 ms
  guards that day for both phones, and failed whenever the training came from a different
  recording, even minutes apart in the same session.
- It does not show that the filter delivers more than a long guard. Measured as recorded (one
  training frame per tested frame) it delivered less than the same evening's long-guard frame;
  it delivered more only in the projection where one training frame serves eight, which no
  recording tested and which the change between recordings argues against.
- It does not show anything over the air, with motion, in another room, or with a filter
  running live.
- The Codex review's point stands: `scratch/reverb_fde_vs_cp.py` was not used.

## What an integration would have to prove next

1. A live receiver that keeps a filter from a known probe on one continuous capture stream,
   with the probe's airtime and about 0.7 s of buffering counted, decoding short-guard frames
   over the air on both phones in both directions.
2. That the response does not change between consecutive transmissions on one open capture
   stream (the change seen here was between recordings that each reopened the capture).
3. The Moto G with its one microphone, and another room, before any claim beyond the Pixel.

## Reproduction

```sh
ln -s /path/to/main/checkout/.venv .venv          # in a worktree
./scripts/test-research.sh                          # builds the codec; runs this spike's tests too
cd scratch/spikes/channel_shortening_c1
../../../.venv/bin/python spike.py run --inputs results/run-20261203T034302Z/inputs.json
                                                    # ~12 min on an M4; needs ~/dev/cyrinx-artifacts/garage
../../../.venv/bin/python spike.py report results/run-20261203T034302Z
../../../.venv/bin/python diag_stationarity.py ladder-desk-rotated-repeat6-down-20261111T102846 16qam-full-g21
```

`run` refuses to start if any input's SHA-256 (recordings and the screen runs' metadata)
differs from the recorded `inputs.json`. Nothing in the pipeline is random.
