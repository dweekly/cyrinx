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

A start at the wrong speed can settle on a wrong answer. A frame still unfinished after that is started again from two
other speeds, keeping the blocks already checked.

## Simulated rooms

Rooms where the whole frame decoded, of 24 (seeds 36 to 59 of `scratch/sim/study.py`), with a microphone that wanders
as if held in a hand:

| RMS speed | Profile 14 (QPSK): shipped | this | Profile 12 (16-QAM): shipped | this |
|---:|---:|---:|---:|---:|
| still | 22 | 24 | 12 | 22 |
| 1 cm/s | 19 | 24 | 6 | 19 |
| 3 cm/s | 8 | 23 | 2 | 5 |
| 10 cm/s | 1 | 10 | 0 | 0 |

The method was settled on other rooms. Restarting from other speeds was then added after looking at failures in these
24, so they are not a clean test of that step.

No block passed its check with wrong contents. The receiver ran only on frames the shipped one did not finish. A frame
took 2.7 s on average and 8.9 s at most in C, on one core of a busy 2.1 GHz server; the frame itself lasts 3 to 4 s.

At 10 cm/s most frames still fail as a whole. In four rooms checked with the true channel given, 16-QAM failed there even so,
because tones leak into each other within a symbol. That needs shorter symbols or a receiver that undoes the leakage.

A device moving in a straight line at a steady speed, 12 rooms (seeds 6 to 17, used in development), profile 14, both
receivers including the wide clock search:

| Speed | Shipped: whole frames | this | Shipped: blocks of 132 | this |
|---:|---:|---:|---:|---:|
| 3 cm/s | 4 | 11 | 48 | 121 |
| 10 cm/s | 4 | 7 | 47 | 90 |
| 30 cm/s | 1 | 5 | 11 | 72 |

Would a better start help? Twelve of the 16-QAM rooms that failed at 3 cm/s were run again with every bit sent given to the
receiver for its first estimate. Ten still decoded none or one of their 42 blocks; the other two decoded 34 and 42. So in most of
these rooms the limit is how well a changing room can be measured from one frame at all, and the answer there is to send
QPSK, not to improve this receiver's start.

## Files

| File | What it is |
|---|---|
| `receiver.py` | The receiver, in Python: `decode(config(14), capture)`. The easier one to read |
| `moving.c` | The receiver in C, called by `receiver.decode_in_c`. It adds the restarts, and made the table above |
| `core_entry.c` | The parts of the C decoder it reuses, and a decoder that reports how sure it is of each bit |
| `rooms_eval.py` | The table above: `rooms_eval.py OUT.jsonl 36 60 14,12 0,.01,.03` (needs `scratch/sim`) |
| `real.py` | The same comparison on retained recordings whose payloads are known |

Set `OMP_NUM_THREADS=1` when running several at once.
