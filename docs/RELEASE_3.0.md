# Cyrinx 3.0: draft release notes and what is left

**Draft. Nothing here is released.** This describes `main` on 2026-12-25. Lines marked OPEN are not true
yet. When every line is true, the last two sections come out, the links are adjusted, and the rest becomes
`docs/releases/v3.0.0.md`.

## In plain English

Cyrinx 2.0 showed how fast sound can carry data from one laptop to one phone, which recorded it for the laptop
to decode afterwards. Cyrinx 3.0 is about conversation: two devices that know nothing of each other find each
other by sound alone, connect, and send messages both ways. The sender learns whether the other device
confirmed each one.

It is a **developer preview**, for people who want to try it or build on it. It is not ready for a product:

- With real sound, it has been tried between two Android phones in one garage: the app library
  `SoundMessenger` in 14 runs, the chat app in 14, and the parts below them. On a Mac the library has run in
  simulation only.
- **On an iPhone and in a second room it is not yet tested.**
- People hear it, anyone nearby can receive it, and nothing proves who sent it.
- Its interfaces and its sounds can still change.

## What you get

- **A library for apps.** `SoundMessenger`, in Swift and Kotlin, finds a nearby device, connects and sends bytes.
  You choose no signal formats and write no audio code. On a Mac it asks for the microphone; on Android your app
  must ask for `RECORD_AUDIO` first ([how to use it](MESSAGING.md), [step by step](ADD_TO_YOUR_APP.md)).
- **One clear ending for each message it accepts**: delivered, not delivered, unconfirmed or cancelled.
  "Delivered" means that the other device reported accepting all of it. Its app may not have read it, and a
  confirmation can be forged.
- **A chat app to try**, for Mac, iPhone and Android, with text, contact cards and small pictures
  ([how to run it](../Apps/Chat/LIVE.md)). The iPhone one has exchanged messages only in Apple's simulator, over a
  silent connection.
- **The live link**, in portable C, for programs that supply their own sound input and output
  ([docs](LIVE_LINK.md)). The two devices take turns. A text of up to 238 bytes takes one sound of about a second.
  Of a longer message, only the parts not confirmed are sent again.
- **Sounds for devices a little apart.** The fast settings of 2.0 were made for a phone lying on a laptop. New
  ones give echoes more time to die down before the receiver reads the next part ([docs](DESK_PROFILES.md)).
- **Tools for bug reports**: a recorder, a file format and an export to JSON. A program has to fill the recorder
  itself, because the live link does not do it yet. Read a file before you share it ([docs](DIAGNOSTICS.md)).

| On | What has been tried with real sound |
|---|---|
| Android 9 or newer | `SoundMessenger`, the live link and the chat app, on a Pixel 7a and a Moto G. You build the libraries from this repository; there is no package to download |
| Mac, macOS 13 or newer | The live link with a phone, on 2026-12-02, with an older and slower control sound. No Mac has exchanged messages using the present one. Two Macs together: simulated only |
| iPhone, iOS 17 or newer | **Not yet tested.** The code for playing, recording and messages is there and has never run on an iPhone. `SoundMessenger` refuses to start there |

## If you already use Cyrinx

**From 2.0: your code should keep building.** No public declaration of 2.0 has been removed or changed, in
Swift or in C. All its package products are still there, beside new ones such as `CyrinxMessaging`, and it still
needs macOS 13 or iOS 17. This comes from comparing the sources of `v2.0.0` and `main`, not from building an app.

**2.0's fast codec (`BulkPHY`, `cyrinx_bulk.h`) and today's read each other.** For all five 2.0 settings and one
smaller one, both versions produced exactly the same samples, and each read the other's frame whole. That
was a check on a computer, without real sound.

**The older transport (`CyrinxSession`, `cyrinx.h`) is still there** and can't exchange messages with the new live
link or `SoundMessenger`.

