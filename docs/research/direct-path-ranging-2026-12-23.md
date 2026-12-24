# Direct sound against reflections, per device pair, 2026-12-23

## In plain English

When one device hears another, the sound arrives several times: straight from the speaker, then
bounced off the desk, the monitor and the walls. The receiver and the distance estimate both need
the straight one. If a bounce is louder, a rule that picks "the loudest" or "at least a third of the
loudest" can pick the wrong one. This measures how loud the straight sound is against the loudest
bounce between a Mac, a Pixel 7a and a Moto G on one bench, how much that changes from one try to
the next, and which test sound shows it best.

**Status: measured once, one bench. The method was written and committed before the scored runs, and the results follow it.**

## Question

For each ordered pair of devices, what is the ratio of the first arrival to the strongest later
arrival, and how stable is it? Two decisions lean on it: pull request #231 accepts an arrival at
least 0.35 of the peak, a fraction chosen on the retained corpus, and issue #240 reports that
two-way ranging (which uses 0.5) returns a consistent wrong distance when the direct sound is weaker.

## Design

- One **run**: both phones record continuously while the Mac, the Pixel and the Moto each play the
  same seven sweeps once, each in its own 5-second slot. The Mac also plays an identical timing
  probe before the first slot and after the last (17 s apart), and one sweep from each speaker alone.
- **Four of the six ordered pairs.** The Mac's microphone could not be opened from the session that
  ran this (the call hung; microphone permission reads "not determined"), so the Mac only plays:
  Mac to each phone, and the phones both ways. The Pixel to Mac and Moto to Mac directions, and the
  Mac's two-way distances, are **not measured**.
- **Sweeps**: linear, the codec's preamble construction at the desk profiles' amplitude 0.5, the same
  signal on both output channels (as the link plays). `frame` 2 to 16 kHz (at 4096 samples, the
  preamble PR #231's rule sees), `wide` 300 Hz to 18 kHz, `low` 300 Hz to 5 kHz, each 4096 samples
  (85 ms) and 16384 (341 ms); and `down`, the 4096-sample frame sweep reversed, a control: an
  artefact of harmonic distortion would move or vanish. 250 ms of silence after each.
- **Volumes**: phones as found (Pixel 25 of 25, Moto 15 of 15) and lower (13 and 8), restored and
  read back. **The Mac stays at 50 % throughout**: it was found at 94 %, a shakedown lowered it, and
  this Mac's guard against changing shared audio settings then stopped both restoring and varying it.
- **Repeats**: 10 per phone volume, 20 runs. The two runs of a repeat share their transmitter and
  sweep orders; every sweep passes through every position; seed 20261223
  (`direct-path-ranging-2026-12-23-plan.json`). The ten repeats are the replication units:
  microphones, directions and sweeps inside a run are not independent.
- **Counting**: all 20 planned runs are reported. A run in which any device failed is a failure and is
  not replaced. Shakedowns are kept apart and not scored into the result.

## Scoring

1. **First arrival.** The recording is divided by the sweep's spectrum with a Hann weight over the
   band. The first arrival is the earliest local maximum within 30 ms before the strongest that
   reaches 0.10 of it and 6 times the noise just before. It is **settled** when 0.05 and 0.20 give the
   same arrival within 5 samples. A sweep is **heard** only at 26 dB over the noise and where the rest
   of its block says it should be; otherwise it is counted as not heard, not measured.
2. **Two ratios.** *First over strongest later*: the first arrival over the strongest later local peak
   within 100 ms (or none resolved). *Early group over echo*: the strongest peak in the first
   millisecond over the strongest after 2 ms. The second was added after shakedown 2, before any
   scored run, because the first millisecond holds several arrivals (two Mac speakers, the desk),
   and confusing those costs centimetres where taking a later echo costs metres.
3. **The codec's own quantity.** For PR #231's rule (absolute correlation, 0.35, 8 times the median),
   its early-over-strongest ratio, its noise test and the lag it picks, for a guard of 4096 samples
   (profiles 11 and 12) and 8192 (profile 14). This is the coarse chirp step only, not a decode.
4. **Rules compared** by lateness against the first arrival: `rangefind.py`'s (envelope, 0.5, 30 ms),
   PR #231's and the strongest peak. **Late** is over 5 cm; **took an echo** is over 1.5 ms (50 cm).
5. **Distance.** Pixel to Moto two-way. Clock rates come from the two identical Mac probes in the same
   run; the same sweep in the Mac's block checks for dropouts between them.
6. **Independent check.** The phones' own sweeps tie their clocks together, which gives how much
   farther the Mac is from the Pixel than from the Moto. That cannot exceed the phones' distance (the
   triangle inequality, 10 cm allowed). It catches an echo mistaken for the direct sound; it cannot
   catch an error of a few centimetres, and passing it does not prove the first arrival is direct.

