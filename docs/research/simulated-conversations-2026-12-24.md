# Whole conversations in simulated rooms: from pressing send to confirmed, 2026-12-24

**Every number here is SIMULATED (`simulated:synthetic`) unless it is marked "garage".**

## In plain English

Two copies of the real link code held conversations through made-up rooms with echoes, noise and
slightly different clocks. One phone lay still. The other lay still too, was held the way people were
measured to hold a phone, or was moved faster. We timed what a person would notice: from pressing send to
seeing the message confirmed.

- **Short texts are quick, also from a held phone.** About 3 seconds, in all 40 rooms.
- **Photos are the weak spot.** With both phones still, a 10.8 KB photo took 21 to 28 seconds and always
  arrived. With one phone held, 13 of 40 conversations did not get through the photo.
- **Shorter data sounds help a held phone, and cost time when nothing moves.** With the 1.4-second sound of
  PR #312, 9 of 40 failed, but the photo took 34 to 37 seconds.
- **A second microphone helps more**: 6 of 40 failed with today's sound, 1 of 40 with the shorter one.
- **A receiver that follows moving echoes solves it here.** The library already has one, switched off because
  it takes more computing. With it, every photo from a held phone arrived, 39 of 40 of them in 21 to 23 seconds,
  as fast as with both phones still. That holds as long as a phone decodes each sound in under 2 seconds. Nobody
  has timed it on a phone in a conversation yet.
- **Some slow texts have nothing to do with the room.** When both phones speak at the same moment, or one while
  the other is still being heard, a text took 5 to 13 seconds: 16 of 480 texts sent at random moments, with both
  phones still. Fixes under way bring that to 9.
- **Waving a phone about breaks it.** At 10 cm/s, 10 of 40 pairs never finished their first exchange.

A failure here is a reason to look closer. A success is not evidence about a real room.

## Does it agree with real phones?

The garage trials of the same day used two still phones in one quiet room.

| | Garage, median | Simulated, still, median of 40 rooms |
|---|---:|---:|
| A text, sent by the phone that opened the connection | 3.0 s | 3.0 s |
| A text, sent by the other phone | 2.7 s | 2.5 s |
| Cold start to a text each way with both receipts | 12.6 s | 11.1 s |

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
- Only the second phone moves, along one path for the whole conversation.
- After the cold start come 8 texts of 40 bytes in turns, 3 seconds after each receipt, then 600, 2,000 and
  10,800 bytes, each from either phone.
- A message is given 2 minutes. If it fails, the conversation ends, and the messages after it count as failed.
  The counts for the longer messages therefore include failures of the shorter ones before them.
- An application sends again when a message ends without a receipt.

The core is `d499e76a` with PR #313 for today's sound, and the same with PR #312 for the shorter one.

## Results

Confirmed within 2 minutes, of 40 conversations (texts: of 320):

| Second phone | Cold start | Texts | 600 bytes | 2,000 bytes | 10,800 bytes |
|---|---:|---:|---:|---:|---:|
| Still, today's sound | 40 | 320 | 40 | 40 | 40 |
| Still, shorter sound | 40 | 320 | 40 | 40 | 40 |
| Held, today's sound | 40 | 320 | 31 | 29 | 27 |
| Held, shorter sound | 40 | 320 | 35 | 32 | 31 |
| Held, two microphones, today's sound | 40 | 320 | 38 | 38 | 34 |
| Held, two microphones, shorter sound | 40 | 320 | 40 | 40 | 39 |
| Moved at 3 cm/s, today's sound | 40 | 320 | 31 | 27 | 24 |
| Moved at 3 cm/s, shorter sound | 40 | 320 | 33 | 27 | 23 |
| Moved at 10 cm/s, today's sound | 30 | 226 | 14 | 13 | 12 |
| Moved at 10 cm/s, shorter sound | 30 | 226 | 14 | 13 | 10 |

Seconds from send to receipt with both phones still, median, by the phone that opened the connection / the other:

| | 40 bytes | 600 bytes | 2,000 bytes | 10,800 bytes |
|---|---:|---:|---:|---:|
| Today's sound | 3.0 / 2.5 | 7.6 / 10.2 | 7.5 / 10.1 | 20.8 / 23.1 |
| Shorter sound | 3.0 / 2.5 | 4.8 / 7.3 | 8.0 / 10.3 | 34.4 / 36.7 |

