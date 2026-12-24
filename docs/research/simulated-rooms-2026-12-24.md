# Simulated rooms: a replay checked against real recordings, and random rooms with movement, 2026-12-24

**Unless a column says "real", every modem number here is SIMULATED.** Replay rows are
`simulated:measured-channel` and random-room rows are `simulated:synthetic`.

## In plain English

This adds two ways to test the modem without playing any sound.

- **Replaying a room we measured.** In one garage session on 2026-12-02, each device played a test
  sweep and a set of modem frames to the others. From the sweep and the room's background noise
  alone, the replay predicts which frames should get through, and the real frames say whether it
  was right. It agreed on 59 of the 60 cases that carry information (57 when a review cropped both
  kinds of recording alike). It is good at "does this work here", and poor at "how much gets
  through" when a link is on the edge.
  Its worst miss led to a fault in the receiver, since fixed ([dead tones](dead-tones-2026-12-24.md)).
- **Rooms made up at random.** A hundred rooms of different sizes and echo, with five kinds of
  noise and a microphone that sits still or moves. Nothing has checked these against a real room.
  With everything still, the sturdiest desk setting got its whole four-second frame through in 99
  of the 100. With the microphone drifting as if held, that fell to 86 at 1 cm/s, 44 at 3 cm/s and
  8 at 10 cm/s. The faster settings fell further. A good second microphone recovered every room at
  1 cm/s for that setting, and 79 of 100 at 3 cm/s. Moving as people were measured to when holding a
  phone at a viewfinder, that setting got 49 of 100 through with one microphone and 74 with two.

Neither says how a real phone in a real hand behaves. No retained recording has a moving device.

## The replay

