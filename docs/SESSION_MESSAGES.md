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
A message with a missing piece ends as partial at the receiver and is never
delivered. Everything here is exercised in simulation only; no frame of this
protocol has been sent between two devices yet.

## How the host drives it

The engine does no signal processing and does not link the bulk codec. The
host chooses a registered bulk profile and tells the engine its block size and
the number of blocks per frame.

| Step | Input or effect | Fields |
|---|---|---|
| Send | `SEND` input | `handle` = connection id; `data`, `data_len` = the message (copied at acceptance); `arg0` = profile id; `arg1` = 0 (best effort); `value` = block_bytes << 32 \| blocks per frame. Result `handle` = transfer id. |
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
while the message waits in the mailbox, `value` = segments done | segments
total << 32. A `CLAIM` publishes the record again with the mailbox bit clear.

## Replacing the live link layer's stand-in transfer

`origin/feature/live-link` (`cyrinx_link_transfer.h`) moves messages with its
own framing. To use the engine's instead, the link layer:

1. Runs the session engine for discovery and `CONNECT` as it would for any
   connection, and waits for `CHANGE_CONNECTION` active.
2. Submits each message with `SEND` (profile 12 or 14 as tonight's bench
   used, `value = 256 << 32 | 42` or `256 << 32 | 11`) instead of its own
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
direction); bit 15 is set when the initiator sent the message, so an endpoint
never takes its own transmissions, heard back, for its peer's.

Announcement, 16 bytes, beacon class:

| Offset | Field |
|---:|---|
| 0 | version 1 (high nibble) \| type 7 |
| 1 | association id, u24, never 0 |
| 4 | message id, u16, never 0 |
| 6 | bit 23: reliable (refused before admission in this version); bits 0-22: length in bytes, never 0 |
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
  up to `frames_per_turn` frames (fewer when a responder's lease has room for
  fewer: the lease must hold the announcement, the frames and the return).
  Nothing is planned in a turn too short for an announcement and one frame
  (an idle poll's lease); the responder returns it with the pending flag and
  the initiator grants a full lease at once.
- The initiator sends its messages before granting the turn, then grants a
  full lease immediately so the responder can answer or send its own.
- `rendering` is committed at the first `TX_DONE` for the message;
  `rendered` and `bestEffortComplete` together when every segment's frame
  was handed to the sink. A refused frame's segments are planned again in a
  later turn. A message still incomplete after `max_rounds` turns ends
  `partial` (some segments played) or `failed` with `RETRIES_EXHAUSTED`.

Receiving:

- An announcement under the live association, from the peer's direction,
  with length at most `max_message_bytes` and at most 1,024 segments, starts
  reassembly. A repeated announcement of the same id must match exactly. A
  newer id (15-bit serial order) supersedes the message in progress, which
  ends `partial` or `failed` with `SUPERSEDED`; an older id is refused.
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
| Segments per message | 1,024; and at most `frames_per_turn * max_rounds` frames | `SEND` refused, `TOO_LARGE` |
| Outbound messages not yet terminal | `outbound_capacity` | `SEND` refused, `QUEUE_FULL` |
| Unclaimed received messages | `mailbox_capacity` | the next complete message ends `failed`, `MAILBOX_FULL` |
| Transfer records | 16 | the oldest terminal record not in the mailbox is reused; `outbound_capacity + mailbox_capacity` must be at most 14, so one message being received always has a record |
| Messages being received | one per connection | a newer announcement supersedes it |
| Engine memory for messages | `max_message_bytes * (1 + outbound_capacity + mailbox_capacity)` + 16,832 bytes, allocated twice | the second copy is the shutdown-reserve probe's, so a message step at the generation reserve can be undone |

Unclaimed mailbox entries survive the end of a run and are discarded,
zeroed, at the next `START` (the contract allows stopping to discard them).

## What an unauthenticated peer can still do

Cyrinx 3.0 has no authentication (contract section 10). The association id,
message id and digest prefix travel in the clear, so anyone who hears them
can:

- announce a newer message and supersede the one being received (each
  supersession ends a transfer with a stated reason; records are reused, so
  the table cannot be filled, and mailbox entries are never displaced);
- send a block with other bytes for a segment already held and fail the
  message with `BLOCK_CONFLICT`, or for a segment not yet held and make the
  digest check fail it with `INTEGRITY`;
- craft a message whose four-byte SHA-256 prefix matches its forged
  announcement: the digest catches accidental mixing and corruption that
  passed a block CRC, not a deliberate forgery.

It cannot make the receiver deliver bytes that were not all admitted for one
announced message, deliver a message twice, or leave bytes of an earlier
message in a later one.

## Where the semantic contract needed an interpretation

- **Rendering starts at the first `TX_DONE`.** The reducer commits only in
  input handlers, so the announcement's (or first frame's) `TX_DONE` is the
  first point at which a sample range is known to have reached the sink.
- **`cancelled(afterRender)` is unreachable in best effort.** `rendered` and
  `bestEffortComplete` commit together; a later `CANCEL` is an idempotent
  no-op.
- **A refused frame is not a failure.** A failed `TX_DONE` leaves those
  segments unplayed and they are planned again, within `max_rounds`.
- **Not in this version:** priority classes, deadlines and profile policies
  from `SendOptions` (section 8.1); `receiptRequired` is refused before
  admission with `UNSUPPORTED` (C3-22 enables it).

## Depends on the parked connection pull request

This builds on `feature/c3-18-election` (PR #166), whose open question is
what happens when the initiator's turn lease is shorter than a responder
needs. Messages inherit it: a responder whose granted leases never hold an
announcement, one frame and a return keeps its message queued (it returns
each turn with the pending flag) until the connection ends or the message is
cancelled; no rounds are spent. Refusing such a pairing before either side is
active, the recommended answer, removes the case. The integration with
#166's code is limited to: a `turn started` hook at each place a turn
begins, the transfer module's transmissions ahead of the grant (initiator)
and the return (responder), the pending flag, a full lease after a turn that
carried messages, and ending transfers when the connection becomes terminal.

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
  commits that matches the snapshot.
