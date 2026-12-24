# Moving echoes, echo timing and noise in a synthetic channel, 2026-12-24

**Every modem number here is SIMULATED** (`simulated:synthetic`). A failure is a lead to
check on hardware. A pass is not evidence that the modem works in a room.

The rows were run again later the same day, after the [dead-tone change](dead-tones-2026-12-24.md) to the
receiver. The net change was small: one more of 2,100 movement conditions arrived whole, and 7 more of 1,344
timing conditions at the shipped setting. The tables below are from before it; the new ones are in
[`scratch/sim/results/tables.md`](../../scratch/sim/results/tables.md).

## In plain English

When a phone moves, the paths that sound takes to it change length. This note asks what that
does to the modem, using made-up echoes on a computer.

- **A strong echo that changes length breaks frames even at a crawl.** With one echo
  lengthening at 3 mm/s, the 16-QAM desk profiles lost data once the echo was 0.4 times as
  strong as the direct sound, and the QPSK ones at 0.6. The same echoes standing still cost
  nothing.
- **Movement that shifts everything together is much easier.** The desk profiles decoded at
  30 cm/s, a slow walk, when the direct sound and echo moved alike. Until the wider clock search of
  #278, merged the same day, they decoded at 10 cm/s and failed at 30.
- **Small swaying was fine.** An echo swaying by about 1.6 mm each way, once a second, cost
  the desk profiles nothing. At about 5 mm, all but the narrow QPSK profile lost some frames.
- **The timing rule merged in PR 231 held up.** It decoded all but two of the 1,060 frames that
  decoded when the receiver was told which arrival to use. Lowering its threshold further gained
  almost nothing here.
- **The streaming receiver can report an empty frame before the real one**, when a faint
  sound arrives more than about 11 ms before the main one. The real frame still followed.
- **A separate defect was found and fixed in our analysis scripts.** They cut the direct sound
  out of three of five retained Mac-to-phone channel measurements.

Whether real hand movement produces echoes this strong is not known. No retained recording
has a deliberately moving device, so that recording is the next check worth making.

## What was simulated

The tester is in [`scratch/sim/`](../../scratch/sim/README.md). It encodes a frame with the C
core, adds two paths, white noise and any clock offset, and decodes with the same C core. The
channel's delays change continuously during the frame. There is no speaker or microphone
response, distortion, or phone audio processing, and the echo keeps its strength as it moves.

| Study | Conditions | What varied |
|---|---|---|
| `motion` | 2,100 | profiles 2 and 11 to 14; four kinds of movement; echo at 0.1 to 0.8 of the direct sound; still to 300 mm/s; three seeds; 30 dB signal to noise |
| `timing` | 1,344 | profiles 11, 12 and 14; an early arrival 0.15 to 1.2 times the later one; 24 to 4,000 samples apart (0.5 to 83 ms); 10 and 25 dB; two seeds |

Speeds are the rate at which a path's length changes. In `motion` the echo starts 480 samples
(10 ms) after the direct sound for the desk profiles and 120 (2.5 ms) for profile 2, inside
each guard interval. All tables are in
[`results/tables.md`](../../scratch/sim/results/tables.md), beside the rows.

## Movement

Whole frames out of 15 (five echo strengths, three seeds) when only the echo lengthens
(SIMULATED):

| Profile | still | 1 mm/s | 3 mm/s | 10 mm/s | 30 mm/s | 100 mm/s | 300 mm/s |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 2 | 15/15 | 8/15 | 3/15 | 2/15 | 3/15 | 3/15 | 3/15 |
| 11 | 15/15 | 12/15 | 9/15 | 9/15 | 9/15 | 9/15 | 9/15 |
| 12 | 15/15 | 11/15 | 6/15 | 6/15 | 6/15 | 6/15 | 6/15 |
| 13 | 15/15 | 9/15 | 6/15 | 6/15 | 6/15 | 6/15 | 6/15 |
| 14 | 15/15 | 15/15 | 9/15 | 9/15 | 9/15 | 9/15 | 10/15 |

The loss is set mostly by the echo's strength, and hardly by its speed from 3 mm/s to
300 mm/s. At 3 mm/s an echo's length changes by about 12 mm over a four-second frame: about a
third of a wavelength at 10 kHz and two thirds at 20 kHz, taking sound as 343 m/s.
The cause is that **the receiver measures the channel once and holds it through the frame**. The
next section tests that directly.

