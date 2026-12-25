/* Cyrinx 3.0 serialized session engine (C3-17), experimental.
 *
 * A reducer: cyrinx_session_step takes one input and the current state and
 * produces the new state, generation-tagged commits, and a bounded list of
 * effects for the caller to run. Time is the `now` of every input; randomness
 * is a seeded generator inside the context. No clocks, sleeps, threads,
 * globals or I/O. A context is not concurrently callable: serialize every call
 * on one executor (ADR 0002). All mutation happens in cyrinx_session_step; a
 * rejected step changes nothing, and an invalid structure prefix writes no
 * output. Obsolete results return OK with disposition DISCARDED_STALE.
 *
 * Contract, limits and interpretations: docs/SESSION_ENGINE.md and
 * docs/CYRINX_3_SEMANTIC_CONTRACT.md. Every symbol here is experimental.
 */
#ifndef CYRINX_SESSION_H
#define CYRINX_SESSION_H

#include "cyrinx_base.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Version 2 added discovery. Version 3 adds connections, turns, messages and
 * reliable delivery: it appends fields to the configuration, input, effect,
 * step-result and snapshot layouts (every version-2 field keeps its name and
 * offset). Structures of an earlier version are rejected. */
#define CYRINX_SESSION_ABI_VERSION 3u

/* Compile-time ceilings: every output structure has a fixed size. */
#define CYRINX_SESSION_MAX_EFFECTS 16u     /* effects one step can request */
#define CYRINX_SESSION_MAX_CHANGES 64u     /* typed changes in one commit */
#define CYRINX_SESSION_MAX_EVENT_QUEUE 64u /* retained commits per cursor */
#define CYRINX_SESSION_MAX_RUN_RECORDS 4u  /* completed runs retained for the cursor */
#define CYRINX_SESSION_MAX_PEERS 8u        /* peer observations held at once */
#define CYRINX_SESSION_CONTROL_MAX 64u     /* bytes in one control message that is not a short text */
#define CYRINX_SESSION_TEXT_MAX 248u       /* bytes in one short text, header included */
#define CYRINX_SESSION_MAX_TRANSFERS 16u   /* transfer records held at once (C3-19) */
#define CYRINX_SESSION_MAX_MESSAGE 65536u  /* ceiling of max_message_bytes (C3-19) */
#define CYRINX_SESSION_MAX_OUTBOUND 8u     /* ceiling of outbound_capacity and mailbox_capacity */
#define CYRINX_SESSION_MAX_BLOCKS 64u      /* blocks in one bulk frame (C3-19) */

/* ---------------- Lifecycle ---------------- */
typedef enum {
    CYRINX_SESSION_LIFECYCLE_STOPPED = 0,
    CYRINX_SESSION_LIFECYCLE_STARTING = 1,
    CYRINX_SESSION_LIFECYCLE_RUNNING = 2,
    CYRINX_SESSION_LIFECYCLE_STOPPING = 3,
    CYRINX_SESSION_LIFECYCLE_FAILED = 4
} cyrinx_session_lifecycle_t;

/* Machine-readable reasons attached to lifecycle states, rejections and
 * (later) connection and transfer outcomes. Values are stable. */
