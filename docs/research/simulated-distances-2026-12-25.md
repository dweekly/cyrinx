# Which rooms and distances stop two phones, in simulation, 2026-12-25

**Every number here is SIMULATED (`simulated:synthetic`) unless it says "garage". A failure is a lead, and a success is
not evidence about a room.**

## In plain English

In January two phones are to be tried in a second real room. Where are they likely to fail? We let a simulated Pixel 7a
and Moto G, with the loudness and pitch response measured in the garage, connect, exchange texts and send a photo in
a bedroom, a living room and a bare or tiled room, 0.5 to 3 metres apart.

- **Two phones lying still, without loud noise: nothing failed**, at any of the distances, in 72 conversations. A test
  of short texts between phones lying close together in a quiet room will probably pass, and says little.
- **Noise nearly as loud as the sound stops photos first.** They began to fail where the sound was less than about 12
  dB above the noise. Short texts mostly still arrived.
- **Low rumble, like a fan's, can keep phones from connecting at all.** At 3 metres none of 8 conversations with the
  loudest such noise got through the first exchange; with other noise of the same strength 9 of 10 did. The cause is
  known, and a simple filter removed it in a trial ([below](#rumble)).
- **One phone in the hand: photos fail from 2 metres on**, 10 of 36 without loud noise, most of them where the echoes
  are much stronger than the direct sound. Short texts all arrived. Before the receiver followed moving echoes (pull
  request 380) 25 of 72 such photos failed at all distances together, now 10.

**What to try in January**, besides texts between phones that lie close together:

1. the same 2 to 3 metres apart, if the cables allow it;
2. with a fan running beside one phone;
3. a photo with one phone in the hand, 2 metres away, in the room with the barest walls.

Write down the distance, whether a phone was held, and what made noise. If possible keep a recording, since only
that shows how far the sound was above the noise.

## What was simulated

The link code of main at `4690d308`, and before it `6b4822c7`. One conversation is a cold start with a text each way,
then two texts of 40 bytes, one message of 600 and one of 10,800, each sent 0.5 to 10 s after the last receipt. It ends
when one takes over two minutes; the rest then count as not confirmed.

| Room | Size | Reverberation time |
|---|---|---:|
| furnished bedroom | 4 × 3.5 × 2.5 m | 0.35 s |
| living room | 6 × 5 × 2.6 m | 0.55 s |
| bare or tiled room | 4.5 × 3.5 × 2.6 m | 0.9 s |

In the garage, 36.5 cm apart and at full volume, a data sound was 46 to 50 dB above the quiet. The simulated phones
play as loudly, so the sound gets weaker with distance, and the noise is 10, 25 or 35 dB louder than in that quiet
garage. Each noise is a hum like a fan's, pink noise, or one that swells like speech. These sizes, times and steps are
choices, not a survey. Each room and distance was tried in 3 places. Each place has one kind of noise (14 fan, 16
pink, 6 like speech) and was tried with it at all three strengths, with the phone still and held. So there are 36
places, not 216 independent trials. The phones are the pair `pixel-moto` of `conversation.py`.

## Results

Confirmed of 3: first exchange (within 60 s of the second phone's start) / 600 bytes / 10,800 bytes. The dB say how far
the noise lay below the sound, in the middle place, from 2 to 20 kHz; they are good to about half a dB.

**Both phones lying still**

| Room | Noise over the garage's | 0.5 m | 1 m | 2 m | 3 m |
|---|---:|---:|---:|---:|---:|
| furnished bedroom | +10 dB | 3 / 3 / 3 of 3, 36 dB | 3 / 3 / 3 of 3, 32 dB | 3 / 3 / 3 of 3, 32 dB | 3 / 3 / 3 of 3, 30 dB |
| furnished bedroom | +25 dB | 3 / 3 / 3 of 3, 21 dB | 3 / 3 / 3 of 3, 17 dB | 3 / 3 / 3 of 3, 17 dB | 3 / 3 / 3 of 3, 15 dB |
| furnished bedroom | +35 dB | 3 / 3 / 3 of 3, 11 dB | 3 / 3 / 2 of 3, 7 dB | 3 / 2 / 1 of 3, 7 dB | 2 / 2 / 1 of 3, 5 dB |
| living room | +10 dB | 3 / 3 / 3 of 3, 36 dB | 3 / 3 / 3 of 3, 30 dB | 3 / 3 / 3 of 3, 26 dB | 3 / 3 / 3 of 3, 30 dB |
| living room | +25 dB | 3 / 3 / 3 of 3, 21 dB | 3 / 3 / 3 of 3, 15 dB | 3 / 3 / 3 of 3, 11 dB | 3 / 3 / 3 of 3, 15 dB |
| living room | +35 dB | 3 / 3 / 3 of 3, 11 dB | 3 / 3 / 2 of 3, 5 dB | 3 / 1 / 1 of 3, 1 dB | 1 / 1 / 0 of 3, 5 dB |
| bare or tiled room | +10 dB | 3 / 3 / 3 of 3, 37 dB | 3 / 3 / 3 of 3, 35 dB | 3 / 3 / 3 of 3, 35 dB | 3 / 3 / 3 of 3, 29 dB |
| bare or tiled room | +25 dB | 3 / 3 / 3 of 3, 22 dB | 3 / 3 / 3 of 3, 20 dB | 3 / 3 / 3 of 3, 20 dB | 3 / 3 / 3 of 3, 14 dB |
| bare or tiled room | +35 dB | 3 / 3 / 3 of 3, 12 dB | 3 / 3 / 2 of 3, 10 dB | 3 / 3 / 2 of 3, 10 dB | 2 / 2 / 0 of 3, 4 dB |

**The second phone held in a hand**

| Room | Noise over the garage's | 0.5 m | 1 m | 2 m | 3 m |
|---|---:|---:|---:|---:|---:|
| furnished bedroom | +10 dB | 3 / 3 / 3 of 3, 36 dB | 3 / 3 / 3 of 3, 32 dB | 3 / 3 / 3 of 3, 32 dB | 3 / 3 / 3 of 3, 30 dB |
| furnished bedroom | +25 dB | 3 / 3 / 3 of 3, 21 dB | 3 / 3 / 3 of 3, 17 dB | 3 / 3 / 2 of 3, 17 dB | 3 / 3 / 3 of 3, 15 dB |
| furnished bedroom | +35 dB | 3 / 3 / 3 of 3, 11 dB | 3 / 3 / 2 of 3, 7 dB | 3 / 1 / 0 of 3, 7 dB | 2 / 2 / 0 of 3, 5 dB |
| living room | +10 dB | 3 / 3 / 3 of 3, 36 dB | 3 / 3 / 3 of 3, 30 dB | 3 / 3 / 3 of 3, 26 dB | 3 / 3 / 3 of 3, 30 dB |
| living room | +25 dB | 3 / 3 / 3 of 3, 21 dB | 3 / 3 / 3 of 3, 15 dB | 3 / 3 / 1 of 3, 11 dB | 3 / 3 / 2 of 3, 15 dB |
| living room | +35 dB | 3 / 3 / 3 of 3, 11 dB | 3 / 3 / 2 of 3, 5 dB | 3 / 1 / 1 of 3, 1 dB | 0 / 0 / 0 of 3, 5 dB |
| bare or tiled room | +10 dB | 3 / 3 / 3 of 3, 37 dB | 3 / 3 / 3 of 3, 35 dB | 3 / 3 / 2 of 3, 35 dB | 3 / 3 / 2 of 3, 29 dB |
| bare or tiled room | +25 dB | 3 / 3 / 3 of 3, 22 dB | 3 / 3 / 3 of 3, 20 dB | 3 / 3 / 1 of 3, 20 dB | 3 / 3 / 1 of 3, 14 dB |
| bare or tiled room | +35 dB | 3 / 3 / 3 of 3, 12 dB | 3 / 3 / 2 of 3, 10 dB | 3 / 2 / 0 of 3, 10 dB | 2 / 2 / 0 of 3, 4 dB |

Over all rooms and distances:

| Sound above noise | still | held |
|---|---:|---:|
| under 3 dB | 6 / 4 / 1 of 6 | 5 / 3 / 0 of 6 |
| 3 to 6 dB | 6 / 6 / 3 of 8 | 6 / 6 / 1 of 8 |
| 6 to 9 dB | 8 / 7 / 5 of 9 | 8 / 6 / 5 of 9 |
| 9 to 12 dB | 13 / 13 / 12 of 14 | 13 / 12 / 9 of 14 |
| 12 to 20 dB | 22 / 22 / 22 of 22 | 22 / 22 / 18 of 22 |
| over 20 dB | 49 / 49 / 49 of 49 | 49 / 49 / 45 of 49 |

And where the sound was at least 12 dB above the noise, by how strong the direct sound was against the echoes:

| Direct sound above echoes | still | held |
|---|---:|---:|
| under -8 dB | 22 / 22 / 22 of 22 | 22 / 22 / 16 of 22 |
| -8 to -4 dB | 9 / 9 / 9 of 9 | 9 / 9 / 7 of 9 |
| -4 to 0 dB | 9 / 9 / 9 of 9 | 9 / 9 / 9 of 9 |
| over 0 dB | 31 / 31 / 31 of 31 | 31 / 31 / 31 of 31 |

Times without loud noise (+10 and +25 dB, 72 conversations each):

| | Still | Held |
|---|---:|---:|
| First exchange, from the second phone's start, middle (longest) | 9.3 s (23.3) | 9.9 s (25.9) |
| Text of 40 bytes, middle | 2.9 s | 2.9 s |
| Photo of 10,800 bytes, middle (longest confirmed) | 19.9 s (29.8) | 20.7 s (86.5) |

With `6b4822c7` the same photos took 19.9 s still and 53.9 s held, counting those that failed as longest. No photo that
arrived there failed with `4690d308`.

## Rumble

With the noise 35 dB above the garage's, the first exchange failed in 8 of 28 conversations with fan noise, all those
at 3 m, in 1 of 32 with pink noise and in none of 12 with noise like speech. The 8 come from 4 places, each once still
and once held. Fan noise is strongest far below 2 kHz, where the link sends nothing, and the dB in the tables leave
that part out: over all pitches the simulated fan is about 23 dB louder than they say, noise like speech 14 dB and
pink noise 5 dB.

To see whether the kind of noise is the reason, we took six of the places at 3 m and changed nothing else:

| Noise, equally strong from 2 to 20 kHz | First exchange confirmed |
|---|---:|
| fan | 0 of 6 |
| pink | 6 of 6 |
| white | 6 of 6 |
| like speech | 6 of 6 |
| fan, and a second-order high-pass filter before the receiver, at 200, 500 or 1,000 Hz | 6 of 6 each |

The rows of this trial were not kept. The reviewer of this page held it again in all 9 places at 3 m: 0 of 9 with fan
noise, and 9 of 9 in every other line.

A phone finds a sound by comparing what it hears with a known chirp, and divides by the strength of everything it
hears, rumble included ([`cyrinx_control_rx.c`](../../Sources/CCyrinx/cyrinx_control_rx.c)). Strong rumble thus
hides a chirp that is well above the noise at its own pitches. Nothing was overloaded in these runs.

The 56 conversations with fan noise at +25 and +35 dB, held again with the filter at 200 Hz:

| | First exchange | 600 bytes | 10,800 bytes |
|---|---:|---:|---:|
| as it is | 48 of 56 | 44 | 31 |
| with the filter | 56 of 56 | 54 | 37 |

None got worse (rows in `distances-fan-filtered.jsonl.gz`). That filter was a one-off trial. Pull request 392 puts one
at 500 Hz into the link; with it all 9 places at 3 m connect with each of the four noises. **Not known:**
how much rumble real fans make and the microphones of real phones pass on. If they cut low pitches, this is rarer.

## Limits

- The simulator was compared with one quiet garage and phones lying still
  ([comparison](simulated-garage-2026-12-25.md)). Nothing real has yet checked distance, noise or a phone in the hand.
- Three places for each case. A difference of one or two between neighbouring cells can be chance.
- Decoding takes no time here. On the real phones the receiver that follows echoes needs 1 to 3 seconds for a long
  sound.
- The echoes of the garage are in the measured response, and the simulated room adds its own.
- A held phone drifts slowly, as in the earlier studies; walking about was not tried. Nobody stood between the phones.

## Repeating it

```sh
.venv/bin/python scratch/sim/distance_study.py run rows.jsonl --commit 4690d308
.venv/bin/python scratch/sim/distance_study.py table rows.jsonl
```

This takes about 30 minutes on four cores. The rows are in `scratch/sim/results/distances.jsonl.gz`, and those of
`6b4822c7` in `distances-before-following.jsonl.gz`.