[`scratch/sim/replay.py`](../../scratch/sim/replay.py) reads a recording made by
`scratch/garage/pair_matrix.py` (#229). For each direction it
takes:

- the impulse response, from the sweep played on both outputs, the arrangement the frames used;
- the background noise, from the quiet minute before the first frame;
- the difference between the two clocks, from the spacing of the frames' chirps.

It passes each transmitted frame through those and decodes the result with this checkout's C core,
with four different stretches of the noise. It then decodes the real frame the same way. Nothing is
adjusted to match the decode results. The rule was written before the first run on a real recording:
a frame "works" when at least 90% of its blocks arrive, and the replay passes if 7 of 8 verdicts
agree.

### Result

Recording `matrix-20261202/m1-20261202-210531`: a MacBook Pro M4, a Pixel 7a and a Moto G on a
garage desk, Mac volume 94%, Pixel 25 of 25, Moto 15 of 15. The Mac and Moto were 20 cm apart by
two-way ranging and the Pixel and Moto about 40 cm; the ranging between the Mac and Pixel failed.

**125 of 126 verdicts agree, so the check passes. That count flatters it.** Profiles 1, 2 and 7
never work between devices here, and the Moto's two channels carry the same signal. Without those
rows, 59 of 60 agree. Always guessing each profile's usual result would get 48. Predicting each
direction from another direction's measurements drops agreement from 34 of 36 to between 24 and 27
(one microphone, profiles 11 to 15, two noise samples a frame where the main run has four), so the measured path does carry the information.

Simulated / real share of blocks, two microphones where the receiver has two different ones:

| From | To | 11 | 12 | 13 | 14 | 15 |
| --- | --- | --- | --- | --- | --- | --- |
| Mac | Pixel | 100 / 100% | 100 / 100% | 100 / 100% | 100 / 100% | 100 / 100% |
| Mac | Moto | 100 / 100% | 100 / 100% | 100 / 100% | 100 / 100% | 100 / 100% |
| Pixel | Mac | 0 / 0% | 0 / 0% | 0 / 0% | 98 / 100% | 68 / 83% |
| Pixel | Moto | 62 / 14% | 4 / 38% | 16 / 0% | 100 / 100% | 100 / 100% |
| Moto | Mac | 100 / 95% | 52 / 29% | 78 / 0% | 100 / 100% | 100 / 100% |
| Moto | Pixel | 100 / 100% | 99 / 100% | 100 / 100% | 100 / 100% | 100 / 100% |

The one wrong verdict is Mac to Pixel on the first microphone alone, profile 13: 88% simulated,
100% real. The clock offsets agree with each other: the two directions of each pair cancel to
within 0.4 ppm, and Moto to Pixel is 21.27 ppm where the other two pairs imply 21.43.

### What a review found

An outside review (Astra 6.3) and follow-up runs on the same recording found:

- **Simulated frames were given more silence around them than real ones** (14,400 samples before the
  frame against 3,072). The code now crops both alike, and was run again at
  `e35008d`: 123 of 126 verdicts agree, and 57 of 60 distinct rows, against the single real decode and
  against the repeated ones described next. The average error in blocks is about the same (6.2 against
  6.3 points). The table above came from the code at `d89c4c0`.
- **On weak links the decoder is touchy.** Real frames were decoded again with a trace of the same
  room's noise added, 30 dB down, six times each. Pixel to Moto on profile 11 gave 5, 5, 12, 0, 17 and
  12 blocks of 21; the untouched recording gave 3. One count on such a link means little. This is not
  a measure of what a second transmission would have done, because the original noise is still there.
- **The worst disagreement was a fault in the receiver, not in the replay.** For Moto to Mac on profile
  13 the replay expected 12 to 32 blocks of 32, and the real frame gave none, or 0 to 2 with the trace added.
  This page first said something was missing from the model. In fact one tone that the phone cannot play made
  the receiver distrust everything else ([the cause and the fix](dead-tones-2026-12-24.md)). With the
  fix both give 32. The average gap over all rows fell from 3.7% to 1.0% of a frame's blocks. The count of
  informative cases that agree stays at 57 of 60, and a constant guess would now get 52, because more frames
  arrive whole. The table above is from before the fix.
- **The response is cut above 21.5 kHz, but profiles 11 to 13 reach 23 kHz.** About 14% of the power
  received from Mac to Moto is up there. Removing it from the Mac's real frames changed no verdict.

### What it can and cannot be used for

- **Can:** ask whether a change to the receiver or the signal would work on these six paths, with
  the devices still.
- **Cannot:** predict a success rate. The marginal links are up to 78 points out, and there is one
  real frame per case (two for profile 14), so the size of the error is itself uncertain. Some
  marginal frames decode differently depending only on where the recording is cropped.
- **Cannot:** say anything about movement, another placement or another room. The speaker's
  distortion is left out, because the sweep separates it from the response.

### The earlier-arrival rule on real recordings

Decoding the same real frames under the old rule (start from the loudest arrival) and the one
merged in #231 (start from an earlier one at least 0.35 as strong) differs in 9 of 84 cases. The
new rule recovers more blocks in 8, for example 0 to 14 of 42 and 16 to 28 of 32, and fewer in one
(21 to 19 of 21). This is a real result on one session's recordings, decoded offline.

## Random rooms

[`scratch/sim/rooms.py`](../../scratch/sim/rooms.py) builds a box-shaped room. Reflections in the
first 25 ms come from mirror images of the speaker. Later ones are random arrivals with the energy
and decay of a diffuse sound field in a room of that size. Each follows the microphone at its own
rate, so movement changes every echo separately. `study.room_for(seed)` draws the rooms:

| Quantity | Range |
| --- | --- |
| Size | 3 to 9 by 2.5 to 6 by 2.3 to 3.5 m |
| Echo decay (RT60) | 0.15 to 0.8 s, the same at every frequency |
| Distance | 0.2 to 3 m |
| Speaker directivity | reflections 0 to 10 dB weaker than from a speaker radiating equally |
| Direct sound blocked by 10 dB | one room in five |
| Noise | white, pink, speech-like, clicks or fan, 10 to 40 dB below the signal at 2 to 20 kHz |
| Clock offset | up to 60 ppm either way |

All the room results on this page were run again after two changes to the receiver the same day
([dead tones](dead-tones-2026-12-24.md) and [second microphone](second-microphone-2026-12-24.md)). Before them
profile 14 gave 96, 79, 42 and 6 whole frames where it now gives 99, 86, 44 and 8.

These ranges are choices, not a survey of real rooms, so the totals below are not success rates
anyone should expect. Comparisons within them, still against moving and one profile against another,
use the same rooms. "Hand" is smooth random wandering at up to 3 Hz with that root-mean-square
speed, and "arc" is steady motion around a 30 cm circle. Neither was fitted to real hand movement.

Whole frames, in the same 100 rooms each time (SIMULATED):

| Profile | Still | Hand 3 mm/s | Hand 1 cm/s | Hand 3 cm/s | Hand 10 cm/s | Arc 30 cm/s |
| --- | --- | --- | --- | --- | --- | --- |
| 2 | 8 | 8 | 7 | 5 | 0 | 0 |
| 11 (QPSK) | 94 | 91 | 67 | 31 | 1 | 0 |
| 12 (16-QAM) | 76 | 63 | 35 | 9 | 0 | 0 |
| 13 (16-QAM, long guard) | 84 | 73 | 39 | 10 | 0 | 0 |
| 14 (QPSK, narrow band) | 99 | 97 | 86 | 44 | 8 | 1 |

It goes with how strong the direct sound is compared with all the echoes together. Rooms where
profile 14 works when still, by that ratio, and how many still work when moving (SIMULATED):

| Direct over reverberant sound | Rooms | Hand 1 cm/s | Hand 3 cm/s | Hand 10 cm/s |
| --- | --- | --- | --- | --- |
| under 0 dB | 33 | 23 | 2 | 0 |
| 0 to 5 dB | 31 | 28 | 7 | 0 |
| 5 to 10 dB | 12 | 12 | 12 | 1 |
| over 10 dB | 23 | 23 | 23 | 7 |

This fits the [moving-echo result](moving-echoes-2026-12-24.md): the receiver measures the channel
once and holds it for the frame, so what matters is how much of the sound is echo and how far the
microphone goes before the frame ends. Holding a phone closer, or pointing the speaker at it, should
therefore help in these rooms; that is an inference, and no recording has tested it.

### With a measured speaker and microphone

The rooms above treat all pitches alike. Real devices do not, so 1,600 of the frames were run again
through the strength against frequency of a real pair, from sweeps made on 2026-06-11 with the
Pixel resting on the Mac (`scratch/hw20k/data/freqresp/*_palmrest_stand_fan.json`), averaged over
1 kHz. The noise stays as it was, and its level is set against the total signal between 2 and 20 kHz.
Whole frames of 100 (SIMULATED):

| Profile | Movement | All pitches alike | Mac to Pixel | Pixel to Mac |
| --- | --- | --- | --- | --- |
| 11 | still | 94 | 89 | 31 |
| 11 | hand 1 cm/s | 67 | 61 | 11 |
| 12 | still | 76 | 66 | 13 |
| 12 | hand 1 cm/s | 35 | 31 | 4 |
| 13 | still | 84 | 73 | 17 |
| 13 | hand 1 cm/s | 39 | 34 | 8 |
| 14 | still | 99 | 93 | 88 |
| 14 | hand 1 cm/s | 86 | 79 | 75 |

Before the dead-tone change, Pixel to Mac on profiles 11, 12 and 13 gave 7, 0 and 0 whole frames when still.

From the Pixel to the Mac, sound at 16 kHz arrives about 12 dB below the sweep's median strength and
at 18 kHz about 34 dB below, so the wide profiles 11 to 13 lose their upper tones. Profile 14 stops at
17 kHz. That fall is the main cause but not the only one. In the first 40 rooms, still, before the change, profile 11
got 38 whole frames with all pitches alike, 4 with the measured response, 28 with the measured response
made level above 15 kHz, and 12 with only the fall above 15 kHz; profile 13 got 33, 0, 25 and 4. The real frames recorded on 2026-12-02 show the same split in that
direction: no block on 11, 12 or 13 (with the change too), and every block on 14. That is one placement, from sweeps six
months older, but nothing was adjusted to make them agree.

The sweeps contain some of the desk as well as the devices. Above about 20 kHz the Pixel to Mac
sweep's own signal-to-noise estimate stops falling with frequency, so the strength there is doubtful.

### With a speaker that adds error of its own

A real speaker also puts out sound that was not in the signal. In the 2026-12-02 recordings, after the still echo
pattern that fits best is taken out, 20 to 26 dB between signal and error is left for the two phones' speakers
over most of the band. The same rooms were run with a speaker that adds error that far below the signal, with the
signal's strength in each 10 ms and at each frequency. Whole frames of 100 (SIMULATED):

| Profile | Movement | None | 26 dB below | 20 dB below |
| --- | --- | --- | --- | --- |
| 11 | still | 94 | 93 | 95 |
| 11 | hand 1 cm/s | 67 | 66 | 66 |
| 12 | still | 76 | 74 | 68 |
| 12 | hand 1 cm/s | 35 | 34 | 33 |
| 13 | still | 84 | 84 | 80 |
| 13 | hand 1 cm/s | 39 | 39 | 36 |
| 14 | still | 99 | 98 | 99 |
| 14 | hand 1 cm/s | 86 | 85 | 88 |

It costs QPSK nothing that shows here, and 16-QAM a few rooms at the worse level. Differences of one or two rooms,
up or down, are chance. So leaving this error out is not what makes these rooms kinder or harsher than real ones,
for these profiles. Denser signals would feel it more; none was run. Some of the measured error may come from the
microphone, the clocks or the fit, so 20 to 26 dB is more likely too harsh than too kind. The cause in a real
phone is not known, and an error that depends on loudness is not covered.

### With a second microphone

A phone often has two microphones, and the desk decoder combines them. The same rooms were run with
another one 14 cm away in a random direction, equally good and with its own separate noise. Whole
frames of 100, with one microphone and with two (SIMULATED):

| Profile | Still | Hand 3 mm/s | Hand 1 cm/s | Hand 3 cm/s |
| --- | --- | --- | --- | --- |
| 11 | 94 to 100 | 91 to 100 | 67 to 99 | 31 to 58 |
| 12 | 76 to 95 | 63 to 94 | 35 to 69 | 9 to 19 |
| 13 | 84 to 99 | 73 to 99 | 39 to 76 | 10 to 22 |
| 14 | 99 to 100 | 97 to 100 | 86 to 100 | 44 to 79 |

No frame that arrived whole with one microphone was lost by adding the second. Clicks and speech would
really reach both microphones. With those shared, in a check made before the two changes, 51 of the 53 affected frames that the second
microphone recovered on profiles 11 and 14 at 1 and 3 cm/s still arrived. This is close to a best
case. A real second microphone may be weaker, muffled by a case or hand, or no second microphone at all:
the Moto G's two channels carry the same signal, and the Mac's recording has one.

### Held as people really hold a phone

The hand speeds above were invented. One published measurement gives a real anchor: ten people held an
iPhone 12 Pro in one hand, keeping an object in the viewfinder
([Chugunov et al., 2021](https://arxiv.org/abs/2111.13738), section 4 and its
[supplement](https://light.princeton.edu/wp-content/uploads/2022/04/hndr_supp.pdf), table 1). `held` is
fitted to that table: the furthest the phone gets across the picture, by length of recording.

| Length | Median, measured | Median, `held` | Over 5 mm, measured | Over 5 mm, `held` | Over 3 mm, measured | Over 3 mm, `held` |
| --- | --- | --- | --- | --- | --- | --- |
| 2 s | 5.75 mm | 6.03 mm | 59% | 60% | 84% | 83% |
| 1 s | 4.02 mm | 4.00 mm | 37% | 37% | 66% | 65% |
| 0.5 s | 2.62 mm | 2.54 mm | 18% | 15% | 43% | 41% |
| 0.25 s | 1.50 mm | 1.53 mm | 6% | 3% | 19% | 16% |

Each room gets a person of its own, because some people are much steadier than others. The least steady
simulated ones go too far: 0.3% pass 25 mm in two seconds, where the paper's figure 6 ends near 17 mm.
Whole frames in the same 100 rooms (SIMULATED):

| Profile | Still | Held | Still, two microphones | Held, two microphones |
| --- | --- | --- | --- | --- |
| 11 | 94 | 42 | 100 | 68 |
| 12 | 76 | 24 | 95 | 42 |
| 13 | 84 | 26 | 99 | 39 |
| 14 | 99 | 49 | 100 | 74 |

**So, in these rooms, simply holding the phone costs the sturdiest profile about half its frames with one
microphone, and a quarter with two.** An earlier version that gave everyone the same steadiness gave 45
and 78 for that profile, with the receiver as it was then. With one microphone, profile 14 arrived whole in 5 of the 34 rooms where the
echoes together are stronger than the direct sound, and in 34 of the 35 where the direct sound is over
5 dB stronger.

What this assumes: that two seconds of measurement extend to a frame of about four, that movement
towards and away from the screen is like movement across it, and that framing a photo is like holding
a phone to send data. Turning the phone is left out, and walking has not been tried.

### Do shorter sounds help?

A desk frame lasts about four seconds and the room is measured once, at its start. Profiles 14 and 15 were cut to
fewer data symbols and sent in the same 100 rooms. The chirp and the two training symbols stay, so the shortest
frame is still 1.15 s. Share of blocks that arrive (SIMULATED):

| Profile | Length | Blocks | Still | Hand 1 cm/s | Held | Hand 3 cm/s | Hand 10 cm/s | Arc 30 cm/s |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 14 | 1.15 s | 1 | 98% | 94% | 83% | 62% | 21% | 12% |
| 14 | 1.83 s | 3 | 99% | 93% | 73% | 53% | 13% | 5% |
| 14 | 2.52 s | 5 | 100% | 95% | 68% | 53% | 14% | 1% |
| 14 | 4.22 s | 11 | 100% | 95% | 59% | 54% | 15% | 1% |
| 15 | 1.15 s | 2 | 90% | 68% | 61% | 30% | 2% | 2% |
| 15 | 1.83 s | 7 | 91% | 61% | 55% | 26% | 1% | 0% |
| 15 | 2.52 s | 11 | 93% | 62% | 48% | 26% | 3% | 0% |
| 15 | 4.22 s | 23 | 93% | 64% | 39% | 27% | 1% | 0% |

- **For a held phone, shorter is safer, but not faster for a lot of data.** Whole frames on profile 14 go from 49 of
  100 at full length to 71 with three blocks. Blocks that arrive per second of sound go the other way, 1.53 to
  1.20, because every frame spends 0.8 s before its first data. A message that fits in three blocks gains twice: less
  sound, and a better chance.
- **Shorter does not rescue a phone that moves faster.** At 10 cm/s even the shortest frame arrives one time in five.
  A receiver that follows the echoes, below, brought 24 of 48 whole there in an earlier test, against 1.
- **"Hand" is the wrong movement for this question.** It wanders around one spot: half the simulated phones are
  within 3.0 mm of where the frame began after 1.15 s, and still within 2.2 mm after 4.2 s, so a longer frame loses little.
  "Held" keeps drifting, 4.8 mm and then 7.6 mm. It is fitted to measurements up to two seconds, and beyond
  that it is an assumption.

Blocks per second counts only the frame's own sound. Turn-taking and receipts add time to every frame, which
favours longer ones.

### With the receiver that follows echoes

The [echo-following receiver](../../scratch/moving/README.md) is experimental and off by default. Profile 14 was
sent in 100 rooms that had not been used before (seeds 52000 to 52099;
[rows](../../scratch/sim/results/echo-following.jsonl.gz)). Whole frames of 100, with the usual
receiver and with that one (SIMULATED):

| Microphones | Still | Held | Hand 3 cm/s |
| --- | --- | --- | --- |
| One | 99 to 100 | 56 to 99 | 43 to 96 |
| Two | 100 to 100 | 80 to 100 | 76 to 100 |

No frame lost a block and no wrong block was accepted. In these rooms, following the echoes does far more for a
moving phone than a shorter frame does. It costs seconds of processor time on a frame the usual receiver
could not finish, and no recording of a deliberately moved phone has tested it.

## Mistakes worth recording

- The first version applied the clock offset by straight-line interpolation. At 40 ppm that adds an
  error only 5 dB below a 20 kHz tone, so nearly every random room carried false noise. Another
  session found it. The numbers here are from after the fix, and the direct-sound test now covers
  clock offsets.
- The 30 cm/s movement was first a straight line, which left the room before a desk frame ended in
  16 to 21 of 100 rooms, and early echoes kept their strength as their distance changed. At
  hand speeds nothing left the room and that strength was at most 1.9 dB out. A test now checks
  that every movement stays inside.
- The replay's guard against over-trust is the comparison above with a constant guess. The raw 125
  of 126 would have been easy to over-read.

## Reproducing

```sh
.venv/bin/python -m pytest -q scratch/sim
.venv/bin/python scratch/sim/study.py rooms /tmp/sim/rooms.jsonl
.venv/bin/python scratch/sim/study.py devices /tmp/sim/devices.jsonl
.venv/bin/python scratch/sim/study.py mics /tmp/sim/mics.jsonl
.venv/bin/python scratch/sim/study.py held /tmp/sim/held.jsonl
.venv/bin/python scratch/sim/study.py report /tmp/sim
.venv/bin/python scratch/sim/replay.py check <garage archive>/matrix-20261202/m1-20261202-210531 /tmp/sim/replay.jsonl
```

The rows and tables are in `scratch/sim/results/`; the recording and the replay's rows are kept outside
the repository. The room rows were made before the faster decoder of #271 and the wider clock search
of #278. Samples decoded again after each (90 room frames, then 160 moving ones) gave the same block
counts.

(Fresh as of 2026-12-24; revisit when a moving device is recorded, when a second room is replayed,
or when the receiver tracks the channel within a frame.)
