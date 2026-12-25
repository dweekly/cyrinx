# The garage trial held again in simulation, 2026-12-25

**Numbers marked "simulated" are SIMULATED (`simulated:synthetic`). The others come from two real phones.**

## In plain English

We have a simulator in which two copies of the link code talk through made-up rooms. How far can it be trusted? On
2026-12-25 a Pixel 7a and a Moto G held 20 conversations in a garage
([trial](garage-quick-turns-2026-12-25.md)). We held the same 20 again in simulation: same versions of the link, same
messages, same moments, five made-up rooms like the garage.

- **How long a message usually takes: yes.** When nothing else was going on, the typical simulated time was 0.05 to
  0.3 seconds shorter than the real one, for messages that took 2.6 to 14.5 seconds. Pictures from the chat app were
  up to 1 second slower than simulated, and in one arrangement 3.5 seconds.
- **Whether messages get through in a quiet room between still phones: it agrees, but that is a weak test.** All were
  confirmed in both, so nothing here says when the simulator would wrongly pass or fail a room.
- **Rare delays: only roughly.** A phone sometimes takes the end of a sound for the start of a new one, and keeps
  quiet for a while. With speakers and microphones that treat all pitches alike this hardly happened in simulation.
  With the measured response of these two phones it happens about as often as on the real Moto, and almost five times
  as often as on the real Pixel. One kind of delay is still too rare: 4 of 12 longer messages from the Moto were
  confirmed over 0.8 s late in the garage, 1 of 30 in simulation.

So the simulator can be used to compare the usual timing of two versions. How often something rare happens in it should
not be taken for how often it happens in a room.

## Times

Seconds from send to receipt, median (range), and the number of messages, for messages that met no other. "Opener" is
the phone that opened the connection; in simulation that is not always the same phone as in the garage. The simulated
phones have the measured response; without it the medians differ by at most 0.02 s.

| Version | Bytes | From | Garage | Simulated |
|---|---:|---|---:|---:|
| `7c51bb8c` | 40, conversation | opener | 2.95 (2.91 to 3.03), 18 | 2.86 (2.86 to 4.16), 87 |
| `7c51bb8c` | 40, conversation | other | 2.60 (2.57 to 2.69), 18 | 2.52 (2.52 to 13.88), 88 |
| `7c51bb8c` | 40, right after a receipt | opener | 3.06 (3.02 to 3.10), 14 | 2.98 (2.98 to 13.04), 70 |
| `7c51bb8c` | 40, right after a receipt | other | 3.07 (3.01 to 3.11), 14 | 2.98 (2.96 to 3.02), 70 |
| `7c51bb8c` | 300 | opener | 4.92 (4.87 to 5.05), 5 | 4.70 (4.62 to 4.98), 29 |
| `7c51bb8c` | 300 | other | 7.19 (7.15 to 7.31), 4 | 7.02 (7.00 to 8.44), 24 |
| `7c51bb8c` | 5,000 | opener | 12.11 (12.06 to 12.73), 4 | 11.92 (11.90 to 13.22), 20 |
| `7c51bb8c` | 5,000 | other | 14.48 (14.45 to 14.63), 4 | 14.20 (14.20 to 14.50), 20 |
| `77296a0f` | 700 | opener | 4.91 (4.86 to 4.93), 4 | 4.72 (4.70 to 4.92), 20 |
| `77296a0f` | 700 | other | 4.02 (3.99 to 5.48), 8 | 3.92 (3.90 to 5.48), 40 |
| `77296a0f` | 5,000 | other | 11.29 (11.25 to 12.45), 4 | 11.12 (11.10 to 11.12), 20 |

- **Messages of both phones at once** agree less well: of the four groups of 3 to 5 real messages the medians lie from
  0.9 s above the simulated ones to 0.05 s below. Their times depend on the exact moment.
- **Cold start to both receipts**: middle 11.3 s in the garage (8.2 to 20.8, 20 starts), 10.1 s simulated (7.7 to 32.3,
  100).