Every failure was attributed to movement: 628 of 2,100 conditions lost data (718 before #278), and each
decoded once its movement was removed. All conditions without movement decoded.

The clock-corrected receiver decoded more whole frames than the released one on every profile
(SIMULATED):

| Profile | Released | Clock-corrected | Of |
| --- | --- | --- | --- |
| 2 | 191 | 246 | 420 |
| 11 | 218 | 341 | 420 |
| 12 | 196 | 295 | 420 |
| 13 | 203 | 294 | 420 |
| 14 | 239 | 351 | 420 |

Profile 2 uses the released receiver, so its row shows a possible gain. This is not a case for
switching it: these conditions are not a sample of real rooms, and profile 2 is registered
with that receiver.

## Why: one measurement of the channel per frame

[`step_change.py`](../../scratch/sim/step_change.py) moves the echo once, in a single 10 ms step,
and changes only when that happens. Blocks decoded for profile 12 with the echo at 0.6 of the
direct sound, clock-corrected receiver (SIMULATED):

| Step taken | 1 mm | 2 mm | 4 mm | 8 mm | 16 mm |
| --- | --- | --- | --- | --- | --- |
| before the training | 42 | 42 | 42 | 42 | 42 |
| just after it | 42 | 40 | 0 | 0 | 0 |
| half way | 42 | 42 | 33 | 0 | 0 |
| in the last tenth | 42 | 42 | 42 | 42 | 42 |

Of 42 blocks.

The echo ends up in the same place in every row. Moving before the training symbols costs nothing;
moving just after them breaks the frame. The pilots inside the frame are used for one phase and one
phase slope per symbol, which cannot follow an echo that moves relative to the direct sound.

## Timing rules

Each rule picks a frame start by accepting an earlier arrival that is at least some fraction
of the strongest. "Best arrival" is told where both arrivals are and keeps the better decode. It is
not an upper limit: a review tried about 25 starts on each of the 284 conditions it did not fully
decode, and 17 more decoded. At 10 dB no rule decoded a whole 16-QAM
frame (profile 12), and a first pass at 0 dB decoded nothing on any profile, so 0 dB was
dropped (SIMULATED):

| Rule | Whole at 10 dB, of 672 | Blocks at 10 dB | Whole at 25 dB, of 672 | Blocks at 25 dB |
| --- | --- | --- | --- | --- |
| strongest | 370 | 51.0% | 647 | 97.2% |
| 0.50 | 383 | 52.1% | 665 | 99.4% |
| 0.35 | 387 | 52.5% | 671 | 100.0% |
| 0.25 | 387 | 54.3% | 672 | 100.0% |
| 0.15 | 387 | 56.1% | 672 | 100.0% |
| two-candidate | 388 | 56.2% | 672 | 100.0% |
| best arrival | 388 | 56.9% | 672 | 100.0% |
| streaming 0.35 | 387 | 52.5% | 671 | 100.0% |

- Always taking the strongest arrival lost frames that every rule with an earlier-arrival
  search kept. This supports PR 231's change.
- 0.35 lost two whole frames that "best arrival" kept. Lowering the threshold to 0.15 lost no
  whole frame that 0.35 kept, and cost blocks in 7 of 1,344 conditions. But this channel has
  no reverberant build-up or impulsive noise ahead of the direct sound, which is where a low
  threshold would be expected to fail. These rows are therefore not a reason to lower it.
- Decoding at both the strongest and an early candidate, then keeping the better, did as well
  as any single rule and costs a second demodulation. The gain over 0.35 was too small here to
  justify it.

### An empty frame before the real one

In 230 of 1,344 conditions the streaming receiver delivered two frames for one sent, and in
228 of those the first had no valid block and the real one followed. Every case had 600
samples (12.5 ms) or more between the arrivals; 512 (10.7 ms), the next shorter delay tested,
had none. In 227 the first arrival was the fainter, at 0.35 of the later one or less; the
other three were not looked into. The streaming receiver kept the same whole frames as the
batch one in every condition. The likely cause for the 227, from reading `cyrinx_stream_rx.c`
and not isolated: the scan cuts its window from the faint arrival, the decoder inside locks to
the louder one, and the frame then runs past the window's 512-sample tail. The receiver
rescans and finds it. An app that treats a frame with no valid block as a lost message would
misreport this. No change to the C core was made.

A first pass of this study scored only the first frame delivered and so counted these as
losses. The scoring was corrected and both studies were rerun; the numbers here are from the
rerun, and `test_sim.py` now covers the case.

## The defect in the measured channels

`scratch/garage/acquire.py` kept 5 ms before a measured channel's strongest arrival and
discarded the rest. When an echo is louder than the direct sound and more than 5 ms behind it,
that discards the direct sound. Three of the five retained Mac-to-phone sweeps have such an
arrival, 8.6 to 9.1 ms ahead and 0.78 to 1.3 times as strong. None of the four phone-to-Mac
sweeps does.

Channels now keep 50 ms. Decay readings still use 5 ms, which matches the C measurement code.
The C3-11 bearer spike used the cropped channels, and comparison 2 used them for development
but not for scoring. C3-11 was rerun with the fix, and its decision did not change: MFSK is
still selected. Individual Mac-to-phone cells moved both ways
([run log](../../scratch/spikes/bootstrap_bearer_c3_11/results/RUNS.md)). Comparison 2 was not
rerun.

## What to do next

1. Record a phone being moved by hand while a desk profile plays, with a still recording as
   the control. That decides whether the movement result matters.
2. Only if it does, compare shorter frames against tracking the channel within a frame.

## Reproducing

```sh
.venv/bin/python scratch/sim/study.py motion /tmp/sim/motion.jsonl
.venv/bin/python scratch/sim/study.py timing /tmp/sim/timing.jsonl
.venv/bin/python scratch/sim/study.py report /tmp/sim
```

Small failures and their surviving neighbours are tests, in
[`cases.json`](../../scratch/sim/cases.json). Each row file's first line holds a hash of the C
core and tester that wrote it.

(Fresh as of 2026-12-24; revisit when a moving phone is recorded, when the receiver tracks the
channel within a frame, or when the synchronizer changes.)
