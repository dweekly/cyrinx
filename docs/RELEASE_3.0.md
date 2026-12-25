# Cyrinx 3.0: draft release notes and what is left

**Draft. Nothing here is released.** Lines marked OPEN are not true yet. This
file becomes `docs/releases/v3.0.0.md` when every line in it is true.

## In plain English

Cyrinx 2.0 showed how fast sound can carry data from one laptop to one phone.
Cyrinx 3.0 is about something more basic: two idle devices find each other by
sound alone and connect. Each sends the other a short message
and learns if it was confirmed.

It is a **developer preview**. It is for people who want to build on it or test
it, not for shipping in a product. It is slow, it has been tried in one
room, and its interfaces will change. The iPhone code has never run on an
iPhone.

## The claim we want to make

> With no network and no pairing, two idle devices find each other over sound
> and exchange a short message each way, each with a receipt, within *T*
> seconds, in *X* of *Y* attempts. Devices, placements, volumes and both rooms
> are named, and every attempt is counted, including the failures.

*T*, *X* and *Y* come from the measurements below and are filled in last.

## What has been measured

A **cold start** below means that both devices have been silent, are then started,
and know nothing of each other. A **receipt** is the other device's reply that
the whole message arrived.

One desk, one evening (2026-12-02), a MacBook Pro, a Pixel 7a and a Moto G,
running the code then on `main`. An attempt passes if both messages and both
receipts arrive within 90 seconds of the second device's start
([method, every attempt and limits](research/cold-start-matrix-2026-12-02.md)).

| Pair | Volume as found | About half volume |
|---|---:|---:|
| Mac with Pixel | 5 of 5 | 1 of 5 |
| Mac with Moto | 5 of 5 | 4 of 5 |
| Pixel with Moto (both set by hand to the same format) | 4 of 5 | 4 of 5 |

That is 23 of 30. The median receipt took about 70 seconds. The volume as found
was near or at maximum on every device.

Those 30 are the planned series. Outside it, that evening: a repeat of the
series was cut short after three passes, with a fourth attempt under way, and 20
attempts using tones for the short control messages all failed. The tones are not
part of the claim.

On 2026-12-24 the two phones ran again on the same bench, at full volume. On
the defaults of that time, with longer sounds, 7 of 8 cold starts passed. In the eighth both messages
arrived, but the second receipt took 141 seconds.