typedef enum {
    CYRINX_SESSION_REASON_NONE = 0,
    CYRINX_SESSION_REASON_STARTUP_FAILED = 1,       /* the bearer reported an open failure */
    CYRINX_SESSION_REASON_STARTUP_TIMEOUT = 2,      /* no open result within startup_timeout_ticks */
    CYRINX_SESSION_REASON_STARTUP_INTERRUPTED = 3,  /* stop committed before running-ready */
    CYRINX_SESSION_REASON_TRANSPORT_FATAL = 4,      /* fatal route loss reported by the host */
    CYRINX_SESSION_REASON_GENERATION_EXHAUSTED = 5, /* the generation reserve was reached */
    CYRINX_SESSION_REASON_TEARDOWN_FAILED = 6,      /* the bearer reported a close failure */
    CYRINX_SESSION_REASON_STOP_REQUESTED = 7,       /* orderly stop */
    CYRINX_SESSION_REASON_LIFECYCLE_STATE = 8,      /* command not valid in this lifecycle state */
    CYRINX_SESSION_REASON_TIME_REVERSED = 9,        /* input `now` earlier than an earlier input */
    CYRINX_SESSION_REASON_CURSOR_BUSY = 10,         /* one live cursor already exists */
    CYRINX_SESSION_REASON_CURSOR_INVALID = 11,      /* unknown, released or invalidated cursor */
    CYRINX_SESSION_REASON_ACK_UNKNOWN = 12,         /* acknowledged a commit the cursor does not hold */
    CYRINX_SESSION_REASON_HISTORY_FULL = 13,        /* START would need to discard an unseen run record */
    CYRINX_SESSION_REASON_STARTUP_CANCELLED = 14,   /* the start's owner cancelled it before running */
    CYRINX_SESSION_REASON_PEER_EXPIRED = 15,        /* no beacon within peer_expiry_ticks */
    CYRINX_SESSION_REASON_RUN_ENDED = 16,           /* the run stopped; its observations end */
    CYRINX_SESSION_REASON_PEER_EVICTED = 17,        /* table full: the longest-silent peer made room */
    /* Connections (C3-18). */
    CYRINX_SESSION_REASON_CONNECTION_BUSY = 18,      /* another connection is not yet terminal */
    CYRINX_SESSION_REASON_PEER_UNKNOWN = 19,         /* no such peer observation in this epoch */
    CYRINX_SESSION_REASON_UNSUPPORTED_SECURITY = 20, /* a nonzero or changed security mechanism */
    CYRINX_SESSION_REASON_VERSION_MISMATCH = 21,     /* no common wire version */
    CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT = 22,  /* no association request was answered */
    CYRINX_SESSION_REASON_LINK_TIMEOUT = 23,         /* nothing valid heard from the peer in time */
    CYRINX_SESSION_REASON_LOCAL_CLOSE = 24,          /* DISCONNECT */
    CYRINX_SESSION_REASON_REMOTE_CLOSE = 25,         /* the peer sent CLOSE */
    CYRINX_SESSION_REASON_TRANSPORT_STOPPED = 26,    /* the transport stopped */
    CYRINX_SESSION_REASON_CONNECTION_UNKNOWN = 27,   /* no such connection, or not the current one */
    CYRINX_SESSION_REASON_UNSUPPORTED = 28,          /* a mode this version does not implement */
    /* Transfers (C3-19, C3-22). */
    CYRINX_SESSION_REASON_NOT_ACTIVE = 29,       /* the connection is not active */
    CYRINX_SESSION_REASON_TOO_LARGE = 30,        /* longer than max_message_bytes, or empty */
    CYRINX_SESSION_REASON_QUEUE_FULL = 31,       /* outbound_capacity or the transfer table is full */
    CYRINX_SESSION_REASON_TRANSFER_UNKNOWN = 32, /* no such transfer */
    CYRINX_SESSION_REASON_CANCEL_BEFORE_RENDER = 33,
    CYRINX_SESSION_REASON_CANCEL_DURING_RENDER = 34,
    CYRINX_SESSION_REASON_CANCEL_AFTER_RENDER = 35,
    CYRINX_SESSION_REASON_REASSEMBLY_TIMEOUT = 36, /* inbound: no new block or repeat in time */
    CYRINX_SESSION_REASON_SUPERSEDED = 37,         /* the peer started another message or association */
    CYRINX_SESSION_REASON_MAILBOX_FULL = 38,       /* inbound: complete but no mailbox slot */
    CYRINX_SESSION_REASON_INTEGRITY = 39,          /* inbound: every block arrived, digest wrong */
    CYRINX_SESSION_REASON_CONNECTION_ENDED = 40,   /* the connection closed or failed first */
    CYRINX_SESSION_REASON_RETRIES_EXHAUSTED = 41,  /* reliable: max_rounds without a receipt */
    CYRINX_SESSION_REASON_REMOTE_REFUSED = 42,   /* reliable: the peer gave it up: full mailbox, or stalled */
    CYRINX_SESSION_REASON_PROFILE_INVALID = 43,  /* block size or frame capacity out of range */
    CYRINX_SESSION_REASON_BUFFER_TOO_SMALL = 44, /* CLAIM: the output cannot hold the message */
    CYRINX_SESSION_REASON_BLOCK_CONFLICT = 45,   /* inbound: a held block arrived again with other bytes */
    /* Connections (C3-18): */
    CYRINX_SESSION_REASON_TIMING_INCOMPATIBLE = 46, /* the leader's longest lease is shorter than the
                                                       follower's return time */
    /* A per-step ceiling (CYRINX_SESSION_MAX_EFFECTS or _CHANGES) was reached:
     * the run failed rather than drop an effect or a change (never expected;
     * the host status is CYRINX_STATUS_ERR_INTERNAL). */
    CYRINX_SESSION_REASON_INTERNAL_LIMIT = 47
} cyrinx_session_reason_t;

/* ---------------- Configuration ---------------- */

/* Optional allocator. Called only from cyrinx_session_create (allocate) and
 * cyrinx_session_destroy or a failed create (release). NULL selects malloc and
 * free. */
typedef struct cyrinx_session_allocator {
    void *(*allocate)(void *context, size_t size);
    void (*release)(void *context, void *pointer);
    void *context;
} cyrinx_session_allocator_t;

#define CYRINX_SESSION_CONFIG_V1_SIZE 64u /* the rejected version-1 layout */
#define CYRINX_SESSION_CONFIG_V2_SIZE 96u /* the rejected version-2 layout */
#define CYRINX_SESSION_CONFIG_V3_SIZE 200u

/* association_flags */
#define CYRINX_SESSION_ACCEPT_INBOUND 1u /* answer association requests from discovered peers */
/* Set it on both endpoints. It needs short texts (text_max_bytes not 0). Once
 * the connection is quiet, the responder may send without waiting for a grant: a
 * short text, or on its first try a longer message whose frames all fit in one
 * turn, but never a message with one round left. Quicker, but the two can now
 * and then speak at once; what is lost that way goes again only as after any
 * other loss, so a best-effort message does not. The initiator also
 * takes most turns back early when it hears no answer, so a host must report
 * sound it senses but cannot read yet, as an empty CONTROL_RECEIVED
 * (docs/SESSION_ENGINE.md, "Speaking up"). */
#define CYRINX_SESSION_SPEAK_UP 2u
/* Send a receipt, a short text and the change of turn in one control frame
 * where they fit (docs/SESSION_MESSAGES.md, "Bundles"). Needs short texts, and
 * a peer that knows bundles; one that arrives is always taken. */
#define CYRINX_SESSION_BUNDLE 4u

