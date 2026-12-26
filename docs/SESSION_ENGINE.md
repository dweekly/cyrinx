# The C session engine

## In plain English

A Cyrinx session has to keep track of many things at once. Today the engine in
`Sources/CCyrinx/cyrinx_session.c` tracks transport startup and shutdown,
which nearby devices it has heard, what an observer has seen, and one
connection to another device: which of the two leads, and whose turn it is to
make sound, so that the two avoid talking over each other. How well that works
depends on playback and decoding delays that have not been fully measured on
real devices. It also carries application messages over a connection, best
effort or with a receipt ([SESSION_MESSAGES.md](SESSION_MESSAGES.md)). It
works like a ledger: the app or platform layer hands it one event at a time (a
command, a timer firing, a result from the audio side) and it answers with the
new state and a short list of things to do next, such as "open the audio
route" or "wake me at tick 5000". It never reads a clock, sleeps, or touches
audio itself, so a test can drive it through exactly the same steps a real
session would, with a fake clock, and get the same bytes out every time.

The live link ([LIVE_LINK.md](LIVE_LINK.md)) runs this engine over real sound:
on one desk, idle devices found each other, connected and exchanged receipted
messages in 23 of 30 timed attempts
([study](research/cold-start-matrix-2026-12-02.md)). That was the code of
2026-12-02. The fixes merged since then, and the rules below for damaged,
hostile or badly timed input, are tested in simulation only. These are steps
C3-17 and C3-18 of the [3.0 plan](CYRINX_3_PLAN.md); every symbol is
experimental.

## The reducer

- **Time** is the `now` field of every input, an injected monotonic tick. An
  input earlier than a previous accepted one is rejected. The engine does not
  define a tick's length; every duration in the configuration is in ticks.
  The defaults assume one tick per millisecond.
- **Randomness** comes from SplitMix64 seeded by `random_seed`. Its state is
  part of the context, so a seed and an input sequence fix every output.
- **Rejection** changes nothing: no commit, no effect, no token and no random
  draw. The result names a status and a reason. When the session, input or
  result structure itself is invalid, nothing at all is written.
- **Stale results** (an obsolete token, epoch or timer) are accepted, counted
  in `stale_results`, and change nothing else.
- **One input, at most one ordinary commit**, except the shutdown-reserve sequence.
- **Executor.** Serialize every call on one context on one executor (ADR
  0002). Only the allocator is called back, inside create and destroy.

### Effects

| Effect | Meaning | Host reports |
|---|---|---|
| `OPEN_BEARER` | Open the audio route and streaming contexts | `EFFECT_RESULT` with the epoch, token and status |
| `CLOSE_BEARER` | Close them (teardown token) | `EFFECT_RESULT`, which commits `stopped` |
| `ARM_TIMER` | Wake the engine at absolute tick `deadline` | `TIMER_FIRED` with the token at or after the deadline |
| `DISARM_TIMER` | Cancel the wake | nothing; a late firing is stale |
| `TX_CONTROL` | Send `control[0..length)` on the control bearer in message class `control_class` | `TX_DONE` with the epoch, token and status once the last sample is handed to the sink (it may still be playing: see "Playout against enqueue time") |

For a responder's frame inside a granted turn, `TX_CONTROL` and `TX_BULK` carry
the last tick at which the frame may start and still end inside the lease
(`deadline`; 0 means any time). A host that waits for a quiet channel must not
send it later than that: it reports `TX_DONE` with a failure status, and the
engine plans again in its next turn.

There is one session timer. The engine keeps its own deadlines and asks for a
wake at the earliest one; each new arming replaces the previous token.

### Inputs

| Input | Valid in | Effect on state |
|---|---|---|
| `START` | any | `stopped`: new epoch, `starting`, requests `OPEN_BEARER`. `starting`: joins. `running`: no change. `stopping`: `ERR_BUSY`. `failed`: `ERR_STATE` with the retained failure reason. |
| `STOP` | any | `stopped`: no change. `stopping`: joins. Otherwise `stopping` and `CLOSE_BEARER` under a teardown token. In `starting`, `arg0 = 1` with the run's epoch marks the start's own cancellation (`STARTUP_CANCELLED`) as distinct from an independent stop (`STARTUP_INTERRUPTED`). |
| `RESET` | `stopped`, no cursor | Clears diagnostic counters. Epochs are never reused. |
| `EFFECT_RESULT` | any | Open result in `starting`: `running` or `failed(startupFailed)`. Close result in `stopping`: `stopped`, retaining a teardown failure. Anything else is stale. |
| `TIMER_FIRED` | any | Startup timeout in `starting`: `failed(startupTimeout)`. An early firing re-arms. |
| `ROUTE_LOST` | any | Carries the bearer's epoch; another epoch's notice is stale. With `arg0 = 1` in `starting` or `running`: `failed(transportFatal)`. Otherwise no change. |
| `SUBSCRIBE`, `ACKNOWLEDGE`, `REBASE`, `RELEASE_CURSOR` | any | Observation only; see below. Never advance the generation. |
| `CONTROL_RECEIVED` | any | One control message the bearer decoded (`data`, `data_len`). Used only while `running`; see Discovery and Connections. |
| `TX_DONE` | any | Ends the transmission with that epoch and token; anything else is stale. |
| `CONNECT` | `running` | `handle`: a peer handle. Opens a connection (`establishing`) and returns its id in the result `handle`. Joins (`JOINED`) an establishing or active connection to the same peer; `ERR_BUSY` (`CONNECTION_BUSY`) while another is live or the same peer's is closing; `ERR_NOT_FOUND` (`PEER_UNKNOWN`) for an unknown handle or an observation already past its expiry; `ERR_UNSUPPORTED` for a peer advertising security (`UNSUPPORTED_SECURITY`) or no common version (`VERSION_MISMATCH`); `ERR_STATE` outside `running`. |
| `DISCONNECT` | any | `handle`: the connection id; `arg0` must be 0 (immediate close; graceful is `ERR_UNSUPPORTED`). See Connections. |
| `SEND`, `CANCEL`, `CLAIM`, `BULK_RECEIVED` | — | Message transfers (C3-19) and reliable delivery (C3-22); see [SESSION_MESSAGES.md](SESSION_MESSAGES.md) for their arguments, results and limits. |

## Discovery

While `running`, the engine advertises itself and records who it hears. It
asks for at most one transmission at a time.

