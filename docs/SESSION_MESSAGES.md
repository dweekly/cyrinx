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
mailbox for the application to collect. This version is best effort: the
sender reports that it played every frame, never that the message arrived.
A message with a missing piece is never delivered; the receiver reports it
partial only if at least one piece arrived. Everything here is exercised in simulation only; no frame of this
protocol has been sent between two devices yet.

## How the host drives it

The engine does no signal processing and does not link the bulk codec. The
host chooses a registered bulk profile and tells the engine its block size and
the number of blocks per frame.

| Step | Input or effect | Fields |
|---|---|---|
| Send | `SEND` input | `handle` = connection id; `data`, `data_len` = the message (copied at acceptance); `arg0` = profile id; `arg1` = 0 (best effort); `value` = `((uint64_t)block_bytes << 32) \| blocks_per_frame`. Result `handle` = transfer id. |
| Play an announcement | `TX_CONTROL` effect | 16 bytes, beacon class, like every other session message |
| Play a frame | `TX_BULK` effect | `profile_id`, `block_bytes`, `block_count`, `length`; the bytes come from `cyrinx_session_read_tx(session, epoch, token, out, capacity, &length)` while the effect is in flight |
| Report it played | `TX_DONE` input | `epoch`, `token`, `status` (a failure means the sink did not take it) |
| A frame was heard | `BULK_RECEIVED` input | `epoch`; `data`, `data_len` = the frame payload; `aux`, `aux_len` = one byte per block, nonzero when that block's CRC passed; `arg0` = airtime; `arg1` = block_bytes; `value` = profile id |
| Collect a message | `CLAIM` input | `handle` = inbound transfer id; `output`, `value` = a buffer and its size. Result `value` = the message length |
| Withdraw a message | `CANCEL` input | `handle` = outbound transfer id |

A `TX_BULK` frame always has the profile's full block count: the engine pads
the last frame of a message with fill blocks of seeded pseudorandom bytes
(all-zero filler defeated a receiver in the 2026-11-22 research). Frame bytes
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

## Replacing the live link layer's stand-in transfer

`origin/feature/live-link` (`cyrinx_link_transfer.h`) moves messages with its
own framing. To use the engine's instead, the link layer:

1. Runs the session engine for discovery and `CONNECT` as it would for any
   connection, and waits for `CHANGE_CONNECTION` active.
2. Submits each message with `SEND` (profile 12 or 14 as tonight's bench
   used, `value = (UINT64_C(256) << 32) | 42` or `(UINT64_C(256) << 32) | 11`) instead of its own
   fragmenter.
3. Executes `TX_CONTROL` through its control bearer and `TX_BULK` by reading
   the frame with `cyrinx_session_read_tx` and modulating it with
   `cyrinx_stream_tx` for that profile, then reports `TX_DONE`.
4. Passes every decoded control frame to `CONTROL_RECEIVED` and every decoded
   bulk frame, with its per-block CRC results, to `BULK_RECEIVED`. It no
   longer reassembles anything itself.
5. Reads outcomes from the commit cursor and collects messages with `CLAIM`.

## Wire formats (session wire version 1)

Multi-byte fields are big-endian. The association id is the connection's
24-bit id. Message ids are 15 bits (1 to 32767, per connection, per
direction), assigned when a message is first planned for a turn, so
messages cancelled in the queue use none; bit 15 is set when the initiator
sent the message, so an endpoint never takes its own transmissions, heard
back, for its peer's.

Announcement, 16 bytes, beacon class:

| Offset | Field |
|---:|---|
| 0 | version 1 (high nibble) \| type 7 |
| 1 | association id, u24, never 0 |
| 4 | message id, u16, never 0 |
| 6 | bit 23: reliable (the sender requires a receipt; this version refuses a local reliable `SEND`, and a receiver that admits such a message gives it no receipt); bits 0-22: length in bytes, never 0 |
| 9 | segment bytes, u8, never 0: every segment but the last is this long |
| 10 | the first four bytes of the SHA-256 of the whole message |
| 14 | CRC-16/CCITT-FALSE of the service id (u16, not sent), then bytes 0-13 |

Data block, the start of every block of a bulk frame (the bulk layer's
per-block CRC covers it, so it has no CRC of its own):

