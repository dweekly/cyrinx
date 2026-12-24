# A receiver that follows moving echoes

Research only: nothing here is used by the library. Results are SIMULATED unless a line says otherwise.

## In plain English

A frame of sound lasts about four seconds. The shipped receiver measures the room once, at the start,
and uses that for the whole frame. If a device moves, each echo changes length by a different amount, and
after a few millimetres that measurement is wrong. This receiver keeps correcting it as the frame goes
on. It listens to exactly the same sound: nothing about the transmission changes.

## How it works

1. **Hold the direct sound still.** Its delay is read in every symbol, and the recording is re-timed along a
   smooth curve through those delays. That removes the part of the movement all sound shares.
2. **Treat the rest as echoes that drift.** The room's echo pattern from the start of the frame says how strong
   sound is at each delay. How fast it can change follows from one unknown, the speed. The most likely
   channel for all symbols is then found together.
3. **Trade information with the error-correcting code.** Bits the code is sure of work as extra pilots, which gives a
   better channel, which makes more bits sure.

Step 3 matters because the pilots alone cannot do it. They sit eight tones apart, so an echo and another
one 21.3 ms later look the same on every pilot. For the same reason, pilots kept out of the estimate are no test of
it: in some simulated rooms they fitted within 2% while the tones between them were off by half their
strength. The error is instead estimated by making up a channel, receiving it the same way, and seeing how far off the
answer is.

The shipped receiver runs first. Its verified blocks are kept, and their bits are known from the start.

Steps 1 to 3 can settle on a wrong answer from a poor start, so a frame still unfinished is started again from two other
speeds. It is also tried without step 1, because when something blocks the direct sound there is little to hold still and
following it does harm. Whichever way fits the pilots better goes first.

## Simulated rooms

**Rooms held back from development.** The thread that owns the simulator ran commit 725117a on 48 rooms (384 frames) that
nobody working on this receiver had seen, with a microphone that wanders as if held in a hand. Whole frames, then share of
blocks in brackets:

| RMS speed | Profile 14 (QPSK): shipped | this | Profile 12 (16-QAM): shipped | this |
|---:|---:|---:|---:|---:|
| still | 45 (99%) | 48 (100%) | 29 (82%) | 43 (93%) |
| 1 cm/s | 34 (83%) | 48 (100%) | 10 (34%) | 30 (78%) |
| 3 cm/s | 13 (41%) | 39 (89%) | 0 (9%) | 11 (38%) |
| 10 cm/s | 0 (3%) | 16 (47%) | 0 (0%) | 0 (0%) |

No block passed its check with wrong contents. One frame came out worse than shipped, 9 blocks to 0, in a room where
something blocks the direct sound. Keeping the shipped receiver's blocks and trying without step 1 came out of that; with
them that frame decodes whole.

**The current version**, on the 24 rooms its latest changes were checked on (seeds 36 to 59 of `scratch/sim/study.py`), so not
a clean test. Whole frames:

| RMS speed | Profile 14: shipped | this | Profile 12: shipped | this |
|---:|---:|---:|---:|---:|
| 1 cm/s | 19 | 24 | 6 | 21 |
| 3 cm/s | 8 | 22 | 2 | 7 |
| 10 cm/s | 1 | 10 | 0 | 1 |

A frame the shipped receiver did not finish took 4.0 s on average and 12 s at most in C, on one core of a busy 2.1 GHz
server; the frame itself lasts 3 to 4 s.

At 10 cm/s most frames still fail as a whole. In four rooms checked with the true channel given, 16-QAM failed there even so,
because tones leak into each other within a symbol. That needs shorter symbols or a receiver that undoes the leakage.

A device carried along an arc at a steady speed, 12 rooms (seeds 6 to 17, used in development), profile 14, both receivers
including the wide clock search:

| Speed | Shipped: whole frames | this | Shipped: blocks of 132 | this |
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
| `receiver.py` | The receiver, in Python: `decode(config(14), capture)`. The easier one to read |
| `moving.c` | The receiver in C, called by `receiver.decode_in_c`. It adds the restarts, and made the tables above |
| `core_entry.c` | The parts of the C decoder it reuses, and a decoder that reports how sure it is of each bit |
| `rooms_eval.py` | The tables above: `rooms_eval.py OUT.jsonl 36 60 14,12 0,.01,.03`, `--motion arc` for the second kind (needs `scratch/sim`) |
| `real.py` | The same comparison on retained recordings whose payloads are known |

Set `OMP_NUM_THREADS=1` when running several at once.