typedef struct cyrinx_session_config {
    uint32_t struct_size;
    uint32_t abi_version;
    /* Seed of the engine's random generator (SplitMix64); must be nonzero.
     * It draws the endpoint's ephemeral identity, so every endpoint needs its
     * own seed (from the platform's random source); tests fix it for replay.
     * Two contexts with the same seed and inputs give byte-identical outputs. */
    uint64_t random_seed;
    /* Ticks to wait for the bearer-open result before failing the start. */
    uint64_t startup_timeout_ticks;
    /* Ticks a cursor stays leased after subscribe, acknowledge or rebase. */
    uint64_t cursor_lease_ticks;
    /* Highest generation the engine may use. 0 means UINT64_MAX. A smaller
     * value exists so tests can reach the shutdown reserve; production callers
     * leave it 0. Must be 0 or at least 4. */
    uint64_t generation_limit;
    /* Discovery (docs/SESSION_ENGINE.md): a beacon every interval plus a
     * random 0..jitter ticks; a peer not heard for peer_expiry_ticks is lost;
     * no beacon starts within lbt_guard_ticks of a received control message,
     * unless it was put off so three times in a row.
     * Each of these is at most CYRINX_SESSION_MAX_DURATION_TICKS, and the
     * jitter must be at least a quarter of the interval (and nonzero) so that
     * two endpoints whose beacons collide drift apart. */
    uint64_t beacon_interval_ticks;
    uint64_t beacon_jitter_ticks;
    uint64_t peer_expiry_ticks;
    uint64_t lbt_guard_ticks;
    /* Commits retained for the cursor before sticky overflow: 1 to
     * CYRINX_SESSION_MAX_EVENT_QUEUE. */
    uint32_t event_queue_capacity;
    /* Beacons carry this 16-bit service identifier; others are ignored. */
    uint32_t service_id;
    const cyrinx_session_allocator_t *allocator;
    CYRINX_ALIGN8 uint64_t reserved1; /* must be zero */
    /* ---- Version 3: connections, turns and messages (docs/SESSION_ENGINE.md).
     * Durations are ticks, each 1 to CYRINX_SESSION_MAX_DURATION_TICKS. */
    uint64_t turn_lease_ticks;         /* a granted turn's length: a multiple of 256, at most 65280 */
    uint64_t turn_latency_ticks;       /* bound on TX_DONE to the peer's decode, sink buffering included */
    uint64_t idle_poll_ticks;          /* initiator: an idle turn is offered this often */
    uint64_t link_timeout_ticks;       /* nothing valid from the peer this long fails the connection */
    uint64_t establish_retry_ticks;    /* association request spacing, plus 0..this much jitter; the
                                          jitter's limit doubles after each try, up to 8 times */
    uint64_t control_airtime_ticks;    /* upper bound on one control message's airtime */
    uint64_t bulk_airtime_ticks;       /* upper bound on one bulk frame's airtime (C3-19) */
    uint64_t reassembly_timeout_ticks; /* inbound: no new block, nor a repeated
                                          announcement, this long ends the transfer */
    uint32_t establish_attempts;       /* association requests before ASSOCIATION_TIMEOUT: 1 to 64 */
    uint32_t association_flags;        /* CYRINX_SESSION_ACCEPT_INBOUND, _SPEAK_UP, _BUNDLE */
    uint32_t max_message_bytes;        /* 1 to CYRINX_SESSION_MAX_MESSAGE (C3-19) */
    uint32_t outbound_capacity;        /* accepted, nonterminal outbound messages: 1 to MAX_OUTBOUND */
    uint32_t mailbox_capacity;         /* received, unclaimed messages: 1 to MAX_OUTBOUND */
    uint32_t frames_per_turn;          /* bulk frames sent per turn, so per acknowledgement: 1 to 16 */
    uint32_t max_rounds;               /* reliable: turns spent on one message before failing: 1 to 64 */
    /* A message whose bytes, 8-byte header and 2-byte checksum fit in text_max_bytes goes
     * whole in one control frame (docs/SESSION_MESSAGES.md, "Short texts") of
     * at most text_airtime_ticks, no more than bulk_airtime_ticks. Both 0
     * when the control bearer carries no such class; text_max_bytes is at
     * most CYRINX_SESSION_TEXT_MAX. */
    uint32_t text_max_bytes;
    uint64_t text_airtime_ticks;
} cyrinx_session_config_t;

#define CYRINX_SESSION_MAX_DURATION_TICKS (1ull << 40)

/* The longest idle poll any initiator uses (a protocol bound, the same on
 * every endpoint): a responder refuses a pairing whose link timeout cannot
 * outlast it (docs/SESSION_ENGINE.md, "Timing"), and create refuses a larger
 * idle_poll_ticks. */
#define CYRINX_SESSION_MAX_IDLE_POLL_TICKS 30000u

/* Fill a version-3 configuration with the documented defaults
 * (docs/SESSION_ENGINE.md), including the ABI prefix; random_seed is left 0
 * and must be set. Writes CYRINX_SESSION_CONFIG_V3_SIZE bytes. */
CYRINX_API void cyrinx_session_config_init_v3(cyrinx_session_config_t *config);

/* The version-2 initializer: writes only CYRINX_SESSION_CONFIG_V2_SIZE bytes
 * with abi_version 2, which cyrinx_session_create now rejects. */
CYRINX_API void cyrinx_session_config_init_v2(cyrinx_session_config_t *config);

/* The version-1 initializer: writes only CYRINX_SESSION_CONFIG_V1_SIZE bytes
 * with abi_version 1, which cyrinx_session_create now rejects. Kept so a
 * caller built against the version-1 header fails cleanly instead of having
 * its memory overwritten. */