- **Very slow texts are too common with the measured response.** 13 of 600 simulated texts took 10 to 21 s. In the
  garage the slowest of 120 took 5.3 s. That could still be chance. Without the measured response none took over 8 s.
  11 of the 13 were in one of the five rooms and 2 in another, the two where a phone hears its own echoes loudest,
  about 4 dB louder than measured in the first. Perhaps those echoes are counted twice; that was not tested.
- **Left out of the table:** the first text of the second phone in two conversations of `7c51bb8c`, 4.33 s in the garage
  and 3.44 s simulated. There were only 2 real ones.
- **The chat app's runs** ([times](../../Apps/Chat/LIVE.md#two-phones-in-a-garage-2026-12-25)), its version
  `8d47b4d6`, held again in four of the rooms with a one-off script whose rows were not kept, the link alone, and phones that treat all pitches
  alike. The card took 3.0 s (garage 3.0 to 3.2), a picture of 5,078 bytes 12.0 s (12.6 to 12.9) and one of 8,461
  bytes 18.0 s (18.5 and 19.0). **One case differs a lot:** with 3 s between the messages, the picture from the phone
  that had not opened the connection was confirmed after 11.1 s, in the garage after 14.5 to 14.8. It arrived as soon
  in both. The app says and asks more than the script does; which part of that costs the 3 seconds was not traced.

Simulated phones are probably quicker because they decode and encode in no time. That was not tested here.

## What holds a message up

A phone listens for the chirps that open control sounds and data sounds. When it finds one that is none, it may keep
quiet for as long as that sound would last.

**The end of its own sound.** We replayed what each phone's first microphone heard through the receiver for the long
data sound (profile 14), and counted sounds it began to read without a single good block, in the six conversations
with texts only. The real recordings also hold the closing sound, which is not simulated, and one more on each phone
after it.

| | Moto | Pixel |
|---|---:|---:|
| Garage, 6 conversations | 9 | 4 |
| Simulated, all pitches alike, per 6 (30 held) | 1.6 | 1.0 |
| Simulated, measured response, per 6 (30 held) | 8.2 | 18.8 |

Over eight recorded conversations 28 of 31 such starts fell at the end of the phone's own sound, mostly 16 to 45 ms
before it was over. For these the way from a phone's speaker to its own microphone matters most.

**The end of the other phone's sound.** This is what made the 4 garage messages late. Replayed through the trial's own
link code, the Pixel's recordings show that it took something in the last half second of the Moto's data sound for
another sound, three times a control sound and once a long data sound, and waited 0.8 to 1.3 s. The three control
chirps scored 0.120 to 0.132, where 0.120 is the limit. The same mistakes earlier in a data sound cost nothing. In
simulation this happens too, but more rarely: 1 of 30 such messages was late with the measured response and none of 30
without. We do not know why. Pull request 358 has since shortened the wait after most such starts.

## What was measured for it

[`scratch/sim/phones.json`](../../scratch/sim/phones.json) holds the strength at each pitch between the two phones, and
from each to its own microphones, in steps of 1 kHz. It comes from 20 sweeps recorded on 2026-12-23 at full volume, and
above 18 kHz from one of 2026-12-02. Two things stand out:

- **Little is left above 14 kHz.** From the Moto to the Pixel, 14 to 17 kHz is about 15 to 24 dB weaker than the
  average of 2 to 17 kHz. The data sound goes up to 17 kHz.
- **The Pixel's speaker holds back on long sounds.** A 341 ms sweep came out 4 to 5 dB weaker between 3 and 8 kHz than
  one of 85 ms. The numbers are the average of both, and the simulator does not imitate it.

`conversation.py --devices pixel-moto` uses them. The Moto has one microphone and delivers it on both channels. The
Pixel's second one hears its own speaker 10 dB louder than the first, so it is put nearer to it. A phone's own sound
is then as much louder than the other phone's as it was measured, for phones at the measured distance.

## Limits

- One garage, one placement, two phones that lay still. Most real rows hold 4 to 8 messages.
- The room is partly a guess. Known were the distance (36 to 37 cm), how far a data sound lay above
  the quiet (46 to 50 dB, from the recordings) and the strength of the echoes. Size and reverberation time were drawn
  at random.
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
