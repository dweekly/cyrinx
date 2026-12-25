# Whole conversations in simulated rooms: from pressing send to confirmed, 2026-12-24

**Every number here is SIMULATED (`simulated:synthetic`) unless it is marked "garage".**

## In plain English

Two copies of the real link code held conversations through made-up rooms with echoes, noise and
slightly different clocks. One phone lay still. The other lay still too, was held the way people were
measured to hold a phone, or was moved faster. We timed what a person would notice: from pressing send to
seeing the message confirmed.

- **Short texts are quick, also from a held phone.** About 3 seconds, in all 40 rooms.
- **Photos are the weak spot.** With both phones still, a 10.8 KB photo always arrived, in 21 to 28 seconds. With
  one phone held, 13 of 40 conversations did not get as far as a confirmed photo. With both held, as in a chat
  between two people, it was 20 of 40. Most of these already failed on a message of 600 or 2,000 bytes.
- **Shorter data sounds help a held phone, and cost time when nothing moves.** With the 1.4-second sound of
  profile 17, 10 of 40 failed with one phone held and 13 with both. The photo typically took 34 to 37 seconds.
- **A second microphone helps**: 6 of 40 failed with today's sound, 1 of 40 with the shorter one.
- **A receiver that follows moving echoes solves it here.** The library already has one, switched off because
  it takes more computing. With it, all 40 photos from a held phone arrived, and 39 of 40 with both phones
  held, typically in 21 to 23 seconds, as fast as with both phones still. In 20 rooms with one phone held it stayed
  that fast while a phone needed up to 1.9 seconds to decode each sound. At 2 seconds the photos still arrived, but
  took about a minute. Nobody has timed it on a phone in a conversation yet.
- **Some slow texts have nothing to do with the room.** When both phones speak at the same moment, or one while
  the other is still being heard, a text took 5 to 13 seconds. That was 16 of 480 texts sent at random moments,
  with both phones still. Two changes to the link brought it to 9.
- **Waving a phone about breaks it.** At 10 cm/s, 7 of 40 pairs never finished their first exchange, and one text
  in three took over 5 seconds or was never confirmed.