Later that day, with a newer build, came a comparison of two settings. With the
shorter sounds of [#297](https://github.com/dweekly/cyrinx/pull/297), which
are on `main` and are the default since [#310](https://github.com/dweekly/cyrinx/pull/310), every attempt passed. So did every
attempt with the longer sounds that were the default then:

| Median (range), seconds | Shorter sounds, 12 starts | Longer sounds, 6 starts |
|---|---:|---:|
| Both messages confirmed, from the second phone's start | 19.0 (12.2 to 51.0) | 57.5 (53.2 to 63.6) |
| One 40-byte message, from send to receipt | 5.3 (4.4 to 6.3) | 26.2 (18.9 to 37.8) |

The three slowest starts were those in which both phones called at the same
moment. Their logs show that this was chance: each phone called when its own
random wait ended. The phones did not move, and the garage was quiet.

A third build that day added [#301](https://github.com/dweekly/cyrinx/pull/301)
and [#304](https://github.com/dweekly/cyrinx/pull/304). In three conversations of
12 texts of 40 bytes each, one text every few seconds, all 36 texts got their
receipt on the first try. The median from send to receipt was 3.0 s for the phone
that opened the connection and 2.7 s for the other. The one earlier conversation
with the same pause took 6.2 s and 13.8 s (medians of five texts each). It ran
earlier in the day, not alternated with these. All 13 cold starts tried with
#301 (7) or with both (6) passed; the medians to both receipts were 14.0 s and 12.6 s.

At about half volume, on the build with both, 12 of 12 cold starts passed: 12.4 s to
both receipts with the short sounds and 57.8 s with the longer sounds (medians, 6
starts each). The signal was still about 30 dB over the noise, so this does not show
where either begins to fail. Every attempt of the day is in the
[study](research/garage-short-sounds-2026-12-24.md).

These numbers describe those builds. The changes still open alter the signal and
the timing, so **the release build needs its own run**, and these must not be
quoted as 3.0 results.

## What is new since 2.0

On `main` now, all of it experimental:

- **The live link**: one C object that finds another device, connects, takes turns and
  exchanges messages, on macOS and Android ([LIVE_LINK.md](LIVE_LINK.md)).
- **Truthful outcomes**: a sender reports a receipt, or "unconfirmed" when it
  cannot know, and "failed" only when loss is proven
  ([SESSION_MESSAGES.md](SESSION_MESSAGES.md)).
- **Sending again only what was lost**: the receiver says which pieces it holds and only the missing ones
  are sent again. Shown in simulation.
- **Desk settings**: signals with pauses long enough for desk echoes to fade, where
  2.0's fast settings recovered nothing ([DESK_PROFILES.md](DESK_PROFILES.md)).
- **Streaming receiver and transmitter** in portable C, for live audio of any
  chunk size ([STREAM_RX.md](STREAM_RX.md), [STREAM_TX.md](STREAM_TX.md)).
- **Short control sounds** that carry answers and changes of turn ([CONTROL_BEARER.md](CONTROL_BEARER.md)),
  active measurements ([MEASUREMENTS.md](MEASUREMENTS.md)) and files to attach
  to a bug report
  ([DIAGNOSTICS.md](DIAGNOSTICS.md)).

## What is left before release

| Item | Why it matters | State on 2026-12-24, 23:20 UTC |
|---|---|---|
| Two phones, or two Macs, connect by default ([#277](https://github.com/dweekly/cyrinx/pull/277)) | Each used to listen for a sound the other never makes | DONE. Every device listens for both formats. Tried with two phones; two Macs not yet |
| Shorter waits while connecting ([#289](https://github.com/dweekly/cyrinx/pull/289)) and shorter sound queues on Android ([#293](https://github.com/dweekly/cyrinx/pull/293)) | Less silence between sounds | DONE |
| Short control sound and short texts ([#297](https://github.com/dweekly/cyrinx/pull/297)) | Send to receipt in about 5 s instead of 26 between two phones | DONE. The default in the library and the apps since [#310](https://github.com/dweekly/cyrinx/pull/310). A device on an older build and one on a newer do not hear each other |
| Speak as soon as it is quiet ([#301](https://github.com/dweekly/cyrinx/pull/301)); receipt, text and turn in one sound ([#304](https://github.com/dweekly/cyrinx/pull/304)) | Before, the device that answered the call waited about 14 s for its receipt, the other about 6 s | DONE. About 3 s for either phone, on one bench at full volume |
| The second phone's first text goes with its first receipt ([#313](https://github.com/dweekly/cyrinx/pull/313)) | It used to wait a whole turn | DONE. Simulated only: both receipts 11.3 s after a cold start instead of 14.9 |
| No waiting for a long sound that was never there ([#317](https://github.com/dweekly/cyrinx/pull/317), [#319](https://github.com/dweekly/cyrinx/pull/319)) | A phone could take the end of its own sound for a long one and stay silent 3.5 s | DONE. Shown by replaying the recording in which it happened |
| Shorter silences after a lost sound ([#325](https://github.com/dweekly/cyrinx/pull/325)), listening to the end of a sound before answering ([#328](https://github.com/dweekly/cyrinx/pull/328)) | One sound lost could cost more than ten seconds | DONE. Simulated only: with one sound in ten lost, a text is confirmed after about 6 s on average instead of 9 |
| Input buffer of three seconds ([#335](https://github.com/dweekly/cyrinx/pull/335)); a sound's own echo no longer delays the next ([#337](https://github.com/dweekly/cyrinx/pull/337)) | On a real phone a busy moment lost sound, and an echo held the channel | DONE |
| Answer sooner after a receipt ([#342](https://github.com/dweekly/cyrinx/pull/342)) | The second device waited for a turn it could have had | DONE. Simulated: 700 bytes sent right after a receipt are confirmed after 4.3 s instead of 9.0 |
| A 1.4-second data sound for a few sentences ([#344](https://github.com/dweekly/cyrinx/pull/344)) | 700 bytes took a 4.2-second sound | DONE. Two still phones in the garage: 300 or 700 bytes confirmed 4.9 s after sending from the phone that opened the connection and 7.2 s from the other, without a repeat |
| The second device sends a longer message at once on a quiet channel ([#350](https://github.com/dweekly/cyrinx/pull/350)) | It first asked for a turn, 2.4 s of every longer message | DONE. Simulated: 700 bytes confirmed after 3.4 s instead of 6.0 on a quiet channel. Real phones: being measured |
| iPhone audio ([#251](https://github.com/dweekly/cyrinx/pull/251)) | iPhone is part of the claim | OPEN. The code is on `main` and has never run on an iPhone |
| Cold starts with an iPhone, both ways | the claim | OPEN. Needs someone at the bench, from January 4, 2027 |
| Cold starts in a second room | the claim | OPEN. Needs someone to carry the devices, from January 4, 2027 |
| Cold starts of the release build on the first desk | the changes above alter the signal | OPEN |
| Version, tag, artifacts | | OPEN. David's decision |

The scoring rules stay those of the December 2 study: the method is committed
before the first attempt, an attempt is 60 s of silence and then a cold start,
and all planned attempts are counted, with the stage at which each failure
happened.

## Known limits to state in the release

- Two rooms are two rooms. Nothing predicts a third.
- Volumes matter: at about half volume one pair mostly failed in the December
  study.
- Moving devices are not supported, and none has been tried. In 100 simulated
  random rooms the phones' data sound arrived whole 96 times with still devices,
  and 46 times with the receiving phone moving as people move a phone they hold
  ([study](research/simulated-rooms-2026-12-24.md)).
- Two Macs together have not been tried.
- In one rare case a connection that could have recovered is ended: when the
  replies to 127 turns in a row are lost although other sound still gets
  through. By calculation that takes about an hour; a delivered message then
  waiting for its receipt is reported "unconfirmed" ([SESSION_ENGINE.md](SESSION_ENGINE.md)).
- The sound is audible.
- No encryption or authentication: anyone in earshot can listen, and a peer's
  identity is not verified.
- Interfaces and the signal format may change without compatibility.

## What 3.0 does not change

The 2.0 result (65.875 kbps, one laptop to one phone lying on it, decoded
afterwards on the laptop) stands as published and is not a 3.0 result. The live link is far
slower: its desk settings carry 2,710 bytes/s from a Mac and 667 bytes/s from a
phone while a burst of sound is playing, before turns and receipts.