| Offset | Field |
|---:|---|
| 0 | version 1 \| type 9 (data) or 10 (fill: the rest of the block is filler) |
| 1 | association id, u24, never 0 |
| 4 | message id, u16, never 0 |
| 6 | segment index, u16 |
| 8 | the segment: `segment bytes` long, or the remainder for the last; filler after it |

A message is cut into `ceil(length / (block_bytes - 8))` segments. Segment
`i` is bytes `i * s` to `min(length, (i + 1) * s)` of the message, where `s`
= block_bytes - 8: the announcement fixes the tiling, so a sender cannot
describe pieces that overlap or leave a gap.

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
- A message that would start in what is left of a turn an earlier message
  used waits for a fresh turn when those frames plus its later rounds cannot
  finish it and a fresh turn's rounds could. Rounds are counted at what one
  full turn of this endpoint carries: `frames_per_turn`, and for a responder
  no more than its own lease holds after an announcement and a return.
- Nothing is planned in a turn too short for an announcement and one frame
  (an idle poll's lease); the responder returns it with the pending flag and
  the initiator grants a full lease at once. If that next turn is still too
  short, the message spends a round, so a peer whose leases never fit ends
  it within `max_rounds`. A responder refuses `SEND` (`PROFILE_INVALID`)
  when its own `turn_lease_ticks` cannot hold two control airtimes and one
  bulk airtime.
- The initiator sends no message before a return, or an admitted message
  from the responder, proved its responder active; then it sends its messages before granting the turn, and grants a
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
  (outbound: `cancelled` with the stage; inbound: `cancelled` with
  `LOCAL_CLOSE` or `STOP_REQUESTED`). A remote close or a link timeout ends
  them `partial` or `failed` with `CONNECTION_ENDED` when the connection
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
- A held segment is never overwritten. An identical copy counts as
  `blocks_duplicate`; a copy with different bytes ends the message `failed`
  with `BLOCK_CONFLICT` and clears its buffer.
- When every segment is held, the SHA-256 prefix of the whole message is
  checked (`failed`, `INTEGRITY` if wrong); then a free mailbox slot takes a
  copy (`failed`, `MAILBOX_FULL` if none); only then is the transfer
  `received`. The reassembly buffer is zeroed when a message starts and when
  it ends, and a mailbox slot is zeroed before use and after its claim.
- No new block for `reassembly_timeout_ticks` ends the message `partial` or
  `failed` with `REASSEMBLY_TIMEOUT`. The connection ending ends every
  nonterminal transfer with `CONNECTION_ENDED`.

## Limits

| Limit | Value | When reached |
|---|---|---|
| Message length | 1 to `max_message_bytes` (at most 65,536) | `SEND` refused, `TOO_LARGE` |
| Block size | 9 to 263 bytes (the segment length travels in one byte) | `SEND` refused, `PROFILE_INVALID` |
| Blocks per frame | 1 to 64 | `SEND` refused, `PROFILE_INVALID` |
| Segments per message | 1,024; and at most `max_rounds` full turns of frames (`frames_per_turn` each, fewer for a responder whose lease holds fewer) | `SEND` refused, `TOO_LARGE` |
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
  passed a block CRC, not a deliberate forgery.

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
- **Not in this version:** priority classes, deadlines and profile policies
  from `SendOptions` (section 8.1); `receiptRequired` is refused before
  admission with `UNSUPPORTED` (C3-22 enables it).

## Depends on the parked connection pull request

This builds on `feature/c3-18-election` (PR #166), whose open question is
what happens when the initiator's turn lease is shorter than a responder
needs. Messages inherit it; locally, a responder refuses sends its own lease
cannot carry, and a message whose peer's full grants never fit spends a
round per such grant and ends within `max_rounds`. Refusing such a pairing
before either side is active, the recommended answer, would remove the
case. The integration with
#166's code is limited to: a `turn started` hook at each place a turn
begins, the transfer module's transmissions ahead of the grant (initiator,
only after a return confirmed the responder) and the return (responder), the
pending flag, a full lease after a turn that carried messages, cancelling
transfers on a local `DISCONNECT`, and ending them when the connection
becomes terminal.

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
