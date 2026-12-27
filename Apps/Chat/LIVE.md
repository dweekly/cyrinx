# The chat sample on the live link

## In plain English

The chat apps for the Mac, iPhone and Android can run on the experimental
live link (`docs/LIVE_LINK.md`) instead of their simulated transport: the two
devices find each other over sound, connect, and each typed message travels
as a chat envelope (`ENVELOPE.md`) inside one link message. Each message shows
the link's real progress: queued, then transmitting while its frames play,
then delivered only when the other side's receipt confirms
it holds exactly those bytes, or failed with a reason.

Two Android phones have exchanged texts, contact cards and small pictures with the
present app ([measured times](#two-phones-in-a-garage-2026-12-25)). No run of the Mac app
over the air is recorded since the link got its present protocol, and none of the iPhone app ever.

Before that, one chat message each way crossed the air between the Mac chat client and
each of two Android phones, on one desk on 2026-12-01. Two earlier runs failed
because Android stopped the chat app while the phone was locked. That was an
earlier version of this code on a branch, before the link used its present
protocol, and the Mac side ran without its window
([record](../../docs/LAUNCH_PUSH_2026-11-30.md)). For the link under the apps, see
[the cold-start study](../../docs/research/cold-start-matrix-2026-12-02.md).
The tests here use no sound: a scripted fake link, and two real C links joined
in one process.

The apps build the repository's C code from source. Building them on a packaged
library instead is planned for 3.0.

## What is connected

| Piece | Mac | iPhone | Android |
|---|---|---|---|
| Adapter | `apple/CyrinxChatLive`, `LiveChatTransportClient` over a `LinkPort` | the same | `android/app/.../live/LiveChatTransportClient.kt` over a `LinkPort` |
| Link | `CLinkPort` over `cyrinx_link_t`; `DeviceLiveLink` on the default devices through `LiveLinkAudioIO` | the same, on the built-in microphone and speaker | `LiveLinkPort` over cyrinx-audio's `LiveLink` and `LiveLinkAudio` (built in place from `Apps/HIL/android/cyrinx-audio`) |
| Profiles | transmit 12, receive 14 and 12 | transmit 14, receive 12 and 14 | transmit 14, receive 12 and 14, stereo unprocessed capture |
| Selected by | `-chat.simulated false` (`CONTRACT.md` 5) | "Chat by sound" on the start screen, or `-chat.simulated false` from a computer | "Chat by sound" on the start screen (debug and preview builds), or `-e chat.simulated false` from a computer (debuggable builds only) |
| Speakers | toolbar menu or `-chat.speakers left\|right\|both` | both, or `-chat.speakers` | the phone's route |
| Microphone | audio-input entitlement; permission checked or requested before any audio opens | system permission dialog before any audio opens | system permission dialog before any audio opens; `RECORD_AUDIO` in the debug and preview builds, removed from the release manifest |
| Trusted launch | the app's own launch arguments | the person's tap; launch arguments only from a computer that the phone trusts | the person's tap, through the `.SoundChat` alias that other apps cannot start; from a computer: debuggable build, `adb shell setprop debug.cyrinx.chat.live 1`, and the `.LiveLaunch` alias (DUMP, shell only) |
| Lifetime | one window; closing it quits; Cmd-N starts a fresh live session | leaving the app says goodbye and ends the session; so does a call, an alarm or plugging in headphones, without the goodbye | the session ends about 10 s after leaving the app (up to 120 s after opening a system screen such as the picture picker), and its last sound plays out |
| Without a window | `chat-live-peer` (same model and adapter) | none | none |

The simulated pair stays the default on both platforms, and its golden traces
are unchanged.

**The iPhone app has never chatted by sound on a phone.** Its audio code has run only in Apple's simulator. On
2026-12-25 the app in one simulated iPhone (iOS 26.5) chatted with the same app in another, both playing to and
recording from one silent virtual sound device on a Mac: in 4 of 4 runs both texts were confirmed, 7.8 to 11.2 s
after the second app started. SIMULATED: there was no air, room, noise, loudspeaker or microphone in between, so
this says that the app, the link and the iOS sound code work together, and nothing about range or a real iPhone.
Whether its goodbye is still heard once the person has left the app is not known either.

## How link events become chat states

| Link (`cyrinx_link.h`) | Chat contract (`CONTRACT.md` 1) |
|---|---|
| `peer-found` | `peerFound`; a peer's id is its 4-byte wire id, the envelope `senderId` it uses |
| `peer-lost` | `peerLost(reason)`: `peerExpired`, `peerEvicted`, ... |
| connection `establishing` / `active` | `connectionChanged(connecting)` / `(connected)` |
| connection `closed` / `failed` | `connectionChanged(disconnected(reason))`: `timeout`, `superseded`, `transportFault`, ... |
| `send` command queued | `messageStatusChanged(queued)` |
| outbound `rendering` | `transmitting` (stays through `rendered` and `awaiting-receipt`) |
| outbound terminal `receipt-confirmed`, link SHA-256 equal to the envelope's | `delivered` |
| `receipt-confirmed` with any other hash | `failed(integrity)` |
| outbound terminal `failed(timeout)` or `failed(retries-exhausted)` | `failed(noAcknowledgment)` |
| `partial`, `cancelled`, `failed(remote-incomplete / remote-refused / ...)` | `failed(partial)`, `failed(cancelled)`, `failed(remoteIncomplete)`, ... |
| `unconfirmed` (sent in full, no receipt and no proof of loss: the peer may hold it) | `failed(unconfirmed)` |
| `rejected` for a send (`queue-full`, `not-connected`) | `failed(queueFull)`, `failed(notConnected)` |
| inbound `received`, claimed from the mailbox | decoded; `messageReceived` only for a valid envelope from the connected peer with an unseen id and a higher sequence; a skipped sequence is `messageGap` |
| lifecycle `failed` | `clientFailed(reason)` |

Received bytes are hostile: anything over 32,139 bytes, any decode error, a
sender other than the connected peer, the id of any message already in the
conversation, an older sequence or one more than 1,024 ahead of the last is
dropped and counted (diagnostics), never shown.

Peer text is displayed as plain text (never Markdown or links) through
`ChatDisplayText`, the same rule on both platforms: every code point of
general category format, line separator, paragraph separator, control
(except line feed and tab), private use, surrogate or unassigned, and every
Default_Ignorable_Code_Point (a fixed copy of Unicode's list: tag
characters, all variation selectors, the blank Hangul fillers U+115F, U+1160,
U+3164 and U+FFA0, joiners and invisible operators), is shown as a visible
`\u{XXXX}`. A zero-width joiner survives only between two emoji and U+FE0F
only directly after an emoji or a keycap base, so emoji sequences such as
families, flags and keycaps still render; subdivision flags (which use tag
characters) do not.
The sanitized form is also what accessibility labels read. The adapters never
log peer text. `fixtures/display-text.jsonl` (generated by
`fixtures/tools/generate_display_text.py`, expected outputs written by hand)
is read by both platforms' tests. Categories come from each platform's
Unicode tables, which can disagree on code points assigned in recent Unicode
versions.

## Where the live link and the contract differ

- No `degraded` and no `linkBudgetChanged`: the link reports no link quality.
  Live mode hides the budget badge rather than show the model's placeholder.
- The link elects roles and connects by itself once it hears a peer, so both
  ends pass through `connecting` (the contract's passive side does not), and
  `connect(toPeer:)` only accepts a discovered peer and shows `connecting`; it
  cannot choose a different peer while the link holds one.
- Retransmission is the link's: the session engine replays lost blocks for
  up to 16 rounds (docs/LIVE_LINK.md). A send that ends without a receipt is
  `failed(unconfirmed)` when all of it was sent and nothing proves a loss,
  `failed(partial)` when a loss is proven and some segments were acknowledged, and otherwise
  `failed(noAcknowledgment)`. A receiver acknowledges in its next turn, so an
  end that stops sooner makes its peer report a delivered message as
  unconfirmed (issue #205); the bench lingers for this: 45 s on a Mac, 90 s on Android.
- `peerLost` does not end the connection: the link has no liveness check.
- `disconnect()` and `stop()` end the session for the app at once (the contract's terminal state). The
  microphone and speaker stay open a little longer to tell the other device, which then shows
  `disconnected(remoteClose)`: up to 8 seconds for that, usually far less, and then until the link has
  stopped. SIMULATED, either device needs 1 to 4 seconds in a quiet chat. If the goodbye is not heard, or does
  not go out in time, the connection stays up at the other end until
  its own timeouts. A message that arrives meanwhile is confirmed to its sender but no longer shown.
- A cancel cannot recall frames already played; the message may still be
  delivered.
- Sequence scope is one link connection: a new connection restarts sequences
  at 1 at both ends (the Mac chat model still numbers its rows with its own
  counter; the Android rows take the wire sequence).
- Android: leaving the app (not rotating) for 10 seconds ends the live session,
  or for 120 seconds when the app itself opened the contacts app or the photo
  picker;
  relaunch to start a new one.

## Pictures

A picture goes as one to a few large messages ([`ENVELOPE.md`](ENVELOPE.md) §12).
The app sends one at a time and lets any waiting text go first, but a part already
on the air is not interrupted: in simulation, the receipt for a text queued
behind a four-frame part from a phone took up to 22 seconds. The app
offers three sizes. From a phone, "small", the first choice, fits two sound frames,
"medium" one part of four frames, and "large" three parts. A Mac's frames hold more:
there the sizes are one, two and three frames, always in one part. Two phones that hear each other clearly and
steadily use a dense sound instead, which holds "small" or "medium" whole; the times below are older than that.

A picture goes only to the device that was connected when you began to choose it. If
another one is connected by then, the picture waits and asks.

Times below are SIMULATED (engine as at commit 00a761bc, default settings), with two links joined in memory,
mild echo and no loss. They count from the connection to the receipt. For pictures between two real phones, see
[below](#two-phones-in-a-garage-2026-12-25). No picture to or from a Mac has
crossed the air yet.

| Picture | Phone to phone | Mac to phone |
|---|---|---|
| 5,361 bytes, small from a phone | 12 s | 9 s |
| 10,321 bytes, small from a Mac | | 9 s |
| 10,817 bytes, medium from a phone | 21 s | |
| 20,737 bytes, medium from a Mac | | 13 s |
| 31,153 bytes, large from a Mac | | 17 s |
| 32,451 bytes in three parts, large from a phone | 61 s | |

In an open conversation that is quiet, from sending to arrival, SIMULATED in the same way between two phones:
mean and worst of 20 sends at different moments. On average the receipt follows 1 to 2 seconds after
arrival. Either device may open the connection; the other may first have to wait for its turn.

| | From the device that opened the connection | From the other |
|---|---|---|
| A text of 100 bytes | 1.3 s (2.3) | 1.8 s (7.0) |
| 250 bytes, just too long for one short sound | 5.2 s (6.2) | 7.5 s (10.1) |
| A picture of 5,400 bytes | 9.6 s (10.6) | 11.9 s (14.5) |
| A picture of 10,800 bytes | 18.4 s (19.3) | 20.7 s (23.3) |

## Running it

Tests without sound:

```console
swift test --package-path Apps/Chat/apple/CyrinxChatLive
# two real links through JNI are among these too, with the C code built for your computer:
cd Apps/Chat/android && ./gradlew :app:testDebugUnitTest
# the same two links on a phone, no audio:
cd Apps/Chat/android && ./gradlew :app:assembleDebug :app:assembleDebugAndroidTest
adb -s SERIAL install -r app/build/outputs/apk/debug/app-debug.apk
adb -s SERIAL install -r app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk
adb -s SERIAL shell am instrument -w -e class com.dweekly.cyrinx.chat.app.live.LiveChatJoinedLinkTest \
    com.dweekly.cyrinx.chat.app.test/androidx.test.runner.AndroidJUnitRunner
# the Mac end and a simulated peer in one process, no audio:
swift run --package-path Apps/Chat/apple/CyrinxChatLive chat-live-peer --dry-run
```

At an acoustic bench only (plays and records):

```console
.venv/bin/python scratch/garage/chat_smoke.py --serial 38291JEHN00306 --speakers right
```

Two devices at once, with the results of both compared, is `scratch/chat_trial/chat_trial.py`. It and its earlier versions made the
runs [below](#two-phones-in-a-garage-2026-12-25), and the test planned for January uses it. Without `--run`
it only prints its plan:

```console
cd scratch/chat_trial
python3 chat_trial.py --apk app-debug.apk --picture photo.jpg --run        # text, card and picture, 3 runs each way
python3 chat_trial.py --bar --directions pixel-moto --apk app-debug.apk \
    --room NAME --distance "50 cm, both lying flat" --commit ID --run      # 10 cold runs of one text each way
python3 -m unittest test_chat_trial                                        # pretend phones, no sound; 16 minutes
```

It needs a Mac with `adb`, and `devicectl` for an iPhone. The two Android phones' serial numbers are written
into it. With an iPhone it has been tried only against a pretend one.

To try the Android app, you need an Android phone and a second device: another Android phone with the same
version of the app, or a Mac running Cyrinx Chat in live mode, built from this repository (below). Two phones
have chatted with it ([times](#two-phones-in-a-garage-2026-12-25)); a phone and a Mac have not yet, in its
present form. To install the phone's app without a computer: open the latest successful `linux-gates` run
on `main` in this repository's Actions tab, sign in to GitHub, download
`cyrinx-chat-android-preview`, unpack it, open the APK on an Android phone (9 or newer) and allow the
installation. Tap "Chat by sound" and allow the microphone. Nothing listens or plays before that tap.
GitHub's machine signs each build with its own debug key, so uninstall the old one before installing a
new one if Android refuses it. It is an experiment, not a release.

By hand from a computer: launch the Mac app with `-chat.simulated false` (it asks for the
microphone first) and the phone app with
`adb shell setprop debug.cyrinx.chat.live 1` then
`adb shell am start -n com.dweekly.cyrinx.chat.app/.LiveLaunch --es chat.simulated false`
(debuggable builds only; the property and the shell-only `.LiveLaunch` alias
(DUMP permission) are the trusted-launch gate, so another
app's intent cannot start recording; API 28 or later); type on either side
once both show connected.

App-only launch arguments (not in `CONTRACT.md` 5's registry):
`chat.speakers` (Mac and iPhone), and for the bench `chat.live.sendText`,
`chat.live.result` (Mac: a path; Android: a file name in the app's files
directory; iPhone: a file name in the app's Documents) and `chat.live.seconds`. The bench can also send
`chat.live.sendCard` (`1`: a made-up contact card) and
`chat.live.sendPicture` (a picture's file name in the same directory, sent at
`chat.live.pictureSize`: `small`, the default, `medium` or `large`), one after
the other with `chat.live.pause` milliseconds between them (default 0), and
waits for `chat.live.expect` things to arrive (default 1). Its result then lists
when each was asked for, seen and ended, a picture's size, and when the link's
counts of sounds changed. On Android it also says how the phone opened its microphone and how
many samples it is known to have dropped (`capture_frames_lost`, a lower bound).

## Two phones in a garage (2026-12-25)

A Pixel 7a and a Moto G in a garage, both at full media volume, the app as at commit 8d47b4d6, started by
the bench above. In each of 14 runs one phone sent a text (70 or 71 bytes), a made-up contact card (114
bytes) and a picture, each once the one before was confirmed. All 42 arrived and were confirmed.
In runs 7 to 10 the sender waited 3 s before the card and before the picture. Seconds from sending to
seen on the other phone, and to confirmed on the sending one:

| Run | From | Connection opened by | Sender connected after | Text | Card | Picture, bytes | Picture | Goodbye heard after |
|---|---|---|---:|---:|---:|---:|---:|---:|
| 1 | Pixel 7a | sender | 4.4 | 1.7 / 3.1 | 1.7 / 3.0 | 5,078 | 10.4 / 12.8 | not heard |
| 2 | Moto G | sender | 4.6 | 1.7 / 3.0 | 1.8 / 3.1 | 5,078 | 10.2 / 12.7 | 1.2 |
| 3 | Pixel 7a | receiver | 9.7 | 1.7 / 3.1 | 1.8 / 3.1 | 5,078 | 10.3 / 12.7 | 1.1 |
| 4 | Moto G | receiver | 8.0 | 1.8 / 3.1 | 1.8 / 3.1 | 5,078 | 10.3 / 12.7 | 1.2 |
| 5 | Pixel 7a | sender | 4.9 | 1.7 / 3.1 | 1.7 / 3.0 | 5,078 | 10.4 / 12.9 | not heard |
| 6 | Moto G | sender | 3.7 | 3.9 / 5.3 | 1.8 / 3.2 | 5,078 | 10.2 / 12.6 | 1.1 |
| 7 | Pixel 7a | receiver | 6.3 | 1.8 / 5.9 | 1.7 / 3.1 | 5,078 | 10.4 / 14.7 | 1.1 |
| 8 | Moto G | receiver | 14.9 | 1.7 / 3.1 | 1.7 / 3.1 | 5,078 | 10.2 / 14.5 | 1.1 |
| 9 | Pixel 7a | receiver | 5.7 | 1.7 / 3.0 | 1.7 / 3.0 | 5,078 | 10.5 / 14.8 | 1.1 |
| 10 | Moto G | receiver | 6.5 | 1.8 / 3.1 | 1.6 / 3.0 | 5,078 | 10.3 / 14.5 | 1.1 |
| 11 | Pixel 7a | receiver | 6.8 | 1.8 / 3.2 | 1.7 / 3.1 | 8,461 | 16.3 / 19.0 | 1.2 |
| 12 | Moto G | receiver | 5.1 | 1.8 / 3.1 | 1.7 / 3.0 | 8,461 | 16.1 / 18.5 | 1.2 |
| 13 | Pixel 7a | receiver | 8.0 | 1.7 / 3.1 | 1.8 / 3.1 | 21,318 | 40.6 / 43.0 | 1.1 |
| 14 | Moto G | sender | 4.4 | 1.7 / 3.1 | 1.7 / 3.1 | 21,318 | 40.5 / 42.8 | 1.2 |

"Seen" compares the clocks of two phones, which were matched to between 0.04 and 0.06 s. What stands out,
with causes read from the times of the sounds and not proven:

- Two goodbyes were not heard. In both runs the staying phone began a sound of its own at about the moment the
  goodbye was in the air. It still showed itself connected when its record ended 23 s later. The bench ended the receiver
  at a fixed time (90 s after its start in runs 1 to 10, at most 120 s in 11 and 12), so 2 in 14 is not a natural
  rate.
- Run 6: the text waited for one more exchange of turns, because the link had just sent a control sound.
- Run 7: the receiver took the text's sound for a long one as well, and confirmed 2.8 s late.
- Run 8: both phones called at the same time and neither heard the other.
- With the 3 s pause the picture is seen as soon but confirmed about 2 s later: one more exchange of turns.

Earlier the same day the same phones ran two older versions. Seconds, lowest to highest, "seen" only for the
card and the small picture without a pause:

| Commit | Runs with these | Card, sender opened | Card, receiver opened | Small picture, sender opened | Small picture, receiver opened |
|---|---:|---:|---:|---:|---:|
| 35f9bbfe | 6 | 1.7 to 2.1 | 4.1 to 8.5 | 10.4 to 10.5 | 15.2 to 15.9 |
| 40c60683 | 6 | 1.7 | 4.1 to 4.2 | 10.4 to 10.7 | 15.0 to 15.5 |
| 8d47b4d6 | 6 | 1.7 to 1.8 | 1.8 | 10.2 to 10.4 | 10.3 |

In between, the phone that had not opened the connection was allowed to send longer messages without waiting for
its turn, each phone keeps its turn for a moment after a receipt, and the bench asks for the next message sooner.
How much each of these contributed was not measured. All 18 messages of the first version and all 33 of the second (11 runs) were confirmed too.

**The same 14 runs with commit 0951e651, later that day:** all 42 messages were confirmed again. Seconds from sending
to confirmed: text 3.0 to 3.3, card 3.0 to 3.2, small picture 13.5 to 17.5 and once 28.7, medium 18.9 and 20.2, large
47.4 and 47.9. Pictures were slower than in the table above. The long sounds followed each other about every 4.9 s instead of
4.4, and in three runs the first sound of the picture did not come and the picture was announced a second time.
[PR 387](https://github.com/dweekly/cyrinx/pull/387) fixed the causes: a phone decoded its own long sounds, and took an echo of its own
short sound for one. One goodbye of 14 was not heard: the staying phone had begun to speak 0.3 s after it.

**The 14 runs once more, with commit 5a04eb67** (that fix, and PR 382, which puts the announcement and the change of turn
inside the last long sound): all 42 messages arrived once and were confirmed, and all 14 goodbyes were heard. Text and card 3.0 to 3.1 s.
Pictures, seconds from sending to seen on the other phone, and to confirmed:

| Picture | From the Moto G | From the Pixel 7a, sturdy sound | From the Pixel 7a, dense sound |
|---|---:|---:|---:|
| 5,078 bytes | 5.2 to 7.5 / 9.4 to 11.7 (5 runs) | 10.4 to 12.8 / 14.5 to 17.0 (4 runs) | 5.2 / 9.5 (1 run) |
| 8,461 bytes | 5.2 / 9.4 (1 run) | 16.3 / 20.6 (1 run) | |
| 21,318 bytes | 13.4 / 17.6 (1 run) | 40.7 / 44.8 (1 run) | |

The Moto used the dense sound in all seven runs, the Pixel in one of seven; which sound it was is read from the number of
sounds. Confirming a picture took 4.1 to 4.3 s after it was complete, about 1.8 s longer than before.
The Pixel heard the Moto just below the clarity of 15 dB that the dense sound then needed (next paragraph).

**14 runs with a lower limit** (f4e6f671: 14 dB, and at most 1.5 dB between the last four short sounds instead of 0.6): all
42 messages arrived once and were confirmed. Both phones used the dense sound every time. Before a picture the Pixel's least
value was 14.5 to 15.1 dB, the Moto's 15.2 to 15.6. **Eight more runs with small pictures** (b167b4c2) added a wait of up to 0.2 s in which
the receiving app can answer: the receipt and the app's "picture is good" then go in one sound. All 24 messages were confirmed, and a picture
was confirmed 1.6 s after it was complete instead of 4.1 to 4.3. Seconds from sending to confirmed:

| Picture | From the Moto G | From the Pixel 7a | With the wait, both ways |
|---|---:|---:|---:|
| 5,078 bytes | 9.4 to 9.5 (3 runs) | 9.4 to 9.5 (3 runs) | 6.8 to 6.9 (5 runs), 9.2 to 9.3 (3 runs) |
| 8,461 bytes | 9.4 and 9.5 | 6.8 and 11.9 | not tried |
| 21,318 bytes | 17.5 and 17.6 | 17.6 and 17.7 | not tried |

The three slower runs, and the 11.9, began one turn late: the Pixel sent a short sound first, on a connection that the Moto had opened. The 6.8 of the
medium picture came without the wait, because the app's answer happened to be in time. In three of these 22 runs the text also went one turn
late, 5.2 to 5.3 s instead of 3.0 to 3.2. One goodbye was not heard and one is uncertain.

**24 runs with small pictures, two fixes for sounds that began one turn late.** With
[PR 404](https://github.com/dweekly/cyrinx/pull/404) (67ee128e, 8 runs) no picture was late, but the first text still was in
two runs: the Moto had begun a short sound at the moment it reported itself connected. With
[PR 407](https://github.com/dweekly/cyrinx/pull/407) as well (375093ce, 16 runs, 12 with the Moto sending) no text was late;
before, 5 of the Moto's 15 were. (Two later changes in
that PR, to how missed answers are counted and to two first texts at once, were tried in simulation only.) In all 24 runs the picture was confirmed after 6.7 to 7.1 s, all 72 messages arrived once
and were confirmed, and every goodbye was heard. In the last 16 a text or contact card was confirmed after 2.9 to 3.1 s.
The test sends its text the moment the phones are connected; somebody who sends later can still wait for the next turn.

**18 runs with the 3.0.0-beta.1 code** (e6977dc6, 2026-12-26; plan and pass rules fixed before the first run, every run counted). Ten
fresh starts with a text each way all met January's rule (below): both texts confirmed 9.1 to 24.1 s after the second app's start, median 12.0. In
eight more runs both phones sent a text on connecting and one then sent a card and the small picture: all 32 messages arrived
once, texts confirmed after 3.2 to 3.5 s, cards 3.1 to 3.2, pictures 6.8 to 6.9. None of the 36 first texts was a turn late. Two runs took 19 to 24 s
to connect, because neither phone heard the first five sounds. One goodbye of 18 was not heard, and that phone showed "connected" for about 23 s more, until the run ended.
The slow connections were bad luck, not a
fault: in the 137 kept garage runs, 418 of 419 calls that overlapped nothing were heard once both apps ran. In 26 runs both phones called within
about 0.7 s of each other before connecting, and then almost always neither heard the other; each time costs about 4.6 s, and it happened twice in both slow runs. Two
phones calling at random moments, 2 to 8 s after their last call, collide about that often (simulated 4,000 times).
The two texts never competed: the phone that opens the connection is connected about 2 s earlier, and the other sends when that first text
arrives. Two people pressing send at the same moment later on was not tried.

**A rehearsal of the test planned for January, with 0951e651:** both apps started fresh, one short text each way, 10
runs with the rule fixed beforehand that 9 must have both texts confirmed within 60 s of the second app's start, and
none may arrive changed or be reported delivered when it was not. All 10 met it, after 9.7 to 16.2 s (median 12.1).

This is one placement. The distance, the noise and whether the phones were moved were not recorded, and
it says nothing about a noisy room or a phone in the hand.

## What should change elsewhere

- The link: a way to ask for a connection to a chosen peer, a link-quality
  estimate the chat could show as its budget, and a liveness check.
- The contract: a reason vocabulary that includes the link's endings, and a
  way to say "no budget known".