CYRINX_API void cyrinx_session_config_init(cyrinx_session_config_t *config);

/* ---------------- Inputs ---------------- */
typedef enum {
    CYRINX_SESSION_INPUT_START = 1, /* command */
    CYRINX_SESSION_INPUT_STOP = 2,  /* command; owner cancellation: arg0 = 1, epoch = OPEN_BEARER.epoch */
    CYRINX_SESSION_INPUT_RESET = 3, /* command; stopped only, no cursor */
    CYRINX_SESSION_INPUT_EFFECT_RESULT = 4,   /* epoch + token + status of an executed effect */
    CYRINX_SESSION_INPUT_TIMER_FIRED = 5,     /* token of the armed session timer */
    CYRINX_SESSION_INPUT_ROUTE_LOST = 6,      /* epoch of the affected bearer; arg0: 1 when transport-fatal */
    CYRINX_SESSION_INPUT_SUBSCRIBE = 7,       /* output: cyrinx_session_snapshot_t */
    CYRINX_SESSION_INPUT_ACKNOWLEDGE = 8,     /* handle: cursor; epoch + value: last applied commit */
    CYRINX_SESSION_INPUT_REBASE = 9,          /* handle: cursor; output: cyrinx_session_snapshot_t */
    CYRINX_SESSION_INPUT_RELEASE_CURSOR = 10, /* handle: cursor */
    /* CONTROL_RECEIVED: epoch of the receiving bearer; data, data_len: one
     * decoded message; arg0: its airtime in ticks, 0 if unknown. 0 bytes mark
     * the channel busy; with an airtime they also say that a sound is coming in
     * which cannot be read yet, and with SPEAK_UP nothing new is then started
     * on a connection until some frame is read or that airtime is over. */
    CYRINX_SESSION_INPUT_CONTROL_RECEIVED = 11,
    /* TX_DONE: epoch + token of a TX_CONTROL or TX_BULK; status. */
    CYRINX_SESSION_INPUT_TX_DONE = 12,
    /* CONNECT: handle = peer handle. Result handle: the connection id. */
    CYRINX_SESSION_INPUT_CONNECT = 13,
    /* DISCONNECT: handle = connection id; arg0 = 0 (immediate, the only mode). */
    CYRINX_SESSION_INPUT_DISCONNECT = 14,
    /* SEND (C3-19): handle = connection id; data, data_len = the message,
     * copied at acceptance; arg0 = profile id; arg1 = CYRINX_SESSION_SEND_*;
     * value = block_bytes << 32 | blocks per frame of that profile. Result
     * handle: the transfer id. */
    CYRINX_SESSION_INPUT_SEND = 15,
    /* CANCEL (C3-19): handle = outbound transfer id. */
    CYRINX_SESSION_INPUT_CANCEL = 16,
    /* CLAIM (C3-19): handle = inbound transfer id; output = a buffer of
     * `value` bytes. Copies the message out and removes it from the mailbox;
     * result value = its length. */
    CYRINX_SESSION_INPUT_CLAIM = 17,
    /* BULK_RECEIVED (C3-19): epoch of the bearer; data, data_len = the frame
     * payload; aux, aux_len = one validity byte per block (nonzero: that
     * block's CRC was valid); arg0 = airtime in ticks; arg1 = block_bytes;
     * value = profile id. */
    CYRINX_SESSION_INPUT_BULK_RECEIVED = 18
} cyrinx_session_input_kind_t;

/* SEND flags. */
#define CYRINX_SESSION_SEND_RELIABLE 1u /* receipt required: selective ARQ (C3-22) */

#define CYRINX_SESSION_INPUT_V2_SIZE 96u /* the rejected version-2 layout */
#define CYRINX_SESSION_INPUT_V3_SIZE 120u

/* One input event. Fields a kind does not use must be zero. Pointers are
 * borrowed only for the duration of the step call. */
typedef struct cyrinx_session_input {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t kind;                  /* cyrinx_session_input_kind_t */
    int32_t status;                 /* EFFECT_RESULT: CYRINX_STATUS_OK or a failure */
    uint64_t now;                   /* injected monotonic tick; never earlier than a previous input */
    uint64_t epoch;                 /* EFFECT_RESULT, ACKNOWLEDGE: the epoch the token or commit belongs to */
    uint64_t token;                 /* EFFECT_RESULT, TIMER_FIRED: the token from the effect */
    uint64_t handle;                /* cursor id for observation inputs */
    uint64_t value;                 /* ACKNOWLEDGE: generation */
    uint32_t arg0;                  /* kind-specific */
    uint32_t arg1;                  /* kind-specific */
    void *output;                   /* SUBSCRIBE, REBASE: where the snapshot is written */
    CYRINX_ALIGN8 const void *data; /* CONTROL_RECEIVED: the message bytes */
    CYRINX_ALIGN8 uint64_t data_len; /* CONTROL_RECEIVED: 0 to CYRINX_SESSION_TEXT_MAX */
    uint64_t reserved0;              /* must be zero */
    /* ---- Version 3 ---- */
    CYRINX_ALIGN8 const void *aux;  /* BULK_RECEIVED: block validity bytes */
    CYRINX_ALIGN8 uint64_t aux_len; /* BULK_RECEIVED: number of blocks */
    uint64_t reserved1;             /* must be zero */
} cyrinx_session_input_t;

