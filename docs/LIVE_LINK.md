# The live link

## In plain English

Until now the pieces that turn audio into messages existed separately: a
transmitter that plays frames, a receiver that finds and decodes them, and a
session engine that keeps track of who is nearby. The live link puts them in
one C object, `cyrinx_link_t` (`Sources/CCyrinx/cyrinx_link.c`), so that two
devices can find each other, agree which of them leads, connect, and send each
other a message, and say exactly what happened to it: whether every frame was
played, whether the other side confirmed it had the whole message, or which
parts went missing.

It runs the same way on a Mac (`cyrinx-air-link`) and on an Android phone (the
HIL app's `link` command), with all the decoding and encoding done on the
device that plays or records the sound.

What is shown so far is simulation only. Two links joined by a simulated
acoustic channel deliver messages in both directions with receipts, report
partial delivery when audio is lost, and give the same bytes every time for the
same seed. On both bench phones, two links running inside the app, with no
audio, did the same. No message has crossed real air through this code yet;
`scratch/garage/link_smoke.py` is the bench run that would show it. Nothing
here is qualified, and parts of it (role election, connections, transfers) are
a stand-in for session-engine work that has not landed.

This document describes the whole live-link change, which lands as a stack:
the header first (#156), then the core (#157), the transfer stand-in and its
tests (#158, #159), the Mac tool (#160) and Android with the bench script
(#161). A checkout of an earlier part of the stack has only what that part
adds.

## What is connected to what

```text
 application (cyrinx-air-link, the Android link command, tests)
   | commands: start, stop, send, cancel      events, mailbox claims
   v                                          ^
 cyrinx_link_t  (worker thread: cyrinx_link_service)
   |-- session engine (cyrinx_session.h): lifecycle, beacons, peers
   |     effects executed by the link: OPEN/CLOSE_BEARER, ARM/DISARM_TIMER, TX_CONTROL
   |     inputs fed by the link: EFFECT_RESULT, TIMER_FIRED, CONTROL_RECEIVED, TX_DONE
   |-- stand-in: role election, CONNECT/ACCEPT, fragmented messages, receipts
   |-- transmit scheduler -> streaming transmitter (cyrinx_stream_tx.h)
   |                         [MFSK bearer: control frames rendered from a link buffer]
   '-- receive path <- streaming receiver (cyrinx_stream_rx.h)
                       [MFSK bearer: + control receiver (cyrinx_control.h)]
   ^ real time: cyrinx_link_push_capture / cyrinx_link_render (audio threads)
 Apple: CCyrinxAudioBridge -> LiveLinkAudioIO     Android: LinkNative JNI -> LiveLinkAudio
```

The link owns one engine, one transmitter, one bulk receiver and, for the MFSK
bearer, one control receiver. It holds the engine's single observation cursor
and turns each commit into link events (lifecycle, peer found or lost) and into
inputs to the stand-in.

## Threads and the clock

| Role | Calls | Restrictions |
|---|---|---|
| Capture (real time) | `cyrinx_link_push_capture`, `cyrinx_link_declare_gap` | one thread; copies into the receivers' rings, no allocation, lock, wait, log or decode |
| Render (real time) | `cyrinx_link_render` | one thread; copies prepared PCM or silence |
| Worker | everything else: commands, `cyrinx_link_service`, `cyrinx_link_poll_event`, `cyrinx_link_claim`, `cyrinx_link_mailbox_peek`, `cyrinx_link_snapshot` | one thread of the caller's choosing |
| Exclusive | `cyrinx_link_create`, `cyrinx_link_destroy` | no other call in progress |

Time is the sample clock: the larger of the frames captured (gaps included) and
the samples rendered, divided by 48 (one tick is 1 ms at 48 kHz). The link never
reads a wall clock. A test that drives two links with the same samples and the
same call pattern gets byte-identical events.

Commands only enqueue; `cyrinx_link_service` applies them in order with every
other input, so a send is admitted, or refused with a reason, at one point in
the event order. Stopping needs the audio to keep running until the link is
`stopped`, because the transmitter's flush takes effect in its next render
call. Wait for the lifecycle in `cyrinx_link_snapshot`, not only the event,
which a full event queue can drop. Both tools wait for the `stopped` event for at most 10 s.

Half-duplex. The link does not decode its own transmissions as a peer's. It
remembers the sample ranges of its last 16 transmissions and drops any received
frame that overlaps one, widened by `self_gate_margin_samples` (default 9600,
200 ms) on each side (`self_frames_gated`). Because the capture and render
clocks of a real device are offset by its latency, a frame that escapes the
position gate is also dropped by sender id (`self_frames_by_id`); the tests
check both, the second with the gate disabled.

## Bearer mapping and airtime

Chosen at create (`config.bearer`). The default is the frame bearer, because
desk OFDM frames are what has crossed 20 cm and 63 cm of air in both directions
(docs/research/desk-distance-2026-11-30.md), while the MFSK control bearer did
not deliver phone-to-Mac at its 120 ms symbol in simulation on measured rooms
(docs/CONTROL_BEARER.md).

| Bearer | What carries a control message | Airtime per control message | Receiver |
|---|---|---|---|
| `CYRINX_LINK_BEARER_FRAME` (default) | one frame of the transmit profile, zero-filled | profile 12: 190,464 samples, 3.97 s; profile 14: 202,752 samples, 4.22 s; plus 0.1 s lead-in from idle and 0.05 s tail | the bulk receiver |
| `CYRINX_LINK_BEARER_MFSK` | one control-bearer frame, beacon class (16-byte slot) | S120_K45 1.13 s, S240_K165 2.09 s, S360_K285 3.05 s (CONTROL_BEARER.md) plus the same padding | a control receiver beside the bulk receiver |

Every control message fits 16 bytes so that it fits the MFSK beacon slot: the
engine's beacon is 16 bytes, CONNECT 15, ACCEPT 13, RECEIPT 15. With the frame
bearer a 15-byte message costs a whole 4-second frame, which carries 2,816
(profile 14) or 10,752 (profile 12) bytes. That is the price of using the
signal that is known to work. Data always travels in bulk frames.

A successful exchange of one short message each way costs, on the frame bearer,
about eight frames: one beacon each, CONNECT, ACCEPT, two data frames and two
receipts. That is roughly 33 s of airtime, before discovery's random beacon
slots and the turn-taking holdoffs.

The engine's discovery timings were set for the MFSK beacon's 1.1 s. The link
passes its own through the engine's configuration instead: beacon interval
10 s plus up to 10 s of jitter, peer expiry 90 s, and a listen-before-talk
guard equal to `turn_guard_ticks`. No engine code was changed for the airtime.

## The stand-in for role election, connections and transfers

The plan puts role election (C3-18), message transfer (C3-19) and receipts
(C3-22) in the session engine, the "one protocol authority". None of those has
landed there, so the link carries the thinnest version that makes an exchange
possible. It is written to move into the engine, and its wire format is not a
promise.

- **Election.** When the engine reports a peer, the endpoint whose (role nonce,
  wire id) is larger is the initiator. Both values come from the engine's
  ephemeral identity and the peer's beacon, so both ends compute the same answer.
- **Association.** The initiator sends CONNECT with a random 16-bit token, up to
  `connect_attempts` times, each waiting `connect_timeout_ticks` after the
  CONNECT's last sample. The responder answers ACCEPT and becomes active when
  its ACCEPT has been rendered; the initiator becomes active when it decodes the
  ACCEPT. A repeated CONNECT with the same token gets the ACCEPT again. One
  connection at a time. A failed election is retried on the peer's next beacon.
- **Messages.** A message of 0 to `max_message_bytes` is cut into at most 32
  fragments of the transmit profile's capacity minus 38 bytes. All fragments
  are queued at once, so they play back to back. The default delivery mode asks
  for a receipt. `CYRINX_LINK_SEND_BEST_EFFORT` ends at the last rendered sample
  instead.
- **Receipts.** When the receiver has decoded the last fragment, or its
  reassembly timer runs out, it answers with a RECEIPT: complete, partial with
  a 32-bit mask of the fragments that arrived, refused (mailbox full), or
  integrity failure. A complete message is admitted to the mailbox before the
  receipt is sent.
- **Turns.** Responses (ACCEPT, RECEIPT) go first. The initiator may start a
  message `turn_guard_ticks` (500 ms) after the last channel activity; the
  responder waits `responder_holdoff_ticks` (6 s), so the two do not start
  together. Nothing starts while a receiver has found a preamble that is not the
  link's own (carrier sense), and nothing but a response starts while the link
  waits for one. While connected, the engine's beacons wait until the channel
  has been quiet for 9 s and nothing is queued, so discovery cannot starve the
  connection. The engine receives `TX_DONE` later and schedules its next beacon
  a full interval after that.

### Transfer states

These are the states of the semantic contract (section 6), with these
outcomes:

| Situation | Sender | Receiver |
|---|---|---|
| Delivered | accepted, rendering, rendered, awaiting receipt, terminal `receipt-confirmed` (mask full) | receiving, terminal `received`, message in the mailbox |
| Some fragments lost | terminal `partial` with the receiver's mask | terminal `partial` with the same mask; nothing in the mailbox |
| Every fragment lost, or the only fragment | terminal `failed` (`remote-incomplete`, or `timeout` if no receipt arrives) | no transfer (none is created before a valid fragment) |
| Cancelled before any frame was rendered | `cancelled` (before render) | nothing |
| Cancelled during or after rendering | `cancelled` (during render, with the rendered sample range, or after render) | whatever it decoded: `partial`, nothing, or, when the frames had all arrived, `received`. A cancel does not reach the peer and cannot withdraw a delivered message, so after a cancel the message may still have been delivered |
| Stop | at the endpoint that was stopped: every open transfer `cancelled`, connection `closed`, then `stopped` | nothing is sent on stop: the peer's connection stays active, and its open transfers end by their own timeouts. Stop each end separately |

Partial bytes are never handed to the application as a message.

### Wire format, link version 1

Multi-byte fields are big-endian.

- Every bulk frame the link sends starts with `C7` and a kind byte: 1 engine
  control, 2 link control, 3 data. Any other kind is a foreign frame.
- Control envelope (kinds 1 and 2, frame bearer only): `C7`, kind, a 16-bit
  length, the message, then a CRC-32 (zlib) over everything before it. Kind 1
  carries only engine messages and kind 2 only link control messages; the
  receiver dispatches by kind. On the MFSK bearer there is no envelope, and
  the first byte of the message tells the two apart.
- Link control messages: `C1` CONNECT (sender u32, target u32, nonce u16,
  token u16), `C2` ACCEPT (sender, target, token), `C3` RECEIPT (sender,
  transfer u16, status u8, count u8, mask u32), each ending with a
  CRC-16/CCITT-FALSE. The first byte never equals the engine wire's `0x11`.
- Data fragment (kind 3), a 34-byte header, then the fragment bytes and
  their CRC-32 (zlib):

  | Offset | Size | Field |
  |---|---|---|
  | 0 | 1 | `C7` |
  | 1 | 1 | kind, 3 |
  | 2 | 1 | flags: bit 0 receipt requested |
  | 3 | 1 | fragment index |
  | 4 | 1 | fragment count, 1 to 32 |
  | 5 | 1 | zero |
  | 6 | 4 | sender wire id |
  | 10 | 4 | target wire id |
  | 14 | 2 | transfer number, nonzero |
  | 16 | 4 | message length |
  | 20 | 4 | message CRC-32 |
  | 24 | 4 | fragment offset: index times the sender's fragment capacity |
  | 28 | 2 | fragment length: the capacity, or the remainder for the last |
  | 30 | 2 | zero |
  | 32 | 2 | CRC-16/CCITT-FALSE of bytes 0 to 31 |

  The header lies in the frame's first 256-byte block, so a frame whose later
  blocks were lost still says which fragment it was.

### Unauthenticated input

Everything a peer sends is unauthenticated: anyone within earshot can claim any
wire id. The link limits what such a sender can do:

- One connection and one reassembly at a time.
- A fragment is accepted only at the place its index fixes: offset equal to
  index times the peer's fragment capacity, and length the full capacity or the
  exact remainder. The count must match the length, and both are bounded before
  anything is copied.
- A stored fragment is never overwritten, and the reassembly buffer is wiped
  when a reassembly starts or ends, so no byte of one message can complete
  another. A test forges such fragments after a real message and fails on the
  code before this rule.
- A repeat of any of the last 16 messages decided on the connection (by
  transfer number) is ignored, also while another message is being received.
  An older repeat is not recognised and can be delivered again: there is no
  replay protection, and an application that must not act twice on one
  message has to recognise repeats itself.

It cannot stop a forged message that is otherwise well formed, a forged receipt,
or a jammer. Received text is escaped before either tool prints or logs it
(`LiveLinkText.terminalSafe`, `LinkText.terminalSafe`); the JSON logs keep the
raw text.

## Limits

| Resource | Limit | When full |
|---|---|---|
| Message | `max_message_bytes`, 1 to 65,536, and at most 32 fragments | `send` refused with `INVALID_ARGUMENT` |
| Accepted outbound messages | `outbound_capacity`, 1 to 16 (default 4) | `rejected` event, `QUEUE_FULL` |
| Mailbox | `mailbox_capacity`, 1 to 16 (default 4) | inbound `failed(mailbox-full)`, receipt `refused` |
| Commands | `command_capacity`, 1 to 64 (default 16) | the command call returns `ERR_BUSY` |
| Events | `event_capacity`, 1 to 256 (default 64) | dropped and counted; one `events-lost` event follows as soon as a slot is free. Mailbox entries are unaffected, and `cyrinx_link_mailbox_peek` finds one whose events were lost |
| Pending transmissions | 32 | an engine message gets `TX_DONE` with a failure; a link message is dropped and its timeout recovers |
| Own-transmission history | 16 ranges | the oldest is forgotten |
| Clock positions | below 2^62 samples | the real-time call is refused and changes nothing |

Memory: the link allocates only in `cyrinx_link_create`, through the injected
allocator when one is given, which also goes to the engine and the bulk
receiver. The transmitter and the control receiver take no allocator and use
the C library's at create. After create the link itself allocates nothing; the
transmitter's prepare and the receivers' decode allocate transient memory on the
worker, as their own documents say. Most of a link's memory is the
transmitter's queue and two prepared frames (its `context_bytes` bound in
`cyrinx_stream_tx.h`) and the receiver's history; the link's own share is its
command, outbound, mailbox and reassembly buffers, each `max_message_bytes`.
The total has not been measured.

## Tests

All in Swift Testing, under `Tests/CyrinxTests`, and run by
`./scripts/test-sanitizers.sh` like the rest of the suite.

- `LinkVirtualChannel.swift` joins two links: each end hears the other after a
  delay, with one echo, seeded noise, an optional clock offset by linear
  resampling, and optional silenced spans. It also hears its own output. Only
  the sample clock drives it.
- `CyrinxLinkExchangeTests`: delivery with receipts both ways for 1 byte, one
  full frame and three frames; a 40 ppm clock offset with stronger echo and
  noise; simultaneous and staggered starts converging on complementary roles;
  1.5 s of silence inside the middle frame of three giving `partial` (mask
  0b101) at both ends and nothing in the mailbox, and inside a one-frame
  message giving `failed`; cancel during and before render; the MFSK bearer at
  S120_K45; stop mid-session.
- `CyrinxLinkHostileTests`: the forged-fragment test above.
- `CyrinxLinkContractTests`: layouts, every configuration refusal, NULL and
  out-of-range arguments, command and event queue limits, allocator calls only
  at create, noise, NaN and infinities, and self-reception with and without the
  position gate.
- `CyrinxLinkDeterminismTests`: 100 seeds each run twice over their first 20 s
  (start, beacons, discovery, election, usually the CONNECT), compared byte for
  byte over every event and every rendered sample. Three seeds are compared the
  same way through a whole exchange. Running all 100 through an exchange took
  about 20 CPU minutes in a debug build, too long for the sanitizer runs.
- `LiveLinkTextTests` and the Android `LinkTextTest`: escape sequences, C1
  controls and bidirectional overrides become visible.

In the debug build on an Apple M4 Max, a two-link exchange of one short message
each way took about 40 to 50 s of simulated audio and 5 to 7 s to compute.

## Tools

```sh
# No sound: two links in one process through a simulated channel.
swift run cyrinx-air-link --dry-run --send-text "hello" --out /tmp/link-dry

# Acoustic bench only: plays and records.
swift run -c release cyrinx-air-link --send-text "hello from the Mac" --speakers right --seconds 150 --out /tmp/link

# Android, debug build: no audio, two links on the phone.
adb shell am start -n com.dweekly.cyrinxhil/.MainActivity --es cmd link_selftest --es request_id selftest-1
# Android, acoustic bench only: plays and records.
adb shell am start -n com.dweekly.cyrinxhil/.MainActivity --es cmd link --es request_id link-1 \
    --ei seconds 150 --es send_text "'hello from the phone'" --ei channels 2

# The bench exchange: takes the audio lock, starts both ends, prints a pass/fail table.
.venv/bin/python scratch/garage/link_smoke.py --serial 38291JEHN00306 --speakers both
```

`cyrinx-air-link` prints one line per event with the message's SHA-256. It
writes `events.jsonl`, `received-<transfer>.bin` and `summary.json`, and exits
0 only when at least one message was delivered. The Android `link` command
logs `link event:` lines and writes `<out_name>.events.jsonl`,
`<out_name>.received-<transfer>.bin` and `<out_name>.summary.json` in the app's
files directory. Neither changes a volume.

## What has and has not been shown

Shown, in simulation only:

- Discovery, election, association, delivery with receipts in both directions,
  partial and failed outcomes, cancellation and stop, through the C link and
  the streaming contexts on a simulated channel.
- Byte-identical runs per seed.
- On a Pixel 7a and a Moto G (2026), `link_selftest`: two links inside the app
  exchanged and confirmed a message each way through the JNI binding, with no
  audio. It simulated 53.4 s of audio in 4.3 s and 7.7 s respectively,
  2026-12-01.
- The Mac dry run delivered both messages with matching hashes.

Not shown:

- Any exchange over the air. `link_smoke.py` has not been run.
- Whether carrier sense, the holdoffs and the self-gate margin suit real
  devices, whose capture and render clocks are offset by an unknown latency. A
  frame that escapes the position gate there is caught by sender id, which the
  counters will show.
- Retransmission. A lost frame ends the transfer `partial` or `failed`, and a
  lost receipt leaves a delivered message reported as `failed(timeout)` at the
  sender. Selective repeat belongs to C3-22.
- More than one peer at a time, a connection liveness check, route-loss
  handling, or iOS.

## What should change elsewhere

- The session engine should own election, association, transfers and receipts
  (C3-18 remainder, C3-19, C3-22). The link would then only execute effects, and
  this stand-in would be deleted.
- The engine should be able to pause or space out discovery while a connection
  is busy. Today the link delays the engine's beacon by holding its `TX_DONE`.
- The bulk receiver could expose the start of a pending frame, so that carrier
  sense could tell an own echo from a peer's frame by position instead of by
  whether the link is transmitting.