**Development builds are different: old and new ones can't hear or can't connect to each other.** If you built
the live link or the chat app from `main` before 2026-12-25, rebuild both ends from the same version. The default
sound for greetings and receipts changed on 2026-12-24 ([#310](https://github.com/dweekly/cyrinx/pull/310)). The
next day devices began to tell each other, while connecting, whether they read a new short data sound
([#344](https://github.com/dweekly/cyrinx/pull/344)), which older builds don't understand. Future versions may break
this again.

Some 2.0 calls behave differently:

- `AcousticCalibration.calculateTHD` returns NaN, not 0, when it cannot measure the distortion.
- `VDSPPHY.demodulateOFDM` throws when you give an expected length and nothing of that length was decoded.
- The fast codec can start reading at an earlier arrival when an echo is stronger than the direct sound. This changes
  the result for some existing recordings.
- `cyrinx_send_stream` with the largest retry limit gives up after 256 attempts for each piece; it used to try for
  ever.
- In the older transport, each session answers a greeting on its own, where one used to silence the others for a
  second, and channel reports stop at their limits instead of wrapping round.
- Two of the old tone codecs, `basic` and `dtmf`, read back their own messages, tested with generated sound. In 2.0
  the first lost every message that was not empty; the second missed 14 of 40 and got one wrong.
- When memory runs out, the fast codec says so. It used to crash, or to report a clean frame as damaged.

One old trap remains: with the five 2.0 settings, a frame that is mostly zeros can be unreadable even without any
noise. Fill unused space with varied bytes, and check `isComplete` before you use a result
([details](BATCH_PHY.md#payload-size-and-content)).

## How fast it is

Times below run from sending until the sender has the other device's confirmation. That is what a person waits
for, and it is far slower than the sound itself.

### Measured with real sound

**The app library.** On 2026-12-25 an app built from the [guide](ADD_TO_YOUR_APP.md) ran on a Pixel 7a and a Moto G
that lay in one garage, at full volume. The distance and the noise were not recorded. All 14 runs were good: every
message arrived once, unchanged, and was confirmed ([every run](research/message-library-garage-2026-12-25.md)).

| Lowest to highest, in seconds | From the Pixel | From the Moto |
|---|---:|---:|
| Swapping two cards, from the second tap until both were confirmed, 6 runs | 8.1 to 16.7 for the pair | |
| 40 bytes, 3 runs each | 2.6 to 3.0 | 2.9 to 3.0 |
| 700 bytes, 3 runs each | 4.0 to 4.9 | 4.8 to 4.9 |
| 5,000 bytes, 3 runs each | 13.1 to 26.9 | 7.9 to 8.0 |
| 20,000 bytes, 1 run each | 47.3 | 11.7 |

The two slowest messages of 5,000 bytes came when the Moto had connected first. The cause is being looked into.
Fourteen runs in one place can't show a failure that happens once in twenty.

**The parts below it**, with more messages. The same two phones lay still in a garage at full volume that day
([study](research/garage-quick-turns-2026-12-25.md)). A test program ran the live link, not `SoundMessenger`, and
both phones were set by hand to listen for one format. There were two development builds. The later one lets the
second phone send longer messages at once. Neither is the release build, and neither had the denser phone sound
described below. Nothing else was being sent:

| Median (range), in seconds | The phone that opened the connection | The other phone |
|---|---:|---:|
| 40 bytes | 3.0 (2.9 to 3.0), 18 messages, earlier build | 2.6 (2.6 to 2.7), 18 messages, earlier build |
| 700 bytes | 4.9 (4.9 to 4.9), 4 messages, later build | 4.0 (4.0 to 5.5), 8 messages, later build |
| 5,000 bytes, about 3 kbps | 12.1 (12.1 to 12.7), 4 messages, earlier build | 11.3 (11.2 to 12.4), 4 messages, later build |

- **Reliability there:** all 176 messages of the trial were confirmed, none sent twice. With so few of each kind,
  a failure that happens once in twenty tries could have been missed.
- **From nothing to a confirmed text each way:** 10.5 s in the middle of 6 starts made to measure this (8.8 to
  12.7), from when the second app started, with the earlier build. Starts can take longer: on the day before, with a
  build older still, the slowest of 12 took 51 s, because both phones had greeted at the same moment.
- **With another message still waiting for its confirmation**, 300 or 700 bytes took 4.7 to 10.6 s, with the earlier
  build.
- **The Android chat app**, between the same two phones in one garage, as of December 25: every message of each trial was
  confirmed. In the newest, 48 of 48 in 16 runs, texts took 2.9 to 3.1 s until confirmed; in the three before it one
  was late in 5 of 30 runs, at about 5.3 s. That build had all but two late corrections to 3.0, which were tested in
  simulation only. A picture of 5,078 bytes took 6.7 to 7.1 s with it, 6.8 to 9.5 s in 22 runs with builds from
  earlier that day, and before those 12.6 to 14.8. Pictures of 8,461 bytes took 6.8 to 11.9 s and of 21,318
  bytes 17.5 to 17.7 s, four runs each, with code a little older.
  These include the app's own check of the picture. This is one pair of phones in one place; a held or moving phone is
  slower and has only been simulated. Distance and noise were not recorded
  ([every trial](../Apps/Chat/LIVE.md#two-phones-in-a-garage-2026-12-25)).

**With a Mac**, on one desk on 2026-12-02, a text each way with a phone was confirmed within 90 seconds in 15 of 20
starts: 10 of 10 at the volume as found, near full, and 5 of 10 at about half
([study](research/cold-start-matrix-2026-12-02.md)). At the volume as found, half the confirmations had come after
about 70 s. That used control sounds of about four seconds. Control messages sent as rows of tones failed in all 20
tries that evening. No Mac has exchanged messages with today's short sound.

**Against other software**, with single sounds recorded between the same two phones and decoded afterwards
([study](research/side-by-side-garage-2026-12-25.md)): Cyrinx's 16- and 140-byte messages were all read when played
alone. With speech or music mixed in, its 16-byte sound was read most often, though each program met different
passages. After strong compression ggwave does better. Cyrinx's 5,376-byte frame arrived whole in only 14 of 32 tries
over four volumes.

### Simulated only

These come from computer models of rooms. They show where to look, not what a real room will do.

- **A phone in the hand**, in simulated rooms with a build of 2026-12-24 and one microphone
  ([study](research/simulated-conversations-2026-12-24.md)): all short texts were confirmed, in about 3 s. A
  photo of 10,800 bytes got across in 27 of 40 conversations with one phone held and 20 of 40 with both, against
  40 of 40 with both still. Most of the others had already stopped at a message of 600 or 2,000 bytes.
- **The same trouble, after a later change** that follows moving echoes when a long sound arrives damaged
  ([#380](https://github.com/dweekly/cyrinx/pull/380)): in 24 other simulated rooms, with both phones held or one
  carried at 3 cm/s, 48 of 48 photos of 10,800 bytes were confirmed
  within two minutes, against 38 of 48 without it. The slowest took 41 s. Walking is far faster than 3 cm/s.
- **A phone moved at 10 cm/s:** 7 of 40 pairs never finished their first exchange of texts (same study).
- **Longer messages**, in a direct connection with no noise, echo or loss: once connected, 10,000 bytes take about
  5.9 s from a Mac and 6.4 s from a phone ([times](ADD_TO_YOUR_APP.md#how-long-a-message-takes)).
- **A denser sound for long messages from a phone** ([#370](https://github.com/dweekly/cyrinx/pull/370)) is why the
  phone's time fell from 20.8 s to 7.9. A phone uses it only while it hears the other device clearly. In 20 simulated rooms
  with echoes and still phones, 10,800 bytes were confirmed sooner in 27 of 40 tries and later in 6. The
  `SoundMessenger` runs above had it, but which sounds the phones chose was not recorded.
- **Fewer sounds for each message** ([#382](https://github.com/dweekly/cyrinx/pull/382)): when a message fits in one
  data sound with room to spare, what announces it and what hands over the turn travel in that sound. This took the
  phone's time from 7.9 to 6.3 s, and a text of 300 bytes from 4.8 to 3.2.
- **Recovery after lost sounds, broken audio or a restarted app** has been worked on and tested in simulation only.

### The 65.9 kbps of 2.0

That result stands as published: one laptop to one phone lying on it, one way, decoded afterwards on the
laptop, with 98.5% of the blocks recovered, which missed the reliability target set for it
([2.0 notes](releases/v2.0.0.md)). It is not a speed for messages between two devices, and not a 3.0 result.

## What does not work, or is not known

- **iPhone:** not yet tested. **A second room:** not yet tested. Two rooms would still not predict a third.
- **Moving devices** have not been tried with real sound on purpose. The latest simulations are much better than the
  first, but only a real trial can tell.
- **Quiet volume:** at about half volume a Mac and the Pixel completed only 1 of 5 starts in time on 2026-12-02. On
  2026-12-24 two phones, with an earlier build of the short control sound chosen by hand, managed 6 of 6 at about
  half volume, still loud against the background. The library never checks or changes the volume.
- **Noisy places** have not been tried with a whole conversation in real sound.
- **You cannot choose who answers.** `SoundMessenger` connects to any device in earshot that uses the same Cyrinx
  settings, which may be running another app. It holds one connection at a time. Start your messages with a mark of
  your own, and check it on what arrives.
- **Size and order:** a message can have 1 to 32,768 bytes, or up to 65,536 if both devices raise the limit. The C
  link starts with a limit of 4,096. Messages go out one at a time, so a short text waits behind a picture.
- **Your app has to keep reading events and to call `stop`.** If it doesn't read, further messages are refused and in the
  end the messenger fails. `stop` can take about 40 seconds, and a messenger runs only once
  ([rules](MESSAGING.md#what-an-app-has-to-know)).
- **`SoundMessenger` needs sound at 48,000 samples a second**, and on Android also recording in two channels.
- **There is no encryption and no proof of identity.** Do not send secrets, and treat what arrives as hostile.
- **It is audible.** There is no silent mode.
- **A device that vanishes, or whose goodbye is not heard,** can take up to two and a half minutes to be noticed.
- **With a third device beside them and many sounds lost,** a live connection can still end by mistake: 3 of 240
  simulated runs, in which up to 35% of the sounds were lost ([#401](https://github.com/dweekly/cyrinx/pull/401)).
- **"Unconfirmed" means nobody can tell.** The message may have arrived, so sending it again can deliver it twice.
- **Nothing compatible is promised yet**, neither in the new interfaces nor in the sounds.

## The claim we want to make

> With no network and no pairing, two idle devices find each other over sound
> and exchange a short message each way, each with a receipt, within *T*
> seconds, in *X* of *Y* attempts. Devices, placements, volumes and both rooms
> are named, and every attempt is counted, including the failures.

The devices, an iPhone among them, the placements, *Y* and the time limit *T* are fixed and written down before the
first attempt; only *X* comes from the result. The numbers above describe earlier builds and must not be quoted as
3.0 results.

## What is left before release

| Item | State on 2026-12-25 |
|---|---|
| The messaging library, the chat apps and the test tools listen for both a computer's and a phone's sounds by default | DONE. Tried with two phones. Two Macs: simulated only |
| The short control sound and quick turns are the default | DONE. Real sound between two phones only |
| A Mac exchanging messages with a phone, with the present sounds | OPEN. The bench Mac needs a permission that someone must grant at its screen |
| iPhone: cold starts with a Mac and with an Android phone, both ways | OPEN. Not yet tested. Needs someone at the bench, from January 4, 2027 |
| Cold starts in a second room | OPEN. Not yet tested. Needs someone to carry the devices, from January 4, 2027 |
| `SoundMessenger` itself with real sound | DONE between two phones, with a development build. A Mac or an iPhone: OPEN |
| Cold starts of the release build on the first bench | OPEN |
| Version number, tag and files to publish | OPEN. David's decision |

The scoring rules stay those of the [December 2 study](research/cold-start-matrix-2026-12-02.md): the method is
committed before the first attempt. An attempt is 60 s of silence and then a cold start, timed from the start of the
second device. It passes if both messages arrive byte for byte and both senders get their confirmation in time. All
planned attempts are counted, with the stage at which each failure happened.