/* ---------------- Effects ---------------- */
typedef enum {
    /* Open the bearer (audio route and streaming contexts). Report the outcome
     * with an EFFECT_RESULT carrying this epoch and token. */
    CYRINX_SESSION_EFFECT_OPEN_BEARER = 1,
    /* Close the bearer. Report completion (or a teardown failure) with an
     * EFFECT_RESULT carrying this epoch and token; that result commits
     * `stopped`. */
    CYRINX_SESSION_EFFECT_CLOSE_BEARER = 2,
    /* Arm the single session timer at absolute tick `deadline`, replacing any
     * earlier arming. Deliver TIMER_FIRED with this token at or after it. */
    CYRINX_SESSION_EFFECT_ARM_TIMER = 3,
    /* Disarm the session timer. A firing that still arrives is discarded. */
    CYRINX_SESSION_EFFECT_DISARM_TIMER = 4,
    /* Transmit control[0..length) on the control bearer, in its message class
     * control_class (a CYRINX_CONTROL_CLASS_* value). A TEXT or LONG_TEXT
     * message is not in control[]: read its length bytes with
     * cyrinx_session_read_tx while it is in flight. Report TX_DONE with this
     * epoch and token once the last sample is handed to the sink, or with a
     * failure status. The engine requests at most one transmission at a time.
     * A nonzero `deadline` is the last tick at which it may start and still end
     * inside a responder's turn: a host that had to wait longer for the channel
     * must not send it, and reports a failure status instead. */
    CYRINX_SESSION_EFFECT_TX_CONTROL = 5,
    /* Transmit one bulk frame of registered profile profile_id: block_count
     * blocks of block_bytes each (length bytes in all). Read the bytes with
     * cyrinx_session_read_tx while it is in flight. Report TX_DONE as for
     * TX_CONTROL. (C3-19) */
    CYRINX_SESSION_EFFECT_TX_BULK = 6
} cyrinx_session_effect_kind_t;

typedef struct cyrinx_session_effect {
    uint32_t kind;  /* cyrinx_session_effect_kind_t */
    uint32_t flags; /* CYRINX_SESSION_EFFECT_FLAG_* */
    uint64_t epoch;
    uint64_t token;
    uint64_t deadline;      /* ARM_TIMER; TX_*: last tick it may start, 0 for any */
    uint32_t length;        /* TX_CONTROL: bytes to send, in control[] or, for a text class, from
                             * cyrinx_session_read_tx; TX_BULK: bytes of the frame */
    uint32_t control_class; /* TX_CONTROL: control bearer message class */
    uint8_t control[CYRINX_SESSION_CONTROL_MAX];
    /* ---- Version 3 ---- */
    uint32_t profile_id;  /* TX_BULK */
    uint32_t block_bytes; /* TX_BULK */
    uint32_t block_count; /* TX_BULK */
    uint32_t reserved0;
} cyrinx_session_effect_t;

typedef enum {
    CYRINX_SESSION_DISPOSITION_REJECTED = 0,        /* the status is an error; nothing changed */
    CYRINX_SESSION_DISPOSITION_APPLIED = 1,         /* state changed, at least one commit */
    CYRINX_SESSION_DISPOSITION_NO_CHANGE = 2,       /* accepted; idempotent or observation-only */
    CYRINX_SESSION_DISPOSITION_JOINED = 3,          /* joined an operation already in progress */
    CYRINX_SESSION_DISPOSITION_DISCARDED_STALE = 4, /* obsolete token or timer; counted */
    CYRINX_SESSION_DISPOSITION_EXHAUSTED = 5        /* superseded by the generation-reserve shutdown */
} cyrinx_session_disposition_t;

#define CYRINX_SESSION_STEP_RESULT_V2_SIZE 1728u /* the rejected version-2 layout */
#define CYRINX_SESSION_STEP_RESULT_V3_SIZE 1984u /* 64 + 120 * CYRINX_SESSION_MAX_EFFECTS */

typedef struct cyrinx_session_step_result {
    uint32_t struct_size;
    uint32_t abi_version;
    int32_t status;            /* same as the return value of the step */
    uint32_t reason;           /* cyrinx_session_reason_t for a rejection or retained failure */
    uint32_t disposition;      /* cyrinx_session_disposition_t */
    uint32_t effect_count;     /* entries of effects[] that are valid */
    uint64_t first_generation; /* first commit of this step, 0 when none */
    uint64_t last_generation;  /* last commit of this step, 0 when none */
    uint64_t handle;           /* SUBSCRIBE: the new cursor id */
    uint64_t value;            /* START refused in failed: the retained host status (as uint32) */
    uint32_t commit_count;
    uint32_t reserved0;
    cyrinx_session_effect_t effects[CYRINX_SESSION_MAX_EFFECTS];
} cyrinx_session_step_result_t;