## Review before the scored runs

An independent review (Codex, read-only) said to hold the first version. Accepted: clock rates were fitted
across different sweeps, which can turn a path difference into drift (now identical probes); missing
sweeps became measurements (now a validity test); a reflection was always reported (now optional); the
ratio was not the codec's quantity (now both); guard of profile 14; amplitude; unbalanced order;
microphones summed before detection; promised checks not coded; single-speaker and reversed-sweep
controls. Not done: measuring the geometry independently (nobody is at the bench).

## What this cannot show

One room, one placement, not inspected today; repeats measure the stability of the equipment and
room, not of placement. True distances are not known. The phones' speaker-to-own-microphone distance
(2 cm) and the air temperature (20 C, about 0.2 % of distance per degree) are assumed. A first
arrival below 0.05 of the strongest would be missed by every threshold here. A coloured speaker or
microphone can put a weak precursor before the true arrival. The Moto delivers one microphone on
both channels. The Mac was at 50 %, below the 94 % it is normally left at.

## Reproduction

```sh
.venv/bin/python -m pytest scratch/garage/test_direct_path.py -q
.venv/bin/python scratch/garage/direct_path.py plan --out docs/research/direct-path-ranging-2026-12-23-plan.json
.venv/bin/python scratch/garage/direct_path.py record --plan docs/research/direct-path-ranging-2026-12-23-plan.json --dir ~/dev/cyrinx-artifacts/garage/direct-path-20261223/scored
.venv/bin/python scratch/garage/direct_path.py score ~/dev/cyrinx-artifacts/garage/direct-path-20261223/scored
```

## Results, 2026-12-23 17:20 to 17:28 PST

20 of 20 planned runs completed, none failed; every sweep was heard. Method commit `89a8826`, tree
clean, load average 1.2 to 3.4, room tone about -83 dBFS (Pixel) and -77 dBFS (Moto), nothing
clipped. Phones restored to 25 and 15 and read back; Mac 50 % throughout. Archive (this Mac only):
`~/dev/cyrinx-artifacts/garage/direct-path-20261223/scored`, all tables in `../scored-summary.txt`.

### Measured: 2 to 16 kHz, 4096 samples, both Mac speakers, both phone volumes pooled

Median and range. For the Mac's paths each run gives three sweeps (the cell and two probes).

| Path (microphone) | Sweeps | First / strongest later | Below 0.5 | Below 0.35 | Early group / echo after 2 ms | Codec early ratio | Took an echo: 0.5 rule / PR #231 / strongest |
|---|---:|---|---:|---:|---|---|---|
| Mac to Moto | 60 | 4.12 (4.04 to 4.26) | 0 | 0 | 14.7 (14.3 to 15.4) | 0.02 (first is strongest) | 0 / 0 / 0 |
| Mac to Pixel (bottom, 0) | 60 | 0.70 (0.65 to 0.74) | 0 | 0 | 0.70 (0.65 to 0.74) | 0.72 (0.61 to 0.87) | 0 / 0 / **60** |
| Mac to Pixel (back, 1) | 60 | **0.26 (0.25 to 0.27)** | **60** | **60** | 0.40 (0.38 to 0.43) | 0.59 (0.51 to 0.80) | 0 / 0 / **60** |
| Moto to Pixel (0) | 20 | 1.21 (1.07 to 1.59) | 0 | 0 | 4.97 (4.11 to 6.34) | 0.06 (0.02 to 0.08) | 0 / 0 / 0 |
| Moto to Pixel (1) | 20 | 0.67 (0.58 to 0.96) | 0 | 0 | 4.05 (3.12 to 4.46) | 0.62 (0.47 to 0.88) | 0 / 0 / 0 |
| Pixel to Moto | 20 | 2.25 (1.98 to 2.28) | 0 | 0 | 11.4 (7.1 to 12.0) | 0.02 (0.01 to 0.04) | 0 / 0 / 0 |
| Pixel to Mac, Moto to Mac | - | not measured | | | | | |

