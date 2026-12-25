# Session engine messages

## In plain English

Once two devices have a connection (docs/SESSION_ENGINE.md), the session
engine can now carry an application message from one to the other. The
sending application hands the engine a message of up to the configured
maximum (at most 64 KiB) and names the bulk profile to use. The engine
copies it, cuts it into pieces that each fill one block of a bulk frame,
announces it with its length and a short fingerprint of its bytes, and asks
the host to play the frames during its own turns. The receiving engine puts
the pieces back together using only the blocks whose checksum passed, checks
the fingerprint of the whole message, and only then places it in a bounded
mailbox for the application to collect. A message can be sent best effort,
where the sender reports only that it played every frame, or reliably, where
the receiver answers after each burst of frames with a short list of the
pieces it holds, the sender plays only the missing ones again, and the
sender reports the message delivered only when the receiver says it has
put the whole message in its mailbox. A message with a missing piece is
never delivered; the receiver reports it partial only if at least one piece
arrived.

Short reliable messages have been exchanged this way over the air between a
Mac and two Android phones on one desk
([study](research/cold-start-matrix-2026-12-02.md)), with the code of
2026-12-02. An earlier branch also moved 20,000 bytes each way between the Mac
and a Pixel 7a, with receipts ([record](LAUNCH_PUSH_2026-11-30.md)); whether any
piece had to be sent again was not established. Longer messages on the merged
code, best-effort messages, recovery rules changed since then, and the handling
of damaged or hostile input have been tested in simulation only.

## How the host drives it

The engine does no signal processing and does not link the bulk codec. The
host chooses a registered bulk profile and tells the engine its block size and
the number of blocks per frame.

| Step | Input or effect | Fields |
|---|---|---|
| Send | `SEND` input | `handle` = connection id; `data`, `data_len` = the message (copied at acceptance); `arg0` = profile id; `arg1` = 0 (best effort) or `CYRINX_SESSION_SEND_RELIABLE`; `value` = `((uint64_t)block_bytes << 32) \| blocks_per_frame`. Result `handle` = transfer id. |
| Play an announcement or acknowledgement | `TX_CONTROL` effect | the announcement: 16 bytes, beacon class; an acknowledgement: 13 to 64 bytes, beacon or capability class as `control_class` says |
| Play a frame | `TX_BULK` effect | `profile_id`, `block_bytes`, `block_count`, `length`; the bytes come from `cyrinx_session_read_tx(session, epoch, token, out, capacity, &length)` while the effect is in flight |
| Report it played | `TX_DONE` input | `epoch`, `token`, `status` (a failure means the sink did not take it) |
| A frame was heard | `BULK_RECEIVED` input | `epoch`; `data`, `data_len` = the frame payload; `aux`, `aux_len` = one byte per block, nonzero when that block's CRC passed; `arg0` = airtime; `arg1` = block_bytes; `value` = profile id |
| Collect a message | `CLAIM` input | `handle` = inbound transfer id; `output`, `value` = a buffer and its size. Result `value` = the message length |
| Withdraw a message | `CANCEL` input | `handle` = outbound transfer id |

A `TX_BULK` frame always has the profile's full block count. When it needs
fewer, the engine repeats them in order until the frame is full, so a receiver
that loses one copy may still have another. Fill blocks (type 10) are no longer
sent, and still accepted. Frame bytes
are copied into the engine's frame buffer when the effect is emitted, so a
cancellation cannot change a frame already handed to the host;
`cyrinx_session_read_tx` returns `CYRINX_STATUS_ERR_NOT_FOUND` once that
frame's `TX_DONE` has been applied or the run has ended.

Transfer progress and outcomes are `CHANGE_TRANSFER` commits: `handle` =
transfer id, `state`, `reason`, `detail` = direction | outcome << 8 | 1 << 16
while the message waits in the mailbox | rounds << 24 (turns spent sending
an outbound message, published whenever it changes), `value` = segments done | segments
total << 32. A `CLAIM` publishes the record again with the mailbox bit clear.
`CHANGE_TRANSFER_INFO` carries the immutable description, when a record is
created and again when an outbound message gets its wire id: `state` =
direction, `detail` = message id | send flags << 16, `value` = bytes |
profile id << 32. With both, a cursor can rebuild every transfer record from
commits, round counts included.

## How the live link carries messages through the engine

The live link (`Sources/CCyrinx/cyrinx_link.c`, [LIVE_LINK.md](LIVE_LINK.md))
has no message framing of its own; the stand-in it once had was removed. It:

1. Runs the session engine for discovery and `CONNECT` as it would for any
   connection, and waits for `CHANGE_CONNECTION` active.
2. Submits each message with `SEND` (profile 12 or 14,
   `value = (UINT64_C(256) << 32) | 42` or `(UINT64_C(256) << 32) | 11`).
3. Executes `TX_CONTROL` through its control bearer and `TX_BULK` by reading
   the frame with `cyrinx_session_read_tx` and modulating it with
   `cyrinx_stream_tx` for that profile, then reports `TX_DONE`.
4. Passes every decoded control frame to `CONTROL_RECEIVED` and every decoded
   bulk frame, with its per-block CRC results, to `BULK_RECEIVED`; it
   reassembles nothing itself.
5. Reads outcomes from the commit cursor and collects messages with `CLAIM`.

## Short texts

A message normally costs an announcement and at least one bulk frame of about
four seconds. Where the control bearer has a class for it, a short message
travels whole in one control frame instead: with the compact control frame
([CONTROL_BEARER.md](CONTROL_BEARER.md)) that is 1.15 seconds for up to 238
bytes. The host turns this on with `text_max_bytes`, the largest control
payload it can carry, and `text_airtime_ticks`, how long one takes at most;
both are 0, off, by default. The live link sets them when `control_geometry` is
`COMPACT`. Both ends must be configured the same way: nothing is negotiated.
The settings govern sending only; a short text that arrives is always taken.