/* ---------------- Observation: commits and snapshots ---------------- */
typedef enum {
    /* state: cyrinx_session_lifecycle_t; reason: cyrinx_session_reason_t;
     * handle: epoch; value: the host status behind the reason, as uint32. */
    CYRINX_SESSION_CHANGE_LIFECYCLE = 1,
    /* This endpoint's ephemeral identity for the run: value: wire id;
     * detail: role nonce. */
    CYRINX_SESSION_CHANGE_LOCAL_IDENTITY = 2,
    /* A peer observation; handle: the peer handle, unique within the epoch.
     * FOUND and UPDATED carry the whole immutable observation: state =
     * version_min << 4 | version_max; detail = flags | security << 8 |
     * caps_hash << 16; value = wire_id | nonce << 32 | update bits << 48
     * (CYRINX_SESSION_PEER_*). UPDATED is published only when an advertised
     * field changes, or as a liveness refresh at most once per half
     * peer_expiry_ticks, plus once after a connection fails with
     * ASSOCIATION_TIMEOUT or LINK_TIMEOUT. LOST: value = wire_id; reason PEER_EXPIRED,
     * PEER_EVICTED or RUN_ENDED. */
    CYRINX_SESSION_CHANGE_PEER_FOUND = 3,
    CYRINX_SESSION_CHANGE_PEER_UPDATED = 4,
    CYRINX_SESSION_CHANGE_PEER_LOST = 5,
    /* A connection's state: handle = connection id; state =
     * cyrinx_session_connection_state_t; reason; detail = role; value = the
     * peer handle. */
    CYRINX_SESSION_CHANGE_CONNECTION = 6,
    /* A transfer's state (C3-19): handle = transfer id; state =
     * cyrinx_session_transfer_state_t; reason; detail = direction | outcome
     * << 8 | 1 << 16 while the message is in the mailbox (a CLAIM publishes
     * the record again with that bit clear) | rounds << 24 (the turns the
     * message has used, at most 64; published whenever it changes); value =
     * segments done | segments total << 32. */
    CYRINX_SESSION_CHANGE_TRANSFER = 7,
    /* A transfer's immutable description (C3-19), published when the record
     * is created and again when its message id is assigned (outbound: when
     * it is first planned for a turn): handle = transfer id; state =
     * direction; reason = 0; detail = message id | send flags << 16; value =
     * message bytes | profile id << 32. Its connection is the connection
     * current when it was created. */
    CYRINX_SESSION_CHANGE_TRANSFER_INFO = 8
} cyrinx_session_change_kind_t;

/* Connection states (contract section 5). This version never enters
 * degraded or recovering. */
typedef enum {
    CYRINX_SESSION_CONNECTION_NONE = 0,
    CYRINX_SESSION_CONNECTION_ESTABLISHING = 1,
    CYRINX_SESSION_CONNECTION_ACTIVE = 2,
    CYRINX_SESSION_CONNECTION_DEGRADED = 3,
    CYRINX_SESSION_CONNECTION_RECOVERING = 4,
    CYRINX_SESSION_CONNECTION_CLOSING = 5,
    CYRINX_SESSION_CONNECTION_CLOSED = 6,
    CYRINX_SESSION_CONNECTION_FAILED = 7
} cyrinx_session_connection_state_t;

#define CYRINX_SESSION_ROLE_NONE 0u
#define CYRINX_SESSION_ROLE_INITIATOR 1u /* holds the turn first; alone may reclaim it */
#define CYRINX_SESSION_ROLE_RESPONDER 2u

#define CYRINX_SESSION_TURN_NONE 0u
#define CYRINX_SESSION_TURN_LOCAL 1u  /* this endpoint may transmit */
#define CYRINX_SESSION_TURN_REMOTE 2u /* the peer may transmit */

/* Transfer states (contract section 6). */
typedef enum {
    CYRINX_SESSION_TRANSFER_ACCEPTED = 1,
    CYRINX_SESSION_TRANSFER_RENDERING = 2,
    CYRINX_SESSION_TRANSFER_RENDERED = 3,
    CYRINX_SESSION_TRANSFER_AWAITING_RECEIPT = 4,
    CYRINX_SESSION_TRANSFER_RECEIVING = 5,
    CYRINX_SESSION_TRANSFER_TERMINAL = 6
} cyrinx_session_transfer_state_t;

#define CYRINX_SESSION_DIRECTION_OUTBOUND 1u
#define CYRINX_SESSION_DIRECTION_INBOUND 2u

/* Terminal outcomes (contract section 6.1). */
#define CYRINX_SESSION_OUTCOME_NONE 0u
#define CYRINX_SESSION_OUTCOME_BEST_EFFORT_COMPLETE 1u
#define CYRINX_SESSION_OUTCOME_RECEIPT_CONFIRMED 2u
#define CYRINX_SESSION_OUTCOME_RECEIVED 3u
#define CYRINX_SESSION_OUTCOME_PARTIAL 4u
#define CYRINX_SESSION_OUTCOME_FAILED 5u
#define CYRINX_SESSION_OUTCOME_CANCELLED 6u
/* Outbound, reliable: the message was sent whole and ended (rounds spent, the
 * connection ended, or a local DISCONNECT or STOP) with no receipt, no refusal
 * and no proof of loss. It may or may not have been delivered; the reason says
 * why it ended. FAILED and PARTIAL need that proof for such a message: an
 * acknowledgement that names a missing segment and that the receiver composed
 * after it can have decoded every frame (#220, docs/SESSION_MESSAGES.md). */
#define CYRINX_SESSION_OUTCOME_UNCONFIRMED 7u

#define CYRINX_SESSION_PEER_SECURITY_CHANGED 1u /* the advertised security mechanism changed */
#define CYRINX_SESSION_PEER_LIVENESS 2u         /* nothing advertised changed; heard again */

typedef struct cyrinx_session_change {
    uint32_t kind;   /* cyrinx_session_change_kind_t */
    uint32_t state;  /* kind-specific new state */
    uint32_t reason; /* cyrinx_session_reason_t */
    uint32_t detail; /* kind-specific */
    uint64_t handle; /* stable id of the changed object */
    uint64_t value;  /* kind-specific */
} cyrinx_session_change_t;

#define CYRINX_SESSION_EVENT_V2_SIZE 2088u /* 32 + 32 * CYRINX_SESSION_MAX_CHANGES */

