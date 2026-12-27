# The live link

## In plain English

The pieces that turn audio into messages exist separately: a transmitter that
plays frames, a receiver that finds and decodes them, and a session engine
that decides who talks when and what each message looks like on the air. The
live link puts them in one C object, `cyrinx_link_t`
(`Sources/CCyrinx/cyrinx_link.c`), so that two devices can find each other,
connect, and send each other messages, and say exactly what happened to each
one: whether every frame was played, whether the other side confirmed it holds
the whole message, or that it arrived only in part.

The session engine is the one protocol authority. It decides roles, turns,
how a message is cut into pieces, which pieces to send again after a loss, and
when a message is complete. The link only does what the engine asks (play this
frame, arm this timer) and tells the engine what it heard. By default a message
is sent reliably: the receiver reports which pieces it holds after every burst
of frames, and the sender plays only the missing ones again until the receiver
confirms the whole message.

It runs the same way on a Mac (`cyrinx-air-link`) and on an Android phone (the
HIL app's `link` command), with all decoding and encoding on the device that
plays or records the sound.

Macs and phones send in different sound formats, each chosen for what that
device's speaker does well. An endpoint can listen for two formats at once, and
the shipped apps and tools listen for both, so two Macs or two phones can
connect as well as a Mac and a phone.

It has worked over real air, on one desk. On 2026-12-02 a Mac, a Pixel 7a and a
Moto G, in pairs, ran 30 attempts from idle with the code then on `main`. In 23,
both devices got the other's short text and a receipt within 90 seconds. It is
slow: the median receipt took about 70 seconds. The Mac with the Pixel at about
half volume passed only 1 of 5, and the two phones needed a setting chosen by
hand to reach each other, because a device then listened for one format only
([cold-start study](research/cold-start-matrix-2026-12-02.md)). On 2026-12-24,
listening for both formats, the two phones passed 7 of 8 attempts on the default
settings of that day, and 12 of 12 with the short control sound that is the
default now. With it a short text was confirmed in about 5 seconds, against 26.

Recovery from losses is shown in simulation only. With two links joined by a
simulated acoustic channel, the message still arrived whole when the test marked
one part of every data frame as damaged after decoding; with retries turned off,
the link reported an incomplete delivery. Repeating a run with the same settings
gives identical results. Nothing here is qualified for general use: this
project's records show no test of this link in a second room, on an iPhone,
between two Macs or with a moving device.

## What is connected to what

```text
 application (cyrinx-air-link, the Android link command, tests)
   | commands: start, stop, send, cancel      events, mailbox claims
   v                                          ^
 cyrinx_link_t  (worker thread: cyrinx_link_service)
   |-- session engine (cyrinx_session.h, ABI 3): lifecycle, discovery, association,
   |     roles, turns, messages, reliable delivery
   |     effects executed by the link: OPEN/CLOSE_BEARER, ARM/DISARM_TIMER, TX_CONTROL, TX_BULK
   |     inputs fed by the link: EFFECT_RESULT, TIMER_FIRED, CONTROL_RECEIVED, BULK_RECEIVED,
   |       TX_DONE, CONNECT, SEND, CANCEL, CLAIM
   |-- transmit queue -> streaming transmitter (cyrinx_stream_tx.h)
   |                     [MFSK bearer: control frames rendered from a link buffer]
   '-- receive path <- one or two streaming receivers (cyrinx_stream_rx.h), one per receive profile
                       [MFSK bearer: + control receiver (cyrinx_control.h)]
   ^ real time: cyrinx_link_push_capture / cyrinx_link_render (audio threads)
 Apple: CCyrinxAudioBridge -> LiveLinkAudioIO     Android: LinkNative JNI -> LiveLinkAudio
```

The link owns one engine, one transmitter, one bulk receiver per receive
profile (one or two) and, for the MFSK bearer, one control receiver. It holds the engine's single observation cursor,
drains and acknowledges every commit as soon as it is made, and turns commits
into link events.

How each engine interaction is carried out:

| Engine side | What the link does |
|---|---|
| `PEER_FOUND` or `PEER_UPDATED` with no live connection | after the step, `CONNECT` with that peer handle. Both ends may ask; the engine elects (the endpoint whose request is answered is the initiator; on a crossing, the smaller wire id answers). A refused `CONNECT` is retried on the next report |
| `cyrinx_link_send` | `SEND` with `arg0` = the transmit profile, `arg1` = `CYRINX_SESSION_SEND_RELIABLE` unless `CYRINX_LINK_SEND_BEST_EFFORT`, `value` = `256 << 32 \| blocks` (42 for profile 12, 11 for profile 14) |
| `cyrinx_link_send_on` | the same `SEND`, only while the named connection is the active one; otherwise rejected with `NOT_CONNECTED` when `service` applies it, also when another connection has replaced it |
| `cyrinx_link_cancel` | `CANCEL` on the engine's transfer id |
| `cyrinx_link_disconnect` | `DISCONNECT` on the current connection: this end's open transfers end `cancelled`, and the connection is `closed` once the engine has told the peer (or after one turn lease). The link then stops asking for connections until the next start; the engine still answers a peer that asks. With no live connection it is rejected and changes nothing |
| `TX_CONTROL` | queued in emission order; on the frame bearer sent as one frame with the control envelope below, on the MFSK bearer in the class the engine names (beacon or capability) |
| `TX_BULK` | queued in emission order; when its turn comes the bytes are read with `cyrinx_session_read_tx` into a zeroed buffer, checked to be the transmit profile and its whole payload, and enqueued on the transmitter with that profile |
| `TX_DONE` | reported when the transmitter says the frame's last sample was handed to the sink (completed), or with a failure when it was cancelled or could not be queued |
| decoded control message | `CONTROL_RECEIVED` with its airtime in ticks |
| decoded bulk frame | `BULK_RECEIVED`: `data` = blocks x 256 bytes, `aux` = one validity byte per block, `arg1` = 256, `value` = the profile, `arg0` = airtime. The block count is the smaller of the decoder's count and that of the profile it was decoded with, and the decoder must have written at least that many bytes; both buffers are zeroed before every decode |
| `CHANGE_CONNECTION` | link `connection` event (states mapped below; the engine's reason in `value`) |
| `CHANGE_TRANSFER_INFO`, `CHANGE_TRANSFER` | link `transfer` events, one per state change |
| an inbound transfer `received` with the mailbox bit | `CLAIM` into a free slot of the link's mailbox (zeroed first), then the `received` event with the SHA-256 of the claimed bytes. With no free slot it waits in the engine's mailbox; the engine's own bound then refuses further messages (`MAILBOX_FULL`) |

## Threads and the clock

| Role | Calls | Restrictions |
|---|---|---|
| Capture (real time) | `cyrinx_link_push_capture`, `cyrinx_link_declare_gap` | one thread; takes out what lies below 500 Hz and copies into the receivers' rings, no allocation, lock, wait, log or decode |
| Render (real time) | `cyrinx_link_render` | one thread; copies prepared PCM or silence |
| Worker | everything else: commands, `cyrinx_link_service`, `cyrinx_link_poll_event`, `cyrinx_link_claim`, `cyrinx_link_mailbox_peek`, `cyrinx_link_mailbox_peek_entry`, `cyrinx_link_snapshot`, `cyrinx_link_set_rx_filter` | one call at a time. They may come from different threads if a lock, or a Swift actor, orders them |
| Exclusive | `cyrinx_link_create`, `cyrinx_link_destroy` | no other call in progress |

Time is the sample clock: the larger of the frames captured (gaps included) and
the samples rendered, divided by 48 (one tick is 1 ms at 48 kHz). The link never
reads a wall clock; every engine input carries this tick. A test that drives
two links with the same samples and the same call pattern gets byte-identical
events.

Commands only enqueue; `cyrinx_link_service` applies them in order with every
other input, so a send is admitted, or refused with a reason, at one point in
the event order. Stopping needs the audio to keep running until the link is
`stopped`, because the transmitter's flush takes effect in its next render
call. Wait for the lifecycle in `cyrinx_link_snapshot`, not only the event,
which a full event queue can drop.

Half-duplex. The engine decides turns; the link adds only a guard: it starts
nothing while a receiver has found a preamble that is not its own (carrier
sense) or within `turn_guard_ticks` after a frame. The engine is told of such a
preamble and of about how long the frame will still take, and on a connection it
decides what to send only after that ([SESSION_ENGINE.md](SESSION_ENGINE.md), "Listening first"). A frame
still waiting when its
connection ends is dropped, except a beacon or a close message: played minutes
later, it could be mistaken for part of the next connection. So is a
responder's frame that waited until it could no longer end inside the turn it
was lent: the initiator may already have taken the turn back. The engine plans
again in the next turn.

The link hears its own transmissions too, and does not take them for a peer's. It
remembers a checksum of what was in each of its last 16. A frame that was read is
its own when its bytes match one of them (`self_frames_gated`). Two devices do not send
the same bytes, because a message carries its sender or its direction; that the 32-bit
checksums of different bytes agree by chance is possible but rare, and costs that frame. Only for a
frame whose bytes could not be read does its place decide: it is dropped when it
overlaps an own transmission, widened by `self_gate_margin_samples` (default 9600,
200 ms) on each side. An older own beacon is dropped by sender id and nonce
(`self_frames_by_id`), and any other own message by the engine.

The place is a position in the capture. It is worked out from the position in the
render stream by comparing how many samples were captured (with the declared gaps)
and rendered. The two drift apart when samples are lost that nobody could count: a
capture gap declared with length 0, or an output that stopped asking for sound. The
link follows such a change after one to two seconds, so that capture which only comes
late, and catches up, does not count. Until December 2026 the two were taken as equal,
and the place alone decided whose a frame was. After a loss of 0.8 to 2 seconds of
recording, a link then dropped its peer's answers as its own sounds, and messages
all but stopped (simulated, two links, 48 messages for each length).

A device plays sound some time after it was handed over, so it hears its own
frame late. The link measures that delay each time it reads one of its own frames,
for delays up to half a second (or `self_gate_margin_samples`, if longer). A frame
heard later than that is still its own, but measures nothing: it may be an echo or
a recording of an earlier sound.

Carrier sense ignores a pending chirp, of either receiver or of the control receiver, that
starts within about 30 ms of where the link's own sound is expected, and a bulk receiver's
chirp inside its own control frame as heard. It also ignores a chirp inside a control
frame it has just decoded or soon after its end, up to about 90 ms for a bulk receiver's
chirp and 140 ms for a faint one of the control receiver: that is an echo of the frame. A
faint one of the control receiver in or right after a data frame it has just read is ignored
too, but only once it is located, at most about 0.3 s later: another device may have started
during so long a frame. In 51 recorded runs with two phones in one garage, the control receiver took such an echo for
a chirp 8 times, 19 to 133 ms after the other phone's frame, and the sender's next sound
began 168 ms after its last at the earliest. All false chirps there scored at most 0.14
(the threshold is 0.12), all frames that were read at least 0.46. So one that scores twice
the threshold is taken for a device that had not heard the frame, and holds the channel.
(A chirp that is ignored may prove to begin a little later than that, up to about 190 ms
after the frame, because finding its exact start takes longer.)
The start of a sound holds the channel for as long as the sound may last. Once
the frame that began there has been read, that hold is over and only the guard is
left, counted from the frame's end; what the channel is held for on account of any
other sound stays. Any other chirp may be another station's, also one
that starts during this link's transmission, and holds the channel. So does a
control frame that the receiver has found to be longer than this link's own: it
is taken for another station's, though it can also be this link's, damaged.
Until the first own frame has been read, a late own frame holds the channel
too: with playback more than about 200 ms late, the next transmission waits for
a frame that nobody is sending. A device that never reads its own frames,
because it listens for another format only or hardly hears its own speaker,
keeps that behavior.

## Bearer mapping and airtime

Chosen at create (`config.bearer`, `config.control_geometry`), the same on both
ends: a link on one does not hear the control messages of the other. The default
is the compact control frame, `CYRINX_LINK_BEARER_MFSK` with
`CYRINX_CONTROL_GEOMETRY_COMPACT`, which also turns short texts on. Until
December 2026 it was the frame bearer, about five times slower for a short text
between two phones (see "What has and has not been shown").

| Bearer | What carries a control message | Airtime per control message | Receiver |
|---|---|---|---|
| `CYRINX_LINK_BEARER_FRAME` | one frame of the transmit profile, zero-filled after the envelope | profile 12: 190,464 samples, 3.97 s; profile 14: 202,752 samples, 4.22 s; plus 0.1 s lead-in from idle and 0.05 s tail | the bulk receivers |
| `CYRINX_LINK_BEARER_MFSK` | one control-bearer frame in the engine's class: beacon (16-byte slot) or capability (64-byte slot) | beacon: S120_K45 1.13 s, S240_K165 2.09 s, S360_K285 3.05 s (CONTROL_BEARER.md) plus the same padding | a control receiver beside the bulk receivers, both classes |
| the same, with `control_geometry` `COMPACT` (default) | one compact control frame (CONTROL_BEARER.md); a message of up to 238 bytes also goes whole in one | beacon 0.64 s, capability 0.81 s, text 1.15 s, plus the same padding | the same |

**What the compact frame saves.** Most of a short exchange on the frame bearer
is 4-second control frames. With two simulated links (profiles 12 and 14, a
40-byte message each way with receipts, light noise and echo), starting cold to
both receipts took 69.4 s on the frame bearer (mean of 6 of 6) and 28.4 s with
the compact frame (mean of 20 of 20, worst 34.5 s). 4,000-byte messages took
72.8 s (2 of 2) and 30.7 s (4 of 4).

**Short texts.** With the compact frame the link also sends a message of up to
238 bytes whole in one 1.15-second control frame instead of an announcement and
a 4-second data frame (docs/SESSION_MESSAGES.md, "Short texts"). For two
simulated phones (both sending profile 14), 40 bytes each way took 13.6 s from
a cold start to both receipts (mean of 20 of 20, worst 19.4 s), against 21.3 s
with the compact frame alone and 53.4 s on the frame bearer. Of the 13.6 s,
about 9 pass before the two are connected. Both ends must use the same
`control_geometry`: a frame-bearer link does not hear these.

**The short data sound.** A link with a control receiver that listens for profile 14 also
listens for profile 17, the same kind of sound a third as long, and tells the peer so.
Between two such links the last 744 bytes of a message, or up to 1,488, travel in one or
two sounds of 1.41 seconds ([SESSION_MESSAGES.md](SESSION_MESSAGES.md), "The short data
frame"). One receiver reads both, with the same memory. When it finds the start of a data
sound, the channel is held for the short one's length at first and then a little at a
time, because the start does not say which of the two it is.

**The dense data sound between phones.** Such a link listens for profile 16 as well, which
has profile 14's band but 47 blocks where that has 11, and lasts 4.48 s instead of 4.22. A link that sends
profile 14 sends what does not fit in one of those in profile 16, but only

- to a peer that said, when they connected, that it reads that sound;
- while it hears the peer clearly and steadily: each of the peer's last four control sounds
  (or the two or three heard so far, its greeting included) measures 14 dB or more
  (`effective_snr_db`), and they lie less than 1.5 dB apart. The measurement moves when a
  device does. Otherwise a message starts in profile 14. The snapshot gives both ends of that range
  (`heard_least_cdb`, `heard_most_cdb`);
- as long as it arrives: after a break, the rest of the message and the next one go in
  profile 14 ([SESSION_MESSAGES.md](SESSION_MESSAGES.md), "The sturdy data frame").

The sender measures the wrong direction: the listener's noise and the difference between the
two devices' speakers are not in it. What limits the dense sound in a room is mostly the
echo, and that is much the same both ways: in simulated rooms the directions differed by
1 dB on average. SIMULATED, 131 dense sounds between phones lying still or held in 22 random rooms:
68 of the 77 that these rules allow arrived with most of their blocks, and 17 of the 54 others.
Until December 25, 2026 the limits were 15 and 0.6 dB, which allowed 52, of which 49 arrived.
The new limits were chosen on those same rooms, so other rooms may do worse. REAL, a Pixel
7a and a Moto G lying still in one garage: 15.2 to 16.3 dB in both directions, all but one of
about 800 sounds; neighbouring ones were within 0.1 dB on the Moto G and 0.9 dB on the Pixel.
In later trials there the Pixel heard the Moto G at 14.5 to 15.1 dB, wavering by at most 0.7 dB, so with the old
limits it chose the dense sound in 1 of 7 connections. With the new ones both phones chose it in 7 of 7, no long
sound was damaged, and pictures from the Pixel were confirmed sooner: 5,078 bytes after 9.4 to 9.5 s (before
9.5 to 17.0), 21,318 bytes after 17.6 and 17.7 s (before 44.8, one
run). The later build had two other changes that shorten a message. Two phones in one place, no more than that.
SIMULATED in 46 rooms, sending to confirmed with the old and the new limits: 10,800 bytes between still phones
14.1 and 13.5 s on average (7 of 92 faster, 1 slower), between held ones 19.4 and 19.0 s (10 faster,
8 slower, those by about 7 s); 5,000 bytes 8.6 and 8.3 s, and 10.7 and 10.1 s.

SIMULATED, 20 other rooms, from sending to the receipt, before this sound and with it. Phones lying still:
10,800 bytes 20.4 and 12.5 s on average (median 20.7 and 7.8; 27 of 40 faster, 6 slower, by about 3 s), 5,000
bytes 11.6 and 10.0 s. Phones held in the hand: no clear difference (10,800 bytes 34.7 and 33.8 s, 33 and 32 of 40
confirmed within two minutes).

**The sturdy data sound.** A link that sends a denser data sound than profile 14, as a Mac
does, and listens for profile 14 uses that one towards such a peer for messages that fit in
it (2,728 bytes), and for the rest of a message after its own sound brought little
([SESSION_MESSAGES.md](SESSION_MESSAGES.md), "The sturdy data frame"). A longer message goes in
the sturdy sound from the start if the link hears the peer poorly: one of the peer's last four control
sounds (or of the two or three heard so far) measures less than 14 dB, or less than 10 dB
if they lie within 0.6 dB of each other. Only the compact control sound is measured; with
another one the link begins in its own data sound.

SIMULATED, 488 messages of 5,000 and 10,800 bytes in 64 random rooms, phones lying still,
held or carried at 3 cm/s, all begun in profile 12. "Broke" means that a message's sounds of
profile 12 brought less than as many of profile 14 can hold. In the 40 rooms the limits were
chosen on, 34 of the 201 messages broke that the rule leaves in profile 12, and 94 of the 109
others; in the 24 other rooms, 31 of 113 and 58 of 65.

SIMULATED, whole conversations in another 24 rooms, from sending to the receipt, without this
rule and with it: 10,800 bytes 23.1 and 20.7 s on average, 23 of 72 sooner by more than a
second and one later; 5,000 bytes 12.0 and 11.6 s, 9 sooner and 6 later, because one sound of
profile 12 holds that much and two of 14 are needed. One conversation of 72 stalled in each
run, not in the same room; its messages count as 120 s here. No real device has been tried
with it.

While a control receiver runs, it and the bulk receivers share the microphone, so the
link reconciles them. The control receiver runs first, and what all of them
have finished by then is handled in the order the frames ended. With two bulk receivers each is treated this way. A bulk chirp found inside a
control frame the link has read, a peer's or its own, is dismissed, and the bulk
receiver goes back to searching, so a real bulk frame just behind the control
frame is still found. One that only lies where the link expects its own sound is not
dismissed: that place can be wrong, and a peer's frame would be lost. The exception is one at the
place where the link's own data frame began, or up to 0.2 s later: decoding its own frames cost a phone about
half a second just when the next one was due. A bulk chirp in the link's own control frame, or up to 0.5 s
after it, may be an echo. The link looks for the first two symbols of a data frame behind it. Until it knows, at
most 0.8 s, it sends nothing, and if there are none the chirp is dismissed too. Before, such an echo kept a phone quiet for up to 14 s.
A bulk frame of which nothing could be read holds the channel no longer than it lasted. A bulk chirp that no control frame has explained yet
holds the channel only for as long as a control frame could last; after that
it is taken for a bulk frame. If the audio system reports lost samples in the
middle of a bulk frame, the frame cannot be decoded, but the link still keeps
quiet until it would have ended.

Frame-bearer control envelope (big-endian): `C7`, kind `1`, a 16-bit length
(at most 64), the engine's message, then a CRC-32 (zlib) over everything before
it. Any frame whose first block is valid and starts with `C7` is a control
frame; anything else is handed to the engine as a bulk frame. Every block of an
engine bulk frame starts with the engine's data-block header, whose first byte
is `0x29` or `0x2A` (docs/SESSION_MESSAGES.md), so the two cannot be confused.
The bulk frame's bytes are the engine's own wire format; the link adds nothing.

The engine needs upper bounds on airtime to plan turns. The link computes them
at create from the actual profiles and bearer, in ticks:

- bulk airtime = the longest frame of any profile sent or received, plus lead-in, tail and gap padding, `turn_guard_ticks` and a
  250-tick margin. For profiles 12 and 14 with the defaults: 4,225 + 200 + 500 +
  250 = 5,175 ticks.
- control airtime = the same on the frame bearer; on the MFSK bearer the
  capability-class frame of the chosen geometry plus the same padding.
- turn lease = 3 control airtimes (announcement and two acknowledgement
  fragments) plus 4 bulk airtimes, rounded up to a multiple of 256 and capped
  at 65,280: 36,352 ticks (36.4 s) for profiles 12 and 14 on the frame bearer.
  If the configured link timeout is too short for that, the lease is shortened
  in 256-tick steps until it fits, down to a turn that carries one bulk frame.
  With the default 150-second timeout only the longest tone geometry (360 ms
  tones, about 10 seconds for one control frame) needs this. A shorter turn
  carries fewer frames; it changes nothing on the air. When even one frame per
  turn does not fit, the session engine checks the full lease as it is and
  normally refuses it (`ERR_INVALID_ARGUMENT`). Room for one frame is only
  promised when the lease was not kept full for that reason and both ends use
  the same settings: the initiator lends its own lease, so a responder with a
  longer guard may be unable to send.

### Listening for two profiles

`config.rx_profile_id` is the profile an endpoint receives. A second one in
`config.second_rx_profile_id` makes it receive both; 0 means none, and then the
link behaves as it did before the field existed. The field took over half of a
reserved word that had to be zero, so the structure's size and version did not
change and a caller built earlier selects no second profile.

| Endpoint | Sends | Listens for |
|---|---|---|
| Mac chat, `cyrinx-air-link` | 12 | 14 and 12 |
| Android chat, the Android `link` command | 14 | 12 and 14 |
| the iOS `link` command | 14 | 12 and 14 |

Nothing on the air says which profile a frame uses, and nothing about the
frames changed. Profiles 11 to 15 start with the same chirp, so both receivers
find every frame and only one can decode it. The link sorts that out, on the
worker thread:

- A frame with at least one valid block is handled at once. The other receiver
  drops the same chirp undecoded if it has not decoded it yet, and continues
  where that frame's data starts. A valid block shows that the frame went on
  past its chirp, so a chirp found before that point is an echo.
- A frame with no valid block waits, and the receiver that found it stops,
  until the other receiver has decoded or passed the same chirp. If that one
  reads it, the failed decode is discarded: it is not counted, does not reach
  the engine and does not count as activity on the channel. If neither reads
  it, only the result of the receiver that last read a frame of the peer's
  counts (the one for `rx_profile_id` until then), as if it had been alone. A
  frame a gap cut short is therefore no frame, as with one receiver. It is reported when the wait
  ends, up to a quarter of a second later, so a control frame that ended in the
  meantime can be reported before it.
- A receiver treats an undecodable chirp inside a frame it delivered as that
  frame's echo. The link applies the same rule when the other receiver
  delivered the frame.
- Carrier sense ignores a pending chirp in two cases: it lies between the start
  of a frame the other receiver read and that frame's data, or it is this
  endpoint's own transmission heard back. Any other pending chirp of either
  receiver holds the channel.
- A pending chirp is given up once the connected peer has sent a whole control
  frame that began after it and ended before a bulk frame from that chirp could have:
  the shortest one its receiver reads, or the longest once the chirp could not be read
  as a shorter one. The peer cannot send both at once, so the chirp was something else, most
  often the end of this endpoint's own last sound, heard late. A third device's long frame
  is given up too, and the channel may then read as free before it ends.

So `frames_received`, `frames_unparsed` and `fragments_damaged` count each frame
once. The capture callback copies its samples into a second ring; it still does
not allocate, lock, wait or decode. A receiver that is waiting still empties its
ring. A gap is declared to both receivers. Each counts what its own ring could
not take.

An older endpoint sends its control messages in whole frames, so an updated one
needs `CYRINX_LINK_BEARER_FRAME` to talk to it. One that listens for a single
profile then works with the profile it listens for: an updated Mac with an older phone, or an updated phone with an
older Mac. Two Macs, or two phones, need the update on both ends.

#### What it costs

Measured on 2026-12-24 on the two bench phones with
`scratch/garage/link_rx_cost.c`, a native program built with the NDK at `-O2`
like the app and run from the shell, without sound. It feeds one link 10 ms of
two-channel audio at a time and counts this thread's CPU time inside
`cyrinx_link_service`. Each run hears six frames, one second apart; each setting
was run three times, and the three agreed within 4%. The largest value is shown.
Share is CPU time over the length of the audio.

| Phone | Frame heard | One format | Both formats |
|---|---|---|---|
| Pixel 7a | 12 | 96 ms, 1.9% | 123 ms, 2.5% |
| Pixel 7a | 14 | 79 ms, 1.5% | 213 ms, 4.1% |
| Moto G (2026) | 12 | 202 ms, 4.1% | 271 ms, 5.5% |
| Moto G (2026) | 14 | 176 ms, 3.4% | 459 ms, 8.8% |

A frame of profile 14 costs more because the receiver for the shorter profile 12
is due first and decodes it in vain. A frame of 12 is read before the receiver
for 14 is due, so that one only looks for chirps.

- **Memory:** the link's own contexts grow from 3.4 to 6.6 MB, and the program's
  peak from about 26 to 30 MB. (Since then each receiver keeps three seconds of
  input, not two: 0.2 MB more per receiver and microphone, and 0.27 MB for the
  [blocks it could not read](STREAM_RX.md#how-a-frame-is-found-and-decoded).)
- **Held on the four slow cores:** at most 16% of real time for one format and
  34% for both (Moto).
- **Simulated room with 24 strong echoes:** a receiver tries most early echoes
  as frames of their own, and that costs far more than a second format does. On
  the Moto, frames of 12 took 51.9% of real time with one format and 53.3% with
  both; frames of 14 took 40.3% and 45.8%. The cost for one format is not new.
- No run lost a sample.

With the frame bearer a 13-byte receipt costs a whole 4-second frame; with the
compact control frame, 0.64 s.

### Engine configuration

| Engine field | Value |
|---|---|
| `random_seed` | `config.random_seed` (must be nonzero and distinct per endpoint) |
| `beacon_interval_ticks`, `beacon_jitter_ticks`, `peer_expiry_ticks` | passed through (defaults 2,000, 6,000, 90,000; with any other control sound 10,000, 10,000, 90,000) |
| `lbt_guard_ticks` | `turn_guard_ticks` (150; other control sounds 500) |
| `turn_lease_ticks`, `control_airtime_ticks`, `bulk_airtime_ticks` | computed as above |
| `turn_latency_ticks` | 3,000 |
| `idle_poll_ticks` | `responder_holdoff_ticks` (20,000, since the responder need not wait for a turn; other control sounds 8,000) |
| `link_timeout_ticks` | `establish_timeout_ticks` (default now 150,000: the engine refuses a link timeout that does not exceed three turn leases plus latency and a control airtime, 123,231 ticks for profiles 12 and 14 on the frame bearer) |
| `establish_retry_ticks` | `connect_timeout_ticks` (4,000; other control sounds 16,000) |
| `establish_attempts` | `connect_attempts` (default now 8) |
| `reassembly_timeout_ticks` | passed through (default now 60,000) |
| `max_message_bytes` | passed through |
| `outbound_capacity`, `mailbox_capacity` | the link's, capped at 7 each (the engine requires their sum to be at most 14) |
| `frames_per_turn`, `max_rounds` | 4 and 16 |
| `association_flags` | `CYRINX_SESSION_ACCEPT_INBOUND`, and with the compact frame `CYRINX_SESSION_SPEAK_UP` ([rules](SESSION_ENGINE.md#connections-and-turns)) and `CYRINX_SESSION_BUNDLE` ([rules](SESSION_MESSAGES.md#bundles)) |
| `cursor_lease_ticks` | 2^40: the link acknowledges every commit as it is made |

`receipt_timeout_ticks` is no longer used (it must still be nonzero).

### Transfer states and outcomes

Link states and outcomes have the engine's numbering (contract section 6). A
link transfer id is the link's own, never reused; `value` carries the engine's
message id; `fragments_total` and `fragments_valid` are the engine's segment
count and segments done (sent, or acknowledged when reliable, for outbound;
held, for inbound); `fragment_mask` is all ones (up to 32 segments) when every
segment is done and 0 otherwise. `connection` and the peer are those of the
connection the transfer belongs to, also when a later one has replaced it.
`sample_first` and `sample_end` cover the message's bulk frames, each with its
tail, but not its announcement. They are 0 in `rendering`, which says that the
message is scheduled; the first position known is in the next event after its
first frame has started.

| Situation | Sender | Receiver |
|---|---|---|
| Delivered, reliable (default) | accepted, rendering, rendered, awaiting receipt, terminal `receipt-confirmed` | (receiving, for more than one segment), terminal `received`, message in the mailbox |
| Lost blocks, reliable | the same, after the missing segments are played again in later rounds | the same; a message is never delivered with a missing piece |
| Lost final receipt, reliable | the next round is the announcement alone; the receiver repeats the receipt; `receipt-confirmed` | one `received` and one mailbox entry |
| No receipt within 16 rounds | terminal `partial` (some segments acknowledged) or `failed`, reason `retries-exhausted` | `partial` or `failed` after its reassembly timeout |
| Best effort (`CYRINX_LINK_SEND_BEST_EFFORT`) | terminal `best-effort-complete` once every frame was played | `received` when every segment arrived, otherwise `partial` (reason `timeout`) after `reassembly_timeout_ticks`; nothing in the mailbox |
| Cancelled | `cancelled` with the stage (before, during or after render) | as the engine's rules say (docs/SESSION_MESSAGES.md); not tested through the link |
| Disconnect | every open transfer `cancelled`, connection `closed` (`value` = the engine's `LOCAL_CLOSE`) | connection `closed`, reason `remote-close` |
| Stop | every open transfer `cancelled`, connection `closed`, then `stopped` | not tested through the link: the peer's connection ends on the engine's close message if it was played before the flush, otherwise by its link timeout. Disconnect first for an orderly close |

Link reasons map engine reasons: association, link and reassembly timeouts are
`timeout`; local close, stop and run end are `stopped`; new reasons
`retries-exhausted` (19), `connection-ended` (20), `block-conflict` (21),
`remote-close` (22) and `engine` (23, any other engine reason; the connection
event's `value` and a rejection's `value` carry the engine's own reason).

Partial bytes are never handed to the application as a message.

### Unauthenticated input

Everything a peer sends is unauthenticated. Since the engine reassembles,
docs/SESSION_MESSAGES.md ("What an unauthenticated peer can still do") is the
account of what a forger can and cannot do, including forged receipts. The link
adds: every buffer handed to the engine is zeroed before use and bounded by
the decoder's counts; the mailbox slot is zeroed before a claim and after a
failed one; received text is escaped before either tool prints or logs it
(`LiveLinkText.terminalSafe`, `LinkText.terminalSafe`); the JSON logs keep the
raw text.

## Limits

| Resource | Limit | When full |
|---|---|---|
| Message | `max_message_bytes`, 1 to 65,536; the engine also refuses more than 1,024 segments (248 bytes each) or more than 64 frames | `send` refused with `INVALID_ARGUMENT` over the configured size; an empty message or one the engine refuses gets a `rejected` event, `too-large` |
| Accepted outbound messages | `outbound_capacity`, 1 to 16 (default 4); the engine holds at most 7 | `rejected` event, `queue-full` |
| Mailbox | `mailbox_capacity`, 1 to 16 (default 4), plus the engine's (at most 7) | inbound `failed(mailbox-full)`; a reliable sender ends `partial` or `failed` with `remote-refused` |
| Commands | `command_capacity`, 1 to 64 (default 16) | the command call returns `ERR_BUSY` |
| Events | `event_capacity`, 1 to 256 (default 64) | dropped and counted; one `events-lost` event follows as soon as a slot is free. Mailbox entries are unaffected, and `cyrinx_link_mailbox_peek` finds one whose events were lost |
| Pending transmissions | 32 | the engine gets `TX_DONE` with a failure |
| Own-transmission history | 16 ranges | the oldest is forgotten |
| Clock positions | below 2^62 samples | the real-time call is refused and changes nothing |
| Profiles | 48 kHz, payload 1 to 64 whole 256-byte blocks | `create` returns `UNSUPPORTED` |

Memory: the link allocates only in `cyrinx_link_create`, through the injected
allocator when one is given, which also goes to the engine and the bulk
receiver. The transmitter and the control receiver take no allocator and use
the C library's at create. After create the link itself allocates nothing; the
transmitter's prepare and the receivers' decode allocate transient memory on the
worker, as their own documents say. The engine's message memory is
`max_message_bytes * (1 + outbound + mailbox)` plus 16,832 bytes, allocated
twice (docs/SESSION_MESSAGES.md); the link's own share is its command and
mailbox buffers, each `max_message_bytes`. The total has not been measured.

**Rumble.** A receiver finds a frame by comparing its chirp with all the sound in the chirp's
time, at every pitch. A fan or an engine far below the chirps, which begin at 2 kHz, could therefore
hide a frame that it does not cover: in simulated rooms two phones never connected beside
noise that grows toward low pitches. The link takes such sound out before its receivers get it, with a
second-order high-pass at 500 Hz (24 dB less at 125 Hz, 0.02 dB at 2 kHz). The formats a link sends carry
data from 300 Hz up: about one tone in a hundred lies below 500 Hz and gets up to 9 dB weaker, and the noise
beside it as much, so little should change for them. After a declared gap the filter starts anew. An app that uses `cyrinx_control_rx` or `cyrinx_stream_rx` without the link has to do
this itself. Rumble so strong that the microphone clips cannot be repaired.

Captured audio waits in each receiver while a service call runs. There is room for
three seconds, the engine's turn latency. If one call takes longer than that, the sound
that did not fit is lost and counted in `receiver_overflows`. That is room, not an age
limit: after several slow calls in a row, older sound may still be read. More room would do harm: a
turn offered longer ago than the turn latency may have been taken back, and answering it
could cover the peer's next sound.

## Tests

All in Swift Testing, under `Tests/CyrinxTests`, and run by
`./scripts/test-sanitizers.sh` like the rest of the suite.

- `LinkVirtualChannel.swift` joins two links: each end hears the other after a
  delay, with one echo, seeded noise, an optional clock offset by linear
  resampling, and optional silenced spans. It also hears its own output. Only
  the sample clock drives it. Profile 12 from A, 14 from B.
- `CyrinxLinkTwoProfileTests`: both ends are configured with the profiles read
  from the sources of the shipped apps, never by exchanging one end's settings.
  - `CyrinxLinkShippedPairTests`: a Mac with a Mac, a Mac with a phone and a
    phone with a phone, three seeds each and both starting together: exact bytes
    both ways, one delivery each, confirmed receipts, inside a time limit; and
    updated endpoints with ones that listen for a single profile.
  - `CyrinxLinkTwoProfileListenerTests`: a listener for two profiles reports the
    same frame counts as a listener for the right one alone, for clean, partly
    damaged and destroyed frames and three capture chunk sizes.
- `CyrinxLinkEngineTests`:
  - one block of every bulk frame damaged after the real decoder (bits flipped
    inside the block and its validity byte cleared, through the test hook
    `cyrinx_link_set_rx_filter`), a four-frame message each way, reliable: both
    delivered hash-correct and claimed byte for byte. Each end heard 5 frames
    (4 plus one retransmission), 131 s of simulated audio for both exchanges;
  - 20,000 bytes each way (81 segments: 2 frames of profile 12 from A, 8 of
    profile 14 from B) with the same damage: both delivered hash-correct; A's
    message took 3 frames, B's 9, 151 s of simulated audio in all;
  - the same damage, best effort, two frames: the sender reports
    `best-effort-complete`, the receiver `partial` with fewer segments than the
    total, nothing in the mailbox, no `received` and no `receipt-confirmed`;
  - a lost final receipt (everything the receiver plays from its `received`
    event until its first transmission ends is silenced): the sender still ends
    `receipt-confirmed`, the receiver has exactly one `received`, and the claim
    matches;
  - a disconnect: this end `closed`, the peer `closed` with `remote-close`,
    and a second disconnect refused;
  - two seeds with damage, each run twice: identical events and audio.
- `CyrinxLinkExchangeTests`: delivery with receipts both ways for 1 byte, one
  full frame and three frames' worth; a 40 ppm clock offset with stronger echo
  and noise; simultaneous and staggered starts converging on complementary
  roles; 1.5 s of silence inside a one-frame reliable message (sent again and
  delivered once); 1.5 s of silence inside the middle frame of a best-effort
  message (`partial`, nothing in the mailbox); cancel during render; the MFSK
  bearer at S120_K45 and with the compact frame, whose exchange must take under
  0.6 of the frame bearer's time; stop mid-session; two sends after 7 s idle.
- `CyrinxLinkHostileTests`: frames in the retired stand-in's format, forged
  after a real message, create no transfer and deliver nothing.
- `CyrinxLinkContractTests`: layouts, every configuration refusal, NULL and
  out-of-range arguments, command and event queue limits, allocator calls only
  at create, noise, NaN and infinities, and self-reception with and without the
  position gate.
- `CyrinxLinkDeterminismTests`: 100 seeds each run twice over their first 20 s,
  compared byte for byte over every event and every rendered sample; three
  seeds the same way through a whole exchange (200 s budget).
- `LiveLinkTextTests` and the Android `LinkTextTest`: escape sequences, C1
  controls and bidirectional overrides become visible.

## Tools

```sh
# No sound: two links in one process through a simulated channel.
swift run cyrinx-air-link --dry-run --send-text "hello" --out /tmp/link-dry
swift run cyrinx-air-link --dry-run --send-file /tmp/msg20k.bin --seconds 400 --out /tmp/link-dry-20k

# Acoustic bench only: plays and records.
swift run -c release cyrinx-air-link --send-text "hello from the Mac" --speakers right --seconds 240 --out /tmp/link
# Control messages in whole four-second frames, the default until December 2026, or in slower tones
# (s120, s240, s360) instead of the compact control frame. Both ends need the same.
swift run -c release cyrinx-air-link --send-text "hello" --bearer frame --out /tmp/link-frame
swift run -c release cyrinx-air-link --send-text "hello" --geometry s360 --out /tmp/link-s360

# Android, debug build: no audio, two links on the phone.
adb shell am start -n com.dweekly.cyrinxhil/.MainActivity --es cmd link_selftest --es request_id selftest-1 \
    --ei seconds 300
# The other link is a Mac by default; --es peer phone makes it a second phone. cyrinx-air-link --dry-run
# takes --dry-run-peer mac the same way.
# Android, acoustic bench only: plays and records.
adb shell am start -n com.dweekly.cyrinxhil/.MainActivity --es cmd link --es request_id link-1 \
    --ei seconds 240 --es send_text "'hello from the phone'" --ei channels 2
# --es bearer frame there is the Mac tool's --bearer frame.

# The bench exchange: takes the audio lock, starts both ends, prints a pass/fail table.
.venv/bin/python scratch/garage/link_smoke.py --serial 38291JEHN00306 --speakers both
# 20,000 bytes each way: a file from the Mac, generated bytes from the phone.
.venv/bin/python scratch/garage/link_smoke.py --serial 38291JEHN00306 --mac-file /tmp/msg20k.bin \
    --phone-size 20000 --seconds 360
```

`cyrinx-air-link` prints one line per event with the message's SHA-256. It
writes `events.jsonl`, `received-<transfer>.bin` and `summary.json`, and exits
0 only when at least one message was delivered. The Android `link` command
logs `link event:` lines and writes `<out_name>.events.jsonl`,
`<out_name>.received-<transfer>.bin` and `<out_name>.summary.json` in the app's
files directory. It refuses an `out_name` whose files are already there. When
both messages are done and the linger time (6 s by default) has passed, each
disconnects before it stops: a disconnect first sends the receipt the peer may
still wait for, a stop does not. A run can therefore last up to about 100 s
longer than its time limit. The phone's summary counts microphone samples the
platform dropped (`frames_lost`, a lower bound) and says when the microphone or
speaker gave up (`audio_failure`). Neither changes a volume. The phone's `link`
command sends `send_text`, or with `--ei send_size N` N generated bytes (a
fixed LCG, `LinkCommands.generatedMessage`, which `link_smoke.py --phone-size`
computes too), reliably unless `--ez best_effort true`. `link_smoke.py
--mac-file` sends a file of up to 32,768 bytes from the Mac. The phone's
`send_size` and `best_effort` options have been built and unit-tested but not
run on a phone, since they need audio.

To time replies on a connection that stays open, give both phones
`--ei exchange N --ei think_ms T` beside `send_text`, and one of them
`--ez exchange_first true`. After the opening messages, N texts of 40 bytes
follow in turn, each sent T milliseconds after the one before arrived. The event
file marks each with an `exchange-send` line; its receipt is the `transfer` line
that follows. If a text never arrives the conversation stops there, and the run
ends at its time limit.

## What has and has not been shown

Shown over the air, on one desk and one evening (2026-12-02, `main` at `3a7e0cd`):

- Discovery, connection and one short reliable text each way between a Mac and
  two Android phones, in all three pairs: 14 of 15 attempts within 90 seconds at
  the volume as found and 9 of 15 at about half volume, failures counted
  ([method, every attempt and limits](research/cold-start-matrix-2026-12-02.md)).
  Mac with Pixel at half volume passed only 1 of 5. The phone pair had both
  ends set by hand to receive the format they send (profile 14); two phones on
  their defaults listened for a format neither sent (issue #230). The Mac was
  busy with other work, which was not recorded attempt by attempt.
- Two phones on their default settings, listening for both formats (2026-12-24,
  a build of `e9dc797`): 7 of 8 cold starts passed within 90 seconds, by the
  same rule and on the same bench, with both phones at full volume. The Pixel 7a and the Moto G were
  where they had been left on 2026-11-30. In the seven, both receipts were in
  after 72 to 79 seconds. In the eighth both messages also arrived exactly, but
  the second receipt took 141 seconds: each phone's first three greetings
  started within 0.6 seconds of the other's, so neither heard the other until
  73 seconds. No setting was changed between attempts.
  Eight earlier launches stopped before any sound, because the script could not
  find `adb`; they are not counted.

- The compact control frame with short texts (2026-12-24, a build of `d466f8e`),
  same phones and bench, full volume, one 40-byte text each way from a cold
  start. The order and the start differences (0 to 10 seconds) were fixed
  beforehand, nothing was changed between attempts, and every attempt passed:

  | Median (range), seconds after the second phone started | Compact (the default now), 12 starts | Whole frames (the default then), 6 starts |
  |---|---:|---:|
  | Both connected | 12.7 (6.2 to 44.7) | 21.5 (19.3 to 29.6) |
  | First receipt | 15.2 (8.5 to 47.1) | 36.0 (33.7 to 44.3) |
  | Both receipts | 19.0 (12.2 to 51.0) | 57.5 (53.2 to 63.6) |
  | One text, from send to receipt | 5.3 (4.4 to 6.3) | 26.2 (18.9 to 37.8) |

  The three slowest compact starts (30.0, 30.2 and 51.0 seconds) are those in
  which both phones greeted at the same moment. No request or text had to be
  sent again. Then ten more texts on one open connection, alternating, 3 seconds
  after each arrival, all confirmed: the initiator's in 6.2 seconds (median),
  the responder's in 13.8, because a responder waits to be offered a turn.
  One placement, a quiet garage, still phones; the two conversations were one
  run each.

- The same comparison at about half volume, later that day, with a build in which
  each turn is one sound (PR #304): 12 of 12 passed, no text or request was sent
  twice, and decoding both phones' recordings afterwards found every sound (79
  compact, 117 whole frames).

  | Median (range), seconds after the second phone started | Compact, 6 starts | Whole frames, 6 starts |
  |---|---:|---:|
  | Both connected | 7.0 (5.5 to 10.4) | 23.9 (19.7 to 30.5) |
  | First receipt | 8.5 (7.1 to 11.9) | 38.4 (34.1 to 45.1) |
  | Both receipts | 12.4 (10.9 to 15.7) | 57.8 (53.2 to 64.3) |
  | Send to receipt, the phone that opened | 3.2 (3.0 to 3.4) | 19.0 (18.8 to 19.4) |
  | Send to receipt, the other phone | 5.3 (5.3 to 5.5) | 33.4 (33.1 to 33.6) |

  The sound still arrived about 30 dB above the noise, so this does not show where
  either begins to fail. The first two starts were both whole frames, because a
  fault in the script stopped the first compact ones before any sound; from the
  third pair on the two alternated. Same placement, still phones.

Tried over the air without success, on the evening of 2026-12-02:

- Control messages sent as sequences of tones (the MFSK bearer) instead of
  whole frames: 0 of 20 attempts passed. This used a Mac tool built from PR
  #247 with the same C library and phone app, and the Mac was under heavy load.
  A phone detected the Mac in 18 attempts; the Mac detected a phone in 7.

Shown in simulation and file-fed runs only:

- Recovery from one damaged block per frame and from a lost receipt,
  best-effort partial outcomes, cancellation and stop, through the C link, the
  session engine and the streaming contexts on a simulated channel.
- Byte-identical runs per seed.
- The Mac dry run (`--dry-run`, 2026-12-01): a short text each way delivered
  and confirmed with matching hashes in 77.2 s of simulated audio; a 20,000-byte
  file from the Mac (81 segments, 2 frames of profile 12) with a short reply,
  both confirmed, in 81.4 s.
- On a Pixel 7a and a Moto G (2026), `link_selftest` (2026-12-01): two links
  inside the app exchanged and confirmed a message each way through the JNI
  binding and the engine, with no audio: 73.2 s of simulated audio in 6.1 s
  and 10.4 s respectively. The Pixel's first launch after the install produced
  no log line for the command at all; a second launch passed. The cause was
  not found.

Not shown:

- Any second room, an iPhone, two Macs, a moving device, or how a longer
  transfer behaves over the air on `main`. One transfer of 20,000 bytes each way
  between the Mac and the Pixel completed with both receipts on a branch before
  the merge (2026-12-01, PR #181); whether anything had to be sent again was
  not established.
- Whether the computed airtimes, the 3,000-tick turn latency, carrier sense and
  the self-gate margin are good choices. The cold starts ran with them; the study
  compares no other values and did not measure the devices' playback latency
  (issue #236).
- Block loss as the real decoder reports it on a real channel. The damage
  tests clear validity bytes after decoding; the PCM channel itself did not
  produce single-block losses (silencing up to 1,024 samples of a frame damaged
  no block).
- More than one peer at a time, route-loss handling, or iOS.

## What should change elsewhere

- The engine's open review items (#170, #172) apply here unchanged; the link
  does not decide them.
- The bulk receiver could expose the start of a pending frame, so that carrier
  sense could tell an own echo from a peer's frame by position instead of by
  whether the link is transmitting.