- A message that fits with its 10 bytes of header and checksum is sent as a
  short text, a longer one as before. The profile named in `SEND` is still
  checked, but not used.
- The effect is `TX_CONTROL` in the smallest class that holds it. Up to 64
  bytes (54 of text) that is `CAPABILITY`, with the bytes in `control[]`: 0.81
  seconds with the compact frame. Beyond that it is `TEXT` or `LONG_TEXT`,
  whose bytes are read with `cyrinx_session_read_tx`.
- The receiver treats it as the announcement and the only segment of a
  message, so ids, duplicates, receipts, the mailbox and outcomes follow the
  rules below unchanged. No other message is in progress on either side while
  one is sent.
- A reliable text without a receipt is sent whole again under the same id. It
  spends a round each time.
- A turn that carried only texts and receipts is followed by a grant of a
  short lease, enough for a receipt, one text and the return, so with the live
  link's settings a lost grant costs about 11 seconds instead of 30, or 3 to 4.4
  where both speak up (SESSION_ENGINE.md, "A lost grant or return"). A return
  whose sender has more than one text waiting, or could not fit what it owed,
  asks for the full lease. So does silence where a return was due, if the peer
  was heard in that turn or on the second time in a row
  ([SESSION_ENGINE.md](SESSION_ENGINE.md), "Turns").

## The short data frame

A data frame lasts as long however little it carries: 4.22 seconds with profile 14,
also for the 300 bytes of a few sentences. A host can offer a second, short frame with
the same block size. The live link does so where the compact control frame is used and
the link listens for profile 14: profile 17 is the same kind of sound with 3 blocks (744
bytes of a message) in 1.41 seconds ([DESK_PROFILES.md](DESK_PROFILES.md)). It then
listens for both and says so in its association request or acceptance.

To a peer that said so, whatever profile the message was given for:

- When what is left of a message in this turn fits in one short frame, it goes in one;
  when it needs two and the turn has room for two frames, in two. Everything before
  that goes in long frames.
- Once a block has to be sent again after a short frame carried part of the message,
  the rest of the message goes in long ones. Those carry a few blocks several times
  over, so they survive more.
- The announcement, receipts, rounds and outcomes are the same as before.

In simulation, two phones with nothing lost, a text sent at a random moment was confirmed
after 6.7 seconds and not 10.1 (300 bytes), 7.2 and not 11.2 (700 bytes) and 8.8 and not
10.5 (1,400 bytes), on average. With one sound in ten lost, 700 bytes took 9.9 and not
15.5 seconds (120 texts each). Between two still phones in a garage, 300 or 700 bytes were
confirmed after 4.9 seconds from the initiator and 7.2 from the responder (medians, free channel).

## The sturdy data frame

A Mac sends profile 12: 42 blocks in 3.97 seconds, but in 16-QAM, which breaks more easily
than profile 14's QPSK (11 blocks in 4.22 seconds) when one of the devices moves. Both have
the same block size, and a peer that reads the short data frame listens for profile 14 too.
So a host whose own frames carry more can offer profile 14 as well
(`session_set_sturdy_frame`; the live link does), and to such a peer:

- What is left of a message in this turn goes in one sturdy frame when it fits in one.
- When an acknowledgement shows that fewer segments of the host's own frames arrived than as
  many sturdy frames could have carried, the rest of the message goes in sturdy frames,
  provided that the rounds left can carry it with one to spare.
- The next message then goes in sturdy frames from the start. The one after it tries the
  host's own again; each further break in a row doubles the number of messages that go
  without, up to eight. A message that arrives in the host's own frames ends this.
- A host that does not expect its own frames to arrive says so (`session_prefer_sturdy`), and
  messages begun from then on go in sturdy frames from the start.

Phones use it too: they send profile 14 as before, and to a peer that reads the short frame
also profile 16 (47 blocks in 4.48 seconds), with 14 as the sturdy frame. The rule for when is
in [LIVE_LINK.md](LIVE_LINK.md), "The dense data sound between phones".

After a data frame, a listener that lent no turn waits for the next one of the same message.
A host that notices a sound when it begins sets `session_set_follows`: if none has begun by
then, the listener answers at once instead of after the longest frame's time. This holds also
after a frame of which nothing could be read (`session_frame_unread`).

Short frames come first where both would do. SIMULATED, two devices that both send profile
12 and listen for both, one of them held in a hand (random rooms, `scratch/sim/conversation.py`):
2,500 bytes were confirmed within two minutes in 44 of 50 rooms and not 25. With three photos of
10,800 bytes in each of 40 other rooms, 82 of 120 and not 45 were; a conversation ended at its
first failure. With both devices still, nothing got slower. Waiting for a second bad round
before the change made photos slower. Not yet tried on real devices.

## The announcement and the turn inside the last block

