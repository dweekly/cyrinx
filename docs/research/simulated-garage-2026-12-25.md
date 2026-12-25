# The garage trial held again in simulation, 2026-12-25

**Numbers marked "simulated" are SIMULATED (`simulated:synthetic`). The others come from two real phones.**

## In plain English

We have a simulator in which two copies of the link code talk through made-up rooms. How far can it be trusted? On
2026-12-25 a Pixel 7a and a Moto G held 20 conversations in a garage
([trial](garage-quick-turns-2026-12-25.md)). We held the same 20 again in simulation: same versions of the link, same
messages, same moments, five made-up rooms like the garage.

- **How long a message takes: mostly.** When nothing else was going on, the typical simulated time was 0.05 to 0.3
  seconds shorter than the real one, for messages that took 2.6 to 14.5 seconds. Pictures from the chat app were up to
  1 second slower than simulated, and in one arrangement 3.5 seconds.
- **Whether messages get through in a quiet room between still phones: it agrees, but that is a weak test.** All were
  confirmed in both, so nothing here says when the simulator would wrongly pass or fail a room.
- **What holds a message up: only in part.** Real phones sometimes take the tail of their own sound for the start of a
  new one. The simulated ones did so much less, because their speakers and microphones treated all pitches alike. With
  the measured response of these two phones they do it about as often as the real Moto, and three times as often as
  the real Pixel. But in the garage 4 of 12 longer messages were also confirmed over a second late, and in simulation
  only 2 of 60. We don't know why.

So the simulator can be used to compare the timing of two versions. Its count of rare delays is too low.

## Times

Seconds from send to receipt, median (range), for messages that met no other. "Opener" is the phone that opened the
connection. Simulated phones have the measured response; without it the medians differ by at most 0.03 s.

| Version | Bytes | From | Garage | Simulated |
|---|---:|---|---:|---:|
| `7c51bb8c` | 40 | opener | 2.95 (2.91 to 3.03), 18 | 2.86 (2.86 to 4.16), 90 |
| `7c51bb8c` | 40 | other | 2.60 (2.57 to 2.69), 18 | 2.52 (2.52 to 2.98), 90 |
| `7c51bb8c` | 40, right after a receipt | opener | 3.05 (2.94 to 3.10), 16 | 2.98 (2.86 to 13.04), 80 |
| `7c51bb8c` | 40, right after a receipt | other | 3.07 (3.01 to 4.47), 16 | 2.98 (2.50 to 3.50), 80 |
| `7c51bb8c` | 300 | opener | 4.92 (4.87 to 5.05), 5 | 4.71 (4.70 to 4.98), 30 |
| `7c51bb8c` | 300 | other | 7.19 (7.15 to 7.31), 4 | 7.04 (7.00 to 8.44), 25 |
| `7c51bb8c` | 5,000 | opener | 12.11 (12.06 to 12.73), 4 | 11.92 (11.90 to 13.22), 20 |
| `7c51bb8c` | 5,000 | other | 14.48 (14.45 to 14.63), 4 | 14.20 (14.20 to 14.24), 20 |
| `77296a0f` | 700 | opener | 4.91 (4.86 to 4.93), 4 | 4.72 (4.70 to 4.98), 20 |
| `77296a0f` | 700 | other | 4.02 (3.99 to 5.48), 8 | 3.92 (3.90 to 4.92), 40 |
| `77296a0f` | 5,000 | other | 11.29 (11.25 to 12.45), 4 | 11.12 (11.10 to 12.10), 20 |

- **Messages of both phones at once** agree less well: the four groups of 3 to 5 real messages have medians 0.3 to 1.0
  s above the simulated ones. Their times depend on the exact moment.
- **Cold start to both receipts**: middle 11.3 s in the garage (8.2 to 20.8, 20 starts), 10.6 s simulated (7.7 to
  26.7, 100).
- **The chat app's runs** ([times](../../Apps/Chat/LIVE.md#two-phones-in-a-garage-2026-12-25)), its version
  `8d47b4d6`, held again in four of the rooms with a one-off script, the link alone, and phones that treat all pitches
  alike. The card took 3.0 s (garage 3.0 to 3.2), a picture of 5,078 bytes 12.0 s (12.6 to 12.9) and one of 8,461
  bytes 18.0 s (18.5 and 19.0). **One case differs a lot:** with 3 s between the messages, the picture from the phone
  that had not opened the connection was confirmed after 11.1 s, in the garage after 14.5 to 14.8. It arrived as soon
  in both. The app says and asks more than the script does; which part of that costs the 3 seconds was not traced.

Simulated phones are probably quicker because they decode and encode in no time. That was not tested here.

## What holds a message up

A phone listens for the chirp that opens a data sound. When it finds one that is none, it may keep quiet for as long as
that sound would last. We replayed what each phone's first microphone heard through the same receiver (profile 14) and
counted sounds it began to read without a single good block, in the six conversations with texts only:

| | Moto | Pixel |
|---|---:|---:|
| Garage, 6 conversations | 10 | 6 |
| Simulated, all pitches alike, per 6 (30 held) | 1.8 | 1.2 |
| Simulated, measured response, per 6 (30 held) | 8.2 | 17 |

In the garage, 28 of 31 such starts (these six conversations and two others) fell at the tail of the phone's own sound,
mostly 16 to 45 ms before its end. So what matters most is the way from a phone's speaker to its own microphone.

This did not bring back the late receipts. Of the longer messages from the second phone with version `77296a0f`, 4 of
12 arrived on time in the garage and were confirmed over 0.8 s late. Simulated it was 1 of 60 with all pitches alike
and 2 of 60 with the measured response. A speaker that distorts, with the distortion 20 or 14 dB below the sound, gave
2 and 3 of 60. Pull request 358 has since removed the wait after most such starts.

## What was measured for it

[`scratch/sim/phones.json`](../../scratch/sim/phones.json) holds the strength at each pitch between the two phones, and
from each to its own microphones, in steps of 1 kHz. It comes from 20 sweeps recorded on 2026-12-23 at full volume, and
above 18 kHz from one of 2026-12-02. Two things stand out:

- **Little is left above 14 kHz.** From the Moto to the Pixel, 14 to 17 kHz is about 15 to 24 dB weaker than the
  average of 2 to 17 kHz. The data sound goes up to 17 kHz.
- **The Pixel's speaker holds back on long sounds.** A 341 ms sweep came out 4 to 5 dB weaker between 3 and 8 kHz than
  one of 85 ms. The numbers are the average of both, and the simulator does not imitate it.

`conversation.py --devices pixel-moto` uses them. A phone's own sound is then as much louder than the other phone's as
it was measured, for phones at the measured distance.

## Limits

- One garage, one placement, two phones that lay still. Most real rows hold 4 to 8 messages.
- The room is partly a guess. Known were the distance (36 to 37 cm), the loudness over the noise (29 to 33 dB) and the
  strength of the echoes. Size and reverberation time were drawn at random.
- The sweeps were recorded in the same garage, so its echoes are in the measured response, and the simulated room adds
  its own.
- Nothing here checks rooms with more noise, more distance or a phone in the hand. A failure there is a lead.

## Repeating it

```sh
.venv/bin/python scratch/sim/garage_talks.py run rows.jsonl --rooms 5          # add --flat for all pitches alike
.venv/bin/python scratch/sim/garage_talks.py table rows.jsonl
```

100 conversations take about 6 minutes on four cores. The rows are in `scratch/sim/results/garage-talks.jsonl.gz` and
`garage-talks-flat.jsonl.gz`.
