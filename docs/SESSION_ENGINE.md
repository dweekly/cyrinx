# The C session engine

## In plain English

A Cyrinx session has to keep track of many things at once. Today the engine
in `Sources/CCyrinx/cyrinx_session.c` tracks transport startup and shutdown,
which nearby devices it has heard, and what an observer has seen; electing
roles, connections and message tracking are planned separately and will live
in the same place. It
works like a ledger: the app or platform layer hands it one event at a time
(a command, a timer firing, a result from the audio side) and it answers with
the new state and a short list of things to do next, such as "open the audio
route" or "wake me at tick 5000". It never reads a clock, sleeps, or touches
audio itself, so a test can drive it through exactly the same steps a real
session would, with a fake clock, and get the same bytes out every time.

This is built and tested in simulation only. Nothing here has been run over
the air; the audio side and the robust control bearer it will drive are
being built separately. Plan steps C3-17 and C3-18 (discovery part); every
symbol is experimental.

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
| `TX_CONTROL` | Send `control[0..length)` on the control bearer in message class `control_class` | `TX_DONE` with the epoch, token and status once the last sample is handed to the sink |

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
| `CONTROL_RECEIVED` | any | One control message the bearer decoded (`data`, `data_len`). Used only while `running`; see Discovery. |
| `TX_DONE` | any | Ends the transmission with that epoch and token; anything else is stale. |
| `CONNECT`, `DISCONNECT` | `running` | Connections, roles and turns (C3-18), in `cyrinx_session_connection.c`; their description and wire formats are added to this document by the pull request after the one that built them. |
| `SEND`, `CANCEL`, `CLAIM`, `BULK_RECEIVED` | — | Declared by version 3 for messages (C3-19); refused with `ERR_UNSUPPORTED` until they are built. |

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
  `beacon_interval_ticks`; after each `TX_DONE` the next is due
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
- **Peers.** A beacon with this endpoint's service id from another wire id
  adds a peer (`PEER_FOUND`). Later beacons refresh its liveness silently and
  publish `PEER_UPDATED` only when an advertised field (nonce, capability
  hash, version range, security, flags) changed, or, if nothing changed, as
  a liveness refresh at most once per half `peer_expiry_ticks`. Each change
  carries the whole observation (see the header), and the snapshot gives the
  tick and generation of each peer's last publication. A peer not heard for
  `peer_expiry_ticks` is removed (`PEER_LOST`, `PEER_EXPIRED`), checked before
  any received beacon is applied. Stopping removes every peer (`RUN_ENDED`)
  in the stopping commit. Peer handles are unique within an epoch.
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
| Flooding the event queue with repeated beacons | Unchanged beacons publish nothing; liveness refreshes at most once per half expiry per peer | Changing advertised fields (for example the nonce) on every beacon still costs one commit each, bounded by the admission limit for new ids but not for known ones |
| Holding off our beacons with constant traffic | At most three consecutive listen-before-talk deferrals | Our beacon may be sent into a busy channel and be lost |
| Faking a peer's capabilities or security offer | None; observations are evidence only, and no connection exists yet | Everything the beacon claims |

### Control-message wire format, version 1

Multi-byte fields are big-endian. Every message ends with a CRC-16/CCITT-FALSE
(polynomial 0x1021, initial value 0xFFFF, no reflection, no final XOR) over the
bytes before it. The control bearer adds its own CRC-32; the session CRC also
guards the engine against a bearer or test harness that hands it damaged bytes.

Beacon, 16 bytes, sent in the bearer's beacon class:

| Offset | Size | Field |
|---|---|---|
| 0 | 1 | Wire version (high nibble, 1) and message type (low nibble, 1 = beacon) |
| 1 | 1 | Supported wire versions: lowest (high nibble), highest (low nibble) |
| 2 | 2 | Service id (`service_id`) |
| 4 | 4 | Sender's ephemeral wire id |
| 8 | 2 | Role nonce |
| 10 | 2 | Capability hash: CRC-16 of the two bytes (version range, security mechanism) |
| 12 | 1 | Flags: bit 0 accepting associations, bit 1 seeking a peer, bits 2-4 security mechanism (0 = none) |
| 13 | 1 | Seek target: low byte of the sought peer's wire id (0 when not seeking) |
| 14 | 2 | CRC-16 of bytes 0 to 13 |

