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
almost nothing for the Moto G on 2026-11-22 (11 of 600 blocks) and nothing for either phone at
the 5 ms guard that day (0 of 450). Charging one training frame to each tested frame (on the
evening, exactly what was recorded: one training frame, then one tested frame), the filter
delivered about 15 kbit/s against about 19 kbit/s for the long-guard frame of the same evening;
only if one training frame served eight frames, which no recording tested, would it reach about
26 kbit/s. A filter trained only on the frame's own preamble and two training symbols helped
mostly on the 21 ms, 8,192-point frames, and on two of the 16 ms frames. A filter trained on a frame from another
recording transferred poorly: 76 of 1,356 blocks minutes later in the same session (most of them
on two frames, 33 and 39 of 58) and nothing across sessions; the measured response changed
between recordings. Under the rule written before the run, the result is "no": 49% of scored
blocks pooled, against 90% required.

Everything here is retained-replay evidence: recorded audio decoded again offline. None of it
is an over-the-air result for the filter. The result is run 5. Three review rounds found
defects in how earlier runs measured, and each was corrected and the run repeated; run 5, the
correction after the third round, was not reviewed again. Findings that did not change the
measurement are in the follow-up issue linked from the pull request (#233).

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

## Results (run 5, `results/run-20261203T063017Z`)

Run 5 is the result; runs 1 to 4 are kept as superseded (run log). The third review round
(after the decision on the second round's escalation) found that own training could still see
payload on a path earlier than the alignment (another microphone arrived 878 samples early) and
that the age analysis left out the level-sweep sessions; run 5 fixes both. Against run 4 only A1
and the age analysis's coverage changed. Run 1 had a clock-estimate
defect. The first Codex review round found that run 2's clock estimate used frames not yet
received and samples past the training symbols, that own training used the payload-dependent
transmitted prefix, and scoring and labelling faults; run 3 fixed those. The second round
found that run 3's causal clock estimate refused to pair a scrambled and an unscrambled
profile of one geometry, and could still see payload on a path earlier than the strongest; run
4 fixed those. Pooled A2: 1,150 (run 2), 1,071 (run 3), 1,149 (runs 4 and 5) of 2,328. The
second round's verdict was ESCALATE; the coordinator, under David's delegation, decided for the
run 4 clock rule.

**S1 was excluded by its preregistered integrity check.** Those two sessions were sent with a
341 ms post-chirp guard that this checkout's encoder does not produce, so the rebuilt known
waveform does not match the recording. With S1 gone, no scored session pairs short and long
guards in both directions; the only like-for-like long-guard arm left is the S2 evening.

### Blocks recovered, short-guard frames (clock-corrected receiver)

| Session | Phone | Guard | A0 as decoded | A1 own training | A2 earlier probe |
|---|---|---|---:|---:|---:|
| S2 evening | Pixel, 2 mics | 16 ms (4096/768) | 0/110 | 0/110 | 55/55 |
| S2 evening | Pixel, 2 mics | 21 ms (8192/1024) | 36/116 | 58/116 | 58/58 |
| S2 rotated | Pixel, 2 mics | 16 ms | 0/550 | 77/550 | 161/275 |
| S2 rotated | Pixel, 2 mics | 21 ms | 6/580 | 399/580 | 267/290 |
| S3 11-22 (a) | Moto / Pixel | 5 ms (profiles 7, 2) | 0/300, 0/300 | 0/300, 0/300 | 0/225, 0/225 |
| S3 11-22 (c) | Moto / Pixel | 16 ms (profiles 6, 1) | 0/300, 0/300 | 0/300, 0/300 | 0/225, 224/225 |
| S3 11-22 (d) | Moto / Pixel | 16 ms | 0/450, 0/450 | 0/450, 0/450 | 11/375, 373/375 |
| **Pooled, all frames** | | | 42/3456 (1.2%) | 534/3456 (15.5%) | 1149/2328 (49.4%) |
| **Pooled, the 34 frames with an A2 result** | | | **24/2328 (1.0%)** | **318/2328 (13.7%)** | **1149/2328 (49.4%)** |

A2 has no result for the first frame of each recording (18 frames: nothing earlier to train
on). The released receiver recovered 0, 25 and 756 blocks in the three arms over all frames.
The filter was applied to the decoder's window (4,096 samples before the frame, 8,000 after),
so a 65,536-tap filter saw zeros where neighbouring audio existed; the review measured that
filtering the whole recording instead changed two frames by one block each. A continuous
receiver would filter the stream.

### Goodput against the long guard (application kbit/s of frame airtime)

Delivered application bits: a zero-padded 128-byte record counts 1,024 bits when its first
block verifies, however many padding blocks also verify.

| Session | Arm | Frames | Median | Minimum |
|---|---|---:|---:|---:|
| S2 evening | A3 long guard, 16-QAM r1/2, 16,384 / 8,192, `evening-repeat4`, 1 mic (384/390 blocks) | 10 | 18.91 | 17.45 |
| S2 evening | A2, 16 or 21 ms guard, probe charged to the frame (one probe, one tested frame: as recorded) | 2 | 14.92 to 14.97 | |
| S2 evening | A2, same, probe charged once per 8 frames (projection) | 2 | 26.52 to 26.61 | |
| S2 rotated | A2, 21 ms guard, probe charged to the frame | 5 | 14.71 | 10.06 |
| S2 rotated | A1, 21 ms guard (no extra airtime) | 10 | 22.71 | 8.77 |
| S3, Pixel dense frames, 16 ms guard, 16-QAM r3/4 | A2, probe charged to each frame (once per 8 frames) | 4 | 19.1 (33.9) | 18.7 (33.2) |

K = 1 is the cost of an isolated probe and tested frame. It matches the S2 recordings, where
each recording held one probe and one tested frame; in S3 one probe frame served up to three
later frames, so there K = 1 overstates the cost the recording paid and K = 8 is a projection.
On the S2 evening, the preregistered rule ("A2's minimum at K = 8 at least 1.05 times A3's
median") is met by the projection (26.5 against 19.9), with one frame per cell; the measured
case (K = 1) is below the long guard. A microphone-0-only replay of the same two evening frames
(the age analysis's "same recording" row) also recovered them, so the two-microphone filter is
not what separates them from the one-microphone A3. The rotated session recorded long guards only
at 64-QAM r3/4 and 256-QAM (0/1,040, 0/1,170, 15/780 and 119/870 blocks): context, not a comparator. For S3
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
| Same session, an earlier recording (minutes) | 24 | 24 | 76/1356 (5.6%): 33/58 and 39/58 on the two evening 21 ms frames (17 and 19 unfiltered), 0 to 3 elsewhere |
| Earlier session at the same placement (2 min to 6 h) | 4 | 12 | 0/678 |
| Afternoon 2.5 ft session to evening or rotated, same band | 24 | 216 | 0/12204 |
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

- **Length.** A2 on S2 recovered 541 of 678 blocks at 65,536 taps, 502 at 16,384, 78 at 4,096
  and 0 at 1,024. The 78 at 4,096 taps include 53 of 58 on one evening 21 ms frame (19 as it
  was), so shorter filters are not useless everywhere; pooled, recovery falls steeply below
  16,384. The useful filters are mostly anticipatory: their first tap sat 31,982 to 35,843
  samples (0.67 to 0.75 s) before the main path, so a receiver would buffer that much audio.
- **Target window.** A single-tap target (full equalization) recovered 624 of 678, more than
  the preregistered 200-sample window (541); windows nearly as long as the guard (728 and 984
  samples) recovered 55 of 330 and 63 of 348. Seen after the run; not used to choose anything.
- **Regularization.** lam from 1e-3 to 1e-1 gave 535 to 539; the estimator ridge at 3e-3 gave
  544. A shorter response estimate (4,800 samples) gave 329.
- **Shortening and noise enhancement.** With the Pixel's two microphones the filter put 27 to
  32 dB more of the combined response inside the target window than outside, with a
  noise-enhancement factor of -2.0 to +0.2 dB relative to the better single microphone. On the
  Moto (one microphone) it was 18 to 19 dB of shortening and +2.5 to +2.7 dB of noise
  enhancement, and the frames did not decode.
- **Own training.** A1's fit on its own known samples was 4 to 35 dB. On the scoring split it
  helped most on the 21 ms, 8,192-point frames (399 of 580 rotated, 58 of 116 evening), whose
  preamble and training symbols span 24,576 samples; on the 16 ms 4,096-point frames it recovered
  77 of 550 (31 and 32 of 55 on two frames, little on the rest) and on the registered profiles
  nothing. FFT size, guard and recording varied together, so this does
  not isolate training length; on the development split it recovered 12 of 24 blocks of one 16 ms
  frame with about 0.25 s of training.

## What this does and does not show

- It shows that on this desk a pre-FFT filter trained on a known frame seconds earlier in the
  same recording can turn short-guard frames that decode almost nothing into frames that mostly
  decode, on retained recordings, for the Pixel 7a with two microphones.
- It shows that this is not reliable: it failed for the Moto G on 2026-11-22, failed at 5 ms
  guards that day for both phones, and transferred poorly when the training came from a different
  recording: 33 and 39 of 58 on two frames minutes later in the same session, little or nothing
  on the rest, and nothing across sessions.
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
../../../.venv/bin/python spike.py run --inputs results/run-20261203T063017Z/inputs.json
                                                    # ~18 min on an M4; needs ~/dev/cyrinx-artifacts/garage
../../../.venv/bin/python spike.py report results/run-20261203T063017Z
../../../.venv/bin/python diag_stationarity.py ladder-desk-rotated-repeat6-down-20261111T102846 16qam-full-g21
```

`run` refuses to start if any input's SHA-256 (recordings and the screen runs' metadata)
differs from the recorded `inputs.json`. Nothing in the pipeline is random.
