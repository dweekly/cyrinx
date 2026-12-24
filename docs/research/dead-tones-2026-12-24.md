# One dead tone could make the receiver distrust a whole symbol, 2026-12-24

## In plain English

Desk profiles 11 to 13 send tones up to 23 kHz. Phone speakers put out almost nothing near the top of
that range. The receiver checks a known tone every eight, and used the average error of those checks to
decide how far to trust everything sent at that moment. A check on a tone that never left the speaker is
noise divided by nearly zero, so its error could be thousands of times a normal one. One such tone
outweighed hundreds of good ones, and the receiver threw away sound that it could have read.

Now one tone can add only a limited amount to that average. The same recordings, decoded again:

| From | To | Profile | Blocks sent | Before | Now |
| --- | --- | --- | --- | --- | --- |
| Moto | Mac | 11 | 21 | 20 | 21 |
| Moto | Mac | 12 | 42 | 12 | 42 |
| Moto | Mac | 13 | 32 | 0 | 32 |
| Pixel | Moto | 11 | 21 | 3 | 20 |
| Pixel | Moto | 12 | 42 | 16 | 37 |
| Pixel | Moto | 13 | 32 | 0 | 32 |
| Moto | Pixel | 11 | 21 | 17 | 18 |
| Moto | Pixel | 12 | 42 | 5 | 28 |
| Moto | Pixel | 13 | 32 | 19 | 28 |
| Mac | Pixel | 12 | 42 | 14 | 13 |
| Mac | Pixel | 15 | 23 | 22 | 23 |
| Pixel | Mac | 15 | 23 | 19 | 21 |

These are the frames that changed, first microphone, in the garage recording of 2026-12-02
(`matrix-20261202/m1-20261202-210531`). Over all 36 frames, 519 blocks became 687 of 840. Pixel to Mac on
profiles 11 to 13 still gives nothing. With both of the Pixel's microphones every frame was whole before
and after.

A separate session decoded 546 real frames from the project's retained recordings, which may include the
ones above. Blocks went from 9,719 to 9,998 of 16,306 and whole frames from 290 to 302. 90 frames gained 321
blocks and **27 frames lost 42**: 16 frames became whole and 4 stopped being whole, each short of one or two
blocks. The worst loss was 18 to 13 of 78.

## How it was found

The replay in `scratch/sim/replay.py` predicts how a frame should decode from a measured channel. It
expected 12 to 32 of 32 blocks from Moto to Mac on profile 13, and the real frame gave none. The
simulated write-up first put that down to something missing from the model. It was the receiver: in that
frame one pilot, at 20,461 Hz, made up at least 94% of the average, which came out between 59 and 2,077.
The pilots below 20 kHz averaged 0.06 to 0.35.

With the fix the replay expects 32, 32, 32 and 32 of 32 and the real frame gives 32. The average gap between
expected and real, over all 126 rows, fell from 3.7% to 1.0% of a frame's blocks.

Four frames from a cold-start recording that played no part in finding the flaw went from 0, 4, 24 and 1
blocks to 40, 38, 40 and 39 of 42.

## The change

In the clock-corrected receiver, for each symbol:

- before: the mean of every pilot's squared error;
- now: the same mean, with each pilot adding at most `max(1, 8 x the symbol's median squared error)`.

An error of 1 is that of a pilot that came out as zero. The mean is a quarter of what sets each tone's
trust. The other three quarters come from the 11 nearest pilots, and those keep their full error, so the
tones around a dead pilot are still distrusted. The error figure that a decode reports, `evm_rms`, still
counts every pilot in full, so it can look alarming on a frame that decodes well.

The released receiver (profiles 1 to 10) is unchanged, because its results are documented as fixed. Profiles
1, 2 and 7 have the same weakness: with a limit, an outside review's simulated frames went from about 10 to 23
of 75 blocks to between 53 and 56, but the real frames on those profiles gave 0 blocks either way.

### Why the median

