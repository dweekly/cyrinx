# Comparison 1: receive-side channel shortening against long guards — 2026-12-02

## In plain English

The desk's echo keeps arriving for 50 to 120 ms, so frames with a short pause (guard)
between symbols lose most of their data, and the desk profiles use 85 to 171 ms guards
instead. A receiver can instead try to cancel the late echo before decoding: a "shortening"
filter learned from sound it already knows. This comparison replayed retained desk recordings
(no new sound was played) and asked whether such a filter makes short-guard frames decode, and
what it costs against a long guard.

The answer on these recordings is **partly, and not reliably enough to replace a long guard**.
A filter trained on an earlier frame of the same recording a few seconds before recovered
every block, or nearly every block, of short-guard frames that recovered nothing as they were:
on the Pixel 7a with both of its microphones, at 16 to 21 ms guards, on 2026-11-10 and
2026-11-22. There it carried about 26 to 34 kbit/s against about 19 kbit/s for the long-guard
frame of the same evening. It did nothing for the Moto G on 2026-11-22 (13 of 600 blocks) and
nothing for either phone at the 5 ms guard that day (0 of 450). A filter trained only on the
frame's own preamble and two training symbols worked only where those known symbols were long
(21 ms guard with an 8,192-point FFT), and a filter trained on a frame from another recording,
even minutes earlier in the same session, recovered almost nothing: the measured response
changed between recordings. Under the rules written before the run, the result is "no": the
filter recovered 49% of scored blocks pooled, against the 90% required.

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
(commit `f0115d1`, before any scored run); run log in
[results/RUNS.md](../../scratch/spikes/channel_shortening_c1/results/RUNS.md).

**Arms, all on the same recorded samples except A3.** The decoder is the C batch demodulator
from this checkout with the clock-corrected receiver on `main` (the released receiver is
reported beside it).