/* One commit: every change made by one reducer commit, in order. */
typedef struct cyrinx_session_event {
    uint32_t struct_size;
    uint32_t abi_version;
    uint64_t epoch;
    uint64_t generation;
    uint64_t tick;         /* the input's `now` when this commit was made */
    uint32_t change_count; /* 1 to CYRINX_SESSION_MAX_CHANGES */
    uint32_t reserved0;    /* zero */
    cyrinx_session_change_t changes[CYRINX_SESSION_MAX_CHANGES];
} cyrinx_session_event_t;

/* How one completed run started and ended. */
typedef struct cyrinx_session_run_record {
    uint64_t epoch;
    uint64_t stopped_generation; /* the commit that reached stopped */
    uint32_t start_reason;       /* REASON_NONE when the run reached running */
    int32_t start_status;        /* status the host reported for the bearer open, if any */
    uint32_t end_reason;         /* cause of stopped, as in the lifecycle change */
    int32_t end_status;          /* status the host reported for the bearer close */
} cyrinx_session_run_record_t;

/* One peer observation: ephemeral and unauthenticated (contract section 2.2). */
typedef struct cyrinx_session_peer_view {
    uint64_t handle;
    uint32_t wire_id;
    uint16_t nonce;
    uint16_t caps_hash;
    uint8_t version_min;
    uint8_t version_max;
    uint8_t security; /* advertised mechanism; 0 = none */
    uint8_t flags;    /* beacon flags */
    uint32_t reserved0;
    uint64_t observed_at;         /* tick of the published observation */
    uint64_t observed_generation; /* generation of the commit that published it */
} cyrinx_session_peer_view_t;

/* The newest connection of this epoch, terminal or not. */
typedef struct cyrinx_session_connection_view {
    uint64_t id;          /* 0 when there has been none this epoch */
    uint64_t peer_handle; /* the peer observation it was made with */
    uint32_t state;       /* cyrinx_session_connection_state_t */
    uint32_t reason;      /* cyrinx_session_reason_t of the last change */
    uint32_t role;        /* CYRINX_SESSION_ROLE_* */
    uint32_t turn;        /* CYRINX_SESSION_TURN_*: scheduling, not published as a change */
    uint32_t peer_wire_id;
    uint32_t tag; /* 24-bit association id */
    /* SecurityStatus: Cyrinx 3.0 has only the unsecured baseline, all zero. */
    uint32_t security_authentication;
    uint32_t security_confidentiality;
    uint32_t security_peer_identity;
    uint32_t security_mechanism;
    uint32_t turn_sequence; /* last grant sent (initiator) or accepted (responder) */
    uint32_t reserved0;
} cyrinx_session_connection_view_t;

/* One transfer record (C3-19). */
typedef struct cyrinx_session_transfer_view {
    uint64_t id;
    uint64_t connection;
    uint32_t direction; /* CYRINX_SESSION_DIRECTION_* */
    uint32_t state;     /* cyrinx_session_transfer_state_t */
    uint32_t outcome;   /* CYRINX_SESSION_OUTCOME_* once terminal */
    uint32_t reason;    /* cyrinx_session_reason_t */
    uint32_t message_id;
    uint32_t flags; /* CYRINX_SESSION_SEND_*, and CYRINX_SESSION_TRANSFER_IN_MAILBOX */
    uint64_t bytes; /* message length, 0 while unknown */
    uint32_t segments_total;
    uint32_t segments_done; /* outbound: sent, or acknowledged when reliable; inbound: held */
    uint32_t rounds;        /* outbound: turns spent sending it */
    uint32_t profile_id;
} cyrinx_session_transfer_view_t;

#define CYRINX_SESSION_TRANSFER_IN_MAILBOX 0x80000000u /* inbound, received and not yet claimed */

#define CYRINX_SESSION_SNAPSHOT_V2_SIZE 656u /* the rejected version-2 layout */
#define CYRINX_SESSION_SNAPSHOT_V3_SIZE 1816u