- **Identity.** Entering `running` draws an ephemeral 32-bit wire id (never
  0) and a 16-bit role nonce from the seeded generator, committed as a
  `LOCAL_IDENTITY` change. `random_seed` must be nonzero and must differ
  between endpoints (take it from the platform's random source): two
  endpoints with the same seed draw the same identity and each would take
  the other's beacons for its own echo. The identity is not stable across
  runs, not a hardware identifier and not authenticated (contract 2.2).
- **Beacons.** The first beacon is due at a random point in the first
  `beacon_jitter_ticks`; after each `TX_DONE` the next is due
  `beacon_interval_ticks` plus a random 0 to `beacon_jitter_ticks` later, so
  two peers started together drift apart. The jitter must be at least a
  quarter of the interval: with none, two endpoints whose first beacons
  collide would collide forever, since neither ever decodes the other.
- **Listen before talk.** Every `CONTROL_RECEIVED` for the current run, a
  beacon or not, including an empty (zero-byte) frame, marks the channel busy for `lbt_guard_ticks`, or for the
  frame's airtime when the host passes it in `arg0` and it is longer. A
  beacon that falls due while the channel is busy moves to a random slot
  after the busy period, at most three times in a row; the fourth time it is
  sent anyway. The engine only knows about frames it was given; carrier sense
  below the decoder is the bearer's business.
- **Bystanders.** A grant or a return from one other endpoint to another, and
  then one back within 35 seconds, show that the two are connected. (One side
  alone does not: a device that restarted hears its old peer go on offering
  turns to its old wire id.) Neither can answer a beacon, and a beacon may cover
  one of their messages. So for 35 seconds after each such answer, a wait for the
  next beacon that starts then is four times as long as drawn, but at most a third
  of `peer_expiry_ticks`, unless what was drawn is longer. With the live link's
  compact sound that is 8 to 30 seconds instead of 2 to 8. Beacons never stop: a
  fourth endpoint may be looking for this one. A `CLOSE` between the two ends this
  from the next beacon on. Only one such pair is remembered. An
  endpoint that was asking the sender of that answer for a connection
  sends no further request. A request already sent can still be accepted for
  the time two control messages and their decoding take, or
  `establish_retry_ticks` if longer; then, or at once if none was sent, the attempt fails
  (`ASSOCIATION_TIMEOUT`), and the host learns of the sender again from its next
  beacon.
- **Peers.** A beacon with this endpoint's service id from another wire id
  adds a peer (`PEER_FOUND`). Later beacons refresh its liveness silently and
  publish `PEER_UPDATED` only when an advertised field (nonce, capability
  hash, version range, security, flags) changed, or, if nothing changed, as
  a liveness refresh at most once per half `peer_expiry_ticks`, plus the first
  beacon after a connection failed because its peer went silent
  (`ASSOCIATION_TIMEOUT`, `LINK_TIMEOUT`), so a host that lost one peer hears at
  once of another that is there. A refusal does not count: a host that connects
  to whatever is reported would meet it again at beacon rate. Each change
  carries the whole observation (see the header), and the snapshot gives the
  tick and generation of each peer's last publication. A peer not heard for
  `peer_expiry_ticks` is removed (`PEER_LOST`, `PEER_EXPIRED`), checked before
  any received beacon is applied. Stopping removes every peer (`RUN_ENDED`)
  in the stopping commit. Peer handles, like connection ids, are never
  reused for the engine's lifetime, so a handle from an earlier run names
  nothing in a later one.
- **Echo and collision.** A beacon carrying this endpoint's current
  identity, the one before its last renewal, or the identity of either of the
  last two beacons it asked the host to send, is its own echo and is
  ignored. The same wire id with another nonce is a collision report.
- **Rejection.** A nonempty frame that is not a well-formed version-1
  beacon with a valid CRC is counted in `control_rejected` and changes
  nothing else. A
  frame delivered for another epoch's bearer, or while not running, is stale.

### What an unauthenticated peer can still do

Cyrinx 3.0 is unauthenticated: anyone within earshot can send beacons with
any content, and the engine cannot tell a real peer from an invented one. The
limits below keep such a sender from cheaply starving or churning a session;
they do not stop spoofing.

| Abuse | Limit | What still gets through |
|---|---|---|
| Filling the peer table with invented ids | At most four new peers admitted per beacon interval (the rest counted in `peers_ignored`); when the table of eight is full a newcomer evicts the peer silent longest, preferring one heard only once (`PEER_LOST`, `PEER_EVICTED`, counted in `peers_evicted`) | A sustained flood still churns the table at four peers per interval and can evict a real peer that has been silent longer than the invented ones |
| Forcing identity renewal with our wire id | Renewal only after two collision reports within `peer_expiry_ticks` (so a genuine twin, heard once per transmit cycle, still triggers it), and at most once per beacon interval; others counted in `identity_suppressed` | A sender repeating our id can still force one renewal per interval and can impersonate us to others |
| Flooding the event queue with repeated beacons | Unchanged beacons publish nothing; liveness refreshes at most once per half expiry per peer, plus once after a connection fails by silence, which takes at least the reply window of a request, or `link_timeout_ticks`, or the limit on unanswered turns, unless an attempt is given up sooner because of turn messages or another beacon (rows below) | Changing advertised fields (for example the nonce) on every beacon still costs one commit each, bounded by the admission limit for new ids but not for known ones |
| Slowing our beacons, or ending our attempt to connect, with invented turn messages between two others | The wait between beacons is drawn anew, up to four times as long but not past a third of the peer expiry, unless the ordinary wait is longer; the host may ask again | Finding a peer takes up to four times as long, and an attempt whose target's wire id the sender knows can be ended |
| Holding off our beacons with constant traffic | At most three consecutive listen-before-talk deferrals | Our beacon may be sent into a busy channel and be lost |
| Ending our attempt to connect with an invented beacon | Only once two requests have gone unanswered and the peer asked has been silent for two of the longest beacon intervals, whether or not it is still in the peer table | An attempt whose peer is there but out of earshot for that long ends early, and may be followed by one to the invented id |
| Ending a connection with an invented beacon | Only once the peer has been silent for longer than two beacon intervals and a turn take, or for two beacon intervals and three questions where this endpoint speaks up, and only by an id first heard after that silence began, or by the peer's own id | Someone who can also drown out the peer for that long ends the connection sooner than the link timeout would |
| Faking a peer's capabilities or security offer | None; observations are evidence only, and no connection exists yet | Everything the beacon claims |

### Beacon wire format

Multi-byte fields are big-endian. Every message ends with a CRC-16/CCITT-FALSE
(polynomial 0x1021, initial value 0xFFFF, no reflection, no final XOR) over the
bytes before it. The control bearer adds its own CRC-32; the session CRC also
guards the engine against a bearer or test harness that hands it damaged bytes.

Beacon, 16 bytes, sent in the bearer's beacon class:

| Offset | Size | Field |
|---|---|---|
| 0 | 1 | Beacon format (high nibble, 1) and message type (low nibble, 1 = beacon) |
| 1 | 1 | Supported wire versions: lowest (high nibble), highest (low nibble); 2 and 2 |
| 2 | 2 | Service id (`service_id`) |
| 4 | 4 | Sender's ephemeral wire id |
| 8 | 2 | Role nonce |
| 10 | 2 | Capability hash: CRC-16 of the two bytes (version range, security mechanism) |
| 12 | 1 | Flags: bit 0 accepting associations (set while `CYRINX_SESSION_ACCEPT_INBOUND` is on), bit 1 seeking a peer (set while the sender knows none), bits 2-4 security mechanism (0 = none) |
| 13 | 1 | Seek target: low byte of the sought peer's wire id (0 when not seeking) |
| 14 | 2 | CRC-16 of bytes 0 to 13 |

This version never sets a security mechanism or a seek target; a connection is
requested with its own message instead. A request that answers a greeting with
the seeking flag set, from the only peer known and with nothing heard since,
goes out without listen before talk: its sender knew nobody, so it cannot be
asking us, and has stopped to listen. If that greeting may have crossed our
own, its sender may be about to answer ours the same way: then only the smaller
wire id goes ahead. After any other frame a request waits its random turn as
above.

The beacon's layout and first byte do not change with the wire version, so
endpoints of different versions still find each other and `CONNECT` can say
`VERSION_MISMATCH`.

## Connections and turns

`Sources/CCyrinx/cyrinx_session_connection.c`. One connection at a time, to
one discovered peer. Its states are the contract's (section 5): this version
enters `establishing`, `active`, `closing`, `closed` and `failed`, never
`degraded` or `recovering`. Every state change is a `CONNECTION` change
(handle: connection id; detail: role; value: peer handle); the snapshot's
`connection` view adds the wire id, association id (in `tag`), turn and the
connection's `SecurityStatus`, which is always the unsecured baseline (all
zero). Connection ids are unique within an epoch.