- **Later: a quicker echo-following receiver helps a fast phone too.** It is not switched on in the link yet. With it,
  28 photos arrived instead of 14 in 40 other rooms with a phone moving at 10 cm/s. A second attempt at the control
  sound let 38 of 40 pairs finish their first exchange of texts instead of 34
  ([details](#moving-phones-with-both-changes)).
- **Later: sudden noise delays messages and lost none** between still phones. With a short burst about every 7 seconds,
  17 of 40 photos took over 25 seconds instead of 2 ([details](#sudden-loud-sounds)).

A failure here is a reason to look closer. A success is not evidence about a real room. The timing was later
checked against 20 real conversations ([comparison](simulated-garage-2026-12-25.md)).

## Does it agree with real phones?

The garage trials of the same day used two still phones in one quiet room.

| | Garage, median | Simulated, still, median of 40 rooms |
|---|---:|---:|
| A text, sent by the phone that opened the connection | 3.0 s | 3.0 s |
| A text, sent by the other phone | 2.7 s | 2.5 s |
| Cold start to a text each way with both receipts | 12.6 s | 11.3 s |

This checks the timing of the conversation, and the 0.25 s playback delay it assumes. It says nothing about
whether the rooms or the movement are right, because the garage phones did not move.

## How it works

[`scratch/sim/conversation.py`](../../scratch/sim/conversation.py) runs two `cyrinx_link_t` as the apps do:
the compact control sound, data frames in profile 14 (or 17), listening for 12 (or 17) and 14.

- The rooms, noises, clock offsets and movements are those of the
  [frame study](simulated-rooms-2026-12-24.md), rooms 0 to 39.
- What one phone plays is heard 0.25 s after hand-over, the middle of the 0.2 to 0.3 s measured on two
  phones. It reaches the other phone through the room, and its own microphone from 12 cm away.
- The noise is set against the loudness of a data frame at the other phone.
- Only the second phone moves, along one path for the whole conversation, except where the table says that both
  are held. Then each follows its own path.
- With two microphones, the second is 14 cm from the first on both phones, and hears its own noise.
- After the cold start come 8 texts of 40 bytes in turns, 3 seconds after each receipt, then 600, 2,000 and
  10,800 bytes, each from either phone.
- A message is given 2 minutes. If it fails, the conversation ends, and the messages after it count as failed.
  The counts for the longer messages therefore include failures of the shorter ones before them.
- A conversation is also cut off after 400 seconds, and what it had not confirmed by then counts as failed.
- An application sends again when a message ends without a receipt.

Unless a table says otherwise, the core is main at `35f9bbfe`. Main has changed since: the link keeps three
seconds of sound instead of two while a phone decodes, and sends the last few blocks of a message in the short
sound of profile 17. "Today's sound" and the limit on decoding time below are those of `35f9bbfe`.

Every row names the core, the settings and a hash of the code that made it, except those of the first three
lines under "Two phones speaking at once". The core named `basefollow` is `35f9bbfe` with one line changed: in
`cyrinx_profiles.c`, `CLOCK_CORRECTED` is defined as `CYRINX_RECEIVER_ECHO_FOLLOWING_EXPERIMENTAL`.

## Results

Confirmed within 2 minutes, of 40 conversations (texts: of 320):

| Second phone | Cold start | Texts | 600 bytes | 2,000 bytes | 10,800 bytes |
|---|---:|---:|---:|---:|---:|
| Still, today's sound | 40 | 320 | 40 | 40 | 40 |
| Still, shorter sound | 40 | 320 | 40 | 40 | 39 |
| One held, today's sound | 40 | 320 | 33 | 29 | 27 |
| One held, shorter sound | 40 | 320 | 35 | 35 | 30 |
| One held, two microphones, today's sound | 40 | 320 | 40 | 39 | 34 |
| One held, two microphones, shorter sound | 40 | 320 | 40 | 40 | 39 |
| Both held, today's sound | 40 | 320 | 26 | 23 | 20 |
| Both held, shorter sound | 40 | 320 | 33 | 31 | 27 |
| Moved at 3 cm/s, today's sound | 40 | 320 | 29 | 26 | 25 |
| Moved at 3 cm/s, shorter sound | 40 | 320 | 32 | 28 | 21 |
| Moved at 10 cm/s, today's sound | 33 | 257 | 13 | 13 | 12 |

Of the photos that a conversation got as far as trying, 27 of 29 arrived with one phone held, and 20 of 23 with
both. With the shorter sound it was 30 of 35 and 27 of 31.

Seconds from send to receipt with both phones still, median, by the phone that opened the connection / the other:

| | 40 bytes | 600 bytes | 2,000 bytes | 10,800 bytes |
|---|---:|---:|---:|---:|
| Today's sound | 3.0 / 2.5 | 7.6 / 10.2 | 7.5 / 10.1 | 20.8 / 23.1 |
| Shorter sound | 3.0 / 2.5 | 4.8 / 7.3 | 8.0 / 10.3 | 34.4 / 36.7 |

The slowest cold start with both phones still took 39 s. The full tables, with the slowest tenth, the slowest and
the rooms that failed, come from `conversation.py table` on the `conversation-*.jsonl.gz` rows in
[`scratch/sim/results/`](../../scratch/sim/results/).

With the shorter sound, one photo between still phones failed too, in room 18.

**What happens when a photo stalls.** The link keeps sending the same 4.2-second sound. In one room of an earlier
run, 20 of them brought 3 blocks. The receiver gives up 60 s after the last new block, the sender is told
"remote refused", and an application that sends again starts from nothing.

## Following the echoes

The echo-following receiver (`CYRINX_RECEIVER_ECHO_FOLLOWING_EXPERIMENTAL`, PR #285) is in the library but no
profile uses it. Here every desk profile did, on the same main, sending today's sound (profile 14). Confirmed
within 2 minutes, of 40:

| Second phone | Receiver | 600 bytes | 2,000 bytes | 10,800 bytes | Photo within 25 s |
|---|---|---:|---:|---:|---:|
| One held | today's | 33 | 29 | 27 | 18 |
| One held | echo-following | 40 | 40 | 40 | 39 |
| Both held | today's | 26 | 23 | 20 | 14 |
| Both held | echo-following | 40 | 39 | 39 | 37 |
| Moved at 3 cm/s | today's | 29 | 26 | 25 | 14 |
| Moved at 3 cm/s | echo-following | 39 of 39 | 39 of 39 | 39 of 39 | 37 of 39 |

The slowest photos took 62 s with one phone held, 32 s with both and 97 s at 3 cm/s. The one conversation that
failed was room 36 with both held, at 2,000 bytes. No message arrived wrong. At 3 cm/s the 40th conversation, room
18, was left out: in an earlier run it had not finished after 23 minutes of processor time.

**What it costs.** When the ordinary decode finds every block, one receiver does nothing more: 0.06 to 0.09 s of
processor time per frame in the cloud container. Rescuing a held frame took 0.6 to 1.0 s, and a frame it could not
rescue 3.7 s. These are single timings of six frames on a busy machine. **But a link listens for two formats.**
Every profile 14 frame is also tried as profile 12. That try always fails, and here it then went through the whole
rescue: 1.2 to 1.7 s for a clean frame in 3 rooms on an M4 Mac, against 0.03 s for the decode that counts. So with
this receiver on for both formats, still phones pay too. Before it is switched on, it has to run for the right
format only. Room 18 at 3 cm/s takes more processor time than the conversation lasts, so the receiver also needs to
give up sooner.

**How slow may a phone be?** Rooms 0 to 19, held, with every data frame made to take the same time to decode. The
link gets no service meanwhile, and goes on recording:

| Seconds to decode a frame | Photo confirmed | Median, opener / other | Slowest |
|---:|---:|---:|---:|
| 1 | 20 of 20 | 20.9 / 23.4 s | 23.5 s |
| 1.5 | 20 of 20 | 21.4 / 24.0 s | 24.0 s |
| 1.9 | 20 of 20 | 21.8 / 24.2 s | 24.3 s |
| 2 | 20 of 20 | 59.6 / 62.4 s | 62.5 s |
| 4 | 20 of 20 | 67.6 / 70.1 s | 71.0 s |

At 2 seconds the receivers' input buffers, which hold two seconds, lose sound in every conversation, and frames
have to be sent again. This treats every frame as slow. On a phone the time varies from frame to frame.

## Two phones speaking at once

The runs above sent every text exactly 3 seconds after the last receipt, and so hardly met this. With the pause drawn
between 0.5 and 20 seconds and both phones still, 480 texts:

| | Mean | Over 5 s | Over 10 s | Slowest |
|---|---:|---:|---:|---:|
| main at `9c0d622a` | 3.03 s | 16 | 9 | 13.4 s |
| with an unanswered turn taken back sooner (`cd870bcd`) | 3.00 s | 16 | 6 | 13.0 s |
| and nothing prepared while the other is being heard (`ab547d43`) | 2.96 s | 9 | 6 | 13.0 s |
| main at `35f9bbfe`, which has both changes | 2.96 s | 9 | 6 | 13.0 s |

The first three rows were made with an earlier version of the simulator. What changed since does not touch the
sound path of still phones with one microphone.

All 16 were sent by the phone that had not opened the connection. In 7 of them the text arrived at once and only
the receipt was late. The last change fixed those.

The rest have a different cause. Two of them were traced on main, and one of the two again on the last branch. The
phone that opened the connection offers the other a turn every 20 seconds when nothing happens. The offer started
within 0.2 s of the other phone's text. Neither phone can hear the other until the playback delay has passed, so
both sounds are lost. The text is sent again after about 5 seconds, and the receipt can wait another 5.

## Moving phones with both changes

Added on 2026-12-25, in rooms not used for anything above. "Today" is main at f728b56f. "Following" is the quicker
echo-following receiver of [#331](https://github.com/dweekly/cyrinx/pull/331), switched on for the data sounds of
profiles 14 and 17 by a change of one line in `cyrinx_link.c` that is not on main. "And second attempt" adds the
[second attempt at the control sound](../CONTROL_BEARER.md#the-compact-frame-wire-format-version-2) of
[#351](https://github.com/dweekly/cyrinx/pull/351). One microphone, two texts between the cold start and the longer
messages. The number is how many of 40 conversations got as far as a confirmed message of that size, and the last two
columns are about the 10,800 bytes.

| Second phone | Receiver | 600 bytes | 2,000 bytes | 10,800 bytes | within 25 s | Slowest confirmed (s) |
|---|---|---:|---:|---:|---:|---:|
| still | Today | 40 | 40 | 40 | 38 | 28.5 |
| still | Following | 40 | 40 | 40 | 40 | 23.0 |
| one held | Today | 38 | 35 | 32 | 16 | 107.7 |
| one held | Following | 40 | 40 | 40 | 38 | 41.7 |
| both held | Today | 32 | 25 | 21 | 11 | 99.3 |
| both held | Following | 40 | 40 | 40 | 37 | 53.0 |
| moved 3 cm/s | Today | 28 | 24 | 21 | 14 | 75.2 |
| moved 3 cm/s | Following | 40 | 40 | 39 | 35 | 49.9 |
| moved 10 cm/s | Today | 17 | 17 | 14 | 1 | 105.7 |
| moved 10 cm/s | Following | 32 | 29 | 28 | 18 | 43.2 |
| moved 10 cm/s | Following and second attempt | 32 | 30 | 28 | 18 | 43.2 |

Rooms 200 to 239, and 240 to 279 for 10 cm/s. The following receiver alone brings the gain for long messages. At 10
cm/s, 11 of the 14 extra photos are in rooms where today's receiver never got as far as the photo. All pairs
connected with every receiver. With the second attempt 38 of 40 finished the first exchange of texts at 10 cm/s,
and 34 with either of the others: four rooms better and none worse, which can still be chance. Decoding takes no
time in these runs. On a phone the following receiver needs a second or more for a damaged sound, so the times are
the best case.

The rows name builds that exist nowhere else. `follow331` is #331 at 84260343 with `both ? 3u : 1u` in place of the 0
that `cyrinx_link.c` gives `cyrinx_internal_stream_rx_create_shapes` as `follow`. `both331` is that with #351 at
f62fa2c2 merged in. `bursts`, in the next section, has the C core of #351 and today's receiver for data sounds.

## Sudden loud sounds

Added on 2026-12-25. `--knocks 20` and `--knocks 7` play a sudden sound every 20 or 7 seconds on average, at random
moments. They are short fading bursts of noise, standing in for knocks, slams and shouts: 0.03 to 3 seconds long, half
of them under 0.3, starting 3 dB below to 23 dB above a data frame between 2 and 20 kHz, and dying away by 40 dB over
their length. So each is louder than a data frame for only about 0.16 seconds on average, and a real shout stays loud
for longer. Both phones hear it at once. Rooms 300 to 339, both phones still, 8 texts and 3 longer messages at
random moments, with today's receiver and the second attempt.

| Sudden sounds | Texts confirmed | Texts over 5 s | Slowest text (s) | 10.8 KB photo, median (s) | 9 in 10 within | Slowest |
|---|---:|---:|---:|---:|---:|---:|
| none | 320 of 320 | 1 | 15.8 | 20.7 | 20.7 | 26.1 |
| one in 20 s | 320 of 320 | 5 | 16.8 | 20.7 | 25.8 | 30.5 |
| one in 7 s | 320 of 320 | 12 | 16.1 | 21.2 | 34.5 | 53.0 |

Nothing was lost, because the link repeats what the noise covered, but that takes time: with a burst about every 7
seconds the photo took longer in 20 of 40 rooms and was faster in none. The loudness, lengths and rates are
guesses, not recordings. Steady loud noise is harder ([next section](#steady-noise)); music was not tried.

## Steady noise

Added on 2026-12-25. `--noise DB` sets how far each room's own kind of noise (white, pink, speech-like, clicks or a
fan) lies below a data frame of profile 14 at the other phone, between 2 and 20 kHz. Rooms 360 to 399, both phones
still, one microphone, 4 texts and 2 longer messages at random moments, on main with #351.

| Noise below the data frame | First exchange of texts | Texts confirmed | of them within 5 s | 600 bytes | 10,800 bytes sent | and confirmed |
|---|---:|---:|---:|---:|---:|---:|
| 10 dB | 39 of 40 | 153 of 160 | 146 | 38 of 40 | 38 | 38 of 40 |
| 7.5 dB | 38 of 40 | 152 of 160 | 146 | 36 of 40 | 36 | 30 of 40 |
| 5 dB | 38 of 40 | 152 of 160 | 140 | 24 of 40 | 24 | 22 of 40 |
| 2.5 dB | 34 of 40 | 136 of 160 | 125 | 14 of 40 | 14 | 13 of 40 |
| 0 dB | 31 of 40 | 124 of 160 | 107 | 13 of 40 | 13 | 8 of 40 |

A conversation ends at the first message that takes over 2 minutes, and what it never came to counts as failed. So
a photo often fails because the 600 bytes before it did. At 5 dB, 24 conversations got as far as the photo and 22
confirmed it, and all 152 texts that were sent were confirmed.

The kind of noise matters most, so these numbers hold for this mix of rooms only. At 5 dB the photo was confirmed
in 13 of 13 rooms with speech-like noise, 2 of 2 rooms with clicks, 6 of 12 rooms with white noise, 1 of 4 rooms
with pink noise and 0 of 9 rooms with a fan. Both rooms that failed at 10 dB had a fan, and so did seven that
worked. A fan's noise is strongest at the low end, where the control sound is, which may be why.

Profiles 11 and 12 were tried for the longer messages in 20 other rooms at 5 dB, and got no more photos through.

## Through measured speakers and microphones

Added on 2026-12-25. The phones above play and hear all pitches alike. `--devices mac-pixel` gives them the strength at each
pitch that was measured between a Mac and a Pixel 7a on 2026-06-11, averaged over 1 kHz: Mac to Pixel for the first
phone's sound, and Pixel to Mac for the second's
([how](simulated-rooms-2026-12-24.md#with-a-measured-speaker-and-microphone)). A data frame leaves as loud between
2 and 20 kHz as before, so the weak pitches come closer to the noise. (After the room it arrives within 0.4 dB of
that, and the noise is set from what arrives.) A phone's own sound in its own microphone stays as it was: only the
two measurements between the devices are used. Rooms 460 to 499, one microphone, 4 texts and 3 longer messages
at random moments, main with #369. The numbers are confirmed messages of 40, and the last column is about the
photo.

| Phones | Pitches | 600 bytes | 2,000 bytes | 10,800 bytes | within 25 s |
|---|---|---:|---:|---:|---:|
| both still | all pitches alike | 40 | 40 | 40 | 40 |
| both still | measured | 40 | 40 | 38 | 34 |
| one held | all pitches alike | 34 | 33 | 30 | 18 |
| one held | measured | 33 | 31 | 27 | 18 |

All 160 texts were confirmed in each of the four rows. With both phones still, four photos took more than 3 seconds
longer and two were never confirmed. All six were among the ten rooms with noise less than 15 dB below the data
frame. Shorter messages also slowed in two quieter rooms (noise 18 and 20 dB below). With one phone held, four
photos were lost and one was gained; the photo was tried in 33 rooms without the measured pitches and 31 with them.
Differences of 40 to 38 and 30 to 27 can be chance.

The way back seems to suffer more. With both phones still, 15 of the 66 longer messages sent through the Pixel to
Mac measurement were lost or took more than 3 seconds longer, against 3 of 54 the other way. With one held it was
18 of 59 against 5 of 38. That fits the measurement, where Pixel to Mac is weaker at the high pitches the data
sound uses. It is a lead, not proof: the noise is not shared evenly between the two directions.

One pair on one desk was measured, and with it some of that desk.

## Limits

- 40 rooms from ranges we chose. With 40 conversations, a difference of a few between rows can be chance.
- Rooms 0 to 39 were also used to find these faults, so a change should be judged on others.
- A held phone hears its own sound through a room that stands still.
- Decoding times are good to about 0.04 s.
- The held movement was fitted to recordings of up to 2 seconds. Over minutes it is a guess.
- Except in the table with decoding times, decoding takes no time. On a phone it does, and it adds to every wait.
- No speaker distortion, no audio processing by the phone, and only one measured pair of devices. The noise
  does not pass through the measured microphone, which would also weaken it at some pitches, so `--devices` may
  overstate the harm. The background noise
  does not change during a conversation, except for the sudden sounds above. Those have no echo, and the loudest are
  cut off at the microphone's limit as they start.