/* An atomic view of the state after the last commit. */
typedef struct cyrinx_session_snapshot {
    uint32_t struct_size;
    uint32_t abi_version;
    uint64_t epoch;            /* 0 only before the first start */
    uint64_t generation;       /* 0 only before the first start */
    uint32_t lifecycle;        /* cyrinx_session_lifecycle_t */
    uint32_t lifecycle_reason; /* cause of failed, stopping or stopped; teardown failure is retained */
    uint32_t has_active_run;   /* 0 in stopped */
    /* SecurityStatus. Cyrinx 3.0 has only the unsecured baseline: all zero. */
    uint32_t security_authentication;  /* 0 = none */
    uint32_t security_confidentiality; /* 0 = none */
    uint32_t security_peer_identity;   /* 0 = unauthenticated */
    uint32_t security_mechanism;       /* 0 = absent */
    uint32_t event_queue_capacity;
    uint64_t stale_results;    /* effect results and timer firings discarded as obsolete */
    uint64_t events_dropped;   /* commits not retained for the cursor */
    uint64_t observation_lost; /* cursors invalidated after their lease expired */
    uint64_t cursor_id;        /* the live cursor, 0 when none */
    uint64_t cursor_ack_epoch; /* last acknowledged commit of the live cursor */
    uint64_t cursor_ack_generation;
    uint32_t cursor_overflow;  /* 1 when the live cursor must rebase */
    int32_t lifecycle_status;  /* host status behind lifecycle_reason; CYRINX_STATUS_OK if none */
    uint32_t run_record_count; /* entries of run_records that are valid */
    uint32_t reserved0;
    /* Completed runs, oldest first: every run whose stopped commit the live
     * cursor has not acknowledged, and always the most recent one. A cursor
     * that rebases after losing commits learns how every run ended. */
    cyrinx_session_run_record_t run_records[CYRINX_SESSION_MAX_RUN_RECORDS];
    cyrinx_session_run_record_t active_run_record; /* the run in progress (has_active_run) */
    uint32_t local_wire_id;                        /* this run's ephemeral identity; 0 before running */
    uint32_t local_nonce;
    uint32_t peer_count;
    uint32_t reserved1;
    uint64_t control_rejected;    /* control messages that failed to decode */
    uint64_t identity_collisions; /* times another endpoint used our wire id */
    uint64_t peers_ignored;       /* new peers refused by the admission rate limit */
    uint64_t peers_evicted;       /* peers removed to make room for a newcomer */
    uint64_t identity_suppressed; /* collision reports that did not change our identity */
    cyrinx_session_peer_view_t peers[CYRINX_SESSION_MAX_PEERS];
    /* ---- Version 3 ---- */
    cyrinx_session_connection_view_t connection;
    uint32_t transfer_count;       /* entries of transfers that are valid */
    uint32_t mailbox_count;        /* received messages not yet claimed */
    uint64_t associations_ignored; /* association messages not acted on */
    uint64_t turns_reclaimed;      /* turns the initiator took back, early ones too (SPEAK_UP) */
    uint64_t turn_rejected;        /* turn messages for another association, or stale grants */
    uint64_t messages_rejected;    /* announcements or blocks that failed validation */
    uint64_t blocks_duplicate;     /* valid blocks an earlier frame brought; copies in one frame count once */
    uint64_t acks_conflicting;     /* acknowledgements that withdrew an earlier positive claim */
    uint64_t acks_rejected;        /* acknowledgements with a wrong identity or impossible content */
    uint64_t retired_table_full;   /* inbound attempts refused for want of room to remember them; the
                                      configuration check keeps this 0 */
    cyrinx_session_transfer_view_t transfers[CYRINX_SESSION_MAX_TRANSFERS];
} cyrinx_session_snapshot_t;

/* ---------------- Entry points ---------------- */
typedef struct cyrinx_session_engine cyrinx_session_engine_t;

/* Validate the configuration and allocate a context in the never-started
 * state, epoch 0 and generation 0. All storage is allocated here. Returns
 * CYRINX_STATUS_ERR_INVALID_ARGUMENT for a bad configuration and
 * CYRINX_STATUS_ERR_INTERNAL when allocation fails; *out_session is written
 * only on success. */
CYRINX_API cyrinx_abi_status_t cyrinx_session_create(const cyrinx_session_config_t *config,
                                                     cyrinx_session_engine_t **out_session);

/* Release a context in any state, including with effects outstanding. Results
 * for those effects must not be delivered afterward. NULL is a no-op. */
CYRINX_API void cyrinx_session_destroy(cyrinx_session_engine_t *session);

/* Apply one input. When the session, input and result prefix are valid the
 * result is fully rewritten and its status is returned; otherwise
 * CYRINX_STATUS_ERR_INVALID_ARGUMENT is returned and nothing is written. */
CYRINX_API cyrinx_abi_status_t cyrinx_session_step(cyrinx_session_engine_t *session,
                                                   const cyrinx_session_input_t *input,
                                                   cyrinx_session_step_result_t *result);

/* Write the current snapshot. Read-only. */
CYRINX_API cyrinx_abi_status_t cyrinx_session_snapshot(const cyrinx_session_engine_t *session,
                                                       cyrinx_session_snapshot_t *out_snapshot);

/* Copy the oldest unacknowledged commit retained for `cursor`. Read-only.
 * Returns CYRINX_STATUS_OK with the commit, CYRINX_STATUS_ERR_NOT_FOUND when
 * nothing is pending, or CYRINX_STATUS_ERR_STATE when the cursor must rebase
 * (overflow reached) or is no longer valid. */
CYRINX_API cyrinx_abi_status_t cyrinx_session_peek_event(const cyrinx_session_engine_t *session,
                                                         uint64_t cursor, cyrinx_session_event_t *out_event);

/* Test hook: lower the per-step ceilings on effects (1 to
 * CYRINX_SESSION_MAX_EFFECTS) and changes per commit (1 to
 * CYRINX_SESSION_MAX_CHANGES), 0 restoring each, so a test can reach the
 * INTERNAL_LIMIT failure the full ceilings are designed never to reach.
 * Applications never call it. Reaching a ceiling restores both. */
CYRINX_API cyrinx_abi_status_t cyrinx_session_set_output_limits(cyrinx_session_engine_t *session,
                                                                uint32_t max_effects, uint32_t max_changes);

/* Copy the bytes of the bulk frame or short text in flight, the TX_BULK
 * effect (or TX_CONTROL effect of a text class) with this epoch and token, into out[0..capacity); *out_length
 * receives the effect's `length`. Read-only. Returns CYRINX_STATUS_ERR_NOT_FOUND when that effect is no
 * longer in flight (its TX_DONE was applied, or the run ended) and CYRINX_STATUS_ERR_INVALID_ARGUMENT when
 * capacity is too small (C3-19). */
CYRINX_API cyrinx_abi_status_t cyrinx_session_read_tx(const cyrinx_session_engine_t *session, uint64_t epoch,
                                                      uint64_t token, void *out, uint64_t capacity,
                                                      uint64_t *out_length);

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_SESSION_H */