- **Association and election.** `CONNECT` makes this endpoint a requester:
  it sends association requests (listen before talk, as for beacons, then
  `establish_retry_ticks` plus a jitter span that starts at
  `establish_retry_ticks` and doubles after each unanswered request, up to
  eight times, so two requesters whose requests collided drift apart) until one
  is accepted. A beacon of the target that comes `turn_latency_ticks` and one control message
  after a request suggests that the request was lost, as a target that took it would answer and
  send no more beacons: the next request is then due within half of `establish_retry_ticks`,
  unless two others are heard talking. (It is no proof: a beacon can wait for a quiet channel,
  and a target can refuse. The number of requests stays the same, so an attempt whose target
  greets but hears nothing ends sooner.) The attempt fails with `ASSOCIATION_TIMEOUT` after
  `establish_attempts`, or once another request could not be delivered
  within the association lifetime (300,000 ticks from `CONNECT`, the same on
  every endpoint). It fails sooner, with the same reason, when the peer seems
  to be gone and another is there: on the beacon of another peer that accepts
  connections and shares our version and security, once two requests have gone unanswered and the peer asked has been silent for two of the
  longest beacon intervals. The same commit then reports the peer heard
  (`PEER_UPDATED`), so the host can turn to it. A device that restarts comes
  back under a new wire id, so this is how the other side stops calling the
  old one. A request from another device, addressed to this endpoint, does the
  same: a device that is itself asking sends no beacons. That request is then
  answered at once, or, when the host has yet to acknowledge the end, right after it
  does, if that takes no longer than `turn_latency_ticks`; after that its next retry
  is. The last request must be older than `establish_retry_ticks` and
  than two control messages with their latency. That covers an acceptance sent
  at once by a peer whose control messages are no longer than this endpoint's,
  even if it had one on the air first. This is an exception to the full reply
  window below: a peer that takes longer to answer, or has a much longer
  `control_airtime_ticks`, may after that much silence find its acceptance
  ignored. Nothing is lost, since it could not send yet, but unless another
  request follows it stays taken until its link timeout. The endpoint that accepts a request becomes the
  *responder*; the requester whose request was accepted becomes the
  *initiator*. The acceptance repeats the request's association id, so the roles are
  complementary by construction. When both endpoints request at once, only
  the one with the smaller wire id answers (and publishes its role change);
  the larger keeps waiting for the answer to its own request. Without
  `CONNECT`, an endpoint with `CYRINX_SESSION_ACCEPT_INBOUND` (the default)
  answers requests addressed to it. A request from a sender not yet heard is
  observed as that peer (`PEER_FOUND`, under the beacon admission limit),
  since a requester stops beaconing. Beacons pause while a connection is
  live and resume when it ends; the connection's own traffic keeps its peer
  observation from expiring.
- **Timing.** A request carries the requester's longest lease
  (`turn_lease_ticks`) and an acceptance the responder's return time (the
  next whole lease unit above its `control_airtime_ticks`). If the
  responder's return time is longer than the requester's lease, the pairing
  is refused on both sides before either reports `active`: the responder
  still sends its acceptance, so the initiator learns why, then fails with
  `TIMING_INCOMPATIBLE`; the initiator fails with the same reason on reading
  the acceptance and never grants. Every pair using the default
  configuration is compatible (96 units of lease against a 13-unit return).
- **Lease admission (the rule since #220).** A pairing, and then a send, is
  admitted only if the turns it implies can carry it; otherwise it is refused
  before anything is accepted, never accepted and then failed. The responder
  also refuses the timing (`TIMING_INCOMPATIBLE` on both sides, before either
  is active) when its own `turn_lease_ticks`, which caps every grant, cannot
  hold an acknowledgement and a return (twice its return time), or when its
  `link_timeout_ticks` does not exceed the longest silence an initiator may
  leave it: the turn it is lent (the shorter of the two leases), the
  protocol's longest idle poll (`CYRINX_SESSION_MAX_IDLE_POLL_TICKS`, 30,000;
  `cyrinx_session_create` refuses a larger `idle_poll_ticks`), two latency
  bounds and a control airtime. The initiator cannot see either, so the
  acceptance says so: a timing byte of 0 (never valid otherwise, so an endpoint built before this rule rejects the acceptance) refuses the pairing. The initiator
  refuses a reliable `SEND` (`TIMING_INCOMPATIBLE`) when its own lease cannot
  hold the responder's acknowledgement and return (twice the stated return
  time); best effort is still carried. A responder counts its rounds, and
  refuses a `SEND` its turns can never carry (`PROFILE_INVALID`), at the
  shorter of its own lease and the initiator's stated one. The initiator
  sends in its own turn only while its link deadline still leaves a grant,
  the full lease and two latency bounds for the peer's answer, and counts its
  rounds at what such a turn holds. This keeps the shared timing profile:
  nothing is negotiated beyond the two existing timing bytes.
