/* Cyrinx 3.0 serialized session engine (C3-17), experimental.
 *
 * The engine is a reducer. The caller owns one context and feeds it input
 * events, one at a time, through cyrinx_session_step. Each step reads the
 * current state and the event and produces a new state, zero or more commits
 * (each one externally visible change with its own generation), and a bounded
 * list of effects for the caller to execute: open or close the bearer, arm or
 * disarm the session timer. The engine never reads a clock, sleeps, starts a
 * thread, touches a global, or performs I/O. Time arrives as the `now` field of
 * every input (an injected monotonic tick count); randomness comes from a
 * seeded generator whose state is part of the context.
 *
 * Executor contract (ADR 0002): a context is not concurrently callable. Every
 * call on one context, including the read-only ones, must be serialized by the
 * caller, normally on one serial executor. The calls may move between
 * operating-system threads. No call invokes caller code; the only callbacks are
 * the injected allocator's, and those run only inside create and destroy.
 *
 * Mutation: every change to session or observation state happens inside
 * cyrinx_session_step. cyrinx_session_snapshot and cyrinx_session_peek_event
 * only read.
 *
 * Rejection: a step that returns an error status changes nothing (no commit,
 * no effect, no token, no random draw). When the session, input or result
 * prefix is invalid it writes no output at all; otherwise the result carries
 * the status and a reason and every other field reads zero. A step whose input is valid but obsolete (a stale
 * effect token, an earlier timer) returns CYRINX_STATUS_OK with disposition
 * CYRINX_SESSION_DISPOSITION_DISCARDED_STALE and counts it in the snapshot.
 *
 * Wire formats, state machines and limits: docs/SESSION_ENGINE.md. Semantics:
 * docs/CYRINX_3_SEMANTIC_CONTRACT.md. Nothing here is a stable API yet; every
 * symbol is classified experimental in docs/api-inventory.json.
 */
#ifndef CYRINX_SESSION_H
#define CYRINX_SESSION_H

#include "cyrinx_base.h"