This version never sets the accepting or seeking flags or a security
mechanism; they are reserved for role election and association.

## Versions

`CYRINX_SESSION_ABI_VERSION` is 3. Version 2 added discovery; version 3
appends the fields connections, turns and messages need (C3-18, C3-19,
C3-22) to the configuration (200 bytes), input (120: `aux`, `aux_len`,
`reserved1`), effect (120: `profile_id`, `block_bytes`, `block_count`),
step-result (1984) and snapshot (1816: `connection`, transfer and mailbox
counts, seven counters, `transfers[16]`) layouts, and declares the new
input, effect, change and reason values. Every version-2 field keeps its
name and offset, so version-2 source recompiles unchanged; binaries built
against version 2 are rejected (`abi_version` must equal 3). The commit
event and change layouts are unchanged. `cyrinx_session_config_init_v3`
fills the defaults; `cyrinx_session_config_init_v2` and
`cyrinx_session_config_init` still write only their own, now rejected,
layouts. Until connections and messages are built, their snapshot fields
stay zero and their inputs are refused.

The engine context lives in `cyrinx_session_internal.h` so that later
modules (connections, messages) can share it; the helpers they need
(`session_emit`, `session_commit` and the rest) are declared there.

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
| Effects per step, changes per commit | 16, 64 (`CYRINX_SESSION_MAX_EFFECTS`, `_CHANGES`) | Cannot happen by construction; the engine aborts rather than drop one |
| Retained commits per cursor | `event_queue_capacity`, 1 to 64, default 32 | Sticky overflow, counted in `events_dropped`, cleared only by rebase |
| Completed-run records | 4 (`CYRINX_SESSION_MAX_RUN_RECORDS`) | `START` refused with `HISTORY_FULL` until acknowledged or lease expiry |
| Live cursors | 1 | `SUBSCRIBE` refused with `ERR_BUSY` until release or lease expiry |
| Peer observations | 8 (`CYRINX_SESSION_MAX_PEERS`) | The peer silent longest is evicted; new peers are admitted at most four per beacon interval |
| Control message | 64 bytes (`CYRINX_SESSION_CONTROL_MAX`) | A longer `CONTROL_RECEIVED` is rejected |
| Transmissions in flight | 1 | The next waits for `TX_DONE` |
| Generations per epoch | `UINT64_MAX` (or `generation_limit` in tests) | Shutdown-reserve sequence |

Defaults: startup timeout 5000 ticks, cursor lease 60000 ticks, event queue 32,
beacon interval 6000 ticks plus up to 6000 of jitter, peer expiry 45000 ticks,
listen-before-talk guard 300 ticks, service id 0. Version 3 fields, validated
now and used once connections and messages are built: turn lease 24064 ticks
(94 units of 256: an announcement, four 4.5 s frames and a return; a whole
number of units, at most 255, above the control airtime), turn latency 2000,
idle poll 8000, link timeout 90000, request spacing 3000, control airtime
bound 3200 (the 64-byte class at the shortest geometry is 3.17 s), bulk
airtime bound 4500, reassembly timeout 60000, eight association attempts
(1 to 64), inbound associations accepted, messages up to 16384 bytes (1 to
65536), four outbound and four mailbox slots (1 to 8), four frames per turn
(1 to 16), sixteen reliable rounds (1 to 64). The beacon schedule was set
for the control bearer's real beacon airtime (about 1.1 s); see Tests for the
discovery times it gives in simulation.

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
   expiry (decided by the session coordinator after a security review).
7. **Observations in `failed`.** Discovery is meaningful only while running
   (section 4), so a failed run neither beacons nor expires peers; its peers
   stay in the snapshot until stopping removes them with `RUN_ENDED`.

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

Tests tagged `manySeeds` read `CYRINX_TEST_SEED_LIMIT`;
`./scripts/test-sanitizers.sh` sets it to 100 (and says so), so the
sanitizer pass runs their first 100 seeds while `swift test` and
`./scripts/check.sh` run all of them.

## Not yet built

Role election, association, half-duplex turns and connections (rest of
C3-18), message transfers and the mailbox (C3-19) come next. Physical
demonstrations, the long noise corpus run, and wiring to the control bearer
(`cyrinx_control.h`) stay open.
