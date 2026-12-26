# What is left before Cyrinx 3.0

## In plain English

The test version `3.0.0-beta.1` can be tried now; [its notes](releases/v3.0.0-beta.1.md) say what it does, what was
measured and what is not known. The full 3.0 promises more: that messages by sound work in two rooms, with an iPhone
among the devices. This page holds that promise, word for word, and what must still be shown before anyone makes it.
When every line is true, the notes of 3.0.0 are written from those of the last test version.

## The claim we want to make

> With no network and no pairing, two idle devices find each other over sound
> and exchange a short message each way, each with a receipt, within *T*
> seconds, in *X* of *Y* attempts. Devices, placements, volumes and both rooms
> are named, and every attempt is counted, including the failures.

The devices, an iPhone among them, the placements, *Y* and the time limit *T* are fixed and written down before the
first attempt; only *X* comes from the result. Numbers from earlier builds, the test version
included, must not be quoted as 3.0 results.

## What is left before release

| Item | State on 2026-12-26 |
|---|---|
| The messaging library, the chat apps and the test tools listen for both a computer's and a phone's sounds by default | DONE. Tried with two phones. Two Macs: simulated only |
| The short control sound and quick turns are the default | DONE. Real sound between two phones only |
| A Mac exchanging messages with a phone, with the present sounds | OPEN. The bench Mac needs a permission that someone must grant at its screen |
| iPhone: cold starts with a Mac and with an Android phone, both ways | OPEN. Not yet tested. Needs someone at the bench, from January 4, 2027 |
| Cold starts in a second room | OPEN. Not yet tested. Needs someone to carry the devices, from January 4, 2027 |
| `SoundMessenger` itself with real sound | DONE between two phones, with a development build. A Mac or an iPhone: OPEN |
| Cold starts of the 3.0.0 build on the first bench | OPEN. Again for the final build, whatever the test version showed |
| A test version, `3.0.0-beta.1` | David's decision of 2026-12-26: publish it now, without the iPhone and the second room, and say so |
| Version number, tag and files of 3.0.0 | OPEN. David's decision |

The scoring rules stay those of the [December 2 study](research/cold-start-matrix-2026-12-02.md): the method is
committed before the first attempt. An attempt is 60 s of silence and then a cold start, timed from the start of the
second device. It passes if both messages arrive byte for byte and both senders get their confirmation in time. All
planned attempts are counted, with the stage at which each failure happened.