| Arm | Given |
|---|---|
| A0 As decoded | The short-guard frame's recorded audio, all microphones (decoder's automatic two-input selection) |
| A1 Own training | The same audio after a filter trained on that frame's preamble and two training symbols only (no payload sample) |
| A2 Earlier probe | The same audio after a filter trained on one earlier frame of the same recording, used as a known probe (whole transmitted waveform, its recorded audio, and the recording's clock offset measured from frame spacing). The probe's airtime is charged once per K frames |
| A3 Long guard as recorded | A long-guard frame of the same session, decoded as it is: a different recording |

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

## Results (run 2, `results/run-20261203T031622Z`)

**S1 was excluded by its preregistered integrity check.** Those two sessions were sent with a
341 ms post-chirp guard that this checkout's encoder does not produce, so the rebuilt known
waveform does not match the recording. With S1 gone, no scored session pairs short and long
guards in both directions; the only like-for-like long-guard arm left is the S2 evening.

### Blocks recovered, short-guard frames (clock-corrected receiver)

| Session | Phone | Guard | A0 as decoded | A1 own training | A2 earlier probe |
|---|---|---|---:|---:|---:|
| S2 evening | Pixel, 2 mics | 16 ms (4096/768) | 0/110 | 0/110 | 55/55 |
| S2 evening | Pixel, 2 mics | 21 ms (8192/1024) | 36/116 | 58/116 | 58/58 |
| S2 rotated | Pixel, 2 mics | 16 ms | 0/550 | 4/550 | 161/275 |
| S2 rotated | Pixel, 2 mics | 21 ms | 6/580 | 448/580 | 267/290 |
| S3 11-22 (a) | Moto / Pixel | 5 ms (profiles 7, 2) | 0/300, 0/300 | 0/300, 0/300 | 0/225, 0/225 |
| S3 11-22 (c) | Moto / Pixel | 16 ms (profiles 6, 1) | 0/300, 0/300 | 0/300, 0/300 | 0/225, 223/225 |
| S3 11-22 (d) | Moto / Pixel | 16 ms | 0/450, 0/450 | 0/450, 0/450 | 13/375, 373/375 |
| **Pooled** | | | **42/3456 (1.2%)** | **510/3456 (14.8%)** | **1150/2328 (49.4%)** |

A2 has no result for the first frame of each recording (18 frames: nothing earlier to train
on). The released receiver recovered 0, 12 and 757 blocks in the three arms.

### Goodput against the long guard (kbit/s of frame airtime)

| Session | Arm | Frames | Median | Minimum |
|---|---|---:|---:|---:|
| S2 evening | A3 long guard, 16-QAM r1/2, 16,384 / 8,192 (384/390 blocks) | 10 | 18.91 | 17.45 |
| S2 evening | A2, 16 ms guard, probe charged once per 8 frames | 1 | 26.52 | 26.52 |
| S2 evening | A2, 21 ms guard, probe charged once per 8 frames | 1 | 26.61 | 26.61 |
| S2 evening | the same, probe charged every frame | 1 | 14.92 to 14.97 | |
| S2 rotated | A2, 21 ms guard, once per 8 frames | 5 | 26.15 | 17.89 |
| S2 rotated | A2, 16 ms guard, once per 8 frames | 5 | 24.59 | 0.00 |
| S2 rotated | A1, 21 ms guard (no extra airtime) | 10 | 26.32 | 15.48 |
| S3 Pixel | A2, 16 ms guard, profile 1 or 6 (16-QAM r3/4), once per 8 frames | 8 | about 34 | |
| S3 Moto | A2, same | 8 | about 0 | |

The rotated session recorded long guards only at 64-QAM r3/4 and 256-QAM, which recovered
15 of 780 to 119 of 870 blocks: not a like-for-like long-guard arm, reported for context only.
For S3 the long-guard arm is quoted, not decoded: on the same day, about 9.5 hours earlier
and at a placement not recorded as the same, 4.224 s QPSK rate-1/2 frames with an 8,192-sample
guard recovered every dense control block on both phones
([2026-11-22 note](../research/receiver-tracking-and-acoustic-acks-2026-11-22.md)).

### Age of the training (microphone 0 only, every available probe)

| Probe relation to the test frame | Test frames | Recovered |
|---|---:|---:|
| Same recording, about 4 s earlier | 12 | 283/678 (41.7%) |
| Same session, an earlier recording (minutes) | 12 | 42/678 (6.2%) |
| Earlier session at the same placement (minutes to hours) | 12 | 0/678 |
| Afternoon 2.5 ft sessions to evening or rotated | 144 | 0/8136 |
| Evening to rotated (pose change, about 12 h) | 100 | 0/5650 |

Every probe here fitted its own recording at 14 to 24 dB, so the failures are not a bad
estimate, with one exception: the first frames of the two excluded 341 ms-guard sessions,
used as probes in the "afternoon to evening or rotated" rows, fitted at about 0.3 dB (their
waveform cannot be rebuilt) and are invalid; every other probe in those rows also recovered
nothing, so removing them leaves the row at 0. A post hoc check (`diag_stationarity.py`, not part of the decision) compared the
estimated responses directly: two frames of one rotated-session recording were 0.87 to 0.96
alike (normalized cross-correlation peak), consecutive recordings of the same cell 0.17 to
0.88. Within a 2.5 ft session the figures were about 0.6 to 0.7 both within and between
recordings. The response the receiver sees changed between recordings of the same session.
Whether the room, the phone's capture path (each recording reopens it) or the Mac's output
changed was not separated.

### Filter figures and sensitivity

- **Length.** A2 on S2 recovered 541 of 678 blocks at 65,536 taps, 502 at 16,384, 80 at 4,096
  and 0 at 1,024. The useful filters are long and mostly anticipatory: their first tap sat
  about 31,000 to 37,000 samples (0.65 to 0.77 s) before the main path, so a receiver would
  buffer that much audio before demodulating.
- **Target window.** A single-tap target (full equalization) recovered 624 of 678, more than
  the preregistered 200-sample window (541); windows nearly as long as the guard (728 and 984
  samples) recovered 55 of 330 and 63 of 348. This was seen after the run and was not used to
  choose anything.
- **Regularization.** lam from 1e-3 to 1e-1 gave 535 to 541; the estimator ridge at 3e-3 gave
  544. A shorter response estimate (4,800 samples) gave 329.
- **Shortening and noise enhancement.** On A2's Pixel frames the filter put 28 to 31 dB more
  of the combined response inside the target window than outside; the noise-enhancement factor
  was about -0.8 dB relative to the better single microphone (the two-microphone combining
  gains more than the tilt costs). On the Moto (one microphone) it was 2.5 to 2.7 dB, with
  18 to 19 dB of shortening that did not decode.
- **Own training.** A1's fit on its own known samples was 4 to 26 dB; it decoded only the
  21 ms, 8,192-point frames, whose known preamble and training symbols span 24,576 samples
  (0.51 s), and essentially nothing where they span 15,872 (4,096-point FFT) or 10,720
  (profile 2) samples.

## What this does and does not show

- It shows that on this desk a pre-FFT filter can turn a short-guard frame that decodes
  nothing into one that decodes, on retained recordings, for the Pixel 7a with two
  microphones, when trained on a known frame seconds earlier in the same recording, and that
  this then delivers more payload per second of airtime than the long-guard frame of the same
  evening (one frame per cell there; the comparison rests on very few frames).
- It shows that it does not do so reliably: it failed for the Moto G on 2026-11-22, failed at
  5 ms guards that day for both phones, and failed whenever the training came from a different
  recording, even minutes apart in the same session.
- It shows that own-frame training needs about half a second of known signal before it helps
  at this desk.
- It does not show anything over the air, with motion, in another room, or with a filter
  running live. The probe filters were trained on whole known frames: a live receiver would
  need a known probe (or a frame whose every block verified) shortly before, on the same
  capture stream.
- It does not decide between the filter and long guards: the like-for-like long-guard arm
  exists for one session, the preregistered S1 pairing could not be scored, and the filter's
  results depend on the phone and the day.
- The Codex review's point stands: `scratch/reverb_fde_vs_cp.py` was not used.

## What an integration would have to prove next

1. A live receiver that keeps a filter from a known probe on the same continuous capture,
   with the probe's cost and the buffering latency (about 0.7 s) counted, decoding short-guard
   frames over the air on both phones in both directions.
2. That the response does not change between consecutive transmissions on one open capture
   stream (the change seen here was between recordings that each reopened the capture).
3. Another room, and the Moto G with its one microphone, before any claim beyond the Pixel.

## Reproduction

```sh
ln -s /path/to/main/checkout/.venv .venv          # in a worktree
./scripts/test-research.sh                          # builds the codec; runs this spike's tests too
cd scratch/spikes/channel_shortening_c1
../../../.venv/bin/python spike.py run --inputs results/run-20261203T031622Z/inputs.json
                                                    # ~25 min on an M4; needs ~/dev/cyrinx-artifacts/garage
../../../.venv/bin/python spike.py report results/run-20261203T031622Z
../../../.venv/bin/python diag_stationarity.py ladder-desk-rotated-repeat6-down-20261111T102846 16qam-full-g21
```

`run` refuses to start if any input's SHA-256 differs from the recorded `inputs.json`.
Nothing in the pipeline is random.
