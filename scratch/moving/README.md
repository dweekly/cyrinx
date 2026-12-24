# A receiver that follows moving echoes

The receiver is in the library, in `Sources/CCyrinx/cyrinx_bulk_echo.c`, as `CYRINX_RECEIVER_ECHO_FOLLOWING_EXPERIMENTAL`. No
profile uses it, so nothing changes for anyone who does not ask for it
([docs/DESK_PROFILES.md](../../docs/DESK_PROFILES.md)). This directory holds how it was tested. Results are SIMULATED unless a
line says otherwise.

## In plain English

A frame of sound lasts about four seconds. The usual receiver measures the room once, at the start, and uses that for the whole
frame. If a device moves, each echo changes length by a different amount, and after a few millimetres that measurement is
wrong. This receiver keeps correcting it as the frame goes on. It listens to exactly the same sound: nothing about the
transmission changes.

## How it works

"Usual" below is the clock-corrected receiver. It runs first. Its verified blocks are kept, and their bits are known from the
start. Then, for a frame it could not finish:

1. **Hold the direct sound still.** Its delay is read in every symbol, and the recording is re-timed along a smooth curve
   through those delays. That removes the part of the movement all sound shares.
2. **Treat the rest as echoes that drift.** The room's echo pattern from the start of the frame says how strong sound is at each
   delay. How fast it can change follows from one unknown, the speed. The most likely channel for all symbols is then found
   together.
3. **Trade information with the error-correcting code.** Bits the code is sure of work as extra pilots, which gives a better
   channel, which makes more bits sure. The filler after the last block is the same in every frame, so its bits are known too.

Step 3 matters because the pilots alone cannot do it. They sit eight tones apart, so an echo and another one 21.3 ms later look
the same on every pilot. For the same reason, pilots kept out of the estimate are no test of it: in some simulated rooms they
fitted within 2% while the tones between them were off by half their strength. The error is instead estimated by making up a
channel, receiving it the same way, and seeing how far off the answer is.

A poor start can settle on a wrong answer, so a frame still unfinished is started again, up to four times in all: with and
without step 1, and from other speeds. A frame that shows no sign of being read is given up sooner. With two microphones each has its own channel, and they share the bits.

## Real recordings

REPLAYED, NOT SIMULATED: 546 frames recorded in November 2026 between the Mac and two phones on a desk, sent at 2.5 ft, 63 cm
and 20 cm, one microphone at a time. No device was moved on purpose, so this shows decoding in real echoes, not tolerance of
movement. The frames include repeats, and pairs of microphones that heard the same frame, so they are not 546 independent
tests.

| Version | Blocks of 16,306 | Whole frames of 546 | Frames worse than usual | Wrong blocks accepted |
|---|---:|---:|---:|---:|
| Usual receiver | 9,719 | 290 | | 0 |
| The library's version (0071008) | 12,823 | 424 | 0 | 0 |

Of 115 frames where the usual receiver read nothing, 12 came back whole. Left out are six frames whose recording is all zeros
and 42 whose recording holds the same signal on both microphones, which are counted once. Two recordings were sent with a longer
silence after the chirp than the receiver expects; the surplus was cut out of them.

An early research version made 64 of these frames worse. It followed the wrong echo: where several arrivals are about equally
strong, it jumped to a louder one 6 to 12 samples away and "corrected" a movement that never happened. The library's version
keeps the usual receiver's blocks, and chooses what to follow by likeness, not loudness.

Two microphones help on real sound too. Of 72 frames with two different microphone signals, the library's version read 48 whole
with both and 31 with the better single one; it read more blocks with both on 29 frames and fewer on none.

## Simulated rooms

**Rooms held back from development.** The thread that owns the simulator ran the library's version (06c7f311) on 48 rooms that
nobody working on this receiver had seen. The rooms are drawn from the same ranges as the ones used in development, so this shows
that the gain is not tuned to particular rooms, not that it holds in real ones. Whole frames of 48, usual receiver to this one,
and this one's share of blocks:

| RMS speed | Profile 14, one microphone | two | Profile 12, one microphone | two |
|---:|---:|---:|---:|---:|
| still | 48 to 48 (100%) | 48 to 48 (100%) | 34 to 41 (93%) | 43 to 48 (100%) |
| 1 cm/s | 39 to 48 (100%) | 48 to 48 (100%) | 19 to 39 (87%) | 31 to 46 (100%) |
| 3 cm/s | 21 to 45 (98%) | 36 to 48 (100%) | 1 to 17 (50%) | 5 to 34 (82%) |
| 10 cm/s | 1 to 24 (54%) | 2 to 34 (77%) | 0 to 1 (5%) | 0 to 2 (13%) |
| held in a hand | 28 to 48 | 40 to 48 | 11 to 31 | 21 to 47 |