A message's last segment seldom fills its block. The rest used to be filler. A sender now puts
its announcement there when one frame carries the whole message, and the grant or return when
nothing else is left to send. So the message needs no control frame of its own before or after
the data. SIMULATED, two still phones with nothing lost: 700 bytes were confirmed after 2.6 seconds
and not 4.2 (initiator) or 3.4 (responder), 2,500 bytes after 5.5 and not 7.0 or 6.3, and
10,800 bytes in a dense frame after 5.7 and not 7.3 or 6.5. Two phones in a garage lost none of 42 messages with it
([times](../Apps/Chat/LIVE.md#two-phones-in-a-garage-2026-12-25)).

- Only to a peer that said that it reads the dense data frame (it reads these blocks too), and only
  if there is room: 18 bytes for one of the two, 35 for both. Otherwise the control frames go as before.
- Only in a message's first round, and in the second when that repeats the message without asking what arrived.
  Every other repeat has its own announcement, which asks what is missing. So a peer that reads the dense
  frame but not these blocks (some development builds of 2026-12-25) gets the message in the third round.
- The block with the announcement goes first in its frame. When the frame has room to spare, it is also the
  first to be carried again, so that one damaged block does not cost the message.
- The receiver takes them as if each had come alone, the announcement before the message and the
  turn after it.
- If such a frame is lost, its announcement is lost with it. When the listener heard the frame but
  could read nothing of it, or only blocks of a message that it knows nothing about, it says so once no other has followed: a responder returns the turn that it
  had before, with the pending flag, and an initiator lends its turn or takes back the one it had
  lent. If it holds a part of a message, its acknowledgement goes along, and only the rest is sent again.
  Without one the sender repeats a message that went in one frame whole; for a longer one it asks first.
  When nothing was heard at all, the waits for an unanswered turn apply.
- An initiator that lent its turn together with a receipt, and got no answer, repeats the receipt with the next
  one. A turn without a receipt therefore says that the message did not arrive.

## Bundles

A turn that carries a receipt, a short text and the change of turn is three
control frames, each with its own preamble and the gap after it. With
`CYRINX_SESSION_BUNDLE` in `association_flags`, which needs short texts, what
fits goes in one frame instead. The live link sets it with the compact control
frame. In simulation with a phone's delay, the median time from send to receipt
for a 40-byte text falls from 3.6 to 2.9 seconds for the initiator and from 2.7
to 2.5 for the responder.

- A bundle holds two or three messages in this order: one acknowledgement, one
  short text, and the grant or return. Each keeps the form it has alone, with
  its own checksum. The receiver takes them one after the other as if they had
  come alone, so every rule for receipts, repeats and turns stays as it is.
  If one of them is refused, those after it are not looked at.
- The turn goes along only when nothing else is left to send in it. An
  acknowledgement of several fragments, an announcement, a repair already due
  and a best-effort text with another message waiting do not end the turn in a
  bundle.
- An acknowledgement with a 51-byte bitmap goes in a frame of its own.
- A text fits beside a change of turn up to 219 bytes, and beside an
  acknowledgement too up to 202. A longer one goes in frames of its own.
- A bundle that arrives is always taken. The flag governs sending, and nothing
  is negotiated.
- **The price:** what is in one frame is lost together. Several frames give the
  peer several chances to hear that the other end is there. With 20% of frames
  lost or damaged and a 90-second link timeout, 15 of 150 simulated connections
  ended early, against 7 without bundles.

## Wire formats (session wire version 2)

Multi-byte fields are big-endian. The association id is the connection's
24-bit id. Message ids are 15 bits (1 to 32767, per connection, per
direction), assigned when a message is first planned for a turn, so
messages cancelled in the queue use none; bit 15 is set when the initiator
sent the message, so an endpoint never takes its own transmissions, heard
back, for its peer's.

Announcement, 16 bytes, beacon class:

| Offset | Field |
|---:|---|
| 0 | version 2 (high nibble) \| type 7 |
| 1 | association id, u24, never 0 |
| 4 | message id, u16; its low 15 bits never 0 |
| 6 | bit 23: reliable (a receipt is required); bits 0-22: length in bytes, never 0 |
| 9 | segment bytes, u8, never 0: every segment but the last is this long |
| 10 | the first four bytes of the SHA-256 of the whole message |
| 14 | CRC-16/CCITT-FALSE of the service id (u16, not sent), then bytes 0-13 |

Data block, the start of every block of a bulk frame (the bulk layer's
per-block CRC covers it, so it has no CRC of its own):

| Offset | Field |
|---:|---|
| 0 | version 2 \| type 9 (data) or 10 (fill: filler, accepted but no longer sent) |
| 1 | association id, u24, never 0 |
| 4 | message id, u16, never 0 |
| 6 | segment index, u16 |
| 8 | the segment: `segment bytes` long, or the remainder for the last; filler after it |

Last data block: type 13 instead of 9, and at the block's end, in place of filler:

| Offset from the end | Field |
|---:|---|
| 1 | how many bytes the messages before it take, with their lengths, u8 |
| 1 + that | length of the first message, u8, then the message: type 7, or 4 or 6, with its version |
| ... | the second one, behind its length: type 4 or 6, after a type 7 |

Short text, 11 to 248 bytes, capability, text or long-text class:

| Offset | Field |
|---:|---|
| 0 | version 2 \| type 11 |
| 1 | association id, u24, never 0 |
| 4 | message id, u16; its low 15 bits never 0 |
| 6 | flags: bit 0 reliable, other bits zero |
| 7 | the message's length in bytes, u8, never 0 |
| 8 | the message |
| 8 + n | CRC-16/CCITT-FALSE of the service id, then every byte before it |

Bundle, 30 to 248 bytes, capability, text or long-text class:

| Offset | Field |
|---:|---|
| 0 | version 2 \| type 12 |
| 1 | length of the first message, u8, never 0 |
| 2 | the first message: type 8, 11, 4 or 6 with its version |
| ... | the next ones, each behind its length; types in the order 8, 11, then 4 or 6, none twice |

A message is cut into `ceil(length / (block_bytes - 8))` segments. Segment
`i` is bytes `i * s` to `min(length, (i + 1) * s)` of the message, where `s`
= block_bytes - 8: the announcement fixes the tiling, so a sender cannot
describe pieces that overlap or leave a gap.

Acknowledgement fragment, 13 to 64 bytes (C3-22):

| Offset | Field |
|---:|---|
| 0 | version 2 \| type 8 |
| 1 | association id, u24, never 0 |
| 4 | the acknowledged message's id, u16 |
| 6 | the first two bytes of its announced digest |
| 8 | flags: bit 0 complete (a receipt), bit 1 refused, bit 2 cumulative, bit 3 early (what the list lacks may still be on its way); complete and refused exclude each other, go without the other bits and carry no bitmap |
| 9 | start, u16: the segment that bit 0 of the bitmap describes; with the cumulative bit, every segment below it is held |
| 11 | bitmap, 0 to 51 bytes: bit k (least significant first) of byte j is set when segment start + 8j + k is held |
| 11 + n | CRC-16/CCITT-FALSE of the service id, then every byte before it |

**Why these classes.** An acknowledgement uses the 16-byte beacon class (3
bitmap bytes, 24 segments) while two such fragments cover everything held
past the first missing segment, and the 64-byte capability class (51 bytes,
408 segments) beyond that. At the shortest control geometry a 16-byte frame
is 1.13 s and a 64-byte frame 3.17 s, so up to two short fragments (2.26 s)
cost less than one long one, and a third would cost more. A receipt or
refusal is 13 bytes, one beacon-class frame. One acknowledgement has at most
four fragments: with a long bitmap that describes 1,632 segments past the
cumulative point, more than a message can have; with short ones it never
needs more than two.

## Rules

Sending:

- One outbound message is on the air at a time, oldest first. In each turn
  the head message is announced, then its segments not yet played go out in
  the frames the turn has left of `frames_per_turn` (fewer when a
  responder's lease has room for fewer: the lease must hold the
  announcement, the frames and the return). A message that finds no frame
  left waits for the next turn without spending a round.
- A message is not announced until `turn_latency_ticks` after the previous
  message's last frame, so that frame can be decoded before a newer
  announcement supersedes it; a timer plans it then if this endpoint still
  holds the turn (a responder returns the turn instead).
- A message that would start in a turn shorter than a full one waits for a
  fuller turn when those frames plus its later rounds cannot finish it and a
  full turn's rounds could. Rounds are counted at what one full turn of this
  endpoint carries while it owes an acknowledgement (see "When a round is
  spent" below): `frames_per_turn`, and no more than fit.
- Nothing is planned in a turn too short for an announcement and one frame
  (an idle poll's lease); the responder returns it with the pending flag and
  the initiator grants a full lease at once. If that next turn is still too
  short (counting the airtime of acknowledgements it owes, which go first),
  the message counts a starved turn, apart from its rounds; past
  `max_rounds` starved turns it ends `RETRIES_EXHAUSTED`, so a peer whose
  leases never fit, or that keeps acknowledgements owed every turn, cannot
  keep it alive. A responder refuses `SEND` (`PROFILE_INVALID`)
  when the shorter of its own `turn_lease_ticks` and the initiator's stated
  lease cannot hold two control airtimes and one bulk airtime; the initiator
  refuses one when its link timeout leaves no frame after the reserve for
  its peer's answer, and refuses a reliable one (`TIMING_INCOMPATIBLE`) when
  its lease cannot hold the responder's acknowledgement and return
  (docs/SESSION_ENGINE.md, lease admission).
- The initiator may send as soon as it is active: the responder accepted, and
  an announcement under the accepted association makes it active as a first
  grant would. It sends its messages before granting the turn, and grants a
  full lease at once so the responder can answer or send its own.
- `rendering` is committed when a message is planned for a turn (its first
  transmission is then scheduled, contract section 6.2); `rendered` when
  every segment's frame was handed to the sink, and `bestEffortComplete` in
  the next reducer turn (the timer is armed for the same tick), so a
  cancellation or failure ordered in between wins. A refused frame's
  segments are planned again in a later turn; a refused announcement drops
  the rest of that turn's plan, so no frame goes out unannounced. A message
  still incomplete after `max_rounds` rounds ends `partial` (some segments
  played) or `failed` with `RETRIES_EXHAUSTED`.
- A local `DISCONNECT` or `STOP` cancels every nonterminal transfer at once
  (outbound: `cancelled` with the stage, except a reliable message sent in
  full and awaiting its receipt, which ends `unconfirmed` unless loss is
  proven; a last frame still on the air leaves it `cancelled`; inbound:
  `cancelled` with `LOCAL_CLOSE` or `STOP_REQUESTED`). A remote close or a
  link timeout ends them `partial`, `failed` or (sent in full, no loss proven)
  `unconfirmed` with `CONNECTION_ENDED` when the connection
  becomes terminal (`CLOSED` or `FAILED`, not `CLOSING`); a fatal route loss
  ends them with `TRANSPORT_FATAL`. A received close is applied before the
  completion of a message already `rendered`, which then ends `partial`.

Receiving:

- Nothing is admitted unless the connection is active. An announcement under
  the live association, from the peer's direction, with length at most
  `max_message_bytes` and at most 1,024 segments, starts reassembly. A
  repeated announcement of the same id must match exactly. An id up to 1,023
  behind the newest one announced is stale and refused; any other id is a
  new message and supersedes the one in progress, which ends `partial` or
  `failed` with `SUPERSEDED`.
- The inbound transfer record is created by the first admitted block
  (contract section 2.4), not by the announcement.
- A block is admitted only when its CRC passed, it names the live
  association, the peer's direction and the announced message id, its frame's
  block size equals the announced segment size plus 8, and its index is below
  the announced segment count. It is copied to exactly `index * s`, for
  exactly the length the announcement implies. Every length is checked before
  any copy, and `BULK_RECEIVED` bounds `aux_len` (1 to 64), `arg1` (9 to 263)
  and `data_len` (`aux_len * arg1`) before reading a byte.
- Blocks of a newer message that was never announced are kept while no announced message is being
  received, at the place their index gives. They make no record and prove nothing. When that message is announced with
  the same block size, they count as received, and the digest decides as always. Blocks of a still newer
  message, another announcement, two different blocks for one place, the reassembly timeout or the end of
  the connection clear them. So a lost announcement of about half a second does not cost the data sounds that follow it. SIMULATED, still
  phones, nothing else lost: 30,000 bytes confirmed after 19 s, before that 73 s, because the sender took the
  silence for broken sounds and sent everything again in the sturdy one.
- A held segment is never overwritten. An identical copy in a later frame
  counts as `blocks_duplicate`; copies within one frame count once. Blocks that
  fail validation count each time, as `messages_rejected`. A copy with different bytes ends the message `failed`
  with `BLOCK_CONFLICT` and clears its buffer.
- When a data frame completes a reliable message and this endpoint has the turn, it waits for the application's
  answer before it sends the receipt: 4/3 of the turn guard, 0.2 s on the live link, or until a message is
  queued. The time begins at the first input or timer after the message was handed over, because a host that was
  busy decoding has a clock that is behind until then. Then both go in one sound. It does not wait when too
  little of its turn is left for the answer. After two messages without an answer it no longer waits for one, until the
  application sends something. SIMULATED: a short answer to 10,800 bytes arrives 6.5 s after sending, before that
  after 8.1 to 8.6; without an answer the receipt comes up to 0.06 s later. Two phones took 0.03 to 0.09 s to
  check and unpack a picture.
- It waits as long when the peer's control frame brings the outcome of a message of its own together with the
  turn: applications often send the next message then, such as a picture after a greeting. SIMULATED, a picture of
  5,078 bytes asked for 0.15 s after the greeting was confirmed is itself confirmed after 6.0 s from the phone that
  was called and 6.7 s from the other one, before that 8.2 and 7.9 s, because the turn had just gone back.
- It waits as long after connecting, for the application's first message. Each of the three cases counts its own
  misses.
- When every segment is held, the SHA-256 prefix of the whole message is
  checked (`failed`, `INTEGRITY` if wrong); then a free mailbox slot takes a
  copy (`failed`, `MAILBOX_FULL` if none); only then is the transfer
  `received`. The reassembly buffer is zeroed when a message starts and when
  it ends, and a mailbox slot is zeroed before use and after its claim.
- No new block, and no repeat of its announcement, for
  `reassembly_timeout_ticks` ends the message `partial` or `failed` with
  `REASSEMBLY_TIMEOUT`. A repeat shows that its sender still tries, but
  only the receiver's own `max_rounds` of them count between two new blocks, so
  that a message cannot hold the buffer without end. A receiver with fewer rounds than
  its peer may therefore give up first. The connection ending ends every
  nonterminal transfer with `CONNECTION_ENDED`.

Reliable delivery (C3-22):

- **When a round is spent (the rule since #220).** A round is one turn in
  which the message sends anything, and rounds are counted at what a turn
  carries while this endpoint owes one acknowledgement fragment: on a
  lossless link a receiver owes at most one per turn (its held segments are
  contiguous, and one reliable message per direction is in flight), so a
  peer that keeps an acknowledgement owed every turn cannot starve a message
  that was admitted. Admission (`frames` at most `max_rounds` such turns) and
  the partial-turn rule use that count. A turn that holds fewer frames than
  that, for whatever reason (an earlier message, more acknowledgement
  fragments, a cancelled message's frame still on the air), is used only if
  the message can still finish; otherwise the message waits for a fuller
  turn, counting a starved turn once per turn (more than `max_rounds` ends it
  `RETRIES_EXHAUSTED`). Nothing is planned while a frame is on the air: a
  cancelled message frees its slot, not the air, so its replacement is
  planned at that frame's `TX_DONE` with the time that is really left. An
  acknowledgement that arrives while the announcement of a round with
  nothing never sent is still on the air fills that round with what it names
  as missing, in place of the repairs planned without it, in the frames the turn still holds, without spending another
  round, and only while a frame slot is left (otherwise it waits for the
  next round). A receiver sends one acknowledgement per turn: one that falls
  due later in the turn (a frame decoded after the grant) waits for its next
  turn, so a turn never owes more than the count assumes. A round's frames
  carry segments never sent before resends, since the remaining rounds were
  counted for them. When a message's rounds are spent its peer gets one more
  full turn (granted at once, without a round) for a receipt owed for a last
  frame it decoded after returning the turn; only after that does the
  latency-bound wait for a receipt begin.
  Cost: a default responder (24,576-tick lease) is admitted three
  frames per round instead of four, though it still sends four in a turn
  that owes nothing; a responder whose lease holds a frame only when it owes
  nothing (11,008 ticks) refuses reliable and best-effort sends up front.
- **Rounds.** The receiver acknowledges in its next turn, so with
  `frames_per_turn` = N it answers after up to N frames (4 by default and in
  the tests).
- **Sender, each round:** segments never sent are chosen first. Then, if the last
  round's acknowledgement arrived, every segment it did not confirm goes
  out, those owed from an earlier round before the rest, as many as fit, the
  choice going on where the last one stopped so that repairs take turns; if
  it did not arrive, only repairs still owed go
  out and the announcement is sent again, which asks the receiver to answer.
  A repair is owed from the acknowledgement that left it missing until a
  frame carrying it has gone out or a later acknowledgement confirms it
  (since #220), so one that did not fit, or that segments never sent
  displaced, is sent in a later round even if every acknowledgement in
  between was lost. A repair already sent again is not owed: only a newer
  acknowledgement can ask for it once more. The segments chosen leave in
  index order. When
  nothing is left to send but no receipt has come, the round is the
  announcement alone, or with it every unconfirmed segment where those fit in one short data
  frame, which lasts no longer than an answer would take. After `max_rounds` rounds the message ends `partial`
  (some segments acknowledged) or `failed`, `RETRIES_EXHAUSTED`, but only
  `turn_latency_ticks` after its last round would have been planned, so a
  receipt sent just before the turn came back still counts. Planning
  reserves the airtime of the acknowledgements owed.
- **States.** `rendering` at the first `TX_DONE`; `rendered` once every
  segment was handed to the sink, and `awaitingReceipt` in the next reducer
  turn; progress (`segments_done`) counts acknowledged segments. A receipt
  or refusal that arrives before that turn publishes `awaitingReceipt` first,
  in the same commit, so an observer always sees rendered, awaitingReceipt,
  then the outcome (contract section 6.2; the rule since #220). A receipt ends it
  `receiptConfirmed`; a refusal ends it `partial` or `failed`,
  `REMOTE_REFUSED`; `CANCEL` while awaiting is `cancelled`,
  `CANCEL_AFTER_RENDER`.
- **Receiver.** It owes an acknowledgement after any announcement or valid
  block of a reliable message, and sends it first in its next turn: a cumulative fragment from the first missing segment, then bitmaps up to
  the last held one. It also owes one when a turn arrives with nothing heard of an
  incomplete reliable message since the last acknowledgement: the data before
  that turn was probably lost (or is still being decoded), and the sender need
  not spend a turn on asking. Such a reminder restarts the reassembly timeout
  and counts against the receiver's rounds, as the announcement it saves would. There are at most four after each
  announcement or new block, because the sender may have given the message up,
  and none in a turn taken without a grant. When the message is admitted to the mailbox it owes a
  receipt; when it ends any other way (`INTEGRITY`, `MAILBOX_FULL`,
  `BLOCK_CONFLICT`) a refusal. It keeps the identity of the last reliable
  message that ended (id and four-byte digest) and repeats the same receipt
  or refusal for a repeated announcement or block of it, without admitting
  it again: one mailbox entry, one `received` outcome. Accepting a newer
  announcement forgets it, so a later reuse of the id is a new message. A
  reassembly timeout is remembered as a refusal.
- **A lost final receipt** is not a failure: the sender's next round (within
  `max_rounds`) is the announcement, the receiver answers it with the
  receipt again.
- **Unconfirmed is a result (since #220).** `CYRINX_SESSION_OUTCOME_UNCONFIRMED`
  (7; the six earlier codes keep their values) ends a reliable outbound
  message that was sent whole (the frame on the air counts) and ended with no
  receipt, no refusal and no proof of loss: rounds spent
  (`RETRIES_EXHAUSTED`), the connection ended (`CONNECTION_ENDED`,
  `TRANSPORT_FATAL`), or a local `DISCONNECT` or `STOP` (`LOCAL_CLOSE`,
  `STOP_REQUESTED`, where it was `cancelled` before). The message may have
  arrived. An explicit `CANCEL` stays `cancelled`. On 2026-12-01 over the air three of five short-text
  runs reported `failed` for messages that had arrived, because the receiver
  stopped while it owed the receipt; they would now report unconfirmed. The
  live link passes the code through (`CYRINX_LINK_OUTCOME_UNCONFIRMED`).
- **`failed` and `partial` need proof (#220, decided 2026-12-24).** An
  acknowledgement that arrives after the last frame can still have been
  composed before the receiver decoded that frame: deliveries reorder within
  `turn_latency_ticks`, and the receiver's link holds a frame back for as long
  as it senses a carrier. Acknowledgements carry no time and no turn number, so
  the sender dates them by the turns. Take a turn of this endpoint: it began
  with the peer's handover (a grant or a return) and ended with its own. An
  acknowledgement proves loss only if, for some such turn:
  - it arrived more than one `turn_latency_ticks` after the peer's handover. An
    endpoint has one transmission outstanding, so what the peer composed before
    its handover had also left before it, and has arrived by then. What comes
    later was composed after this endpoint's own handover, however long the
    link held it back. A turn that was reclaimed did not begin with a handover
    and does not count;
  - this endpoint requested its own handover more than one
    `turn_latency_ticks` after the `TX_DONE` of the message's last data frame,
    so every frame that will ever be decoded had been;
  - it is not marked early, and marks as missing a segment that no acknowledgement ever
    confirmed, and
    no data frame of the message is on the air.

  A later data frame of the message withdraws the proof, also one the sink
  then refuses, since part of it may have played. The only time bound used is
  `turn_latency_ticks`; there is no bound on how long a link waits for the
  channel, and none is needed. The cost: the answer to the last data round is
  normally composed too soon to count. A round that only asks, or a grace turn
  answered late, gives the proof; without either, a message really lost in
  that round ends `unconfirmed`. One condition is the host's: a frame still waiting for
  the channel when its connection ends must never play. A refusal held over
  into a later connection that drew the same 24-bit id could end a delivered
  message `failed`; the live link drops such frames (#263).
- **A receipt owed at a graceful close (#205).** A `DISCONNECT` of an active
  connection sends a receipt or refusal still owed for a message that ended
  here before its `CLOSE`, in this endpoint's turn, so the sender is
  confirmed. Deliveries may overtake each other within
  `turn_latency_ticks`, so `CLOSE` then waits until the first tick after an
  acknowledgement sent can have been decoded (#220). A responder waits
  inside its lease when the wait and the `CLOSE` fit in it; otherwise it
  returns the turn with the pending flag and closes in its next one. When
  the lease holds one control frame, the receipt takes it; if not even a
  return fits after it, the responder stays silent and closes in the turn
  that follows the initiator's reclaim. With a receipt owed, on the air or
  possibly still decoding, the close deadline is therefore one lease (the
  longer of its own and the initiator's) plus three latencies, three control
  airtimes and two ticks.
  Limits: a receipt the sink refuses while closing is not sent again, and a
  peer that holds the turn past the deadline, or past this endpoint's own
  link timeout, is not told of the close (it ends by its link timeout). `STOP` stays an immediate close and sends
  nothing: its peer reports unconfirmed.
- **Checks on every acknowledgement**, before any of it is applied: the live
  association; a message id whose direction bit is ours; the head message,
  reliable and not terminal, with that id and the first two digest bytes; a
  receipt only once every segment was sent at least once (a refusal may
  come earlier: a conflict ends reassembly at once); a
  cumulative point no further than the message's end with every segment
  below it sent; no bitmap claim past the message's end or for a segment
  never sent. One failed check rejects the whole fragment (`acks_rejected`).
  A fragment that marks as missing a segment an earlier one confirmed counts
  in `acks_conflicting`; the earlier confirmation stands (a receiver never
  gives a segment up).

## Limits

| Limit | Value | When reached |
|---|---|---|
| Message length | 1 to `max_message_bytes` (at most 65,536) | `SEND` refused, `TOO_LARGE` |
| Block size | 9 to 263 bytes (the segment length travels in one byte) | `SEND` refused, `PROFILE_INVALID` |
| Blocks per frame | 1 to 64 | `SEND` refused, `PROFILE_INVALID` |
| Segments per message | 1,024; and at most `max_rounds` full turns of frames (`frames_per_turn` each, fewer when a turn that owes an acknowledgement holds fewer) | `SEND` refused, `TOO_LARGE` |
| Outbound messages not yet terminal | `outbound_capacity` | `SEND` refused, `QUEUE_FULL` |
| Unclaimed received messages | `mailbox_capacity` | the next complete message ends `failed`, `MAILBOX_FULL` |
| Transfer records | 16 | the oldest terminal record that is not in the mailbox and whose last change the live cursor acknowledged is reused (also across `START`); when none is, `SEND` is refused `QUEUE_FULL` and a new inbound message is refused until the cursor acknowledges or its lease runs out. `outbound_capacity + mailbox_capacity` must be at most 14. |
| Messages being received | one per connection | a newer announcement supersedes it |
| Engine memory for messages | `max_message_bytes * (1 + outbound_capacity + mailbox_capacity)` + 16,832 bytes, allocated twice | the second copy is the shutdown-reserve probe's, so a message step at the generation reserve can be undone |

Unclaimed mailbox entries are discarded and zeroed when the run starts
stopping (contract section 6.3 allows it); each record is published again
without the mailbox bit, and a later `CLAIM` is refused.

## What an unauthenticated peer can still do

Cyrinx 3.0 has no authentication (contract section 10). The association id,
message id and digest prefix travel in the clear, so anyone who hears them
can:

- announce a newer message and supersede the one being received (each
  supersession ends a transfer that had admitted a block with a stated
  reason; an announced message that never admitted a block has no transfer
  record, so it ends with no change at all; mailbox entries are
  never displaced; terminal records are reused only once the live cursor has
  acknowledged them, so with a lagging cursor the flood can fill the table and
  stall admission (inbound messages and local `SEND`) until the cursor
  acknowledges or its lease runs out);
- send a block with other bytes for a segment already held and fail the
  message with `BLOCK_CONFLICT`, or for a segment not yet held and make the
  digest check fail it with `INTEGRITY`;
- craft a message whose four-byte SHA-256 prefix matches its forged
  announcement: the digest catches accidental mixing and corruption that
  passed a block CRC, not a deliberate forgery;
- forge an acknowledgement or a receipt for the message in flight: once
  every segment was sent, a forged receipt makes the sender report
  `receiptConfirmed` for a message the receiver may not hold (the negative
  control test does exactly this). A receipt is protocol evidence, not
  authenticated identity (contract section 6.4).

The checks above do stop a forged or replayed acknowledgement from counting
for another message identity, for a segment never sent, or as a receipt
before the whole message was sent.

It cannot make the receiver deliver bytes that were not all admitted for one
announced message, deliver a message twice while its id is within the 1,023 ids the receiver
treats as stale (duplicate suppression is bounded to that window), or leave bytes of an earlier
message in a later one.

## Where the semantic contract needed an interpretation

- **Rendering starts when the message is planned for a turn.** The reducer
  commits only in input handlers, never in the transmission pump; planning
  happens in the handler of the step whose pump emits the first
  transmission, so that is when a sample range becomes scheduled.
- **`bestEffortComplete` follows `rendered` by one reducer turn**, through a
  timer armed for the same tick, so `cancelled(afterRender)` is reachable.
- **A refused frame is not a failure.** A failed `TX_DONE` leaves those
  segments unplayed and they are planned again, within `max_rounds`.
- **Running out of rounds with acknowledged segments is `partial`.** Section
  6.2 makes a timeout after rendering `failed` unless selective receipt
  evidence proves a partial result; acknowledged segments are that evidence.
- **A receiver refusal fails the sender.** A full mailbox, an integrity
  failure or a block conflict at the receiver ends the reliable message at
  the sender with `REMOTE_REFUSED` rather than retrying it (section 6.3
  leaves bounded retry or a terminal outcome to policy).
- **Not in this version:** priority classes, deadlines and profile policies
  from `SendOptions` (section 8.1).

## How it fits with connections

Messages use the connections and turns of [SESSION_ENGINE.md](SESSION_ENGINE.md).
A pairing whose turns are too short to carry a message is refused before either
side becomes active (issue #220, PR #244). The two parts meet wherever a
turn begins or ends, in the "more to send" flag and the turn's length, and when
a connection ends: a graceful close sends a receipt still owed, and cancelling,
stopping or losing the connection gives every open message an outcome.

## Tests

`Tests/CyrinxTests/CyrinxSessionMessage*Tests.swift` over
`SessionVirtualAir.swift`, which now carries bulk frames (4,000 ticks of
airtime), seeded per-block CRC failures, frame drops by content, sink
refusals and tampering:

- delivery of 1, 248, 249, 2,728 and 2,729 bytes with profile 14's geometry
  and 31,265 and 65,536 bytes with profile 12's, in both directions, and both
  endpoints sending at once with no overlapping frames;
- loss classes: one block lost per frame (as measured at 63 cm), bursts,
  whole frames, lost announcements, lost turn handovers, sink refusals;
- refusals before admission, cancellation by stage, the mailbox bound and
  single-use claims, a restarted sender, the transfer-record reserve;
- hostile announcements and blocks: blocks that do not tile, oversize
  lengths, conflicting copies, wrong digests, unannounced, misaddressed and
  self-addressed blocks, a flood of 200 announcements, and every
  `BULK_RECEIVED` length bound;
- 200 seeds with every fault at once (capped under the sanitizers): every
  claimed message is byte-identical to one sent, in order, and every transfer
  ends with an outcome and a reason. A negative control removes the digest
  and conflict checks (a reassembler model fed the same frames) and must
  produce false deliveries;
- byte-identical traces for a seed, and a transfer facade rebuilt from
  commits that matches the snapshot;
- regressions from the first review (`CyrinxSessionMessageReviewTests`): a
  refused announcement, two messages in a one-frame turn, short leases,
  admission only when active, cancellation on close and stop, a lagging
  cursor keeping terminal records, the mailbox discarded at stop, `rendered`
  committed before completion with the description changes, and wire ids
  not used by cancelled messages;
- regressions from the second review (`CyrinxSessionMessageRoundTwoTests`):
  the announcement held until the last frame can arrive, the partial-turn
  deferral, a responder's lease bounding admission, an admitted message
  confirming the responder, a close before completion, published round
  counts, an expired cursor, and `TRANSPORT_FATAL` kept on transfers;
  `CyrinxSessionMessageDeferralTests`: a responder's later rounds counted at
  what its lease carries.

Reliable delivery, `Tests/CyrinxTests/CyrinxSessionReliableTests.swift`:

- every size above in both directions confirmed in one round per four
  frames on a lossless channel, and both endpoints sending reliably at once;
- one block lost in every frame, 100 seeds each, four frames' worth of
  message: rounds to `receiptConfirmed` measured and asserted. The repair frame
  has room for copies, so one lost block in it costs nothing: every message was
  confirmed in two rounds. Before copies replaced filler, profile 14 needed
  three or more in 34 of 100 and profile 12 in 10;

  | Geometry | Loss | 2 rounds | Asserted bound |
  |---|---|---:|---:|
  | profile 14, 11 blocks | 1 in 11 | 100 | 5 |
  | profile 12, 42 blocks | 1 in 42 | 100 | 3 |

- `CyrinxSessionLossProofTests.swift`: a message really lost still ends `failed`, or
  `partial`, from either end; an acknowledgement composed early, delayed past
  a newer grant, held by the link past a reclaim, decoded again during a
  repair or naming no gap proves nothing; a newer grant does not discard a
  proof; a frame still playing when the
  connection times out; the 127-turn limit and turn numbers that never
  repeat too soon; and 2,000 random schedules
  (167 of them refused as too long for their rounds) with loss, reordering
  and channel waits, in which no message the receiver
  admitted is reported `failed` or `partial`;
- lost acknowledgements, lost receipts (asked for again, one mailbox entry),
  the round limit (`failed` and `partial`), a full mailbox (refused, never
  confirmed), cancellation while awaiting the receipt;
- forged acknowledgements for another message id, replayed ones from an
  earlier message, another digest, association or direction, cumulative
  points and bitmaps past the end, a conflicting withdrawal, and receipts
  before the whole message was sent;
- 150 seeds with every fault at once: every confirmed message was claimed
  byte for byte by the receiver, and every transfer ends with an outcome and
  a reason. The negative control forges a receipt from a third party and the
  same invariant reports it; the invariant matches each confirmation to a
  distinct delivery;
- regressions from the first review (`CyrinxSessionReliableReviewTests`): a
  receipt decoded after the turn came back, acknowledgements budgeted before
  a responder plans, a peer that keeps acknowledgements owed every turn
  (ends within the bound; a quiet control delivers), an early refusal, and a
  reused id after other messages.

Receipts at a close and owed repairs (`CyrinxSessionReceiptOrderTests`):

- a receipt delivered at the latency bound and a `CLOSE` delivered at once,
  in both directions, with `DISCONNECT` while the receipt is owed, on the air
  and just sent: the sender is confirmed;
- the shortest lease that allows reliable messages, with room for one control
  frame: the receipt goes, then the `CLOSE` in a later turn (control: with
  none owed the `CLOSE` goes at once); a receipt that leaves no room even
  for a return, with the `CLOSE` sent after the initiator reclaims the turn;
  and a late duplicate callback at the tick the `CLOSE` is due;
- an acknowledgement arriving during the announcement replaces a repair it
  confirms, one acknowledgement asks for each repair once, and repairs take
  turns;
- a repair displaced by a segment never sent, and one that did not fit, each
  sent in the next round after a lost acknowledgement (controls: no
  acknowledgement at all repairs nothing, and an unacknowledged segment is
  still sent again when nothing was displaced).

The ten findings of the engine's landing review (issue #220) are one
deterministic regression each in
`Tests/CyrinxTests/CyrinxSessionFindingsTests.swift`. A finding the engine
still has is wrapped in `withKnownIssue`, so that file is the list of what is
open: the suite stays green, and a fix that makes a wrapped expectation pass
fails the suite until the wrapper is removed. `SessionVirtualAir.swift` can
now hold a frame's playout back from its `TX_DONE` (sink buffering,
`outputLatency`) and give every delivery a minimum delay (`minDelay`).

Progress and truth (`CyrinxSessionProgressTests.swift`,
`SessionProgressSupport.swift`) run two engines whose clocks are independent
(each node reads air time through its own offset and a rate error of up to
300 ppm) and keep apart the moments of a transmission: the request, the
sink's acceptance of the last sample (`TX_DONE`), the end of playout, the end
of decoding, and the application's stop. Each endpoint's configuration is
drawn on its own (lease, frames per turn, rounds, idle poll, link timeout,
airtime bounds), so the tests also see two different timing profiles meet.

- **Progress**, 300 seeds, lossless, both endpoints serviced, mailboxes large
  enough, sink buffering plus decoding inside the latency bound: every
  reliable send the engine admits must end `receiptConfirmed` with its exact
  bytes claimed once, in order, and both connections still active; a send it
  cannot carry must be refused with a reason.
- **Truth**, 200 seeds with loss, duplication, corruption and block loss:
  every transfer ends, no confirmation without a delivery, no delivery twice
  or out of order, and every received message is on the connection it came
  on.
- **Boundary orderings**: two peers, one lease, two transfers (one each way)
  and one lost acknowledgement, in four scenarios. A baseline run records each
  timer deadline; every delivery that can land near a deadline of its
  receiver within the latency bound is moved to one tick before it, onto it
  (before and after that tick's other events) and one tick after it, one at a
  time, then in random combinations of three, each failure shrunk to the
  fewest moves that still fail and reported with its event count.

A responder whose own `turn_lease_ticks` cannot hold an acknowledgement and
a return could never confirm a message; it now refuses the pairing in its
acceptance (docs/SESSION_ENGINE.md, lease admission), and the draws include
such responders.