#ifdef __cplusplus
extern "C" {
#endif

#define CYRINX_SESSION_ABI_VERSION 1u

/* ---------------- Compile-time ceilings ----------------
 * Fixed upper bounds on every per-step and per-commit list, so that every
 * output structure has a fixed size. Configuration may only lower the
 * capacities that it exposes. */
#define CYRINX_SESSION_MAX_EFFECTS 16u     /* effects one step can request */
#define CYRINX_SESSION_MAX_CHANGES 64u     /* typed changes in one commit */
#define CYRINX_SESSION_MAX_EVENT_QUEUE 64u /* retained commits per cursor */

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
    CYRINX_SESSION_REASON_ACK_UNKNOWN = 12          /* acknowledged a commit the cursor does not hold */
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

#define CYRINX_SESSION_CONFIG_V1_SIZE 64u

typedef struct cyrinx_session_config {
    uint32_t struct_size;
    uint32_t abi_version;
    /* Seed of the engine's random generator (SplitMix64). Two contexts with the
     * same seed and the same inputs produce byte-identical outputs. */
    uint64_t random_seed;
    /* Ticks to wait for the bearer-open result before failing the start. */
    uint64_t startup_timeout_ticks;
    /* Ticks a cursor stays leased after subscribe, acknowledge or rebase. */
    uint64_t cursor_lease_ticks;
    /* Highest generation the engine may use. 0 means UINT64_MAX. A smaller
     * value exists so tests can reach the shutdown reserve; production callers
     * leave it 0. Must be 0 or at least 8. */
    uint64_t generation_limit;
    /* Commits retained for the cursor before sticky overflow: 1 to
     * CYRINX_SESSION_MAX_EVENT_QUEUE. */
    uint32_t event_queue_capacity;
    uint32_t reserved0; /* must be zero */
    const cyrinx_session_allocator_t *allocator;
    CYRINX_ALIGN8 uint64_t reserved1; /* must be zero */
} cyrinx_session_config_t;

/* Fill a configuration with the documented defaults (docs/SESSION_ENGINE.md),
 * including the ABI prefix. */
CYRINX_API void cyrinx_session_config_init(cyrinx_session_config_t *config);

/* ---------------- Inputs ---------------- */
typedef enum {
    CYRINX_SESSION_INPUT_START = 1,          /* command */
    CYRINX_SESSION_INPUT_STOP = 2,           /* command */
    CYRINX_SESSION_INPUT_RESET = 3,          /* command; stopped only, no cursor */
    CYRINX_SESSION_INPUT_EFFECT_RESULT = 4,  /* epoch + token + status of an executed effect */
    CYRINX_SESSION_INPUT_TIMER_FIRED = 5,    /* token of the armed session timer */
    CYRINX_SESSION_INPUT_ROUTE_LOST = 6,     /* epoch of the affected bearer; arg0: 1 when transport-fatal */
    CYRINX_SESSION_INPUT_SUBSCRIBE = 7,      /* output: cyrinx_session_snapshot_t */
    CYRINX_SESSION_INPUT_ACKNOWLEDGE = 8,    /* handle: cursor; epoch + value: last applied commit */
    CYRINX_SESSION_INPUT_REBASE = 9,         /* handle: cursor; output: cyrinx_session_snapshot_t */
    CYRINX_SESSION_INPUT_RELEASE_CURSOR = 10 /* handle: cursor */
} cyrinx_session_input_kind_t;

#define CYRINX_SESSION_INPUT_V1_SIZE 80u

/* One input event. Fields a kind does not use must be zero. Pointers are
 * borrowed only for the duration of the step call. */
typedef struct cyrinx_session_input {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t kind;   /* cyrinx_session_input_kind_t */
    int32_t status;  /* EFFECT_RESULT: CYRINX_STATUS_OK or a failure */
    uint64_t now;    /* injected monotonic tick; never earlier than a previous input */
    uint64_t epoch;  /* EFFECT_RESULT, ACKNOWLEDGE: the epoch the token or commit belongs to */
    uint64_t token;  /* EFFECT_RESULT, TIMER_FIRED: the token from the effect */
    uint64_t handle; /* cursor id for observation inputs */
    uint64_t value;  /* ACKNOWLEDGE: generation */
    uint32_t arg0;   /* kind-specific */
    uint32_t arg1;   /* kind-specific */
    void *output;    /* SUBSCRIBE, REBASE: where the snapshot is written */
    CYRINX_ALIGN8 uint64_t reserved0; /* must be zero */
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
    CYRINX_SESSION_EFFECT_DISARM_TIMER = 4
} cyrinx_session_effect_kind_t;

typedef struct cyrinx_session_effect {
    uint32_t kind;  /* cyrinx_session_effect_kind_t */
    uint32_t flags; /* CYRINX_SESSION_EFFECT_FLAG_* */
    uint64_t epoch;
    uint64_t token;
    uint64_t deadline; /* ARM_TIMER */
} cyrinx_session_effect_t;

typedef enum {
    CYRINX_SESSION_DISPOSITION_REJECTED = 0,        /* the status is an error; nothing changed */
    CYRINX_SESSION_DISPOSITION_APPLIED = 1,         /* state changed, at least one commit */
    CYRINX_SESSION_DISPOSITION_NO_CHANGE = 2,       /* accepted; idempotent or observation-only */
    CYRINX_SESSION_DISPOSITION_JOINED = 3,          /* joined an operation already in progress */
    CYRINX_SESSION_DISPOSITION_DISCARDED_STALE = 4, /* obsolete token or timer; counted */
    CYRINX_SESSION_DISPOSITION_EXHAUSTED = 5        /* superseded by the generation-reserve shutdown */
} cyrinx_session_disposition_t;

#define CYRINX_SESSION_STEP_RESULT_V1_SIZE 576u /* 64 + 32 * CYRINX_SESSION_MAX_EFFECTS */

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
    uint64_t value;            /* reserved for kind-specific results; 0 */
    uint32_t commit_count;
    uint32_t reserved0;
    cyrinx_session_effect_t effects[CYRINX_SESSION_MAX_EFFECTS];
} cyrinx_session_step_result_t;

/* ---------------- Observation: commits and snapshots ---------------- */
typedef enum {
    /* state: cyrinx_session_lifecycle_t; reason: cyrinx_session_reason_t;
     * handle: epoch. */
    CYRINX_SESSION_CHANGE_LIFECYCLE = 1
} cyrinx_session_change_kind_t;

typedef struct cyrinx_session_change {
    uint32_t kind;   /* cyrinx_session_change_kind_t */
    uint32_t state;  /* kind-specific new state */
    uint32_t reason; /* cyrinx_session_reason_t */
    uint32_t detail; /* kind-specific */
    uint64_t handle; /* stable id of the changed object */
    uint64_t value;  /* kind-specific */
} cyrinx_session_change_t;

#define CYRINX_SESSION_EVENT_V1_SIZE 2080u /* 32 + 32 * CYRINX_SESSION_MAX_CHANGES */

/* One commit: every change made by one reducer commit, in order. */
typedef struct cyrinx_session_event {
    uint32_t struct_size;
    uint32_t abi_version;
    uint64_t epoch;
    uint64_t generation;
    uint32_t change_count; /* 1 to CYRINX_SESSION_MAX_CHANGES */
    uint32_t reserved0;    /* zero */
    cyrinx_session_change_t changes[CYRINX_SESSION_MAX_CHANGES];
} cyrinx_session_event_t;

#define CYRINX_SESSION_SNAPSHOT_V1_SIZE 128u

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
    uint32_t cursor_overflow; /* 1 when the live cursor must rebase */
    /* The most recent run to reach stopped: its stopped commit and cause.
     * Kept until the next run stops, so a cursor that lost that commit to
     * overflow recovers it from a rebase. */
    uint32_t last_run_reason;
    uint64_t last_run_epoch;
    uint64_t last_run_generation;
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
