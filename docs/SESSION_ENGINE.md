# The C session engine

## In plain English

A Cyrinx session has to keep track of many things at once: whether the
transport is starting or stopping, which nearby devices it has heard, whether
it is talking to one of them, and what happened to every message. The engine
in `Sources/CCyrinx/cyrinx_session.c` is the one place that state lives. It
works like a ledger: the app or platform layer hands it one event at a time
(a command, a timer firing, a result from the audio side) and it answers with
the new state and a short list of things to do next, such as "open the audio
route" or "wake me at tick 5000". It never reads a clock, sleeps, or touches
audio itself, so a test can drive it through exactly the same steps a real
session would, with a fake clock, and get the same bytes out every time.

This is built and tested in simulation only. Nothing here has been run over
the air; the audio side and the robust control bearer it will drive are
being built separately.

## Status and scope

Plan step C3-17 (core). Every symbol is experimental
(`docs/api-inventory.json`). The engine is not yet wired to the streaming
receiver or transmitter, the bootstrap bearer (C3-12) or the faulting
simulator (C3-13); it is written against an abstract bearer so those can be
attached without changing its state machines.

Implemented here:

- an opaque context with create, destroy, `step`, snapshot, and reset;
- the transport lifecycle of the semantic contract, section 3, including
  join, idempotence, retained startup failure, stop racing startup, startup
  timeout through the injected timer, fatal route loss, and teardown failure;
- epochs, effect tokens, and stale-result rejection;
- one commit per generation, the generation shutdown reserve, and a single
  observation cursor with acknowledgement, sticky overflow and
  snapshot-and-rebase (section 7);
- the unsecured `SecurityStatus` baseline in every snapshot (section 10).

## The reducer

```text
input event + current state  --cyrinx_session_step-->  new state
                                                     + commits (generation-tagged)
                                                     + effects (at most 16)
```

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
- **One input, at most one ordinary commit.** The only step that makes more is
  the shutdown-reserve sequence.

### Effects

| Effect | Meaning | Host reports |
|---|---|---|
| `OPEN_BEARER` | Open the audio route and streaming contexts | `EFFECT_RESULT` with the epoch, token and status |
| `CLOSE_BEARER` | Close them (teardown token) | `EFFECT_RESULT`, which commits `stopped` |
| `ARM_TIMER` | Wake the engine at absolute tick `deadline` | `TIMER_FIRED` with the token at or after the deadline |
| `DISARM_TIMER` | Cancel the wake | nothing; a late firing is stale |

There is one session timer. The engine keeps its own deadlines and asks for a
wake at the earliest one; each new arming replaces the previous token.

### Inputs

| Input | Valid in | Effect on state |
|---|---|---|
| `START` | any | `stopped`: new epoch, `starting`, requests `OPEN_BEARER`. `starting`: joins. `running`: no change. `stopping`: `ERR_BUSY`. `failed`: `ERR_STATE` with the retained failure reason. |
| `STOP` | any | `stopped`: no change. `stopping`: joins. Otherwise `stopping` and `CLOSE_BEARER` under a teardown token. |
| `RESET` | `stopped`, no cursor | Clears diagnostic counters. Epochs are never reused. |
| `EFFECT_RESULT` | any | Open result in `starting`: `running` or `failed(startupFailed)`. Close result in `stopping`: `stopped`, retaining a teardown failure. Anything else is stale. |
| `TIMER_FIRED` | any | Startup timeout in `starting`: `failed(startupTimeout)`. An early firing re-arms. |
| `ROUTE_LOST` | any | Carries the bearer's epoch; another epoch's notice is stale. With `arg0 = 1` in `starting` or `running`: `failed(transportFatal)`. Otherwise no change. |
| `SUBSCRIBE`, `ACKNOWLEDGE`, `REBASE`, `RELEASE_CURSOR` | any | Observation only; see below. Never advance the generation. |

## Observation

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
6. **Completed runs.** The snapshot keeps the most recent run to reach
   `stopped` (`last_run_epoch`, `last_run_generation`, `last_run_reason`), so a
   cursor that lost that commit to overflow, even across a restart, recovers
   it by rebasing. If a later run stops while a cursor in overflow still has
   not acknowledged that record, the cursor is invalidated and the loss
   counted rather than the record silently replaced.

## Limits

| Resource | Limit | When full |
|---|---|---|
| Effects per step | 16 (`CYRINX_SESSION_MAX_EFFECTS`) | Cannot happen by construction; the engine aborts rather than drop one |
| Changes per commit | 64 (`CYRINX_SESSION_MAX_CHANGES`) | As above |
| Retained commits per cursor | `event_queue_capacity`, 1 to 64, default 32 | Sticky overflow, counted in `events_dropped`, cleared only by rebase |
| Live cursors | 1 | `SUBSCRIBE` refused with `ERR_BUSY` until release or lease expiry |
| Generations per epoch | `UINT64_MAX` (or `generation_limit` in tests) | Shutdown-reserve sequence |

Defaults: startup timeout 5000 ticks, cursor lease 60000 ticks, event queue 32.

Memory is allocated only in `cyrinx_session_create`, through the injected
allocator when one is given: the context, a same-sized copy used only at the generation reserve, and the event queue. The engine has
no globals and starts no threads.

## Executor contract

A context is not concurrently callable. All calls on one context, read-only
ones included, must be serialized by the caller, normally on one serial
executor; they may move between threads. The engine never calls back into
caller code except the allocator inside create and destroy. Destroying a
context with effects outstanding is allowed; their results must not be
delivered afterward.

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
5. **Snapshot reads.** The contract requires subscribe and snapshot capture in
   one reducer turn. Both happen inside one `step`; the separate
   `cyrinx_session_snapshot` call is read-only and, because a context is not
   concurrently callable, also reads one consistent turn.

## Tests

`Tests/CyrinxTests/CyrinxSession*.swift` (Swift Testing). They run under
`swift test` and `./scripts/test-sanitizers.sh`, use a virtual tick counter
and no sleeps or wall clock:

- every lifecycle edge and race listed in section 3, one test each;
- seeded random walks (300 seeds at three queue capacities, 80 inputs each)
  that check every committed lifecycle change against the contract's edge
  list, that every rejected input left the snapshot byte-identical, and that
  a facade rebuilt only from commits and rebases matches the final snapshot,
  with every restart recovered through a rebase rather than a delta;
  a deliberately broken edge (`failed -> stopped`) makes them fail;
- byte-identical step traces for one seed and different traces for another;
- cursor busy, lease expiry, acknowledgement bounds, sticky overflow, failed
  and successful rebase, release, and epoch change in the commit stream;
- the injected allocator: no allocation after create, and destroy with an
  effect outstanding releases everything.

## Not yet built

Discovery and role election (C3-18), connections, message transfers and the
inbound mailbox (C3-19), the control-message wire formats, and terminal-record
retention for transfers come in the following changes. The physical
demonstrations of C3-18 and C3-19 need the bearer and on-device audio work
and remain open.
