# Cyrinx 3.0: draft release notes and what is left

**Draft. Nothing here is released.** Lines marked OPEN are not true yet. This
file becomes `docs/releases/v3.0.0.md` when every line in it is true.

## In plain English

Cyrinx 2.0 showed how fast sound can carry data from one laptop to one phone.
Cyrinx 3.0 is about something more basic: two devices that have been sitting
idle find each other by sound alone, connect, and each sends the other a short
message, and each is told whether its message arrived.

It is a **developer preview**. It is for people who want to build on it or test
it, not for shipping in a product. It works slowly, it has been tried in one
room, and its interfaces will change.

## The claim we want to make

> With no network and no pairing, two idle devices find each other over sound
> and exchange a short message each way, each with a receipt, within *T*
> seconds, in *X* of *Y* attempts. Devices, placements, volumes and both rooms
> are named, and every attempt is counted, including the failures.

*T*, *X* and *Y* come from the measurements below and are filled in last.

## What has been measured

One desk, one evening (2026-12-02), a MacBook Pro, a Pixel 7a and a Moto G,
running the code then on `main`. An attempt passes if both messages and both
receipts arrive within 90 seconds
([method, every attempt and limits](https://github.com/dweekly/cyrinx/pull/268)).

| Pair | Volume as found | About half volume |
|---|---:|---:|
| Mac with Pixel | 5 of 5 | 1 of 5 |
| Mac with Moto | 5 of 5 | 4 of 5 |
| Pixel with Moto (both set by hand to the same format) | 4 of 5 | 4 of 5 |

That is 23 of 30. The median receipt took about 70 seconds. The volume as found
was near or at maximum on every device.

These numbers describe that build. The changes below alter the signal and the
timing, so **the release build needs its own run**, and these must not be quoted
as 3.0 results.

## What is new since 2.0

On `main` now, all of it experimental:

- **The live link**: one C object that finds a peer, connects, takes turns and
  exchanges messages, on macOS and Android ([LIVE_LINK.md](LIVE_LINK.md)).
- **Truthful outcomes**: a sender reports a receipt, or "unconfirmed" when it
  cannot know, and "failed" only when loss is proven
  ([SESSION_MESSAGES.md](SESSION_MESSAGES.md)).
- **Repair**: the receiver says which pieces it holds and only the missing ones
  are sent again. Shown in simulation.
- **Desk settings**: signals with long guards that survive desk echoes, where
  2.0's fast settings recovered nothing ([DESK_PROFILES.md](DESK_PROFILES.md)).
- **Streaming receiver and transmitter** in portable C, for live audio of any
  chunk size ([STREAM_RX.md](STREAM_RX.md), [STREAM_TX.md](STREAM_TX.md)).
- **A control bearer** for short messages ([CONTROL_BEARER.md](CONTROL_BEARER.md)),
  active measurements ([MEASUREMENTS.md](MEASUREMENTS.md)) and diagnostic bundles
  ([DIAGNOSTICS.md](DIAGNOSTICS.md)).

## What is left before release

| Item | Why it matters | State on 2026-12-24 |
|---|---|---|
| Phones reach phones by default ([#230](https://github.com/dweekly/cyrinx/issues/230)) | Two phones on their defaults listen for a sound neither makes | OPEN. Each device will listen for both formats and send as it does today |
| Short control frame ([#272](https://github.com/dweekly/cyrinx/pull/272)) | Most of the 70 seconds is 4-second control bursts. In simulation the exchange falls from about 69 s to about 30 s | OPEN. Written; needs review and a trial through air before it is the default |
| iPhone audio ([#249](https://github.com/dweekly/cyrinx/pull/249), [#250](https://github.com/dweekly/cyrinx/pull/250), [#251](https://github.com/dweekly/cyrinx/pull/251)) | iPhone is part of the claim | OPEN. Written; never run on an iPhone |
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
- Moving devices are not supported. In simulation, one strong echo whose length
  changes by 3 mm per second is enough to lose frames
  ([#264](https://github.com/dweekly/cyrinx/pull/264)).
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

The 2.0 result (65.875 kbps, one laptop to one phone, close range, decoded on
the laptop) stands as published and is not a 3.0 result. The live link is far
slower: its desk settings carry 2,710 bytes/s from a Mac and 667 bytes/s from a
phone while a frame is playing, before turns and receipts.