The slowest cold start with both phones still took 39 s. The full tables, with the slowest tenth, the slowest and
the rooms that failed, come from `conversation.py table` on the `conversation-*.jsonl.gz` rows in
[`scratch/sim/results/`](../../scratch/sim/results/).

**What happens when a photo stalls.** The link keeps sending the same 4.2-second sound. In one room, 20 of them
brought 3 blocks. The receiver gives up 60 s after the last new block, the sender is told "remote refused",
and an application that sends again starts from nothing.

## Following the echoes

The echo-following receiver (`CYRINX_RECEIVER_ECHO_FOLLOWING_EXPERIMENTAL`, PR #285) is in the library but no
profile uses it. Here every desk profile did, on `d499e76a` with PR #313 and PR #312, sending profile 14. The
control is the same code with the receivers unchanged. Neither run sent the 8 texts between the cold start and
the longer messages. Confirmed within 2 minutes, of 40:

| Second phone | Receiver | 600 bytes | 2,000 bytes | 10,800 bytes | Photo within 25 s |
|---|---|---:|---:|---:|---:|
| Held | today's | 33 | 29 | 27 | 18 |
| Held | echo-following | 40 | 40 | 40 | 39 |
| Moved at 3 cm/s | today's | 29 | 28 | 24 | 15 |
| Moved at 3 cm/s | echo-following | 40 | 40 | 40 | 37 |

The slowest photos took 58 s held (room 36) and 113 s at 3 cm/s (room 18). No message arrived wrong. With profile 17
and the echo-following receiver all 40 held photos arrived too, but took 34 to 37 s, and one 66 s. At 3 cm/s all 39
that ran arrived. The 40th, room 18, was stopped after 18 minutes of processor time.

**What it costs.** One frame took 0.06 to 0.09 s of processor time in the cloud container when the ordinary
decode succeeded, the same as today, because the echoes are followed only when blocks are missing. Rescuing a held
frame took 0.6 to 1.0 s. A frame it could not rescue took 3.7 s. These are single timings of six frames on a busy
machine. In that room 18, the conversation took more processor time than it lasted, so the receiver needs to
give up sooner before it is switched on.

**How slow may a phone be?** Rooms 0 to 19, held, with every data frame made to take the same time to decode. The
link gets no service meanwhile, and goes on recording:

| Seconds to decode a frame | Photo confirmed | Median, opener / other |
|---:|---:|---:|
| 0 | 20 of 20 | 20.8 / 23.1 s |
| 1 | 20 of 20 | 20.9 / 23.4 s |
| 1.5 | 20 of 20 | 21.4 / 23.9 s |
| 2 | 20 of 20 | 59.5 / 62.0 s |
| 3 | 20 of 20 | 63.5 / 66.3 s |
| 4 | 20 of 20 | 67.8 / 70.6 s |

At 2 seconds the receivers' input buffers, which hold two seconds, lose sound in every conversation, and frames
have to be sent again. This is harsher than a real phone, where only the frames that need rescuing are slow.

## Two phones speaking at once

The first run sent every text exactly 3 seconds after the last receipt, and so hardly met this. With the pause drawn
between 0.5 and 20 seconds and both phones still, 480 texts:

| | Mean | Over 5 s | Over 10 s | Slowest |
|---|---:|---:|---:|---:|
| main at `9c0d622a` | 3.03 s | 16 | 9 | 13.4 s |
| with an unanswered turn taken back sooner (`cd870bcd`) | 3.00 s | 16 | 6 | 13.0 s |
| and nothing prepared while the other is being heard (`ab547d43`) | 2.96 s | 9 | 6 | 13.0 s |

All 16 were sent by the phone that had not opened the connection. In 7 of them the text arrived at once and only
the receipt was late. The last change fixed those.

The rest have a different cause. Two of them were traced on main, and one of the two again on the last branch. The
phone that opened the connection offers the other a turn every 20 seconds when nothing happens. The offer started
within 0.2 s of the other phone's text. Neither phone can hear the other until the playback delay has passed, so
both sounds are lost. The text is sent again after about 5 seconds, and the receipt can wait another 5.

## Limits

- 40 rooms from ranges we chose. With 40 conversations, a difference of a few between rows can be chance.
- The held movement was fitted to recordings of up to 2 seconds. Over minutes it is a guess.
- Only one phone moves. A phone's own sound comes back through a still room.
- Except in the table above, decoding takes no time. On a phone it does, and it adds to every wait.
- No speaker distortion or measured speaker response, no audio processing by the phone, and noise that does
  not change during a conversation.