A flat limit of 1 fixes the same frames but weakens the warning a loud burst gives. In a burst most
pilots are wrong, so the median rises and the limit with it. Tried in 16 simulated rooms with multiples of
2, 4, 8 and 16: all four recovered the dead-tone frames, and larger multiples kept slightly more of the
frames hit by a burst. 8 is a middle value, not a fitted one. The review tried four other rules on the
recording above (the median alone, no mean at all, the mean of the lowest three quarters, and weights from the
training symbols): 689 to 693 blocks against 687, too close to choose by on one session. Limiting the nearby-pilot average as well
was tried on the first version of this fix and lost far more: a loud 200 ms burst took one profile 14
test from 88 blocks to 0.

## Simulated rooms

**SIMULATED** (`simulated:synthetic`). The rule was chosen on rooms 0 to 15 and checked on 32 others, still
and moving by hand at 1 cm/s, 64 frames a row. `Pixel to Mac` is the measured strength against frequency of
that pair. Whole frames, before and after:

| Profile | All pitches alike | Mac to Pixel | Pixel to Mac |
| --- | --- | --- | --- |
| 11 | 51 to 53 | 46 to 48 | 0 to 15 |
| 12 | 37 to 40 | 36 to 39 | 0 to 2 |
| 13 | 45 to 48 | 42 to 44 | 0 to 3 |
| 14 | 61 to 62 | 55 to 60 | 51 to 58 |
| 15 | 46 to 46 | 42 to 45 | 36 to 41 |

The same frames with 200 ms of noise at four times the signal's level:

| Profile | All pitches alike | Mac to Pixel | Pixel to Mac |
| --- | --- | --- | --- |
| 11 | 44 to 44 | 40 to 40 | 0 to 2 |
| 12 | 33 to 34 | 30 to 31 | 0 to 0 |
| 13 | 43 to 44 | 37 to 37 | 0 to 0 |
| 14 | 56 to 56 | 51 to 52 | 48 to 50 |
| 15 | 41 to 44 | 40 to 41 | 28 to 34 |

Counting blocks, 231 of the 960 frames without a burst improved and 5 lost one block each, none of them a
whole frame. With a burst 185 improved and 20 lost some, and two frames that had arrived whole no longer
did. No block passed its checksum with wrong bytes. A separate session tried 180 more frames in 30
other rooms with the Pixel to Mac response: none got worse.

## Weaknesses that remain

All three were found by an outside review (Astra 6.3) and reproduced in simulation; none was
seen in a recording.

- **A brief tone with an overtone can now cost blocks.** If it lands on one pilot for one symbol, and its
  overtone on a data tone far away, the old mean distrusted the whole symbol and the new one does not. Over 48
  random placements the old receiver lost nothing and the new one lost 51 of 1,776 blocks, spread over 38
  frames. A steady loud whistle with an overtone goes the other way: 1,092 of 1,184 blocks against 973.
- **With half the pilots dead the limit stops working**, because the median is then a dead one's error.
- **Choosing between one microphone and two has a similar fault, not touched here.** In 16 simulated frames
  where one microphone heard nothing above 20 kHz and the other turned noisy after the frame began, the first
  alone read 671 of 672 blocks. The automatic choice combined them every time and read 5.

## What it does not show

- The real frames are ones already recorded, with the devices still, in one room. No new sound was sent.
- It does not put sound where a speaker makes none. Tones above about 20 kHz from a phone are still wasted,
  and a profile that leaves them out does better there: compare 14 and 15 with 11 to 13 above.
- Some frames get worse. Two, one from Mac to Pixel on profile 12 and one cold-start frame to the Moto, lost
  one block and lost it again in all six repeats with a trace of their own room noise added, so those losses
  are real. A flat limit loses the same two. Decoding an unfinished frame a second time with the old mean,
  and keeping blocks that pass either way, would win such blocks back. It would cost a second pass on every
  unfinished frame for about 0.4% more blocks, so it was left out.
- The streaming receiver uses the same function but was not run on these recordings.

## Reproducing

```sh
swift test --filter CyrinxDeskDeadTonesTests
.venv/bin/python scratch/sim/compare.py 1da955f --rooms 61200 61232
```

`compare.py` is a tidied version of the script that made the simulated tables. It starts the burst at a
slightly different moment, so its burst rows will not match exactly.