- **Only Mac to Pixel has an echo louder than its direct sound**, 10.2 ms (bottom) and 10.3 ms (back)
  after the first arrival, in every run.
- **The codec's ratio is not the clean ratio.** At the back microphone the first arrival is 0.26 of the
  echo, but the quantity PR #231 tests, the strongest early peak of the raw correlation, was 0.51 to 0.80.
- **Left speaker alone** (20 sweeps per microphone): the codec ratio falls to 0.41 to 0.49 (bottom) and
  0.24 to 0.38 (back). The 0.5 rule took the echo 40 of 40 times. No first arrival here was settled. At
  the back microphone PR #231's rule was over 1.5 ms late in **14 of 20** against the 0.10 reference and
  **20 of 20** against the 0.05 one; at the bottom in none. Right speaker alone: none, in 40.
- **The usable early arrival comes from the right speaker.** With both playing, the first arrival at the
  Pixel is within 0.1 sample of the right speaker's alone; the left's comes 7 to 14 samples later.
- **Centimetres, not metres.** At the Pixel's bottom microphone PR #231's rule was 6.1 to 10.3 cm late on
  all 20 Moto frame sweeps: the rule skips the last 24 samples before the peak by design.
- **Sweeps.** `low` made the Mac to Pixel first arrival stronger than anything later (3.1 times at the bottom
  microphone, 2.0 at the back), but smears arrivals: its phone distances ranged 30.5 to 48.1 cm. `frame` was steadiest. The
  reversed sweep kept the same echo and similar ratios. Four times the length moved the frame band's
  median ratio by at most 0.024 on the Mac's paths, but raised the codec's at the Pixel's bottom
  microphone from 0.70 to 0.82. The Mac's paths were similar at both phone volumes.
- **Distance, Pixel to Moto**, frame band: 36.2 to 36.9 cm (all runs, both microphones, both lengths).
- **Mac to Pixel minus Mac to Moto**, frame band: 33.7 to 34.1 cm (bottom), 28.7 to 29.2 cm (back).
  Taking the strongest peak gives 381.9 to 387.6 cm, rejected by the triangle check in all 80
  comparisons. No other rule was rejected by it. No absolute Mac distance is available without its microphone.

### Measured: the archived failure in issue #240

Replaying `matrix-20261202/m1-20261202-210531`: moving the 0.5 fraction to 0.2 moves many Mac-to-Pixel
picks earlier by 10.1 ms (bottom) and 10.25 ms (back), and the Pixel-to-Mac picks by at most 0.55 ms.
So the echo was on one leg and about 10 ms late; the 2026-12-02 document's 5 ms is wrong. At 0.35
the back microphone gives 83.6 cm with a spread of 0.6 mm: steady, and beyond the roughly 61 cm the
other two distances allow.

A guess that the harness's mono output had used the left speaker alone was tested (12 more sweeps,
`../mono-check`) and is **wrong**: mono matches both speakers (shape correlation 0.99, level 0.99).

### Measured: frames of 2026-12-02, Mac at 94 %

The same coarse rule on the Mac's nine frames in that archive, whose preamble is this sweep: codec ratio
at the Pixel 0.44 to 0.62 over both microphones, and no echo taken. The lowest, 0.441, is a profile 14
frame at the back microphone. This check was added after the scored runs.

### Interpretation

- PR #231's 0.35 kept the coarse lock off the echo in all 240 frame sweeps with both Mac speakers, at
  both guard lengths. The lowest eligible ratio on the Mac to Pixel path was 0.508 today and 0.441 on
  2026-12-02, so 0.5 would have failed on some of those earlier frames. Only the coarse chirp step was
  tested: not fine synchronization, streaming acquisition or decoding.
- It is not a guarantee. It holds here because the right speaker reaches the Pixel well. Another
  placement could block that speaker with both playing, and the left-only case shows what follows.
- A small spread says nothing about a distance being right, and agreement between thresholds does not
  prove the first arrival is direct. The triangle check rejected every echo taken in the geometry rows.
- The echo keeps its delay to about 0.1 ms and was there on 2026-12-02, so it belongs to the bench. What
  reflects it is not known.

The same reviewer read the results once, reproduced the tables from the rows and corrected the claims above; its
figures used here were recomputed. **Its suggested next experiment**: real frames of profiles 11, 12 and
14 with the Pixel moved and turned through measured placements that block the right speaker, decoded with
and without PR #231, to see whether 0.35 ever loses frames in an ordinary placement. It needs someone at
the bench.
