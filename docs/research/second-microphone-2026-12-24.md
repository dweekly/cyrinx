# When the first microphone turns noisy, 2026-12-24

**Every number here is SIMULATED unless it says "real".**

## In plain English

Many phones have two microphones. The desk receiver used the first one, or both combined, whichever looked
better. It never used the second one alone. So if a hand brushed the first microphone partway through a
message, the message was lost even when the second had heard it perfectly. Now, when pieces are missing, the
receiver also tries the second microphone on its own and adds what it finds.

## What was measured

Ten simulated rooms, phone drifting at 1 cm/s, a second microphone 14 cm from the first with noise of its
own, profiles 11, 12, 14 and 15, all pitches alike or through the Pixel to Mac response. 80 frames and 1,940
blocks a row. CPU time is per frame on a cloud x86 machine.

| What happens to the microphones | Blocks before | Blocks now | Whole before | Whole now | CPU before | CPU now |
| --- | --- | --- | --- | --- | --- | --- |
| Nothing | 1,642 | 1,643 | 60 | 60 | 0.12 s | 0.14 s |
| First one noisy throughout | 1,096 | 1,145 | 39 | 45 | 0.19 s | 0.24 s |
| **First one noisy from a quarter of the way in** | 0 | 1,091 | 0 | 38 | 0.12 s | 0.21 s |
| **One second of loud noise on the first** | 464 | 1,090 | 6 | 39 | 0.12 s | 0.20 s |
| First one muffled, 30 dB down | 1,229 | 1,242 | 47 | 48 | 0.12 s | 0.16 s |
| Second one noisy throughout | 1,123 | 1,123 | 41 | 41 | 0.12 s | 0.20 s |
| Second one noisy from a quarter of the way in | 1,115 | 1,115 | 39 | 39 | 0.12 s | 0.16 s |
| Both the same signal | 1,115 | 1,115 | 39 | 39 | 0.12 s | 0.12 s |

No frame lost a block and no block passed its check with wrong bytes. A frame that is already whole costs
nothing extra. "Noisy" is noise at twice the signal's level; the loud second is at four times.

### Real recordings

The same 136 recorded two-microphone frames were decoded with and without the change, in both microphone
orders: 12 Pixel frames and 10 cold-start frames of 2026-12-02, 72 other retained frames and 42 from Moto to
Pixel on 2026-12-24. **Nothing changed, for better or worse**, because in none of them did the first
microphone turn noisy. So the recordings show that the change is harmless, not that it helps.

Then noise was **added by computer** to the first microphone, twice as loud as the frame, from a quarter of
the way in:

| Recordings | Before | Now | Whole now |
| --- | --- | --- | --- |
| Pixel, 2026-12-02, all desk profiles | 0 | 244 of 280 | 9 of 12 |
| Cold starts, 2026-12-02 | 0 | 290 of 420 | 3 of 10 |
| Retained two-microphone frames | 0 | 696 of 3,016 | 5 of 72 |
| Moto to Pixel, 2026-12-24 | 0 | 774 of 1,608 | 18 of 42 |

No wrong blocks where the sent bytes are known. The two starts were at most 449 samples apart. Five weaker or
shorter noises were added to 126 of the frames as well, 1,260 decodes: the rule that blocks have to agree
refused blocks in 10 of them, at most 36 blocks against 2,214 gained at the same noise level. An unfinished frame took about 1.6 to 1.9 times the processor
time, on an M4: 82 to 146 ms for the retained frames. A false detection costs the same extra, 133 to 240 ms,
and a listening phone meets those more often than real frames.

## How it works

In the clock-corrected receiver (profiles 11 to 16), after the usual decode, if blocks are missing and the
two inputs differ, the second is decoded alone with its own timing and clock offset. Missing blocks that
pass their CRC there are added. A block that was already good is never replaced. The reported error and the
reported choice of microphones stay those of the first decode. If the first decode fails outright, because
the first microphone's false start leaves no room for a frame, the second one's result is used as it is.
Profiles 1 to 10 are unchanged.

### Not mixing two senders

Every block carries its own CRC, so a block from another sender's frame passes as well as the right one. The
first version of this change could therefore fill up one frame from another and report it whole. Two rules
prevent that, unless the two frames share identical blocks:

- the frame has to start within 1,024 samples (21 ms) of where the first decode found it. On real frames
  where the second microphone added blocks, the two starts were at most 449 samples apart;
- blocks that both decodes read have to be identical, and if the first read any there has to be at least one
  such block to compare.

An outside review (Astra 6.3) found the fault, and comparing blocks came out of it. In 216 simulated captures
with two overlapping senders, 11 were mixed without the rules, and none with either rule or both. When the
first decode reads nothing, a frame from another sender that starts within 21 ms can be returned, unmixed.

A second review built the exception: with 9 of 11 blocks the same in both frames, 6 of 72 simulated captures were
still mixed, 4 of them marked whole. A message block starts with a header that names its connection and message,
so two senders' blocks should differ there. A program that sends its own bytes through the batch decoder has no
such protection. The review also found one capture in which the experimental echo-following receiver added a
block of the other sender's to a frame; it did not happen in 264 similar ones. In the review's 108 original
two-sender captures, none is mixed now; the first version mixed 37.

## Something that was tried and not kept

The choice between the first microphone and both compares average pilot errors, and
[one dead tone can dominate such an average](dead-tones-2026-12-24.md). Limiting each error to 1 in that
comparison was tried on 240 simulated frames in 8 rooms, each with three second microphones. It repaired a
rare case (1,065 blocks against 1,044 of 1,520) and hurt a common one, a good second microphone through the
Pixel to Mac response (923 against 950). As it stands the choice was within 2% of the better of the two in
every group. It was left alone.

## Limits

- How often a real microphone turns noisy in the middle of a frame is not known.
- When the first microphone hears only noise, its false start decides whether the second is used. In a recording
  just longer than the frame the second was read in all 60 tries; with 3 seconds of silence after the frame, 18 of
  60 were lost, because the false start was too far away. Without the change all 60 are lost.
- The streaming receiver decodes frames with the same function, but first has to notice them.
- The first microphone alone is not tried when both combined were chosen and turned out worse.
- Two microphones that are both hurt for part of the frame are helped only where a block survives on one.
