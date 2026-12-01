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

/* Version 2 added discovery and enlarged the configuration, input, effect,
 * step-result and snapshot layouts. Version 1 structures are rejected. */
#define CYRINX_SESSION_ABI_VERSION 2u

/* Compile-time ceilings: every output structure has a fixed size. */
#define CYRINX_SESSION_MAX_EFFECTS 16u     /* effects one step can request */
#define CYRINX_SESSION_MAX_CHANGES 64u     /* typed changes in one commit */
#define CYRINX_SESSION_MAX_EVENT_QUEUE 64u /* retained commits per cursor */
#define CYRINX_SESSION_MAX_RUN_RECORDS 4u  /* completed runs retained for the cursor */
#define CYRINX_SESSION_MAX_PEERS 8u        /* peer observations held at once */
#define CYRINX_SESSION_CONTROL_MAX 64u     /* bytes in one control message */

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
    CYRINX_SESSION_REASON_PEER_EVICTED = 17         /* table full: the longest-silent peer made room */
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
#define CYRINX_SESSION_CONFIG_V2_SIZE 96u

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
     * no beacon starts within lbt_guard_ticks of a received control message.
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
} cyrinx_session_config_t;

#define CYRINX_SESSION_MAX_DURATION_TICKS (1ull << 40)

/* Fill a version-2 configuration with the documented defaults
 * (docs/SESSION_ENGINE.md), including the ABI prefix; random_seed is left 0
 * and must be set. Writes CYRINX_SESSION_CONFIG_V2_SIZE bytes. */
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
     * decoded message (0 bytes: an empty frame that only marks the channel
     * busy); arg0: its airtime in ticks, 0 if unknown. */
    CYRINX_SESSION_INPUT_CONTROL_RECEIVED = 11,
    /* TX_DONE: epoch + token of a TX_CONTROL; status. */
    CYRINX_SESSION_INPUT_TX_DONE = 12
} cyrinx_session_input_kind_t;

#define CYRINX_SESSION_INPUT_V2_SIZE 96u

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
    CYRINX_ALIGN8 uint64_t data_len; /* CONTROL_RECEIVED: 0 to CYRINX_SESSION_CONTROL_MAX */
    uint64_t reserved0;              /* must be zero */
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
     * control_class (a CYRINX_CONTROL_CLASS_* value). Report TX_DONE with this
     * epoch and token once the last sample is handed to the sink, or with a
     * failure status. The engine requests at most one transmission at a time. */
    CYRINX_SESSION_EFFECT_TX_CONTROL = 5
} cyrinx_session_effect_kind_t;

typedef struct cyrinx_session_effect {
    uint32_t kind;  /* cyrinx_session_effect_kind_t */
    uint32_t flags; /* CYRINX_SESSION_EFFECT_FLAG_* */
    uint64_t epoch;
    uint64_t token;
    uint64_t deadline;      /* ARM_TIMER */
    uint32_t length;        /* TX_CONTROL: bytes of control[] to send */
    uint32_t control_class; /* TX_CONTROL: control bearer message class */
    uint8_t control[CYRINX_SESSION_CONTROL_MAX];
} cyrinx_session_effect_t;

typedef enum {
    CYRINX_SESSION_DISPOSITION_REJECTED = 0,        /* the status is an error; nothing changed */
    CYRINX_SESSION_DISPOSITION_APPLIED = 1,         /* state changed, at least one commit */
    CYRINX_SESSION_DISPOSITION_NO_CHANGE = 2,       /* accepted; idempotent or observation-only */
    CYRINX_SESSION_DISPOSITION_JOINED = 3,          /* joined an operation already in progress */
    CYRINX_SESSION_DISPOSITION_DISCARDED_STALE = 4, /* obsolete token or timer; counted */
    CYRINX_SESSION_DISPOSITION_EXHAUSTED = 5        /* superseded by the generation-reserve shutdown */
} cyrinx_session_disposition_t;

#define CYRINX_SESSION_STEP_RESULT_V2_SIZE 1728u /* 64 + 104 * CYRINX_SESSION_MAX_EFFECTS */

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
     * peer_expiry_ticks. LOST: value = wire_id; reason PEER_EXPIRED,
     * PEER_EVICTED or RUN_ENDED. */
    CYRINX_SESSION_CHANGE_PEER_FOUND = 3,
    CYRINX_SESSION_CHANGE_PEER_UPDATED = 4,
    CYRINX_SESSION_CHANGE_PEER_LOST = 5
} cyrinx_session_change_kind_t;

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

#define CYRINX_SESSION_SNAPSHOT_V2_SIZE 656u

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

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_SESSION_H */
