# Changelog

Validated, backward-looking milestones — what was built, measured, and proven,
by date. Forward-looking work lives in [ROADMAP.md](ROADMAP.md). The repository
has the public releases v1.0.0 and v2.0.0 and the test version v3.0.0-beta.1; the
research milestones between them remain date-labelled.
Detailed evidence for every claim is in the cited document and its reproduction
commands or content hashes. Newer entries wait in [changelog.d](changelog.d/README.md),
one file each, until a release collects them here.

## v3.0.0-beta.1 — 2026-12-26

A test version: two devices find each other by sound, connect, and send each other messages. So far two Android phones
in one garage have done it, and no iPhone. The [release notes](docs/releases/v3.0.0-beta.1.md) say how fast it is and what
is missing. Below is every change since 2.0, roughly in the order made, so a later entry can replace an earlier one.

- **A frame with room to spare repeats its blocks.** A short message, or the last
  few pieces of a long one, used to be padded with filler. Now the pieces go out
  again until the frame is full, so a piece sent twice survives the loss of one
  copy. The gain is simulated only ([PR 300](https://github.com/dweekly/cyrinx/pull/300)).
- **Profile 16**, experimental: four times the bytes of profile 14 in a frame
  of about the same length. The 44 blocks of a 10.8 KB message fit in one frame of 4.5 s.
  Between two still phones in one garage every block of it arrived, 282 of 282
  each way; nothing uses it by default
  ([docs/DESK_PROFILES.md](/docs/DESK_PROFILES.md),
  [PR 300](https://github.com/dweekly/cyrinx/pull/300)).
- **One tone the speaker cannot play no longer spoils a frame** (2026-12-24):
  phone speakers fall silent near the top of desk profiles 11 to 13, and a
  single such tone could make the receiver distrust all the others. On 546
  recorded frames, 302 instead of 290 are whole, and 9,998 instead of 9,719
  blocks arrive; 27 of those frames lost a few blocks
  (PR #298, [study](/docs/research/dead-tones-2026-12-24.md)).
- **A quicker conversation with the compact control frame** (follow-up to
  PR #297): once both sides are quiet, the device that did not open the
  connection sends without waiting to be given a turn, and calls are spaced to
  collide less often. In simulation with a phone's 0.25 s delay, that device's
  40-byte text is confirmed after 3.0 s on average instead of about 8, and a
  cold start with a text and receipt each way averages about 13.5 s instead of
  17.1 (worst of 180: 35 s).
  Simulation only ([rules](/docs/SESSION_ENGINE.md#connections-and-turns),
  [settings](/docs/LIVE_LINK.md#engine-configuration)).
- **A device that restarts while another is calling it is connected to again
  sooner** (PR #288). A restarted device comes back under a new identity, and
  the caller went on asking for the old one. Simulated: 69 to 91 seconds until
  the two were connected; before, five of six pairs were still apart after
  five minutes.
- **Faults in tools, reports and tests** (PR #288).
  - Release builds of the Android test app refuse the older bench commands, and
    debug builds keep their files inside the app's own directory.
  - Diagnostic bundles accept session steps that carry a message or a bulk
    frame. The limit was 64 bytes and is now 65,536. Older libraries refuse to
    decode such a step.
  - Channel reports hold out-of-range values at the limit instead of wrapping.
  - `cyrinx_send_stream` with the largest retry limit gives up after 256
    attempts instead of trying for ever.
  - The ranging functions no longer report an arrival inside a stretch the
    caller blanked.
- **Sends tied to a connection** (PR #296, `cyrinx_link_send_on`): the link refuses a
  message whose connection has ended, instead of moving it to the connection
  that took its place. `cyrinx_link_mailbox_peek_entry` says on which connection
  a received message arrived, and what its device called itself. Neither proves
  who is there. Both are available on Android too.
  Simulation only.
- **The app example now listens for both sound formats** (PR #303), so it can
  also connect to a device of its own kind. In simulation, messages passed from
  Mac to phone, phone to Mac, phone to phone and Mac to Mac. Two Macs have never
  been tried with real sound
  ([guide](/docs/ADD_TO_YOUR_APP.md)).
- **Stopping, closing and restarting audio loses less and reports more**
  (#219). Tested with fake devices; not yet run on a phone or over the air.
  - A frame that ends just before `stop()` is now decoded, on the Mac, the
    iPhone and Android. It used to be dropped, because the receiver was still
    waiting for the samples after it.
  - The Mac and iPhone link keeps the speakers chosen while it runs when it
    restarts, cancels unsent messages with an event each when it closes, and no
    longer turns the difference between two microphones' clocks into a made-up
    number of missing samples. Its report counts every overload; several close
    together counted as one.
  - The Mac link follows the default device only in the direction it uses, so
    changing the microphone no longer interrupts a device that is only sending.
  - On Android a message given to `TransmitStream.send` while the stream stops
    is refused, instead of being accepted and never sent.
- **What could not be measured is no longer reported as clean.**
  `AcousticCalibration.calculateTHD` returns NaN when it cannot measure the
  distortion; it returned 0, the best possible value, so the gain search could
  settle on a capture it could not judge. `VDSPPHY.demodulateOFDM` throws when
  no length matches the one expected; it returned data of another length.
- **The bench ranging tools say when a distance may rest on an echo** (#240).
  Direct sound under half as strong as an echo was missed the same way in every
  chirp, so a wrong distance looked precise.
- **The Mac's `cyrinx-air-send` and `cyrinx-air-receive` tools** decode a
  recording that ends right after a frame, stop with an error when the link
  fails, and refuse an output directory that already holds a run.
- **A phone whose app dies in the middle of a conversation is connected to
  again sooner.** The other phone waited for the old connection to time out,
  because a restarted app comes back under a new identity. It now gives up once
  the old one has been silent for longer than a turn normally takes and a new device that
  accepts connections has appeared. Only simulated: 12 restarts took 71 to 120
  seconds from the restart to the new connection, 90 seconds on average, instead
  of 149 to 173, 158 on average.
- **One receiver can listen for several sound formats.** Formats that begin with
  the same chirp share one streaming receiver, and each frame is read as soon as
  its own length has arrived. This is a step towards shorter sounds for short
  messages; it is internal, and nothing uses it yet
  ([docs/STREAM_RX.md](/docs/STREAM_RX.md),
  [PR 312](https://github.com/dweekly/cyrinx/pull/312)).
- **Profiles 17 and 18**, experimental: short sounds for small messages and
  repairs, 744 bytes in 1.4 s and 2,976 bytes in 1.7 s. Between two still phones
  in one garage they lost nothing except one frame under a burst of outside
  noise, with both of the Pixel's microphones; with one at a time profile 18
  lost a fifth of its blocks. Nothing uses them by default
  ([docs/DESK_PROFILES.md](/docs/DESK_PROFILES.md)).
- **A rule for which sound to use next**, internal and not used yet. The device
  that listens asks for a sturdy or a dense sound, from how good the path is
  (now measured over both microphones) and from what arrives; the device that
  sends picks the short or the long one. In an exploratory simulation choosing
  between profiles 14 and 16 cut the time for a 10.8 KB message from 23.9 to
  17.9 s.
- **Control message events say how good the path is** (`effective_snr_db`), at
  the end of the event. A program built with the older, shorter event still
  works and does not get the number.
- **The app guide, README and website give the times of the short control sound** (PR #308, PR #326),
  now that it is the default. Two still phones in one quiet garage, at about half volume, connected and
  confirmed a 40-byte text each way a median 12.4 seconds after the second phone
  started. Times for longer messages are
  simulated, and the program and every run are in the repository
  ([guide](/docs/ADD_TO_YOUR_APP.md#how-long-a-message-takes)).
- **The iPhone test app listens for phones as well as Macs**, as the Android one
  does, so an iPhone and an Android phone can find each other on their defaults.
  Its `link` command can also use the short control sound. Not run on an iPhone
  yet ([docs](/docs/IOS_HIL.md)).
- **The live link uses the short control sound by default**, with short texts, on
  the Mac, on Android and in the chat. Before, every control message took a
  four-second sound. An end on the old default does not hear one on the new, so
  update both; `CYRINX_LINK_BEARER_FRAME` still selects the old one
  ([docs](/docs/LIVE_LINK.md#bearer-mapping-and-airtime)).
- **When two devices connect, the second one's first text no longer waits a whole
  turn.** Its application hears of the connection as the first transmission is
  being prepared, so a text sent in answer just missed it. Starting cold, with a
  text each way, both receipts came after 11.3 instead of 14.9 seconds
  (simulated, mean of 200 starts)
  ([docs](/docs/SESSION_ENGINE.md#connections-and-turns)).
- **A reply sent soon after a long message was received goes out at once** instead
  of waiting up to 6 seconds for the other side's next offer. What the listener
  had heard before its own receipt was still counted as sound on the channel
  ([docs](/docs/SESSION_ENGINE.md#connections-and-turns)).
- **Two of the older tone codecs read back their own messages again** (PR #314), on the
  Mac and on Android. The basic codec's decoder read every byte one place late, so it
  lost every message that was not empty. The keypad-tone codec chose its timing badly
  and missed 14 of 40 clean recordings and got one wrong; it now reads all 40. The basic
  codec also no longer takes another codec's sound for its own, and waits for a message
  that has only partly arrived. All six tone codecs now have a test in each language
  and, in Swift, a comment on what they send and what they cannot do. The live link does
  not use them.
- **A small messaging library for apps, `SoundMessenger`**, in Swift and Kotlin:
  it opens the sound, finds and connects to a nearby device, sends bytes, and
  says how each message ended. Experimental and not published as a package.
  Tested in simulation only ([how to use it](/docs/MESSAGING.md), [PR 315](https://github.com/dweekly/cyrinx/pull/315)).
- **A noisy first microphone no longer loses the frame** (2026-12-24): when a
  two-microphone desk frame is incomplete, the receiver now also decodes the
  second microphone alone and adds what it finds. In simulated rooms with the
  first microphone noisy from a quarter of the way in, 1,091 of 1,940 blocks
  arrived instead of none
  (PR #316, [study](/docs/research/second-microphone-2026-12-24.md)).
- **More simulated-room studies** (2026-12-24, all numbers simulated): the tables were rerun
  after the receiver changes of the day, and two questions were added. Error made
  by a phone's own speaker costs little. Shorter frames get through more often
  from a phone held in the hand, but carry less per second
  (PR #316, [study](/docs/research/simulated-rooms-2026-12-24.md)).
- **Stopping a live link loses fewer messages that had already arrived.** A
  message that waited for room in the link's mailbox was always dropped at
  `stop`, even when its sender had been told that it was delivered. Now it moves
  into the mailbox if there is room by then, and can be claimed after the stop.
  So claim what is there before you stop. Simulation only
  ([PR 315](https://github.com/dweekly/cyrinx/pull/315)).
- **A device no longer mistakes its own sound, heard late, for another
  station** (#236). Phones play sound a moment after the app hands it over,
  0.2 to 0.3 seconds on the two bench phones. The live link then could take its
  own frame for somebody else's and wait for it to end before sending again. It
  now measures that delay from its own beacons. Only simulated: with playback
  250 to 490 milliseconds late, a device sends as promptly as with none after
  its first beacon, and still waits for another device that starts at about the
  same time.
- **A data block that belongs to no known message no longer keeps a dead
  connection open.** Any block naming an older message used to count as hearing
  the peer and postponed the connection's timeout, even if that message was
  never announced or the block could not be part of it. Tested in the simulated
  session tests only.
- **A decoder that runs out of memory at its last step says so.** It reported a
  clean frame as wholly damaged, or crashed; the streaming receiver now tries
  the frame again. Tested by failing each of those allocations.
- **The Android test app's `link` and `link_selftest` commands refuse an
  `out_name` that an earlier run used.** The events file was overwritten, but the
  earlier run's received messages and summary stayed and could be taken for the
  new run's.
- **Following moving echoes takes less time.** The echo-following receiver now
  starts from one typical guess, a phone held in a hand, and searches for a better
  one only if that fails. It gives up after six rounds without a valid block, or 20 in
  all. On 618 recorded frames these limits alone kept as many whole as before (471),
  lost 25 of 14,968 blocks, accepted no wrong one, and took a third less time on the
  frames that needed it. The guess more than halves the time where it fits
  ([PR 331](https://github.com/dweekly/cyrinx/pull/331)).
- **The streaming receiver can use it, for frames of the right format only.** A caller
  can mark formats for echo-following. The receiver runs it once per frame,
  after checking that the guard intervals are where that format has them and, when
  it listens for several formats, that the sound has ended. SIMULATED, 40 rooms: 233
  of 240 frames of profile 17 arrived whole, against 201. Internal, and nothing asks
  for it yet ([docs/STREAM_RX.md](/docs/STREAM_RX.md)).
- **A device that takes the end of its own sound for the start of a long one no
  longer waits it out.** Once its peer is heard to say something else, it listens
  on and may answer. In one of 50 garage recordings this had cost 3.5 seconds; the
  replayed recording no longer shows the wait
  ([docs](/docs/LIVE_LINK.md)).
- **The app guide, its example and the website use `SoundMessenger`** (PR #322)
  in place of a file to copy and hand-written audio code, for Mac and for Android
  ([guide](/docs/ADD_TO_YOUR_APP.md)).
- **The guide, README and website give the newest measured times for short texts** (PR #322), from
  [two phones in a garage](/docs/research/garage-short-sounds-2026-12-24.md).
- **A chat message goes out only on the connection it was written for.** One that was still waiting when
  its connection ended could have gone to the next device that connected. It now fails, and the app shows
  that. If the app falls so far behind that it misses what happened to the connection, it ends the session
  and says so. Simulation only (PR 318).
- **The website explains the modem with a drawing** (PR #322) of the tones, the direct sound, an echo and the
  tested blocks, in place of five boxes.
- **A lost sound costs a shorter silence.** With `CYRINX_SESSION_SPEAK_UP`, which
  the link sets with the compact control frame, the side that lent a turn takes it
  back after 3 seconds without a sound (4.4 after a long sound, or the second time
  in a row) instead of after the whole lease, unless a repair or a last receipt
  depends on that turn. With one
  sound in ten lost and both sides sending 40-byte texts, the mean time from send
  to receipt fell from 9.1 to 5.6 seconds and the slowest tenth from 16.4 to 13.0
  (simulated, 216 texts), and for 2,000 bytes the mean fell from 24.5 to 16.1
  seconds. A message whose sender still announces it is given up later,
  after as many repeats as the receiver has rounds ([docs](/docs/SESSION_ENGINE.md#connections-and-turns)).
- **A study of short texts between two phones in a garage**, with every attempt of
  2026-12-24: 43 of 43 cold starts passed. A text each way was confirmed 12.6
  seconds after a cold start (median of 6) with the compact control frame and one
  sound per turn, against 57.5 seconds with the default settings (6 starts). About
  half volume changed neither. One room, two still phones
  ([study](/docs/research/garage-short-sounds-2026-12-24.md)).
- **The chat app and the messaging library say how long things take with the short control sound.** Connecting
  usually takes less than half a minute instead of a minute or two. In simulation, a short text then arrives in
  1 to 2 seconds on average and a picture of 5,400 bytes in 10 to 12, between two phones (PR 324).
- **The iPhone page starts with a plain summary** (PR #326): the speeds there were measured in
  June 2026 with older decoders in Swift and Python, and today's C code has never run on an
  iPhone ([docs](/docs/IOS_HIL.md)).
- **A receipt is no longer left out because its sender decided too early.** With
  `CYRINX_SESSION_SPEAK_UP` the session engine puts nothing together while a sound is
  still coming in. Before, a text or an offered turn that fell due in that time went out
  right after the peer's text without its receipt, which came about 3 seconds later
  ([docs](/docs/SESSION_ENGINE.md#connections-and-turns)).
- **Whole conversations in simulated rooms** (2026-12-24, all numbers simulated): two copies of
  the link code now talk through the simulator's random rooms, timed from pressing send to
  confirmed. Short texts take about 3 seconds from a still or a held phone. Photos from a held
  phone often stall, and more often with both phones held; the receiver that follows moving echoes, still switched
  off, brought 79 of 80 through (PR #330, [study](/docs/research/simulated-conversations-2026-12-24.md)).
- **The security page now covers messages between devices** (PR #329): `SoundMessenger` and the live link
  neither encrypt nor prove who sent a message, and receipts can be forged ([SECURITY.md](/SECURITY.md)). The contributor page, roadmap,
  examples page, glossary and test app page were brought up to date with the
  C core, the merged iPhone audio code and the short control sound. The comments of
  the live link and of the Android link settings now say how to begin.
- **A third device in the room disturbs a conversation less.** It announced itself every few seconds even while two
  others were connected, and could cover their messages; it now does so about a third as often. If it was asking one of
  them for a connection, it stops once it hears the two take turns. And a device waiting to repeat an unanswered text is
  no longer held back by a third device's announcements. Only simulated, 48 runs of 10 texts with a third device
  arriving during the conversation: average time to confirmation 3.8 seconds instead of 6.7, and nine in ten within 5.3
  instead of 15.8.
- **The 3.0 plan, the glossary and the control-signal header describe today's code.** The
  [plan](/docs/CYRINX_3_PLAN.md) no longer says that control messages travel as full data frames, that
  the iPhone path is unmerged, or that no messaging library exists. The [glossary](/docs/GLOSSARY.md)
  lists profiles 17 and 18, and `cyrinx_control.h` opens with the short signal the live link uses.
- **The Mac chat app sends pictures of nearly twice the size in the same time** (PR 334)**.** A "small" picture from a Mac now fills
  one of its sound frames, 10,321 bytes instead of 5,361, and "large" goes in one part instead of two. In
  simulation, from connecting to the receipt, small still takes 9 seconds, medium holds 20,737 bytes in 13, and
  large 31,153 in 17, where 32,451 took 29. Phones send as before.
- **The chat app no longer forgets to confirm a picture when the connection breaks just after it arrived** (PR 334)**.**
  It keeps that answer for the device it is owed to and sends it when the two connect again. Both apps must keep
  running, and it gives up after ten tries. Until now the sender waited a minute and then sent the last part again.
- **The live link keeps three seconds of captured audio while its worker is busy, not
  two.** On a slow phone one hard frame can take that long to decode, and sound that
  arrived meanwhile was lost ([docs](/docs/LIVE_LINK.md#limits)).
- **A phone no longer takes the echo at the end of the other's sound for a new sound.**
  It held its answer back for 1.4 seconds when that happened
  ([docs](/docs/LIVE_LINK.md)).
- **Small corrections in the README and three pages.** `BatchPHY` offers eight settings for devices
  apart on a desk, not six. [RESULTS.md](/docs/RESULTS.md) links
  to the times measured between two phones on 2026-12-24, [ANDROID_AUDIO.md](/docs/ANDROID_AUDIO.md) says
  how many of those tries passed, and a garbled sentence in [PRD_VS_AS_BUILT.md](/docs/PRD_VS_AS_BUILT.md) is repaired.
- **More pages begin in plain English:** the [Android test app](/Apps/HIL/android/README.md), the
  [list of design decisions](/docs/adr/README.md), the publication journal, the September review of
  possible speeds and the golden test files. [DIAGNOSTICS.md](/docs/DIAGNOSTICS.md) now says that a full
  recorder drops its newest record although ADR 0002 asks for the oldest.
- **Two real phones have chatted with the present chat app.** Six runs between a Pixel 7a and a Moto G
  in a garage: all 18 texts, contact cards and small pictures arrived and were confirmed. A text was seen on
  the other phone after 1.7 to 1.9 seconds, a picture of at most 5,361 bytes after 10.4 to 15.9. Phones in the hand,
  larger pictures and noisy rooms are not tried. The measuring mode now sends any picture size, can pause between
  messages, and records a picture's size and when the counts of sounds changed
  ([times](/Apps/Chat/LIVE.md#two-phones-in-a-garage-2026-12-25), PR 340).
- **The app guide, README and website give the first times for pictures sent with real sound.** Between two
  phones in a garage, a picture of at most 5,361 bytes was confirmed 13 to 18 seconds after sending, in six of six
  tries ([every run](/Apps/Chat/LIVE.md#two-phones-in-a-garage-2026-12-25)). Larger pictures and a Mac at one
  end are still simulated only, and the pages say so.
- **The second phone's next message no longer waits when it is sent right after a
  receipt.** The device that did not open the connection keeps its turn for 150 ms
  after a receipt, so what the application sends on being told goes at once. In
  simulation a short text then took 2.5 seconds from sending to its receipt, not 4.8
  ([docs](/docs/SESSION_ENGINE.md)). A longer message goes in that turn too, without
  asking for more time first: 5,000 bytes took 11.5 seconds, not 15.6.
- **A device that found the start of a sound late no longer waits after the sound is
  over** before it answers ([docs](/docs/LIVE_LINK.md)).
- **Messages of a few sentences take one 1.4-second sound, not 4.2 seconds, between two
  phones,** and so does the last part of a longer one. In simulation 700 bytes were
  confirmed after 7.2 seconds on average, not 11.2. Each device says when connecting
  whether it reads the short sound; a development build from before this change does not
  understand that and cannot connect to one with it
  ([docs](/docs/SESSION_MESSAGES.md#the-short-data-frame)).
- **The comments of `SoundMessenger`, in Swift and Kotlin, now explain every call, event and error.** They say
  what to expect in time, that messages go out one at a time and in order, that the library never changes the
  volume, and that the next connection may be with somebody else ([Messages by sound](/docs/MESSAGING.md)). No code changed.
- **After a lost sound in the middle of a long message, the device that opened the
  connection no longer stays silent for up to 30 seconds.** It says after about four
  seconds what is missing. In simulation with one sound in ten lost, the slowest of 192
  messages of 2,500 bytes took 58 seconds, not 100
  ([docs](/docs/SESSION_ENGINE.md)).
- **Something that sounds like the start of a data frame no longer hides a real one that
  begins after it** ([docs](/docs/STREAM_RX.md)).
- **A live receiver spends a limited time on moving echoes.** The streaming receiver
  now ends the echo-following decode of one frame after a fixed amount of work, since
  the link's audio waits meanwhile. It goes on from the ordinary decode instead of
  repeating it, and starts a second microphone where the first does best. Decoding
  recordings has no such limit. Nothing asks for echo-following yet
  ([docs/STREAM_RX.md](/docs/STREAM_RX.md),
  [PR 357](https://github.com/dweekly/cyrinx/pull/357)).
- **A sound that begins just before a gap in the recording is noticed.** When audio was
  lost within about 40 ms of the end of a frame's opening chirp, the receiver could
  miss the chirp, and the live link could then talk over the rest of the frame.
- **The chat apps say goodbye.** When a person ends a chat, leaves the Android app or quits the Mac app, the app
  tells the other device, which then shows that the chat has ended. Before, it showed the device as connected
  for up to two and a half minutes and took messages for it. A receipt still owed goes out as well (PR 345).
- **The app guide no longer promises that a message reported as not delivered never arrived.** It also warns that
  the next connection may be with somebody else ([step 4](/docs/ADD_TO_YOUR_APP.md#mac)).
- **Short messages from a phone that moves fast** (2026-12-25): when the short control sound cannot be read,
  the receiver now works out the changing echoes from the sound's own pilots and tries once more. SIMULATED at
  10 cm/s: 220 of 240 text sounds read with one microphone instead of 181, and in 40 whole conversations 23
  of 320 texts lost, never sent or slower than 5 seconds instead of 95. The sound itself is unchanged, and slower or
  still phones read as before (PR #351, [how](/docs/CONTROL_BEARER.md#the-compact-frame-wire-format-version-2)).
- **The short control sound survives MP3, AAC and Opus at 64 kbit/s** (2026-12-25):
  in 24 simulated rooms, 16 to 140 bytes were read from the compressed audio in
  at least 23. Bulk frames are dependable only at higher rates, and no Cyrinx signal got through Opus at
  16. Real compression, simulated rooms, no sound played
  ([study](/docs/research/audio-compression-2026-12-25.md)).
- **Cyrinx compared with five other open source sound modems** (2026-12-25): in
  24 simulated rooms, Cyrinx read 140 bytes in 24 and 5,376 bytes in 22. aicodix/modem
  read 128 bytes in 22, ggwave 140 bytes in 23 with eight times as much sound. ggwave and aicodix do better after very heavy
  compression. No sound played
  ([study](/docs/research/open-source-modems-2026-12-25.md)).
- **A quiet connection's second device sends a longer message at once too,** up to what
  fits in one turn (about 10 kilobytes), where it used to ask for its turn first. In
  simulation a message of 700 bytes was confirmed after 3.4 seconds, not 6.0, and one of
  5,000 bytes after 10.6, not 13.2 ([docs](/docs/SESSION_ENGINE.md)).
- **When nothing is heard back, a message of a few sentences is repeated at once,** not
  only announced again. In simulation with one sound in ten lost, 700 bytes were confirmed
  after 9.6 seconds on average, not 12.2 ([docs](/docs/SESSION_MESSAGES.md)).
- **Either device can end a quiet connection at once.** The one that did not open it
  waited up to 20 seconds for a turn before it said so, and could give up before that.
- **A lost turn is noticed sooner when a third device is near, or when the other device sends a text meanwhile.**
  The device that opened a connection waits for an answer after it hands over the turn. If that turn was lost,
  every sound of a third device made it wait longer, and so did a text the other side had sent without a turn.
  The same now goes for the end of a longer message. Only simulated: of 80 conversations beside a third device, 12 had a lower mean and 1 a higher one,
  the mean time to the receipt went from 3.7 to 3.6 seconds, and the slowest text took 28 seconds instead of 31.
- **A page compares Cyrinx with other open source packages that send data by sound**, use by use, including
  the ones where another package is the better choice ([docs](/docs/COMPARISON.md)). Most of its numbers are simulated.
  The README and the website carry a short version.
- **Two older statements about other packages are corrected:** minimodem's faster settings failed on one pair of
  devices, not on every pair, and Quiet uses mostly single-carrier signals, not OFDM.
- **The guide, the README and the website give shorter simulated message times,** after the 1.4-second data sound and the
  quicker turns: 4.8 seconds for 300 bytes, not 10, and for 10,000 bytes 7.4 seconds from a Mac and 20.8 from a phone,
  not 10.2 and 23.5 ([docs](/docs/ADD_TO_YOUR_APP.md#how-long-a-message-takes)).
- **A Mac reaches a phone in someone's hand more often.** Messages of up to 2,728 bytes, and what is
  left of a longer one after its dense sound broke, now go in the sturdier sound that phones send. In
  simulated rooms with one device held, 2,500 bytes were confirmed within two minutes in 44 of 50 rooms,
  not 25, and photos of 10,800 bytes 82 times of 120, not 45. Nothing changes between two phones
  ([rules](/docs/SESSION_MESSAGES.md#the-sturdy-data-frame)).
- **Pull requests use fewer Mac minutes** (PR #354): the tone codec tests run few recordings under the
  sanitizers, and the research suites that need no Mac run on Linux, and on a Mac only after a merge.
- **A study of longer messages between two phones in a garage**: 176 of 176 messages confirmed, none sent
  twice. 40 bytes took about 3 seconds from sending to confirmed; 700 bytes from the phone that had not opened
  the connection took 4.0 with PR #350 and 7.3 before; 5,000 bytes 11 to 15. One room, two still phones
  ([study](/docs/research/garage-quick-turns-2026-12-25.md)).
- **Echoes hold back an answer less often.** A phone sometimes took the echo of a greeting for the start of
  a long sound, or the end of a data sound for the start of a short one, and kept quiet until that sound would
  have ended. It now drops such a start once the other phone is heard to say something else, however late, and
  soon ignores a faint one in or right after a data sound it has just read. In a garage, before this change, that
  delayed 2 of 6 first connections by about 2 seconds and 4 of 12 longer messages by 1.1 to 1.5.
- **The guide, the README and the website give the message times measured with real sound on 2026-12-25** beside the
  simulated ones: between two still phones in one garage, a 40-byte text took about 3 seconds from sending to confirmed,
  700 bytes 4 to 5 and 5,000 bytes about 12 ([docs](/docs/ADD_TO_YOUR_APP.md#how-long-a-message-takes)).
- **Making or reading a sound no longer crashes when memory runs out.** The bulk codec used its first
  buffers without checking that it had got them: about 20 while encoding a frame and 28 while decoding
  one. Both calls now report the failure. Tested by refusing each request in turn; the sounds and the
  decoded results are unchanged for all 18 profiles.
- **Simulated conversations with sudden noise, and with fast phones** (2026-12-25): `scratch/sim/conversation.py
  --knocks SECONDS` interrupts a conversation with short loud bursts of noise. SIMULATED, both phones still: with one
  about every 7 seconds all messages in 40 rooms were still confirmed, many of them later. A new table shows what the
  echo-following receiver, still switched off, does for moving phones, alone and with the second attempt at the control
  sound ([results](/docs/research/simulated-conversations-2026-12-24.md#moving-phones-with-both-changes)).
- **A chat by sound stays readable after it has ended.** Both chat apps kept the messages but put the list of
  devices in front of them. They now say "The other device ended the chat." instead of an internal word. If another
  device connects, they ask before you write to it, so that a message begun for one person does not reach
  another (PR 361).
- **Measured again with real sound:** between two phones in a garage a small picture now takes 10 seconds from
  either phone. It took 15 from the one that had not opened the connection (PR 361).
- **The guide, the README and the website give the sample chat app's newer times with real sound:** 42 of 42 messages
  confirmed between two phones in a garage, ten pictures of 5,078 bytes in 13 to 15 seconds and two of 21,318 bytes in 43
  ([docs](/docs/ADD_TO_YOUR_APP.md#how-long-a-message-takes)).
- **A conversation goes on after a phone loses some audio without knowing how much.**
  A phone whose recording stops for a moment, as when a headset is plugged in or another app takes
  the microphone, often can't tell for how long. The link then looked for its own sounds in the wrong place
  and could take the other phone's answers for them. Only simulated: after 0.8 to 2 seconds of lost recording,
  messages all but stopped; now a short one takes 2.9 seconds from sending to the receipt, against 2.8 with nothing lost.
- **A phone that restarted is answered sooner, also when it restarts while the two are connecting.**
  After a restart a phone has a new number. The other one could keep calling the old number, for up to five
  minutes, and ignore calls from the new one; or, having answered the old one, wait for it until its time ran out.
  A phone whose goodbye was lost is missed sooner too.
  After two restarts the other phone calls the number it heard last, not the one in between.
  Only simulated: in four conversations with random breaks both messaged again after 31 to 74 seconds instead of
  118 to 197.
- **The basic tone codec of the 2.x test tools decodes about 70 times faster** (PR #362), with the same
  results on 48 random recordings: it measured the same stretch of sound again and again. The live link does
  not use it.
- **Photos go faster between two phones that lie still.** What does not fit in one of the phones' data
  sounds (2,728 bytes) now goes in a dense one of the same length that holds 11,656. A phone uses it only
  while it hears the other one clearly, and goes back to the sturdier sound when it breaks. In 39 simulated
  rooms that were not used to set the rule, 10,800 bytes were confirmed after 13.9 seconds on average instead
  of 20.4. About half the rooms gain nothing. With phones held in the hand there was no gain
  ([rules](/docs/LIVE_LINK.md)).
- **Quicker recovery from a data sound that broke.** The listener asks for the missing parts as soon as the
  sound is over, 3 seconds sooner than before when the phone that did not open the connection was sending.
- **The iPhone chat app can use real sound.** It had only a simulated chat. It now opens with a start screen like
  Android's, asks for the microphone, and ends the chat when you leave the app or a call takes over the sound.
  Two copies have chatted in Apple's simulator, SIMULATED and without air between them; it has never run on a
  phone (PR 366).
- **Test commands for the Mac and iPhone chat apps** match Android's: they can send a contact card and a picture
  after the text, wait for several messages, and record when each was sent, seen and confirmed (PR 366).
- **The Mac chat app no longer loses a message that arrived just before its connection ended** while the app had
  fallen behind. The sender had been told that it was delivered. Seen in a test, not in use (PR 366).
- **How much steady noise a conversation survives, simulated** (2026-12-25): `scratch/sim/conversation.py --noise
  DB` sets it. SIMULATED, both phones still, 40 rooms, noise 5 dB below the data sound: all 152 texts that were sent
  were confirmed. 24 of 40 conversations got as far as a 10.8 KB photo, and 22 confirmed it
  ([table](/docs/research/simulated-conversations-2026-12-24.md#steady-noise)).
- **Comments that today's faster messages had made wrong are corrected.** `SoundMessenger` (Swift and Kotlin) gives the
  times measured in a garage and says that messages of up to 744 bytes normally need no sound of 4 seconds. The C
  headers say what the second device may send without waiting for its turn, and that the profile list goes up to 18.
- **The guide's card swap now ends by itself.** In [the app guide](/docs/ADD_TO_YOUR_APP.md), `swapCards` stops when both
  cards are across, and the Android part shows how to ask for the microphone and run one swap at a time.
- **The second attempt at a short control sound copes with one disturbed microphone and with a loud late echo**
  (2026-12-25): it now also tries each microphone alone, and allows for direct sound up to 8.3 ms before a louder echo.
  SIMULATED: with a knock against one of two microphones, 73 of 80 texts from a phone moving at 10 cm/s were read instead of
  66 ([how](/docs/CONTROL_BEARER.md#the-compact-frame-wire-format-version-2)).
- **Cyrinx, ggwave and aicodix/modem compared in real sound** (2026-12-25): between two
  still phones in one garage, equally loud in the files. Played alone, Cyrinx's 16- and 140-byte messages were
  all read at every level, and its 16-byte sound held up best under speech and music. Its 5,376-byte frame
  arrived whole in 14 of 32 tries, counting one microphone. After compressing the same recordings, the short
  messages survived at 64 kbit/s; below that ggwave does better
  ([study](/docs/research/side-by-side-garage-2026-12-25.md)).
- **More of the messaging code is tested automatically** (PR #371). On Android,
  the unit tests now run the message library and the chat's live link with the
  real C code, two at a time and without sound; before, that needed a phone. The
  Mac chat's live connection is tested on Linux. A test refuses the live link
  memory, request by request: no message was lost or damaged.
- **The website shows measured message times beside the 65.9 kbps benchmark, and reads better on a phone.** The three
  headline numbers are now all from real sound; before, one came from a simulation. The table of published results no
  longer hides its last columns on a narrow screen, and code can be scrolled with a keyboard (#373).
- **A device no longer talks over a data sound that begins right behind a false start.** What it took for the
  start of its own last sound hid the other device's sound behind it, so it thought the room was quiet. Only
  simulated: it spoke during the other's sound in 18 of 18 cases before, and in none now.
- **The good pieces of a damaged data sound are kept when its first piece is lost.** If such a sound followed the
  device's own closely, all of it was thrown away as its own. Only simulated: 12 of 42 pieces were kept in a
  noisy case that kept none before.
- **The app guide has today's connecting times, and a complete Android screen.** In simulation, two devices connected in
  3 to 13 seconds; earlier that day the slowest needed 35. The card examples in
  [the guide](/docs/ADD_TO_YOUR_APP.md) now ignore messages that do not begin with your app's own mark (#373).
- **Photos and messages get through in more noise.** When a block of data cannot be read, the receiver now
  keeps what it heard of it and adds it up with the next copy. The live link already sends lost blocks again, and
  fills a data sound that has room to spare with copies, so nothing changes on the air. SIMULATED, 60 rooms with
  steady noise 5 dB below the signal: 50 photos of 10.8 KB confirmed within two minutes instead of 28, and
  59 messages of 600 bytes instead of 34. Costs 267 KB for each data receiver
  ([docs/STREAM_RX.md](/docs/STREAM_RX.md)).
- **Simulated conversations through measured speakers and microphones** (2026-12-25): `scratch/sim/conversation.py
  --devices` sends the sound through what was measured between a Mac and a Pixel 7a. SIMULATED, both phones still: 38 of
  40 photos were confirmed instead of 40, which can be chance, and 4 took more than 3 seconds longer; all 6 were among
  the 10 rooms with noise less than 15 dB below the data sound
  ([table](/docs/research/simulated-conversations-2026-12-24.md#through-measured-speakers-and-microphones)).
- **The comparison with other open source packages now has real sound.** [It](/docs/COMPARISON.md) adds a test of Cyrinx,
  ggwave and aicodix modem between two still phones in one garage (#368). Cyrinx is now the provisional first choice for
  short labels in recordings kept at 64 kbit/s or better. ggwave stays first when the compression is unknown, because
  nothing from Cyrinx could be read after a 16 kbit/s speech setting (#377).
- **When an app restarts during a conversation, the other phone finds it again sooner.** It used to wait up to a
  minute for the old connection. Now, when it hears a device it did not know, it asks its partner whether it is
  still there, and moves on after three questions without an answer. Only simulated: the next message was confirmed
  after 37 to 39 seconds on average instead of 59 to 62.
- **A release can be tried without publishing it** (PR #379, `release-rehearsal`, [steps](/docs/RELEASING.md)). It sets
  the version on a throwaway copy, collects the changelog and uses the library from outside projects: on a Mac,
  for iPhone, on Linux, and in an Android app made from the app guide.
- **A program written in C can use the Swift package on Linux.** It did not link, because the package did not
  ask for the maths library.
- **The Android messaging library's own tests also run inside another project.**
- **The iPhone audio code compiles with Xcode 16.4 again.** It used a name that only Xcode 26 knows.
- **A message that fits in one data sound now needs no other sound around it.** What announces it and what
  hands over the turn travel in the unused end of its last block. In simulation, with two still phones and
  nothing lost, 700 bytes are confirmed after 2.6 seconds instead of 3.4 to 4.2, and 10,800 bytes after 5.7
  instead of 6.5 to 7.3. After a sound that could not be read, the listener asks for it again at once
  ([rules](/docs/SESSION_MESSAGES.md#the-announcement-and-the-turn-inside-the-last-block)).
- **Photos arrive between moving phones.** When a data sound between two phones arrives with parts missing, the
  live link now tries again with the receiver that follows moving echoes. SIMULATED, 24 rooms, both phones held or
  one carried at 3 cm/s: 48 of 48 photos of 10.8 KB confirmed, the slowest after 41 s. Without it: 38 of 48. This
  takes the slowest phone tried up to 2.6 s of processor time for a damaged sound. No real moving phone has been
  tried yet. Applies to profiles 14 and 17.
- **A decode that is refused memory while it looks for the clock difference now says that it failed.** It went on
  without the correction before and could lose blocks without a word.
- **The garage trial held again in simulation** (2026-12-25): the simulator gives the typical times of 20 real
  conversations to within 0.3 s when nothing else is going on, and too few of the rare delays
  ([comparison](/docs/research/simulated-garage-2026-12-25.md)). `scratch/sim/conversation.py --devices` now takes a
  pair, and `pixel-moto` uses what was measured between a Pixel 7a and a Moto G, a phone's own sound included.
- **The Android chat app's screen stays in place while you type.** The keyboard used to push the title, the way out
  and the safety notice off the screen. "Back" now ends a running chat and keeps its messages on the screen, instead
  of throwing them away at once. The app also says when it is connected, no longer warns about an ending that you
  chose, and keeps the newest messages and the start buttons in sight (PR 383).
- **The message library has run with real sound for the first time:** 14 runs between two Android phones in a garage,
  every message confirmed. Some messages of 5,000 bytes took 26 seconds; a likely cause was fixed afterwards (PR 387)
  ([record](/docs/research/message-library-garage-2026-12-25.md), PR 383).
- **The app guide shows a complete small Android app, and the checks build it.** Its screen says what is
  happening and has a Stop button, a swap begins to stop after two minutes at the latest, and a card that arrives from a device that
  has just left is no longer lost, also in the Swift example. The guide, the README and the website now give the times
  measured with the app library and real sound between two phones. In simulation, 10,000 bytes from a phone now take 7.9
  seconds, not 20.8 (#384).
- **Phones connect sooner when sounds get lost.** A phone that asks for a connection and some seconds later
  still hears the other one greeting takes this as a sign that its request was lost. It then asks again within
  about two seconds, where it could wait up to 36. Only simulated: with two in five sounds lost, connecting took
  32 seconds on average instead of 35; without lost sounds the times stayed the same.
- **Two slowdowns between phones, new in this development version, are gone.** A phone decoded the long sounds it
  played itself, which put 0.5 seconds between one and the next. And when the echo of its own short sound resembled
  the start of a long one, it kept quiet for up to 14 seconds (seen with two phones in a garage; fixed in simulation).
- **The app guide says what to expect of phones that are held or move slowly.** It gives the simulated result of
  [#380](https://github.com/dweekly/cyrinx/pull/380), 48 of 48 long messages confirmed within two minutes against 38,
  and says that no moving phone has been tried with real sound
  ([guide](/docs/ADD_TO_YOUR_APP.md#how-long-a-message-takes)). A link in an earlier entry works again. No code
  changes.
- **A message whose data sound is lost twice is sent again sooner.** The receiver now says what is
  missing when it gets the turn without having heard the data. Before, it handed the turn back
  without a word, and the sender needed another exchange to ask. In a simulation in which three in
  ten sounds are lost, a message of 3,000 bytes was confirmed after 31.9 s instead of 34.1 on average
  (384 messages). Only simulated, not measured with devices.
- **The script that tests the chat app between two devices is in the repository.** `scratch/chat_trial/` starts
  the app on both, compares what one sent with what the other received, and puts the phones back as they were.
  It made the garage trials with a Pixel 7a and a Moto G, and will make the test planned for January; with an
  iPhone it has been tried only against a pretend one ([how to run it](/Apps/Chat/LIVE.md#running-it), PR 388).
- **Two phones lying still use the faster long sound more often** ([#403](https://github.com/dweekly/cyrinx/pull/403)).
  The sender now accepts a peer heard at 14 dB
  (was 15) and a clarity that wavers by less than 1.5 dB (was 0.6) between control sounds. Simulated, a 10,800-byte
  message is confirmed after 13.5 s on average instead of 14.1; between held phones the gain is within chance.
  Between a Pixel 7a and a Moto G in one garage, together with two other changes, 21,318 bytes from the Pixel took
  17.6 and 17.7 s, before that 44.8 in one run.
- **The live link reports how clearly it hears the other device:** `heard_least_cdb` and `heard_most_cdb` in its snapshot,
  over the last four control sounds, in hundredths of a decibel.
- **A low rumble no longer keeps two phones from finding each other.** A fan or an engine makes strong sound
  far below the pitches that announce a Cyrinx signal. It covered nothing, but the receiver compared each signal with all the sound
  around it and missed it. The live link now takes out what lies below 500 Hz first. Only simulated:
  beside noise like a fan's, two phones never found each other in six of six rooms, and now they do in all six.
- **Which rooms and distances stop two phones, in simulation** (2026-12-25): phones lying still up to 3 m apart got
  everything through unless the noise was loud; low rumble like a fan's could keep them from connecting, and photos to a
  held phone still fail from 2 m on ([study](/docs/research/simulated-distances-2026-12-25.md),
  `scratch/sim/distance_study.py`).
- **Pictures between two real phones take about half the time or less.** In a garage, a Pixel 7a and a Moto G confirmed a picture of 21,318
  bytes after about 17.6 seconds instead of 47.4 to 47.9, and one of 5,078 bytes after 6.7 to 7.1 instead of 13.5 to 28.7. All 180 messages of
  the 60 runs behind these numbers arrived ([times and versions](/Apps/Chat/LIVE.md#two-phones-in-a-garage-2026-12-25), PRs 395, 400 and 405).
- **The Android chat app's measuring mode records how the phone opened its microphone** and how many samples
  the phone is known to have dropped. It also records how clearly the other phone
  is heard, over time.
- **A long message survives the loss of its announcement.** The listener now keeps data that comes before the
  announcement and asks for the announcement alone. In simulation, 30,000 bytes are then confirmed after 19 seconds
  instead of 73, and 44,000 after 23 instead of 105
  ([rules](/docs/SESSION_MESSAGES.md#rules)).
- **The guide, README and website give the shorter simulated message times.** With [#382](https://github.com/dweekly/cyrinx/pull/382),
  300 bytes are confirmed after 3.2 seconds instead of 4.8, and 10,000 bytes after 5.8 from a Mac and 6.3 from a phone
  instead of 7.4 and 7.9. SIMULATED, with no echo, noise or loss ([times](/docs/ADD_TO_YOUR_APP.md#how-long-a-message-takes)).
- **A Mac chooses the sturdier data sound sooner for a phone that is held or moves.** A Mac's own data sound
  carries more than the phones' sturdy one but breaks more easily. When the Mac hears the phone poorly, it now
  begins a longer message in the sturdy sound instead of losing a round first. SIMULATED, 72 conversations in 24
  rooms: 10,800 bytes were confirmed after 20.7 instead of 23.1 seconds on average, sooner in 23 and later in
  one; 5,000 bytes sooner in 9 and later in 6. One conversation of the 72 stalled with the rule and one without.
  Not yet tried on real devices ([rule](/docs/LIVE_LINK.md)).
- **An app's quick answer to a picture or other long message goes along with the receipt.** The listener waits up
  to 0.2 seconds for it. In simulation the answer to 10,800 bytes arrives 6.5 seconds after sending instead of
  8.1 to 8.6 ([rules](/docs/SESSION_MESSAGES.md#rules)).
- **A phone gives up a partner that is still there less often when a third phone appears.** It counted turns
  lent before the third phone was heard as unanswered questions, and it threw away the
  partner's own question when that named an older turn. Only simulated.
- **A picture sent right after a greeting was confirmed no longer waits for another turn.** A device keeps its turn up to
  0.2 s for the application's next message. Between a Pixel 7a and a Moto G in one garage, 5,078 bytes were confirmed
  after 6.8 to 6.9 s in all eight runs; before, some took 9.3.
- **The guide, README and website give the newest measured picture times.** With real sound between a Pixel 7a and a
  Moto G in one garage, a picture of 5,078 bytes was confirmed after 6.8 to 6.9 seconds in 8 of 8 runs, where an earlier
  trial that day took 12.6 to 14.8, and one of 21,318 bytes after about 18 instead of 43 ([times](/docs/ADD_TO_YOUR_APP.md#how-long-a-message-takes),
  [#406](https://github.com/dweekly/cyrinx/pull/406)). The simulated times were measured again: 0.06 to 0.07 seconds
  longer for longer messages.
- **A text sent the moment an app learns that it is connected goes out in the first sound, on slow phones too.** Before,
  the phone's clock was behind after decoding, and the text could wait for the next turn, about 2 s.
- **Receipt, text and change of turn in one sound**, with the compact control
  frame: a turn that needed up to three sounds takes one, and a text of up to 54
  bytes uses the 0.81-second sound instead of the 1.15-second one. In simulation
  with a phone's 0.25 s delay, a 40-byte text is confirmed after 2.9 s (the
  device that opened the connection) or 2.5 s (the other), medians, against 3.6
  and 2.7. What shares a sound is lost together, so a connection over a very
  lossy path ends early more often. Simulation only
  ([rules](/docs/SESSION_MESSAGES.md#bundles)).
- **A compact control frame** (PR #272, off by default): beacons, turns and
  receipts can travel as one coded OFDM frame of 0.64 to 0.81 s instead of a
  whole 4-second bulk frame. In simulation a short message each way with receipts
  takes about 28 s from a cold start instead of about 69 s. Simulation only
  ([frame](/docs/CONTROL_BEARER.md), [link](/docs/LIVE_LINK.md)).
- **Short texts in one sound** (PR #297), with the compact control frame only, off
  by default: a message of up to 238 bytes travels whole in 1.15 s instead of an
  announcement and a 4-second frame. Between two still phones in one quiet
  garage, a 40-byte text was confirmed a median 5.3 s after sending, against 26 s
  with default settings, and a cold start to a text each way with both receipts
  took 19 s against 57.5 s (12 and 6 starts, all passed; the slowest 51 and 64 s)
  ([results](/docs/LIVE_LINK.md#what-has-and-has-not-been-shown),
  [rules](/docs/SESSION_MESSAGES.md), [frame](/docs/CONTROL_BEARER.md)).
- **cyrinx.org has a dark version.** On a device set to dark the whole page,
  the drawing included, now uses dark colours. Before, there was only a light
  version, and on an iPhone that darkened the page the drawing stayed near-black
  on gray (PR #409).
- **The text of cyrinx.org is rewritten to be easier to read.** The newest
  measured picture times are in it (PR #409).

### Live messages between devices, 2026-12-02 to 2026-12-24

Experimental. The over-the-air results are from one desk in one room.

- **Idle devices find each other and exchange a message by sound.** A Mac and
  two Android phones, in pairs, passed 23 of 30 timed attempts on 2026-12-02,
  from `main`: 14 of 15 near full volume and 9 of 15 at about half. A repeat
  series stopped early (3 passes, one attempt cut off), and the Mac was also
  doing unrelated work. Half the
  receipts took longer than about 70 seconds. A separate test build that sent
  the control messages as sequences of tones completed 0 of 20, on a busy Mac
  ([study](docs/research/cold-start-matrix-2026-12-02.md)).
- **The live link** (PRs #156 to #161, #181), which joins listening, sending
  and the conversation rules, with a Mac command-line tool and Android commands
  ([docs/LIVE_LINK.md](docs/LIVE_LINK.md)).
- **Each frame-level session answers its own peer.** A session made with
  `cyrinx_open` answers a peer's handshake at most once a second. That limit was
  shared by every session in the process, so one session's answer kept the
  others silent for a second.
- **Streaming audio in** (PRs #135, #136, #217) and adapters for macOS (PR
  #140) and Android (PRs #142, #199 to #201)
  ([receiver](docs/STREAM_RX.md), [macOS](docs/APPLE_AUDIO.md),
  [Android](docs/ANDROID_AUDIO.md)). From a file on a Pixel 7a, the receiver
  processed at least 22.7 seconds of audio per second of processor time
  (PR #224).
- **Sound leaves an Android phone sooner.** From handing over a sample to
  recording it with the phone's own microphone went from about 470 to 275 ms on a Pixel 7a and from about 493 to
  204 ms on a Moto G (2026), with no gap in the sound and every frame decoded
  ([measurements](docs/ANDROID_AUDIO.md#playback-delay)).
- **Connections, turns and messages in the session engine** (PRs #166, #168,
  #170 to #172): choosing which device leads, best-effort messages, and
  reliable ones with receipts.
- **Chat apps on the live link** (PRs #169, #175 to #179, #242) for macOS and
  Android ([Apps/Chat/LIVE.md](Apps/Chat/LIVE.md)).
- **Contact cards in the chat apps**, on macOS, iOS and Android, checked by
  shared test files and in simulation. Not yet sent over the air
  ([format](Apps/Chat/ENVELOPE.md)).
- **Connecting without needless waits.** The first message follows the
  acceptance at once, where 3 to 6 seconds of silence and an empty turn came
  first, and a lone greeting is answered at once. In simulation a short text
  each way between two phones, from the start of both to the second receipt,
  takes 53 seconds instead of 72 (means of 10 and 20 runs, all completed). Not
  yet tried over the air (PR #289).
- **Small pictures in the chat apps**, with progress, stop and going on after a
  lost connection. Tested in simulation only
  ([format](Apps/Chat/ENVELOPE.md), [times](Apps/Chat/LIVE.md)).
- **An Android chat app to install and start by hand**, built by CI and
  unpublished. It chats with a Mac in live mode or, untried with this app so far,
  with another Android phone. Nothing listens or plays before the person taps
  "Chat by sound" ([how](Apps/Chat/LIVE.md)).
- **Session engine repairs** (issue #220; PRs #232, #239, #244, #248, #253,
  #255, #257, #258, #260). A pairing that could never carry a message is
  refused at the start, a graceful disconnect tries to send a receipt it owes before closing, and internal
  limits end the session cleanly where the library used to abort the program.
  Simulation only.
- **"Failed" now needs proof** (PR #262, decided 2026-12-24): a reliable
  message that was sent whole and got neither a receipt nor a refusal ends
  `unconfirmed`, unless an acknowledgement composed after every frame can have
  been decoded names a missing part. Before, any acknowledgement after the last frame was enough,
  and a delivered message could be reported lost. One rare way for that to
  happen remained, and PR #270 fixed it in the live link (issue #263). No wire change. Simulation
  only ([rules](docs/SESSION_MESSAGES.md)).
- **Frames can be timed from an arrival earlier than the loudest** (PR #231),
  if it is strong enough to trust. This matters when an echo is stronger than
  the direct sound. This changes
  the decoded results of some retained recordings.
- **Decoding takes a half to a third of the processor time** (PR #271),
  measured on Linux with simulated frames. The speeds quoted above are from
  before this.
- **A control frame no longer hides the frame behind it** (PR #275): with tones
  for control messages, the receiver could take the end of one for the start of
  a bulk frame, wait a whole frame for it, and miss a real one. A 40-byte message
  each way with 240 ms tones takes 52 s in simulation instead of 77 s.
  Simulation only ([link](docs/LIVE_LINK.md)).
- **Devices of the same kind can connect** (PR #277, issue #230): the live link
  can listen for two sound formats at once, and the Mac chat, `cyrinx-air-link`,
  the Android chat and the Android `link` command now listen for both that Macs
  and phones send. Before, two Macs or two phones never heard each other. Two
  phones then passed 7 of 8 timed attempts; two Macs are untested over the air.
  No wire change ([rules](docs/LIVE_LINK.md)).
- **An experimental receiver that follows changing echoes**, off unless a
  program asks for it. It takes over when the usual one leaves a frame
  unfinished. On 546 recorded frames, with no device moved on purpose, it read
  424 whole where the usual receiver read 290. It takes
  seconds of processor time per frame
  ([how and how well](scratch/moving/README.md)).
- **Heavy Mac tests run on GitHub's machines** (PRs #261, #266).

### Landing, 2026-12-01 to 2026-12-02

Pull requests from the launch push that merged afterwards. All of it is
experimental, and none of it had been sent over the air from `main` when it
merged; the entry above records what has been since.

- **A device moving at a steady speed** (2026-12-24): when the clock search of
  the desk receiver does not settle, it now looks wider. In simulation that
  takes steady movement from about 10 cm/s to about 70 cm/s, and frames that
  settled before decode exactly as they did. No wire change. Simulation only
  ([table](docs/DESK_PROFILES.md)).
- **An infinite sample no longer hides a good frame** (#94, 2026-12-24): the
  search for a frame's start skips positions that touch a NaN or infinite
  sample. NaN was already skipped, by a search that took far longer; both now
  take the fast one.
- **Streaming control-bearer receiver** (PRs #148, #165):
  `cyrinx_control_rx_*`, mono or stereo, with limit, simulated-channel and
  false-detection suites. Simulation only.
- **Active measurements** (PRs #150, #153, #163): sine-sweep impulse response
  and noise floor, delay spread and a versioned guard policy, and two-way
  ranging. The clock-offset measurement is held in draft PR #189.
- **Diagnostic bundles** (PRs #167, #180): a support-bundle writer and
  validating reader, and a JSON export with a schema and `cyrinx-diag-json`.
- **Transmitter and conformance tests** (PRs #134, #125, #133): the streaming
  transmitter against the batch reference, the open replay conformance
  items, and a test JNI binding of the batch PHY.
- **Bootstrap bearer comparison** (PRs #131, #130), offline: neither the
  legacy D-CSS chirp bearer nor the RS(15,11) MFSK floor met the
  preregistered bar; the MFSK floor is selected by the fallback rule, from
  run 4 on the harness as merged
  ([write-up](docs/spikes/c3-11-bootstrap-bearer-20261130.md)).
- **Linux gates on GitHub-hosted runners** (PR #129), and the desk profile
  doc and screen script (PR #147).

### Launch push, 2026-11-30 to 2026-12-01

What merged to `main` in the session recorded in
[docs/LAUNCH_PUSH_2026-11-30.md](docs/LAUNCH_PUSH_2026-11-30.md). Work from
that session that is still in open pull requests is not listed here.

- **Why registered profile 2 recovered nothing across a desk, and what does
  decode.** With a Moto G about 20 cm and a Pixel 7a about 63 cm from a
  MacBook Pro, profile 2 and its scrambled twin recovered no block; much of
  the sound arrives after their 5 ms guard. Settings with 43 to 171 ms guards
  decoded in both directions
  ([docs/research/desk-distance-2026-11-30.md](docs/research/desk-distance-2026-11-30.md)).
- **A clock-corrected receiver in the C core** (PR #132). The research
  decoder's clock-offset estimate, resampler and coherent pilot fit moved
  into `Sources/CCyrinx`, chosen per decode. The released receiver's results
  are unchanged.
- **Desk profiles 11 to 15** (PR #137): long-guard, scrambled, experimental,
  each naming the clock-corrected receiver, in a new whole-registry view;
  existing views, profiles and digests are unchanged. An over-the-air screen
  of profiles 11, 12 and 13 through the batch decoder passed on both phones
  at those placements on 2026-12-01, with one block of 42 lost in one Pixel
  7a frame. That is one desk and one run per profile; it qualifies nothing.
- **A queued streaming transmitter in C** (PR #127), experimental:
  `cyrinx_stream_tx`. Its render call makes no allocation in the tests'
  instrumented check, measured on the Mac.
- **The control bearer's codec and transmitter in C** (PRs #141, #146),
  experimental: RS(15,11) over GF(16) and an MFSK encoder with three named
  symbol geometries, equal to the Python reference on generated vectors. No
  receiver is on `main` and none of it has been sent over the air.
- **A session engine core and discovery in C** (PRs #139, #149, #154, #162),
  experimental: a reducer with no clock, threads or audio of its own, and
  discovery by 16-byte beacons. Tested in simulation only.
- **Passive measurements in C** (PR #145), experimental: level, band noise,
  clipping, and whether two channels are one microphone.
- **Diagnostic records in C** (PRs #155, #164), experimental: a versioned
  record format, a bounded recorder, and record kinds for the parts of the
  stack on `main`. A record keeps a payload's length and SHA-256, never its
  bytes. Nothing feeds the recorder yet.

### Over-the-air screen of the scrambled profiles: no answer

- **The screen ran and could not answer.** The Mac played dense control
  frames and 128-byte records, on scrambled profiles 7 and 6 and their
  unscrambled parents, to a Pixel 7a and a Moto G as they lay on the bench.
  No frame decoded on either phone, including the dense controls of the
  unscrambled profile 1, so the runs say nothing about recovery. The
  measurements taken did not isolate the cause
  ([NEGATIVE_FINDINGS entry 28](docs/NEGATIVE_FINDINGS.md)).
- **The recordings show the scrambler's effect on level.** An unscrambled
  short record went out about 5 dB below a dense frame and arrived 4 to 5 dB
  below; the scrambled one went out and arrived at the dense frame's level.
- The screen is still open. It needs the phones placed where the parent
  profiles decode, by someone at the bench.

### Scrambled profiles in Swift, Kotlin and the replay

- **`BatchPHY` offers the scrambled profiles.** `Profile(id:)` finds IDs 6
  to 10, `Profile.registeredIncludingScrambled()` lists all ten, and
  `Profile.registered()` still returns the five unscrambled ones. On a
  scrambled profile `BatchPHY.encode` accepts a payload of any length up to
  the frame's capacity and fills the remainder with zeros; the frame carries
  no length, so the decoder returns the whole frame. Unscrambled profiles
  still require a full frame. [docs/BATCH_PHY.md](docs/BATCH_PHY.md).
- **A scrambled registered profile is in the cross-binding replay.** One
  frame of profile 8, made by the Python reference modem with a mostly-zero
  payload, decodes identically through C, Swift and Kotlin/JNI on both FFT
  backends, under the sanitizers, on a Pixel 7a and a Moto G, and as a
  32-bit x86 program: 107 of 107 blocks. A damaged copy keeps 78 blocks at
  their own offsets.
- **The tall peaks are gone, by measurement.** Before the clip can act, the
  peak-to-RMS ratio of profiles 6 to 10 is 4.2 to 5.0 for the zero, short,
  sparse and 0xff payloads. The unscrambled profiles' zero frame reads at
  least 10 on the same measurement.
- None of this had been sent over the air; the entry above records the
  first attempt.

### Scrambled profiles in the C core

- **Profiles 6 to 10 are profiles 1 to 5 with a payload scrambler.** The
  sender XORs each frame's payload and CRC bits with a fixed pseudorandom
  pattern before coding, and the receiver removes it. In digital loopback
  they recover every block of an all-zero frame, a 128-byte record padded
  with zeros and a sparse frame, which their parents lose entirely
  ([NEGATIVE_FINDINGS entry 26](docs/NEGATIVE_FINDINGS.md)). They are
  experimental: none has been sent over the air.
- **They are reached through a new v2 profile type and v2 batch entry
  points in C.** `cyrinx_profile_v2_t`, `cyrinx_batch_encode_v2` and
  `cyrinx_batch_decode_v2` sit beside the existing ones. Profiles 1 to 5,
  their waveforms and digests, and every existing function are unchanged;
  an existing caller still sees five profiles. The entry above adds them to
  the Swift `BatchPHY` and the Kotlin probe.
  [docs/SCRAMBLER_PLAN.md](docs/SCRAMBLER_PLAN.md) records the design, its
  approval and what remains.
- **The Python reference modem has the same scrambler, and the two agree.**
  A new golden case, a four-block frame with a sparse payload, is made by
  the Python modem; the C core reproduces its waveform within the golden
  tolerance and decodes its audio on both FFT backends. Before the clip the
  scrambled frame's peak-to-RMS ratio is 4.0, against 23.7 for the same
  payload unscrambled.

### Conformance: full result records, sanitizers, negative controls

- **Every binding now reports the whole decode result**, and the replay
  runner compares it field by field: status, identity, decisions and counts
  exactly, and the EVM and pilot residuals against a tolerance declared per
  fixture. Thirteen fixtures give 117 cross-binding outcomes on a Mac and two
  phones, plus the two research outcomes.
- **The C core runs under AddressSanitizer and UndefinedBehaviorSanitizer** on
  every fixture. Neither reported anything.
- **Generated faults**: a truncated capture is rejected by every binding with
  the same status; a not-a-number sample and an overdriven capture are counted
  as evidence; and a capture that starts too late to hold its frame fails to
  decode, with every binding reporting the same failure evidence.
- **Negative controls**: changing a payload byte, a mask position, a count, an
  identity byte or a metric beyond its tolerance each fails the run and names
  the field. Partial work toward C3-08; see the status ledger in
  [docs/CYRINX_3_PLAN.md](docs/CYRINX_3_PLAN.md).

### 32-bit x86 supported by the C core

- **The Cyrinx 3 batch and profile structures now have one layout on every
  ABI.** The batch channel view was 28 bytes on 32-bit x86 and 32 everywhere
  else. Its first 64-bit member is now eight-byte aligned everywhere, its
  field offsets are asserted, and the core builds for arm64-v8a,
  armeabi-v7a, x86_64 and x86. Layout on the other three is unchanged. The
  2.x structures make no such promise and still differ on 32-bit x86
  ([NEGATIVE_FINDINGS entry 27](docs/NEGATIVE_FINDINGS.md)).
- **The decoder runs correctly as a 32-bit x86 program.** Built in a 32-bit
  x86 Linux container with the Android x86 ABI's floating-point settings, it
  gives the same identity, receiver decision, mask and payload bytes as the
  macOS arm64 build on the five checkout replay fixtures
  (`scripts/check-x86-32.py`). The Android runtime on 32-bit x86 is untested.

### Layout checked on four Android ABIs; released waveforms pinned

- **The C structures' layout assertions now compile for arm64-v8a,
  armeabi-v7a, x86_64 and x86** (`.venv/bin/python scripts/check-abi-layout.py`). They hold
  on the first three. At the time 32-bit x86 was refused at compile time:
  the batch channel view was 28 bytes there, not 32
  ([NEGATIVE_FINDINGS entry 27](docs/NEGATIVE_FINDINGS.md)). The entry above
  fixes it.
- **Each released profile's transmitted waveform is pinned by digest**
  (`Tests/CyrinxTests/ReleasedWaveformTests.swift`), so a change to shared
  modulation code cannot alter a released sound unnoticed.
- **A generated capture ending inside the frame now reaches the decode-failure
  path** in the Swift tests, on every registered profile.
- **The whole test suite runs clean under AddressSanitizer and
  ThreadSanitizer** (`./scripts/test-sanitizers.sh`): 108 XCTest cases and
  38 Swift Testing tests, with the C core instrumented, and no report from
  either. The script first proves each sanitizer catches a known defect.

### Why sparse payloads fail; scrambler plan

- **The zero-payload failure is the transmitter's amplitude clip.** An
  all-zero fill puts about 95% of data bins on one constellation point, the
  peak-to-RMS ratio rises from about 4.6 to 26 to 28, and the 3.3-sigma clip
  removes the peaks. With the clip off every tested pattern recovers every
  block on all five profiles. An all-0xff frame fails on profiles 3 to 5 as
  zeros do. Reproduction: `scratch/garage/zero_payload_mechanism.py`;
  [NEGATIVE_FINDINGS entry 26](docs/NEGATIVE_FINDINGS.md).
- **A scrambler was planned.** [docs/SCRAMBLER_PLAN.md](docs/SCRAMBLER_PLAN.md)
  proposed scrambled profiles under new IDs beside the existing five. The
  entry at the top records what has since been built.

### Research: acknowledged acoustic file transfers

- **Acknowledged acoustic file transfers, bench-coordinated.** A Mac delivered
  a 64 KiB file to a Pixel 7a and a Moto G (2026) with the file data and the
  acknowledgments both sent as sound, USB scheduling the turns, and the
  handset SHA-256 checked. Sending up to four frames per acknowledgment was
  faster than one in both run orders on both phones (Pixel 4.17 to 8.23 kbps,
  Moto 2.17 to 3.64 kbps in the repeat). Two observations per phone at each
  of those two settings, host load uncontrolled. Record:
  [docs/research/receiver-tracking-and-acoustic-acks-2026-11-22.md](docs/research/receiver-tracking-and-acoustic-acks-2026-11-22.md).
- **Whitening a sparse payload restored recovery over the air on one phone.**
  In one six-frame broadcast a Moto G (2026) recovered both 128-byte records
  after a reversible XOR mask and neither plain record; a Pixel 7a recovered
  both either way. Same record.

### Swift batch binding candidate and cross-binding replay

- **`BatchPHY`, an experimental Swift binding to the C batch contract**, with a
  migration example in [docs/BATCH_PHY.md](docs/BATCH_PHY.md). It is a
  candidate for plan item C3-06 whose merge gate remains open.
- **Cross-binding replay.** Nine fixtures give the same ordered block mask,
  receiver selection and payload bytes through direct C, Swift and Kotlin/JNI
  on both FFT backends. CI runs the digital subset and a reversed-mask
  negative control. Partial work toward C3-07 and C3-08; see the status ledger
  in [docs/CYRINX_3_PLAN.md](docs/CYRINX_3_PLAN.md).
- **Negative finding: sparse, zero-padded payloads did not decode.** With no
  scrambler in the codec, an all-zero frame and a 128-byte record followed by
  zeros recovered no blocks in digital loopback on all five registered profiles
  ([NEGATIVE_FINDINGS entry 26](docs/NEGATIVE_FINDINGS.md)). `BatchPHY.encode`
  rejects a short payload; the C entry point still zero-pads. No scrambler
  has been built.

### Local gates run on the current toolchain; simulator plan

- **Swift Format advanced to 604.0.0.** The tree needed no reformatting under
  the new version.
- **API inventory checker no longer depends on a build engine's private
  file.** Swift 6.4's default build engine does not write the
  `description.json` the checker read its compiler flags from, so it now
  extracts the Swift surface with `swift package dump-symbol-graph`. The
  inventory is regenerated on Swift 6.4.2: 808 symbols as before, nine
  declarations respelled by the compiler (nested types no longer qualified
  with `BulkPHY.`), no API change.
- Capture tools pull raw phone recordings into the retained directory instead
  of the checkout.
- Recorded that microphone choice depends on phone orientation and must come
  from listening to every microphone (roadmap rank 9, live record section 3),
  with the phone's own description of which channel is which.
- Roadmap entry and a first plan for a measured-channel replay simulator.
  Nothing built.

### Research: live two-microphone link, ranging, speaker matrix

- Live at 2.5 ft with the research receiver: combining the phone's two
  microphones carried 39.0 kbps Mac → Pixel (867 of 870 blocks, five runs);
  one microphone carried 17.5 kbps down and 12.6 kbps up. One desk position,
  two-frame bursts, decoded on the Mac
  ([record](docs/research/live-two-microphone-link-and-ranging-2026-11-10.md)).
- Added two-way acoustic ranging and a per-speaker path-matrix measurement
  under `scratch/garage/`.
- `ladder.py --speakers` compares arrangements of the Mac's two speakers. In
  this placement the right speaker alone decoded more blocks than both playing
  the same signal in all twelve paired runs on marginal cells.
- Fixed the Android HIL `playrec_pcm` command, which rejected a static output
  track before its buffer was written and so never ran.

### Research: pilot timing fit and blind clock correction

- Offline replay of the retained 2.5 ft captures found that the decoder's
  per-symbol pilot timing fit loses whole frames on wide, long symbols, in
  white-noise simulation as well as on hardware captures. A research build
  (`scratch/garage/clock_offset.c`) adds a coherent fit and a receiver that
  estimates and removes the clock offset from each frame's training symbols.
  With both, ten of the eleven five-times-repeated cells of that session decode
  all or all but one block with nothing hinted; the eleventh decodes 314 of 350. Replay of one desk session, not a live
  link ([record](docs/research/pilot-fit-and-blind-clock-correction-2026-11-10.md)).
- The shipped decoder is unchanged in behaviour: its two pilot-fit call sites
  now go through a macro that defaults to the existing fit.

### Audit fixes: BPSK mapping, chirp search cost, Android X25519

- Fixed the Python reference modem's BPSK mapping (`uint8` wraparound under
  NumPy 2 sent a 1 bit as +255). This was the whole of the "1-bit bins are
  broken" failure in issue #4; Negative Finding 12 is corrected. Digital
  loopback only; BPSK is unmeasured over the air.
- The C coarse chirp search now uses block FFT cross-correlation and then
  evaluates the few candidate lags exactly, so it returns the same lag as the
  direct loop it replaces. On an Apple M4, searching 10 s of 48 kHz audio fell
  from about 1,069 ms to about 7 ms. Not measured on a phone.
- Fixed the Android HIL `X25519`: the ladder used the wrong term with the
  curve constant, so it never produced RFC 7748 output and could not have
  agreed a key with the Apple side; it also threw on the all-zero private key
  the config holds when the envelope is off. It now passes the RFC 7748
  vectors. The envelope remains an unreviewed, off-by-default prototype.

### C3-03..05 reconstruction: versioned ABI, profile registry, batch contract

- Reconstructed the rejected `c3-02-05-batch-demod` branch work fresh against
  the reviewed contracts ([docs/reviews/C3_03_05_RECONSTRUCTION.md](docs/reviews/C3_03_05_RECONSTRUCTION.md)):
  a fixed-width versioned ABI base (`cyrinx_base.h`), a profile registry with
  SHA-256 wire identity over a domain-separated canonical serialization
  proved against a checked-in JSON source (`cyrinx_profiles.h`), and a batch
  capture contract with explicit strided channel views and caller-provided
  block validity (`cyrinx_batch.h`). Digital loopback and boundary coverage
  only; no OTA, streaming, or on-device claims. The new C surface is
  classified `experimental` in the API inventory until the C3-05 review
  freezes the v1 layouts.

### Documentation and claim-boundary corrections

- Replaced the unqualified C-ABI stability claim with the actual boundary: a
  public 2.x API, a versioned receiver contract, and an active ABI migration.
- Quarantined the optional Apple/Android HIL crypto envelope as an unaudited
  interoperability prototype. The implementation record now identifies the
  custom SHA-256 XOR stream, eight-byte sequence, eight-byte truncated HMAC,
  unauthenticated key exchange, and missing receive-side replay protection.
- Classified the headline Cyrinx 2 measurements as integrity-record evidence,
  not public replay, because the full raw captures, manifests, and frozen
  binaries are absent from the checkout. New comparative headline claims now
  require their replay bundle and command in the same change.
- Updated the Cyrinx 3 status ledger and research roadmap so branch-only work,
  simulator-only chat, stopped Rank 8 spikes, and the non-identifiable Rank 11
  audit are not presented as merged or active capabilities.
- Marked `walkthrough.md` as a historical legacy-HIL narrative and removed its
  current-product wording.
- Added a mechanical claims gate to prevent recurrence of the corrected
  compatibility, security, and legacy-HIL phrases.

## v2.0.0 — 2026-07-17 — Cyrinx 2.0 Pixel receiver and goodput campaign

- **Swift Format advanced to 603.0.0.** The strict `Sources`/`Tests` formatter
  pass remains clean under the current release. The repository keeps an exact
  formatter version because formatter output is not stable across releases; the
  pin is advanced deliberately rather than retaining 602.0.0 as a compatibility
  dependency.
- **The separate Cyrinx 2.0 follow-on whitepaper is published in-tree.** The
  11-page source/PDF records the 65.875 kbps same-schedule flagship, failed
  reliability gate, +347-block same-capture receiver replay, separately classed
  69.652 kbps zero-gap result, rejected branches, calibration limitations,
  ultrasonic asymmetry, implementation drift, and evidence-availability gap.
  The Cyrinx 1.0 paper remains a separate historical record.
- **Cyrinx 2.0 reached 65.875 kbps in the accepted Pixel schedule class.**
  The prospective Mac-to-Pixel campaign used five 64-symbol frames with four
  250 ms gaps, CP 96, pilot spacing 16, 64-QAM rate 2/3, 48 kHz stereo
  `UNPROCESSED` capture, Mac volume 50%, and waveform peak 0.18. All 16 runs
  completed; the candidate won 8/8 pairs (`p = 1/256`) and recovered
  4,215/4,280 ordered byte-identical blocks (98.481%). The paired 16-QAM
  control recovered 2,999/3,000 (99.967%), so the predeclared
  baseline-equivalent resilience gate failed. The result is 1.801× the
  accepted 36.571 kbps number, not almost tripled.
- **A separate zero-gap profile measured 69.652 kbps mean.** CP 96, pilot
  spacing 64, 64-QAM rate 2/3, and 96-symbol frames recovered 6,129/6,760
  blocks (90.666%), range 65.731–72.641 kbps, gross mean 68.636 kbps. The
  paired baseline recovered 4,509/4,520 (99.757%); all 16 runs completed and
  the candidate again won 8/8 (`p = 1/256`), but the resilience gate failed.
  This `five-frame-ota-sr48000-gap0-samples` class is not directly equivalent
  to the accepted 250 ms-gap schedule. Its mean is 1.9045×, or 90.45% above,
  36.571 kbps. Evidence: plan SHA-256 `8e5f1062dcccc42bbfac866a8659bf8d1884dd54bb054a9f42d944a1919e966b`,
  completed manifest SHA-256 `9846a33717c18e457169578217dbbdabe740eaa26c09965cb24ce128c9d1e462`,
  frozen decoder SHA-256 `c6e4e5adc0865a379dc036c549cef4cd91528152ffffa66ee2fdf9be47580956`.
- **The C receiver gained frequency-local known-pilot LLR reliability.** After
  affine pilot phase correction, an endpoint-replicated 11-pilot boxcar is
  linearly interpolated onto data bins and blended 25% global / 75% local with
  sync noise. Nonfinite observations become low-confidence erasures. A fixed
  72-byte receiver-contract ABI and deterministic edge/nonfinite tests pin the
  semantics for mono and MRC.
- **Fresh same-capture replay isolated the receiver contribution.** The local
  receiver recovered 4,215/4,280 candidate blocks versus 3,868/4,280 for the
  frozen global-only decoder: +347 blocks, all eight runs improved, none
  regressed. Payload bytes, CRC results, decoded bits, and Viterbi metrics are
  forbidden reliability inputs.
- **Pilot-only automatic diversity now ships in C.** Even pilot ordinals train
  the phase model; odd ordinals score primary versus MRC before demapping. The
  Pixel zero-gap confirmatory campaign selected MRC in 26/40 candidate frames
  and mic0 in 14/40, without payload or CRC leakage. Swift remains a thin C binding;
  Kotlin remains a legacy control decoder; Python is the research oracle and
  independent referee.
- **The campaign path was hardened before playback.** Dry and execute plans
  bind the target/APK/route/calibration, five Python implementation hashes,
  canonical C/KISS inputs, runtime receiver contract, behavioral challenges,
  integral-sample schedule, balanced order, and every planned failure slot.
  The decoder is built from retained source snapshots, content-addressed,
  read-only, and rehashed before/after playback. A separate comparator verifies
  capture/timing/payload identity for legacy/current replay.
- **Longer frames exposed a resilience limit rather than a free speedup.** A
  128-symbol zero-gap campaign reached 66.102 kbps but only 7,662/8,600 blocks
  (89.093%). Across separate sessions and configurations, that observed mean
  was only 0.34% above the fresh 64-symbol/250 ms-gap result; this is not a
  causal estimate of frame length or gap. Pilot residuals and CRC recovery
  degraded with session time while timing, capture level, and sync-derived SNR
  remained healthy. Naive fixed-comb pilot interpolation did not generalize to
  data bins, so a tracker was not shipped.
- **Additional full campaigns mapped the throughput/resilience frontier.**
  Pilot-16/64-symbol zero-gap measured 69.110 kbps at 97.009% block success;
  pilot-32 measured 68.960 kbps at 93.311%. A 600 Hz lower-band extension was
  rejected after its first predeclared screen recovered only 60/110 candidate
  blocks (39.948 kbps) versus a 77/77 baseline. Earlier CP 48, Pixel 64-QAM
  rate 3/4, and rate 5/6 screens also remained rejected.
- **Route-specific Swift factories replace a universal-fast-profile fiction.**
  `makeMotoG2026NearFieldHighGoodputProfile` pins the retained 46.915 kbps
  Moto CP240/p8/16-QAM/r3/4 geometry;
  `makePixel7aNearFieldFlagshipProfile` pins the schedule-comparable Pixel
  pilot-16/rate-2/3/64-symbol geometry, while
  `makePixel7aNearFieldPeakGoodputProfile` pins the separate zero-gap
  pilot-64/rate-2/3/96-symbol geometry. The old `makeCyrinx2Fast` spelling
  remains only as a deprecated evidence-limited CP96/rate-5/6 candidate. A
  recovered unversioned bench narrative reports 83.708 kbps, 5,356/5,360
  blocks, and a failed baseline-equivalent reliability gate, but the named
  ignored manifest and raw bundle are missing. It is recorded in the historical
  correction ledger, not promoted as a durable public benchmark. Inter-frame
  scheduling, automatic diversity input, and acoustic level qualification stay
  outside the PHY configuration.

## 2026-07-08

- **OTA re-validation of the diversity stack (A1 step 4) — the paper's
  robustness claims now demonstrated end-to-end in the live loop** (PR #52;
  docs/EXPERIMENTS.md 2026-07-06→08 table). Clean cell reproduced exactly
  (46.915 kbps post-sounding ordered PHY payload rate, 225/225, MRC never
  invoked — identical pre/post a Pixel OS
  update). Three defects invisible to digital calibration were found and
  fixed OTA: RS-floor false-erasure budget burn (first OTA contact decoded
  0/6 frames; errors-only decode now runs first → 9/9 at 138 bps, ×2.03 the
  June repetition floor); the floor gained a stereo tone-energy combining
  rung (non-coherent MRC analog, never worse than the best mic on all saved
  captures); and the sounder's single-mic EVM probe couldn't see MRC
  potential — it now probes library-MRC EVM (`via_mrc` tiers) with one 2×-CP
  retry before conceding to the floor. That retry was available but not
  invoked in the reverberant-overhang result:
  **11.366 kbps post-sounding QPSK PHY payload rate with 0/75 blocks decodable
  on either mic alone and 75/75
  MRC-rescued** (82× the floor it previously accepted). New diagnostic
  spike: `scratch/hw20k/mfsk_diag.py`.
- **swift-format gate green** (issue #25, PR #51): pinned 602.0.0, 890 → 0
  violations, 83/83 tests, formatting-only reformat.
- **Pre-public secret/PII sweep: CLEAR TO PUBLISH** (gitleaks + independent
  greps + per-blob strings over full history, all branches; only benign
  path-leak notes).
- **Whitepaper 25 → 26 pp:** §Robustness gains the OTA re-validation
  paragraph (the measured RS-floor number replaces "pending"; the live-loop
  MRC demonstration; the three digital-blind defects as a methods lesson).
  Site ladder/copy updated to match (138 bps floor, 75/75 MRC, 26 pp).
- **Site deployed to Cloudflare Pages** (`cyrinx.pages.dev`; custom-domain
  binding to cyrinx.org pending a dashboard action).

## 2026-07-02

- **Whitepaper revised (22 → 25 pp)** for flow, approachability, and the
  benchmark framing: restructured three-paragraph abstract; de-nested
  introduction; new frame-anatomy spectrogram figure generated from the
  reference modem (`scripts/gen-paper-figures.py`); "Building on this work"
  extension-points subsection; MRC-in-C-library and RS-floor results
  integrated with explicit measured-vs-digital labeling; and a new section
  "AI-Agent Development, and the Project as a Capabilities Benchmark" — a
  commit-trailer-documented era table (GPT-5.5 Feb–May: <0.3 kbps measured
  vs 20+ kbps claimed; Fable 5 Jun 9–10: 36.6/27.3 kbps; Opus 4.8 Jun
  10–12: 38.4 kbps payload-normalized historical console aggregate
  (historically reported as a 39.3 kbps coded-information rate) + robustness;
  Fable 5 Jul: library
  diversity + site), the verification-discipline analysis, five properties
  that make the task a hard-to-game agent benchmark, a scoring protocol
  (goodput delta + claims-integrity audit), and the honest limits of the
  n=1 comparison. Builds clean on BasicTeX via `lmodern`.
- **cyrinx.org website built** (Track C; deploy pending user auth on
  Cloudflare). Static, dependency-free single page in `site/`: the hero
  synthesizes a deterministic control-profile geometry illustration in-browser
  (chirp, guard, random-QPSK OFDM at 1.1–23 kHz and NFFT 2048/CP 768), renders
  its spectrogram on canvas, and plays it via WebAudio on click; it does not
  implement sync, pilots, payload mapping, FEC, or CRC. The interactive
  16-QAM/EVM constellation demonstrating the measured 64-QAM ceiling;
  graceful-degradation ladder; measured-results table with the honest goodput
  definition; prior-art section; whitepaper PDF. OpenGraph card generated
  from a real frame spectrogram (`scripts/gen-site-assets.py`); JSON-LD,
  sitemap, robots, cache/security headers. Rendering validated desktop +
  mobile via Chrome DevTools (clean console).
- **A2: two-mic MRC ported into the shipped C codec** (digital validation
  complete; OTA pending a bench). `cyrinx_bulk_demodulate2` implements
  per-subcarrier maximal-ratio combining exactly as the validated Python
  reference (`modem.demodulate_frame(rx2=...)`): identical payloads/block
  counts and EVM equal to 4 decimals on the same captures across the MCS/CP
  grid, including the null-fill rescue where mic0 alone decodes 0/N and MRC
  decodes N/N. Pinned by a new committed golden case (`qam16_r34_mrc`:
  complementary per-mic dead bands over distinct multipath, mic0-alone failure
  recorded in the manifest) on both KISS and vDSP FFT backends. Swift surface:
  `BulkPHY.decode(_:combining:)`. The adaptive loop's MRC escalation is now
  library-native end-to-end, and its per-rep accounting was fixed to
  per-block ordered verification (the old all-or-nothing payload check gave
  partial decodes zero credit). The single-mic path is bit-identical to
  before. 83/83 Swift tests + 23/23 Accelerate-backend tests green.

## 2026-07-01

- **A3 MFSK-floor FEC upgrade, digital complete** (OTA re-measurement pending
  a bench): Reed–Solomon RS(15,11) over GF(16) with detector-confidence
  erasures (`scratch/hw20k/rs16.py`) replaces the 3× repetition + majority
  vote in `mfsk.py`. One RS code symbol = one nibble = one 16-FSK tone
  decision; codewords block-interleaved across OTA symbols. **×2.06 net rate
  at the same symbol duration** (32 B frames: 68 → 138 bps by the airtime
  formula) and **more robust at the low-SNR edge**, not less (40 ms reverb,
  20 trials: at −3 dB SNR repetition decoded 5/20, RS 18/20 — the erasure
  flags exploit confidence the majority vote discarded). The whitepaper's
  measured 68 bps floor figure describes the repetition implementation.
- **A1 auto-MRC, digital steps complete** (steps 1–3 + 5 of
  [docs/A1_AUTO_MRC.md](docs/A1_AUTO_MRC.md)):
  - `scratch/hw20k/xcompat_validate.py` **proved the cross-compat hypothesis**:
    frames encoded by the library C codec decode through the Python reference
    RX (`modem.demodulate_frame`), mono and two-mic MRC, across the full
    MCS/CP grid the adaptive loop emits — including the null-fill case
    (complementary per-mic spectral notches: mic0 alone 0/N blocks, MRC N/N).
  - `clib.modem_cfg_from_clib()` bridges clib Cfg → `modem.Config` with a
    geometry-parity assertion between the two implementations.
  - `adaptive.py` coherent decode now escalates **clib-first → two-mic MRC**
    when the library single-mic decode is imperfect, with per-rep provenance
    (`clib_verified`, `mrc_rescued_blocks`, `decode_path`) in the JSONL;
    goodput accounting unchanged. Covered by a new offline
    `adaptive.py selftest`.
  - Remaining for A1: step 4, OTA re-validation across the orientation set
    (needs a bench).
- **PR #43 merged:** A1 auto-MRC execution plan recorded as
  [docs/A1_AUTO_MRC.md](docs/A1_AUTO_MRC.md) (docs only; implementation pending).
- **Environment reproduced on a second Mac (M1 Max MacBook Pro):** full Swift
  suite (80/80) and all `scratch/hw20k` offline selftests + the clib digital
  loopback pass. All prior *measured OTA numbers* remain M4-MacBook-Pro-specific;
  bench gain-staging constants do not transfer across Macs.
- Docs consolidated: `CHANGELOG.md` added; `ROADMAP.md` rewritten as the single
  forward-looking plan; `docs/NEXT_SESSION.md` folded into the two and removed.

## 2026-06-12 — Robustness/diversity layer, validated over the air

The link now degrades gracefully across placements — measured
**46.915 kbps post-sounding PHY payload rate (clean) → 11.366 kbps
post-sounding PHY payload rate (reverberant, rescued) → 68 bps (shadowed) →
never zero** where a naive receiver collapsed. A separate 5.154 kbps MRC probe
had CRC-only validation and no retained byte oracle; it was not a closed-loop
rung. Whitepaper folded it all in (22 pp). PRs #38–#42.

- **EVM-probe sounder** replaces repeated-pilot SNR estimation for MCS selection
  (fixes the systematic under-call; see EXPERIMENTS.md finding 3).
- **Distance sweep finding:** mic-position-over-keyboard, *not* distance, is the
  dominant axis on this bench; the best cell contributed to the historical
  38.4 kbps payload-normalized console aggregate.
- **Non-coherent MFSK floor modem** (`mfsk.py`): 68 bps floor that decodes at
  delay spreads where coherent CP-OFDM fails outright.
- **Decode-based mic selection + adaptive cyclic prefix** rescue reverberant
  high-SNR cells (RMS-loudness mic selection was picking the wrong mic).
- **Two-mic maximal-ratio combining validated OTA** (ROADMAP #15 at the time):
  combining beats selection; at `edge_below_laptop` MRC decoded 8/11 blocks
  where *each mic alone decoded 0/11* (`scratch/hw20k/mrc_validate.py`).
- Known gap at close: the robustness layer lives in the Python reference /
  bench loop, not yet in the shipped C codec (tracked as Track A in ROADMAP.md).

## 2026-06-11 — Library-native OTA exceeds the harness headline

First live bench session with the experiment harness (PRs #36–#37,
docs/EXPERIMENTS.md).

- **38.400 kbps payload-normalized library-native OTA aggregate** (16-QAM r¾;
  contemporaneous console output reported 375/375 across five independent
  one-frame trials):
  the shipped C codec (`libcyrinxbulk`) decoding over the air, exceeding the
  36.6 kbps Python-harness headline and retiring the paper's earlier
  "library only hit 12.8 kbps OTA" caveat.
  Earlier project material labeled this 39.3 kbps by counting CRC and fill in
  the numerator. Conditional on the console aggregate, five times 19,200
  payload bytes over five times 4 s is 38.400 kbps under the current metric.
  No matching machine-readable run record or raw capture was retained; the
  tracked 150/150 env-sweep row is a different run.
- **64-QAM r3/4 ceiling in this June cell:** 64-QAM r3/4 decoded 0/339 at
  EVM 0.173 despite 52 dB raw channel SNR — that profile was bounded by the
  effective-SINR/EVM floor (~15 dB), not raw channel SNR. This was not a
  universal constellation limit: the later Pixel Cyrinx 2.0 rate-2/3 profile
  closed at high goodput, with a measured resilience tradeoff.
- Adaptive-sounder repeated-pilot SNR estimation shown unreliable for MCS
  selection (pessimistic); led to the EVM-probe sounder (2026-06-12).
- Measured channel-response figure grid + whitepaper revision (19 → 21 pp).

## 2026-06-10 — Portable-C port, iOS parity, publication groundwork

The publication effort's Phase 0/1 (PRs #23–#34) plus the iOS HIL merge.

- **Portable C bulk-PHY codec** (`cyrinx_bulk`: DetRng, CRC-32, K=7
  convolutional FEC + puncturing, Gray QAM, OFDM over vendored KISS FFT behind
  the `cyrinx_fft` plan interface, soft Viterbi) — TX *and* RX — validated
  bit-exact / float-tolerant against committed golden vectors; Swift `BulkPHY`
  binding round-trips in pure Swift. vDSP/Accelerate FFT backend behind the same
  interface, validated against the same vectors.
- **First library-native OTA result:** 12.8 kbps QPSK r½, byte-verified, via
  `libcyrinxbulk` + `clib.py` (coupling-limited, not codec-limited — superseded
  2026-06-11).
- **iPhone 17 Pro Max parity** (docs/IOS_HIL.md): **36.57 kbps Mac→iPhone**
  (decoded on-device by `BulkDemod.swift`, bit-compatible with the Python
  reference) and **16.87 kbps iPhone→Mac** (iPhone speaker is band-limited to
  ≈11 kHz usable coherent band). `devicectl`-based device control (the iOS
  analog of `adb am`).
- **Ultrasonic-band investigation** (docs/ULTRASONIC_BAND.md): inaudible 96 kHz
  variant; iPhone speaker found phase-incoherent in the ultrasonic band.
- Repositioning-guidance API; crypto cost/security tradeoff analysis
  (docs/CRYPTO_TRADEOFF.md); adaptive sounder + MCS ladder (first iteration).
- **docs/NEGATIVE_FINDINGS.md** established: durable record of dead ends and
  disproved hypotheses.
- First whitepaper draft merged (17 pp).

## 2026-06-09 — Measured wideband bulk PHY (the headline result)

Merge of `acoustic-20kbps` (docs/ACOUSTIC_BULK_PHY.md).

- **36.6 kbps Mac→Pixel 7a** (decoded on-device by `BulkDemod.kt`) and
  **27.3 kbps Pixel→Mac**, historical expected-set byte-verified over-the-air
  metrics on a MacBook Pro M4, audible band, palm-rest geometry. The verifier
  did not retain decoded-record uniqueness, strict stream order, or scheduled
  slot attribution.
- Four physical-layer defects diagnosed and cataloged; diagnostic methodology
  and platform gotchas written up.
- README reframed as a research prototype with explicit originality and
  limitations sections; PRD-vs-as-built analysis (docs/PRD_VS_AS_BUILT.md).
- External project review recorded; its priorities drove the June work (see the
  review-feedback appendix in ROADMAP.md for per-item status).

## 2026-05-22 → 2026-05-24 — Handshake & sensing experiments

- 2×2 MIMO acoustic handshake experiment, channel-capacity broadcast, THD
  characterization.
- 10-byte capabilities handshake; transducer-calibration EQ curves; programmatic
  acoustic gain staging.
- Dynamic background room-tone noise notcher; closed-loop handshake.
- Curve25519 ECDH key exchange + CTR/HMAC envelope (experimental, unaudited —
  see SECURITY.md).
  - Correction (2026-08-27): the implementation uses a custom SHA-256-derived
    XOR stream and truncated HMAC, not a standard CTR construction.

## 2026-02-12 → 2026-05-08 — Ultrasonic transport stack (original strand)

- C core (`CCyrinx`) with stable ABI + Swift wrapper; bit-packed frame codec
  (CRC16/CRC32C), fragmentation/reassembly; half-duplex ping-pong MAC with ACK +
  selective retransmission; ARC gear state machine; stream-multiplexed transport
  API; in-memory linked transport for deterministic tests.
  - Correction (2026-08-27): this historical bullet overstated the boundary.
    The repository has a public 2.x API and versioned receiver contract, but the
    general ABI was not frozen.
- Apple audio scaffolds (RemoteIO iOS / AVAudioEngine macOS); Android HIL app
  with ADB automation; raw tone codecs (OOK/nibble/DTMF/Morse); vDSP OFDM-QPSK
  and D-CSS modulators; acoustic PHY bridge with dual-ZC sync.
- Net result: functional but slow as measured — **<0.3 kbps OTA** in the
  18.5–23.5 kHz band. This ceiling motivated the audible-band bulk PHY.