- **Turns.** After the election the initiator holds the turn. It grants the
  turn with a lease and stays silent until the turn comes back; the
  responder transmits only while it holds an unexpired lease, starts nothing
  that would not end inside it, and ends its turn with a return. A grant is
  accepted once (its 8-bit serial sequence must be newer than the last one
  accepted), so a duplicated or delayed grant cannot extend a lease, and a
  grant never lends more than the responder's own `turn_lease_ticks`. Only
  the initiator may reclaim the turn, at the grant's `TX_DONE` plus the lease
  plus twice `turn_latency_ticks` (sooner where it speaks up, see "A lost grant or
  return" below): the responder's lease started when it
  decoded the grant, no earlier than that `TX_DONE`, so as long as delivery
  takes at most `turn_latency_ticks` the responder is silent by its own rule
  before the initiator speaks again, and a return sent at the end of the
  lease is decoded before the turn is reclaimed (a return that arrives after
  reclaim is stale). A duplicate return is not evidence of liveness. After
  becoming active an initiator also holds off
  until its last request's `TX_DONE` plus `turn_latency_ticks` plus the longer
  of its own `control_airtime_ticks` and the responder's stated return time,
  plus 512 ticks in which a repeated acceptance may start late,
  if the acceptance it heard answers an earlier request, because one to the
  last may still follow. When it answers the last request the initiator may
  speak at once. Requests are numbered within an attempt and an acceptance
  repeats the number it answers; a responder answers each number at most once
  and none below the newest it has seen, so no further acceptance can come,
  however late or often a copy of a request arrives. A repeated acceptance also
  carries a latest start: held up by a busy channel past the moment the
  initiator may speak, it is dropped, and an initiator that heard neither asks
  again. A message planned during the hold-off counts it against the link
  timeout. With nothing to send, the
  first grant waits `lbt_guard_ticks` (or `idle_poll_ticks` if that is
  shorter), so that an application told of the connection just now can send
  first. For the same reason a responder that bundles
  ([SESSION_MESSAGES.md](SESSION_MESSAGES.md), "Bundles") waits as long before
  its first transmission after the connection became active, unless it already
  has a message, is in the middle of receiving a longer one, or its lease has no
  room to spare. In simulation, with both
  applications sending at once on being connected, that took the mean time from
  start to both receipts from 14.9 to 11.3 seconds. A responder that refused the timing takes
  no grant. An idle grant lends just enough for a return (the next whole lease
  unit above `control_airtime_ticks`), so a lost grant costs
  about five seconds; it is never shorter than the responder's stated
  return time. A return flagged "more to send" earns the next grant
  the full `turn_lease_ticks`. Where short texts are on
  ([SESSION_MESSAGES.md](SESSION_MESSAGES.md), "Short texts"), an idle grant,
  and one after a turn that carried only texts and receipts, also has room for
  a receipt and one text, and a return says when no more than that is waiting.
  An endpoint that speaks up (below) always lends the full lease: it notices a lost
  grant by the silence, long before either lease is over, and a peer with a longer
  message need not hand the turn back to ask for more. In simulation that saved a
  second phone 1.8 seconds on a message sent right after a receipt.
  The initiator offers an idle turn every
  `idle_poll_ticks`.
- **A moment for the application.** It learns of a connection, or of the receipt
  (or refusal) for its message, when the engine does, and may send something at that very
  moment. So where bundles are on, an endpoint that has the turn and nothing to send holds its
  first transmission after connecting, after an outcome of its own message and after
  a message it received in data frames, for 4/3 of `lbt_guard_ticks`, an acknowledgement it owes
  included. The time begins at the first input or timer after the event, as a host that was busy decoding has a
  clock that is behind; for an initiator still holding back after a repeated request, once that has passed.
  A message given to it meanwhile goes at once, in that turn. After two such
  events of one kind that brought no message it no longer waits for that kind, until the application sends
  something ([SESSION_MESSAGES.md](SESSION_MESSAGES.md#rules)).
- **Speaking up.** Off by default. `CYRINX_SESSION_SPEAK_UP`, which needs short
  texts, governs what this endpoint does; nothing is negotiated, so set it on
  both. After a return that said nothing is waiting, a
  responder that is then given a message does not wait for the next grant. From
  half a `turn_latency_ticks` after that return has ended, if nothing was
  heard since it began, it sends the message at once, and nothing with it, not even an
  acknowledgement it owes: a short text, or the first time a longer message whose
  frames all fit in one turn, with its announcement. The initiator
  then holds its answer back until the last of those frames has come, or for one bulk
  airtime and `turn_latency_ticks` after the announcement or the last frame with something of
  the message in it, and never longer than a full turn's frames take. For anything else, and
  for a message with only one round left, it repeats the return with the pending flag, which the initiator
  takes as a request for a turn. Heard sound that does not decode puts this off by one answer time (the
  sound's airtime, `turn_latency_ticks` and `control_airtime_ticks`), unless it turns
  out to be the beacon or the turn message of a third endpoint (sound
  reported before that message began, by its airtime, still counts); a frame
  from the initiator ends it until the next idle return. Without an answer it
  tries once more after the same time and half a `turn_latency_ticks`, so that
  a peer that spoke at the same moment tries first, then waits for a grant. The price is
  that the two can speak at the same moment, which grants alone rule out: both
  frames may be lost, and the message goes again under the usual rules. What
  counts as delivered, confirmed or repeated does not change.
- **Listening first.** Where this endpoint speaks up, it starts nothing on a
  connection while the host reports sound that cannot be read yet, for the airtime
  the host gives with it. The frame would have to wait for a quiet channel anyway,
  and one put together before the peer's text has been read leaves out the receipt,
  which then costs another turn. Whether or not a frame comes of it, the timer looks
  again when that airtime is over, so in its own turn a false alarm holds a message back no longer
  than the sound, though a short turn may then have no room left for it. Nothing is
  planned meanwhile, so no round is spent and no message id given out. Any frame that
  is read ends the wait, even one that has nothing to do with the sound reported; the
  receipt may then go a turn later. Sound reported again and again keeps the
  endpoint silent as long as it lasts; the link timeout still applies.
- **A lost grant or return.** Where this endpoint speaks up, an initiator also
  notices sooner that a turn it lent will not come back. A responder answers as
  soon as it has read the grant and the channel is quiet, so after `turn_latency_ticks` without a sound the
  initiator takes the turn back, not after the whole lease. It waits one answer
  time (`control_airtime_ticks` more) when that happens twice in a row, so that a
  slow device is not talked over each time, and after bulk frames, which take
  longer to decode. With the live link's settings that is 3.0 or 4.4 seconds.
  Each sound it is told of, read or not, puts the moment off to one answer time
  after that sound, if that is later, but never past the lease's own limit above.
  So the host must report sound as soon as it senses it, as the live link does.
  A sound that turns out to be the beacon or the turn message of a third endpoint
  counts no more than for speaking up (see above), except that the peer is left half a
  `turn_latency_ticks` to begin an answer that waited for it to end. When a short text of
  the peer's, or the last data frame of a longer message, is read, the turn comes back after half a `turn_latency_ticks` of silence: a
  peer that has the turn sends something right behind it, at least the return, so
  one that falls silent probably never got the grant. Both hold only for the first turn
  that goes unanswered. The return may have ended and still be on its way to the
  initiator, and then a turn is wasted; the next wait is a full one, so a peer that is
  there gets a return through.
  *Known limit (2026-12-25):* a turn taken back early counts as one of the two
  unanswered turns after which a newly heard device can end the connection ("A connected
  peer that restarted", below). That still takes a second one, waited for in full, and a
  peer unheard for as long as said there.
  The two may now speak at once here too, because a responder can have been held up.
  The usual repeats then apply, but a best-effort message may be lost. Some rules
  keep the rest as it was:
  - The turn is not taken back before the lease's own limit while it is the one
    left for the receipt of the initiator's own message, whose rounds are spent.
  - A list of what is missing goes out as usual, but until that limit or the return of
    the turn taken back it is marked early: the responder may still be sending those
    parts. It says what to send again, and proves nothing lost
    ([SESSION_MESSAGES.md](SESSION_MESSAGES.md), wire format).
  - A turn lent after an unanswered one is never shorter than that one.
  - A responder lent a turn it is still using goes on with its plan.

  In simulation with one sound in ten lost and both sides sending 40-byte
  texts at random times, the mean time from send to receipt fell from 9.1 to 5.6
  seconds and the slowest tenth from 16.4 to 13.0 (216 texts); for 2,000 bytes the
  mean fell from 24.5 to 16.1 seconds (144 messages).
- **Order of checks.** Every received frame first applies any overdue
  association or link timeout, so a late timer cannot let a frame revive an
  expired connection. A responder keeps the association it adopted until it
  is confirmed or abandoned: a request with another association id
  replaces it only `turn_latency_ticks` or more after the last adoption (an
  older request delivered late arrives within that bound) and only if it
  passes the same admission as a fresh inbound request (accepting inbound,
  one per `establish_retry_ticks`, not a retired attempt); the abandoned
  attempt then fails (`SUPERSEDED`) and the newer one gets a new connection
  id. A retry of an inbound attempt that already ended here is ignored, also
  after other connections in between, for the association lifetime plus a
  latency bound, whatever ended it (a refusal for security, version or timing included). A sender
  holds at most four live entries (its own oldest gives way to its newest);
  another sender's live entry is never taken. Entries are added at most once
  per inbound admission window (`establish_retry_ticks`, which a crossed
  answer to our own `CONNECT` also uses), and the table (128 entries) is
  sized so that rate cannot fill it: a configuration is refused at create
  unless the lifetime plus a latency bound, divided by the window and
  rounded up, plus five fits (the defaults need 106; `establish_retry_ticks`
  below about 2,440 is refused). Should the table ever have no room, the
  attempt is refused and counted in `retired_table_full`, which the
  configuration check keeps at zero. A repeated request while
  our acceptance is still on the air is not answered twice, unless that
  acceptance is never played and none was before it. When both
  endpoints requested, the smaller wire id answers even if the two drew the
  same association id, and the larger asks again at once if it has a
  request left. Every request can be answered until the first tick after
  twice `turn_latency_ticks` plus `turn_lease_ticks` from its end (one
  transmission the responder may already have on the air, then a compatible
  responder's acceptance); a retry that listen-before-talk defers never
  shortens that, and after the last request only that window is armed. The one
  thing that cuts it short is giving up a silent peer for another one heard,
  described under "Association and election" above. No transmission starts once a deadline the timer would act on has
  passed, whatever input runs first. An idle grant that
  went unanswered is followed by one with the full lease (with short
  texts on, only if the peer was heard in that turn or the turn before it went
  unanswered too), in case the
  responder's airtime bound needed more.
- **Playout against enqueue time (the rule since #220).** `TX_DONE` means
  the sink took the last sample, not that it has played. A transmission has
  four moments: the engine asks for it, the sink takes its last sample
  (`TX_DONE`), its last sample plays, and the peer's decoder hands it over.
  `turn_latency_ticks` bounds the time from `TX_DONE` to that hand-over,
  sink buffering and playout included, not only decoding; every deadline the
  engine counts from a `TX_DONE` (the reclaim, the request's reply window,
  the hold-off, the message boundary) adds it. A host sets it to its output
  buffering plus its decode and service delay. With that bound the reclaim
  at the grant's `TX_DONE` plus the lease plus twice the bound plus one is
  never early: the grant is decoded within one bound, the return ends inside
  the lease, and it is decoded within one more. The engine code did not
  change; the reviewer's case (200 ticks of buffering and 2,000 of decoding
  against a 2,000-tick bound) is outside the stated bound, and the test
  keeps it as the negative control.
- **Liveness (the rule since #220).** Nothing valid from the peer under the
  association for `link_timeout_ticks` fails the connection
  (`LINK_TIMEOUT`); a responder that accepted but never received a grant
  fails after the same time (`ASSOCIATION_TIMEOUT`). Only traffic that is
  accepted, or recognized as a repeat of something accepted, counts as
  hearing the peer: an acknowledgement after every check passed, an
  announcement admitted or repeated exactly, a block admitted or a copy of
  one held or of the newest message announced, after it ended here. A stale
  receipt, a refused announcement, a block no announcement covers or a block
  of any older message does not postpone the timeout, and a refused
  announcement does not prove the responder active.
- **A connected peer that restarted.** A device that dies without a `CLOSE`
  comes back under a new wire id, and waiting for the old one until
  `link_timeout_ticks` keeps it out. The same goes for a requester that
  restarts after it was answered and before its first grant, and for a peer
  that ended the connection when its `CLOSE` was lost, or gave up its request
  when the answer was: it beacons again under its own wire id, which a
  connected device does not do. So the connection fails sooner, with the
  reason its time limit would give, on such a beacon when all of this holds:
  its sender accepts connections and shares our version and security; the
  connected peer was last heard in the connection before that (for a new wire
  id, before its first beacon; the last 8 devices to leave the peer table are
  remembered for this); and the connected peer has been silent for two of the
  longest beacon intervals and for one `turn_lease_ticks`, two
  `turn_latency_ticks`, one `control_airtime_ticks` (or `text_airtime_ticks`,
  when longer) and one idle poll together. The idle poll is an initiator's own
  `idle_poll_ticks`; a responder is not told its peer's and allows for the
  longest, 30,000. Where this endpoint speaks up it asks instead, and the idle
  poll, the lease and the rest need not pass once the questions are spent (see
  "Asking a doubted peer"). An initiator must also have reclaimed two turns since the
  last return, and hold the turn: a device heard while the peer may still be
  answering is acted on when that turn is reclaimed. The same commit reports the new peer
  (`PEER_UPDATED`; of several the one heard last), so the host can turn to it. This is a rule of thumb, not a
  proof: a peer whose control messages last longer than ours, or one that waits
  for a busy channel, can be silent for longer. Nothing says that it is the
  same device: a stranger that arrives while the peer cannot be heard for that
  long ends the connection too. For a responder one lost grant can be enough,
  if a stranger appears just then.
- **Asking a doubted peer.** Where this endpoint speaks up, a beacon that could be the restarted peer's
  (as above: a device that accepts connections, first heard since the peer was, or the peer's own beacon)
  makes it ask. An initiator that holds the turn lends it half a `turn_latency_ticks` later instead of at
  the next idle poll. A responder that was lent a turn before repeats its return with the pending flag,
  but only one answer time and half a `turn_latency_ticks` later, so that the two do not ask at the same
  moment when both heard the beacon, and again after each such time without an answer. Three questions
  without an answer and two of the longest beacon intervals of silence end the connection. A question
  that was not played does not count, nor does a turn that the initiator lent before it heard the beacon,
  and anything heard from the peer starts the count again. A responder that missed the last grants asks
  under the number of the last one it read. The initiator takes the peer to have been there one
  `turn_latency_ticks` before it hears that, so only a device first heard later can still be the peer,
  restarted. It does not count as hearing the peer for `link_timeout_ticks`, because an old copy could
  say the same. The initiator then lends a turn at once, unless its last grant ended less than a
  `turn_latency_ticks` ago. While an endpoint listens to a sound it sends no question; noise puts off the
  end by one answer time at most. When two others are heard to connect to each other, the doubt ends
  until a device is heard again, and while two others talk only the ordinary turns go on: their messages
  would cover the answers. Normally a stranger costs one exchange. With the live link's settings the next
  message after a restart was confirmed after 39 to 40 seconds on average instead of about 60
  (simulated). A live peer that cannot be heard for that long while a stranger appears is given up sooner
  too.
- **Turn numbers (the rule since #220).** They run from 1 to 255 and then
  repeat, and a responder tells newer from older over half of them, 127. Two
  rules keep an old frame from passing for a current turn. An initiator that
  has reclaimed 127 turns since the last return it accepted ends the
  connection (`LINK_TIMEOUT`): the responder may by then take its grants for
  old ones, and a return held back any longer could meet its own number
  again. And it spends more than one `turn_latency_ticks` on every 32 numbers,
  so a copy still under way is never 127 turns old. Neither shows in ordinary
  use: with the default 90,000-tick link timeout a silent peer ends the
  connection long before, and 32 real turns take over half a minute.
  *Known limit, accepted for 3.0 (2026-12-24):* the initiator counts returns
  it did not hear, not grants the responder missed. If 127 returns in a row
  are lost while other frames still arrive, it ends a connection that could
  have recovered, and a delivered message still waiting for its receipt ends
  `unconfirmed`. At the default timing that takes about an hour (calculated,
  not measured). Zero is never sent, so a responder whose last accepted number
  is 129 to 255 takes only the next 126 grants; the 127th is one wasted turn
  before the connection ends.
- **Channel wait.** The engine starts nothing that does not fit its lease, but
  `TX_DONE` may come later than that: the live link holds a frame back while
  it senses a carrier, with no limit, so a responder's frame can play after
  its lease ended and its turn was reclaimed. No outcome depends on that wait
  being short ([SESSION_MESSAGES.md](SESSION_MESSAGES.md), "`failed` and
  `partial` need proof"). A host must drop a frame that still waits when
  the connection it was composed under ends, and report its `TX_DONE` with an
  error status. Ids can repeat, so a frame played later could be taken for
  part of another connection. Beacons and `CLOSE` may still go out. The live
  link does this (#263).
- **Last request (the rule since #220).** When the request just sent is the
  last one (by count or by the association lifetime), the attempt records
  that no retry remains: its reply window is only the time to accept the
  final reply, and at its end the attempt fails `ASSOCIATION_TIMEOUT` (or
  before it, when the peer is given up for another); it is never read as the
  time of another request.
- **Close.** `DISCONNECT` on an `establishing` connection commits `closing`
  and `closed` together and sends nothing. On an `active` one it commits
  `closing`, sends `CLOSE` in this endpoint's turn and commits `closed` at
  its `TX_DONE`; a responder whose `CLOSE` was not sent (its `TX_DONE` has an
  error status, for example because the lease ran out first) sends it in its
  next turn; if no turn comes within one lease plus latency plus two
  control airtimes, it commits `closed` without telling the peer. A responder that
  may speak up (see "Speaking up") sends `CLOSE` without a turn, once, when it could
  send a text that way and owes no receipt. A receipt
  owed goes first and `CLOSE` waits until it can have been decoded, with a
  longer deadline ([SESSION_MESSAGES.md](SESSION_MESSAGES.md), "A receipt
  owed at a graceful close"). A received
  `CLOSE` from the peer, to us, with the association id commits `closed`
  (`REMOTE_CLOSE`).
  `STOP` commits the connection `closing`, then `closed` (`TRANSPORT_STOPPED`), in the
  stopping commit, before the lifecycle change; a transport-fatal failure
  commits it `failed` (`TRANSPORT_FATAL`) in the failing commit, before the
  lifecycle change.
- **Security and version.** Every beacon from the connected peer is
  checked, also one that re-creates an expired observation and one that
  discovery's admission limit refuses to observe: a security offer fails
  the connection with `UNSUPPORTED_SECURITY`, a version range without ours
  with `VERSION_MISMATCH`. A request that requires security from a sender
  not yet heard is not observed at all. A peer whose beacon advertises a security
  mechanism cannot be connected (`CONNECT` refused); a request or acceptance
  carrying one (on every path that adopts a request), or a change of the
  peer's advertised security while the connection is live, fails it with
  `UNSUPPORTED_SECURITY`. Nothing raises
  the connection's `SecurityStatus`.
- **Identity.** The wire id is not renewed while a connection is live
  (collision reports are counted in `identity_suppressed`).

### What an unauthenticated peer can still do with connections

Every connection message names its sender, its target and a 24-bit
association id from the seeded generator; a turn message counts only if all
three match, so guessing or reusing another pair's id does nothing. This is
not authentication: anyone who hears one exchange can copy all three. That
residual exposure, out of scope for 3.0, is what the table describes; it
closes only once a negotiated mechanism's MAC (see the wire format) is checked.

| Abuse | Limit | What still gets through |
|---|---|---|
| Creating connections with invented requests | New inbound associations, including one replacing an abandoned attempt, at most one per `establish_retry_ticks` and only while accepting inbound; senders not yet heard are admitted only at the beacon admission rate; one connection at a time | A sender that knows our wire id can occupy our one connection slot until it times out |
| Ending a connection | `CLOSE` must come from the peer's wire id, to ours, with the association id | A sender that heard an exchange and copies all three |
| Breaking turn-taking | Turn messages addressed as above; a grant is accepted once and must be newer (8-bit serial sequence); a grant never lends more than this endpoint's own `turn_lease_ticks`; a return must match the grant in force | A copying sender can give a responder a (bounded) lease while the real initiator may also transmit, or give the initiator the turn early |
| Requiring or offering security | Every path that adopts a request (new inbound connection, repeated request, a newer attempt replacing an abandoned one, the crossed-request answer) fails the connection with `UNSUPPORTED_SECURITY` when the request or the peer's beacon carries a mechanism | Nothing: 3.0 never runs a connection that claims one |
| Reopening an attempt this endpoint ended | Every ended inbound attempt is remembered for its retry span, at most four per sender; another sender's entry is never taken; the table is sized so the admission rate cannot fill it | Replay protection never weakens and remembered attempts cannot be evicted or used to lock admission out. A forged request can consume the admission window, which delays an honest newcomer by at most one window per forged request admitted. A sender spoofing another's wire id can end attempts in its name and so push out that sender's own oldest entries, which an honest requester (one attempt at a time) does not need |
| Replacing an active association | A request never replaces an active connection; it waits for the link timeout | A silent peer holds the connection for `link_timeout_ticks` |

### Connection message wire formats, version 2

Same conventions as the beacon (big-endian, CRC-16 last). All are 16 bytes,
sent in the beacon class (1.13 s at the shortest geometry).

Association request (type 2) and acceptance (type 3):

| Offset | Size | Field |
|---|---|---|
| 0 | 1 | Wire version 2 (high nibble), type (low nibble) |
| 1 | 1 | Bit 7: the sender requires security. Bit 6: the sender also reads the short data frame ([SESSION_MESSAGES.md](SESSION_MESSAGES.md), "The short data frame"). Bit 5, in a request: the sender also reads the dense data frame ([LIVE_LINK.md](LIVE_LINK.md), "The dense data sound between phones"). An acceptance of such a request has it set if its sender does *not*, because earlier builds took it for part of the number and repeat it. Bits 0 to 4: the request's number within its attempt, 1 to 32 with 32 sent as 0, and then from 1 again; in an acceptance, the number of the request it answers |
| 2 | 4 | Sender's wire id |
| 6 | 4 | Target's wire id (never the sender's) |
| 10 | 3 | Association id: drawn by the requester from the seeded generator, never 0; repeated by the acceptance |
| 13 | 1 | Turn timing in units of 256 ticks, never 0. Request: the requester's longest lease. Acceptance: the responder's return time, or 0 when it refuses the pairing's timing (accepted only in an acceptance) |
| 14 | 2 | CRC-16 of the service id (2 bytes, big-endian, not sent) followed by bytes 0 to 13 |

Turn grant (type 4), close (type 5) and turn return (type 6):

| Offset | Size | Field |
|---|---|---|
| 0 | 1 | Wire version 2, type |
| 1 | 1 | Grant: lease in units of 256 ticks (nonzero). Return: flags, bit 0 = more to send, bit 1 (only with bit 0) = a short lease holds it, other bits zero. Close: 0 |
| 2 | 4 | Sender's wire id |
| 6 | 4 | Target's wire id (never the sender's) |
| 10 | 3 | Association id (never 0) |
| 13 | 1 | Grant: sequence (never 0). Return: the sequence of the grant returned. Close: 0 |
| 14 | 2 | CRC-16 of the service id (not sent) followed by bytes 0 to 13 |

The CRC covers the full 16-bit service id without sending it, so a
connection message for another service fails its CRC (`control_rejected`).

Room for a MAC: a version that negotiates a mechanism
appends its MAC before the CRC, moving to the 64-byte class; this version
accepts only 16 bytes, so such a message is rejected, never read without it.

A well-formed message that does not apply (another sender, target,
association or state) is counted in `associations_ignored` or
`turn_rejected`; a malformed one in `control_rejected`.

## Versions

`CYRINX_SESSION_ABI_VERSION` is 3. Version 2 added discovery; version 3
appends fields for connections, turns and (from C3-19) messages to the
configuration (200 bytes), input (120: `aux`, `aux_len`, `reserved1`),
effect (120: `profile_id`, `block_bytes`, `block_count`), step-result (1984)
and snapshot (1816: `connection`, transfer and mailbox counts, seven
counters, `transfers[16]`) layouts. Every version-2 field keeps its name and
offset, so version-2 source recompiles unchanged; binaries built against
version 2 are rejected (`abi_version` must equal 3). The commit event and
change layouts are unchanged. `cyrinx_session_config_init_v3` fills the
defaults; `cyrinx_session_config_init_v2` and `cyrinx_session_config_init`
still write only their own, now rejected, layouts. Until messages are built,
the transfer fields stay zero and `SEND`, `CANCEL`, `CLAIM` and
`BULK_RECEIVED` are refused.

The engine context lives in `cyrinx_session_internal.h`, shared by the
engine's modules (`cyrinx_session_connection.c` for connections); the
helpers they need (`session_emit`, `session_commit` and the rest) are
declared there.

## Observation

Every commit records the `tick` (the input's `now`) it was made at, so a
replaying observer recovers when each observation happened.

Every commit is one `cyrinx_session_event_t`: epoch, generation, and an
ordered, nonempty list of typed changes. A facade observes them through the
single cursor:

1. `SUBSCRIBE` registers the cursor and writes the baseline snapshot in the
   same step, so no commit can fall between them. A second live cursor is
   refused with `ERR_BUSY`; a cursor whose lease has expired is replaced and
   counted in `observation_lost`.
2. `cyrinx_session_peek_event` (read-only) returns the oldest unacknowledged
   commit, `ERR_NOT_FOUND` when there is none, or `ERR_STATE` when the cursor
   has reached a gap or is no longer valid.
3. `ACKNOWLEDGE` with an epoch and generation removes every retained commit
   up to it and renews the lease. A forward acknowledgement must name a
   retained commit exactly; anything else is refused. Acknowledging an
   already acknowledged position is a no-op. Deltas never cross an epoch: on
   a commit from a new epoch the facade rebases.
4. When the queue is full the cursor enters sticky overflow: further commits
   are dropped and counted until a successful `REBASE`, which writes a fresh
   snapshot, positions the cursor after it, acknowledges through it and clears
   the overflow in one step. A failed rebase changes nothing.
5. **Lease.** A cursor's lease runs only while it lags: from the first
   unacknowledged commit (or gap) until the acknowledgement or rebase that
   clears it, renewed by each forward acknowledgement. An idle cursor never
   expires. An expired cursor cannot renew itself: its acknowledge, rebase
   and release are refused, the next accepted step invalidates it, and the
   loss is counted in `observation_lost`.
6. **Completed runs.** The snapshot carries a record for every run whose
   stopped commit the cursor has not acknowledged, plus the most recent run:
   how it started (`start_reason`, the host's open status) and how it ended
   (`end_reason`, the host's close status). A cursor that rebases after a
   restart therefore learns how every earlier run ended. There is room for
   four; `START` is refused with `ERR_BUSY` (`HISTORY_FULL`) rather than let a
   later stop discard an unseen record, until the cursor acknowledges or its
   lease expires (then it is invalidated and the loss counted). This follows
   section 7.4: terminal records stay until acknowledged, with a bounded
   lease. `active_run_record` shows how the live run started, so an observer
   that missed `running` still knows startup had succeeded. The host status
   behind every failure (`lifecycle_status`, and the
   `value` of the lifecycle change) is kept, so a timeout stays distinct from
   an internal error.

## Limits

| Resource | Limit | When full |
|---|---|---|
| Effects per step, changes per commit | 16, 64 (`CYRINX_SESSION_MAX_EFFECTS`, `_CHANGES`) | Not reached by design. Should a step reach one, the library does not abort (since #220): the commit that lost a change is not published, the step's effects are withdrawn, and a starting or running run fails with `INTERNAL_LIMIT` (host status `ERR_INTERNAL`, also the step's `reason`); a stopping run is asked again to close its bearer. `cyrinx_session_set_output_limits` (a test hook) lowers the ceilings so tests reach both paths |
| Retained commits per cursor | `event_queue_capacity`, 1 to 64, default 32 | Sticky overflow, counted in `events_dropped`, cleared only by rebase |
| Completed-run records | 4 (`CYRINX_SESSION_MAX_RUN_RECORDS`) | `START` refused with `HISTORY_FULL` until acknowledged or lease expiry |
| Live cursors | 1 | `SUBSCRIBE` refused with `ERR_BUSY` until release or lease expiry |
| Peer observations | 8 (`CYRINX_SESSION_MAX_PEERS`) | The peer silent longest is evicted; new peers are admitted at most four per beacon interval |
| Control message | 64 bytes (`CYRINX_SESSION_CONTROL_MAX`) | A longer `CONTROL_RECEIVED` is rejected |
| Transmissions in flight | 1 | The next waits for `TX_DONE` |
| Connections | 1 live at a time; an ended one is kept until the live cursor has acknowledged its outcome (or its lease ends) | `CONNECT` refused with `CONNECTION_BUSY`; an inbound request is kept for up to `turn_latency_ticks` and answered after the acknowledgement; after that a retry opens it |
| Remembered ended inbound attempts | 128, at most four live per sender, each for the association lifetime plus a latency bound | Sized so admission (one per `establish_retry_ticks`) cannot fill it; `cyrinx_session_create` refuses a configuration that breaks this (`establish_retry_ticks` below about 2,440), or whose idle poll and its return, or first grant after a retry's airtime and the hold-off and its return, cannot fit inside `link_timeout_ticks`, or whose `idle_poll_ticks` exceeds `CYRINX_SESSION_MAX_IDLE_POLL_TICKS` (30,000). Should it fill, the attempt is refused and counted in `retired_table_full` |
| Generations per epoch | `UINT64_MAX` (or `generation_limit` in tests) | Shutdown-reserve sequence |

Defaults: startup timeout 5000 ticks, cursor lease 60000 ticks, event queue 32,
beacon interval 6000 ticks plus up to 6000 of jitter, peer expiry 45000 ticks,
listen-before-talk guard 300 ticks, service id 0. Version 3 fields: turn
lease 24576 ticks (96 units of 256: an announcement and a return at the
3200-tick control bound plus four 4500-tick frames is 24400; a whole number
of units, at most 255, above the control airtime), turn latency 2000, idle
poll 8000, link timeout 90000, request spacing 3000, control airtime bound
3200 (the 64-byte class at the shortest geometry is 3.17 s), eight
association attempts (1 to 64), inbound associations accepted. The message
fields, validated now and used from C3-19: bulk airtime bound 4500,
reassembly timeout 60000, messages up to 16384 bytes (1 to 65536), four
outbound and four mailbox slots (1 to 8), four frames per turn (1 to 16),
sixteen reliable rounds (1 to 64). The beacon schedule was set
for the control bearer's real beacon airtime (about 1.1 s); see Tests for the
discovery times it gives in simulation.

Known limit of the remembered-attempt table (issue #198): a sender's fifth
ended attempt within one lifetime replaces its first, so a replay of that
first one can open a connection again; an honest requester has one attempt
at a time.

Memory is allocated only in `cyrinx_session_create`, through the injected
allocator when one is given: the context, a same-sized copy used only at the generation reserve, and the event queue. The engine has
no globals and starts no threads.

## Where the semantic contract needed an interpretation

1. **Joining callers.** Section 3 lets later `start` callers join a startup
   and `stop` callers join a teardown. The engine reports `JOINED` and the
   facade owns the waiters; the engine keeps no per-caller state.
2. **Generation reserve.** Section 7.1 says the sequence happens "when
   another ordinary commit would be required" at `UInt64.max - 3`. At the
   reserve the engine runs the input against a saved copy of its state. If
   the input would make an ordinary commit, the copy is restored and the
   reserve sequence runs instead (disposition `EXHAUSTED`); stale, joined,
   rejected and no-change inputs keep their normal outcome. From `starting`
   or `running` the sequence commits `failed` and `stopping` in the first two
   reserved generations and requests `CLOSE_BEARER`; the bearer's result
   commits `stopped` in the last, so a new epoch cannot open while the old
   bearer is closing. From `failed` it commits only `stopping`. A commit that
   reaches `stopped` is itself allowed at the reserve, so a teardown failure is
   still recorded there. `stopping -> failed` is not a contract edge, so the
   sequence never takes it.
3. **Reset.** The plan asks for explicit reset behavior but the contract does
   not define it. Reset is accepted only in `stopped` with no live cursor, so
   it can never discard history a cursor has not acknowledged, and it never
   reuses an epoch.
4. **Resource exhausted.** The contract names `resourceExhausted` for a second
   subscription; the C status space has no such code, so it is `ERR_BUSY`
   with reason `CURSOR_BUSY`.
5. **Snapshot reads.** Subscribe and its snapshot happen in one `step`; the separate read-only snapshot call also reads one turn.
6. **Peer reobservation.** Section 4 says reobserving a peer updates its
   snapshot and advances the generation. Publishing every beacon would let
   any nearby sender flood the event queue, so an unchanged beacon refreshes
   liveness without a commit and the snapshot exposes only published
   observations; a liveness `PEER_UPDATED` is published at most once per half
   expiry (decided by the session coordinator after a security review), plus
   once per peer after a connection fails because its peer went silent.
7. **Observations in `failed`.** Discovery is meaningful only while running
   (section 4), so a failed run neither beacons nor expires peers; its peers
   stay in the snapshot until stopping removes them with `RUN_ENDED`.
8. **`degraded` and `recovering`.** Section 5 defines them, but this version
   has no link evidence or recovery action to enter them with, so it never
   does; consumers must still accept them.
9. **Close modes.** Section 5 requires the local close to choose graceful
   (with a deadline) or immediate. With no messages yet, graceful has nothing
   to drain; it is refused with `ERR_UNSUPPORTED` rather than treated as
   immediate. Closing while `establishing` tells the peer nothing (it has no
   association to close yet; its attempt times out).
10. **Role changes.** Section 5 forbids a role change the reducer does not
    commit, so the crossed-request case, where a requester becomes the
    responder, publishes a `CONNECTION` change with the state still
    `establishing` and the new role.
11. **Peers, reasons, restarts.** Beacons pause during a connection, so its
    own messages refresh its peer's liveness (section 4: expiry never closes
    it), and a request from an unheard sender becomes that peer's
    observation. A failure at the generation reserve gives the connection
    the lifecycle's reason, not `transportFatal` (section 3). A request never
    replaces an `active` connection, which must time out first, or be given up
    for a new peer (see "Connections and turns").
12. **Incompatible timing.** Section 5's `establishing --> failed` edge is
    taken with `TIMING_INCOMPATIBLE` when the initiator's longest lease cannot
    cover the responder's return time, and a responder attempt abandoned for
    a newer one ends `failed` with `SUPERSEDED`.

## Tests

`Tests/CyrinxTests/CyrinxSession*.swift` (Swift Testing, virtual ticks, no
sleeps) cover each lifecycle edge and race of section 3 and each cursor rule
above; they also run under `./scripts/test-sanitizers.sh`.

Seeded random walks (300 seeds at three queue capacities, 80 inputs each,
every lifecycle input valid or not) check every step's lifecycle change, and
every commit the facade reads, against the contract's edge list; that each
rejected input left the snapshot byte-identical; and that a facade rebuilt
only from commits and rebases (rebasing on every epoch change, failing on any
unexpected read or refused acknowledgement) matches the final snapshot,
including the host status behind a failure. A deliberately
broken edge (`failed -> stopped`) makes them fail. One seed gives
byte-identical step traces; another seed gives a different trace.

Discovery tests run engines over `SessionVirtualAir.swift`, a seeded model of
a shared half-duplex channel: a frame occupies the air for its airtime; a
receiver misses it if it was transmitting or another frame overlapped, or by
seeded loss; a delivered frame may be duplicated, delayed or have one bit
flipped. The airtime is the control bearer's own beacon frame length at its
shortest geometry (`cyrinx_control_frame_samples`, about 1.1 s), so the
channel load is the real one; a receiver hears a frame only if it was in
the same run from the frame's start to its end. With the default schedule
and 10% loss, 5% duplication and 5% corruption, two peers started at the same
tick or up to 5000 ticks apart found each other in a median 14750 ticks, 90%
within 34750 and all 1000 seeds within 93750 (the test asserts 40000 and
120000). Five simultaneous advertisers saw every pair in a median 95750 ticks,
all 100 seeds within 234250 (asserted: 300000). With 3000 + 2000 ticks, the
earlier defaults, five advertisers loaded the channel past capacity and took
a median 260500 ticks. These are simulated targets for an experimental
engine, not measured over the air;
with every delivered frame corrupted, no peer is ever found or updated. A
hand-built beacon (independent encoder and CRC in Swift) checks the layout,
the receive rules and each abuse limit above.

Connection tests (`CyrinxSessionElectionTests.swift` over the air; the
hand-driven ones in `CyrinxSessionConnectionTests.swift`,
`CyrinxSessionConnectionReviewTests.swift`,
`CyrinxSessionHostileConnectionTests.swift` and
`CyrinxSessionAssociationLandingTests.swift`) use the same air;
every connection message is in the 16-byte class (1.13 s). With 10% loss, 5%
duplication, 5% corruption and up to 50 ticks of delay, both endpoints
sending `CONNECT` in the same tick once each has heard the other: 999 of
1000 seeds converged on one initiator and one responder (median 13500 ticks
from asking to both active, 90% within 30250, all within 94250; asserted
40000 and 120000) and one ended in `ASSOCIATION_TIMEOUT` on both sides. Over
300 seeds each: one side asking, all converged (median 9250, slowest 89000);
30% loss with 10% duplication and corruption, 291 converged (median 23250,
slowest 104250) and 9 failed with association or link timeouts (asserted:
at most 6% fail, only with those reasons); delays up to 1500 ticks, all
converged. Each run continues 120000 ticks past convergence and no two
frames of the pair overlap from the election until either connection ends;
with `turn_latency_ticks` 1 and delays up to 3000 the same check finds
overlaps (negative control). Hand-built messages (an independent Swift
encoder) check each wire layout, the hold-off and reclaim deadline, that the
responder never reclaims, timeouts, the cascades and each hostile case above,
including misaddressed turn messages, the lease bound, 24-bit association
ids, all four request-adopting paths refusing security, and one regression
test per finding of the first review (coalesced acceptances, equal ids,
reordered attempts, closed attempts, service and security of unheard
senders, beacons after expiry, version changes, stale handles, late
timers, airtime mismatch) and of the second (timing refused on both sides,
including the reviewer's 3,328-tick lease against a 3,500-tick airtime over
the air; beacons checked when admission is rate-limited; retired attempts;
the last request's reply window; a new id for a newer attempt; expired
observations; nothing sent past a deadline; `CONNECT` while closing; and
supersession passing inbound admission). Removing a guarded check makes its
test fail (checked by hand for the security, addressing, coalescing and lease
fixes, and for every second-review fix).
A facade rebuilt from `CONNECTION` changes matches the snapshot; a seed gives
byte-identical traces.

A wire fuzz test (`CyrinxSessionWireFuzzTests.swift`, modelled on the
diagnostics reader's) feeds two connected engines, mid-transfer, 20 seeds of
300 mutations each of real session traffic: control messages (half with a
recomputed CRC, so they reach the decoders) and bulk frames with random
block validity. Every input must be applied or refused by status, the
bounded tables stay bounded, nothing is delivered that was not sent, and the
mutations must reach every rejection counter. It runs under both sanitizers
with the rest of the suite; no fuzzing engine or new build step is involved.

Tests tagged `manySeeds` read `CYRINX_TEST_SEED_LIMIT`;
`./scripts/test-sanitizers.sh` sets it to 100 (and says so), so the
sanitizer pass runs their first 100 seeds while `swift test` and
`./scripts/check.sh` run all of them.

## Not yet built

- A long run on recorded room noise, to show that noise is never taken for a
  message.
- Proof that taking turns is safe in every case over the air. It depends on
  each device decoding within `turn_latency_ticks`, and that delay has not been
  measured on real devices (issue #236).
- Demonstrations over the air of the recovery and rejection rules above. The
  one study so far exchanged short messages only.