The second microphone is 14 cm away and shares the late echoes; its noise is separate. "Held in a hand" moves as measured for ten
people holding a phone to take a photo (arXiv 2111.13738, table 1 of its supplement), extended from two seconds to a whole frame;
walking or gesturing will be worse. That row was run later than the others, with 99f20ca. Through a measured phone speaker and
Mac microphone, profile 14 with one microphone went from 42, 34, 19, 1 and 25 to 47, 48, 41, 18 and 47. No block passed its check
with wrong contents, and no frame had fewer blocks than with the usual receiver. In the first four rows, a frame the usual receiver did not finish took 3.7 s of CPU on average with one microphone and 6.8 s with
two, at most 13.2 and 18.5 s, on a cloud server running four at once.

**The library's version**, on the 24 rooms used in development (seeds 36 to 59 of `scratch/sim/study.py`), so not a clean
test. Whole frames:

| RMS speed | Profile 14: usual | this | Profile 12: usual | this |
|---:|---:|---:|---:|---:|
| still | 22 | 24 | 12 | 22 |
| 1 cm/s | 19 | 24 | 6 | 21 |
| 3 cm/s | 8 | 23 | 2 | 6 |
| 10 cm/s | 1 | 9 | 0 | 1 |

**Two microphones** 10 cm apart, moving together, in the same rooms (`two_microphones.py`). Whole frames of 24:

| RMS speed | Profile 14: usual with both | this with one | this with both | Profile 12: usual with both | this with one | this with both |
|---:|---:|---:|---:|---:|---:|---:|
| 1 cm/s | 24 | 24 | 24 | 16 | 21 | 23 |
| 3 cm/s | 20 | 23 | 24 | 2 | 6 | 18 |
| 10 cm/s | 2 | 9 | 16 | 0 | 1 | 2 |

This flatters two microphones somewhat: the late part of the reverberation and the noise are drawn separately for each, where real
ones 10 cm apart share some of both at low frequencies.

A frame it had to work on took 4 s on average on one core of a busy 2.1 GHz server, and 2 s on an M4; the frame itself lasts
3 to 4 s.

**What still limits it** is knowing the room, not noise. Given the true channel, one number per tone and symbol, 16-QAM frames at
3 cm/s decoded whole or nearly so in five of eight rooms (39 to 42 of 42 blocks) where this receiver read all in two and nothing in
three; the other three rooms were too noisy. Undoing the leakage between tones as well added only a few blocks. Tried without gain: letting
the tap powers follow the estimate from round to round, and a second look at each symbol through a later window.

A device carried along an arc at a steady speed, 12 rooms (seeds 6 to 17, used in development), profile 14, both receivers
including the wide clock search, measured with 66e171b:

| Speed | Usual: whole frames | this | Usual: blocks of 132 | this |
|---:|---:|---:|---:|---:|
| 3 cm/s | 4 | 11 | 45 | 130 |
| 10 cm/s | 4 | 8 | 44 | 88 |
| 30 cm/s | 0 | 4 | 0 | 49 |

Would a better start help? Twelve of the 16-QAM rooms that failed at 3 cm/s were run again with every bit sent given to the
receiver for its first estimate. Ten still decoded none or one of their 42 blocks; the other two decoded 34 and 42. So in most of
these rooms the limit is how well a changing room can be measured from one frame at all, and the answer there is to send
QPSK, not to improve this receiver's start.

## Files

| File | What it is |
|---|---|
| `receiver.py` | Builds the library's receiver and calls it: `decode(config(14), capture)` |
| `rooms_eval.py` | The tables above: `rooms_eval.py OUT.jsonl 36 60 14,12 0,.01,.03`, `--motion arc` for the second kind (needs `scratch/sim`) |
| `held_back.py` | The table for rooms held back from development: `held_back.py OUT.jsonl FROM TO`, with `--held` for its last row. A range counts only once |
| `two_microphones.py` | The table for two microphones: `two_microphones.py OUT.jsonl 36 60 14,12 .01,.03,.1` |
| `real.py` | The same comparison on retained recordings whose payloads are known |

Set `OMP_NUM_THREADS=1` when running several at once.
