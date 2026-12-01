/* Cyrinx 3.0 session engine: the context shared by the engine's source files
 * (internal). See cyrinx/cyrinx_session.h and docs/SESSION_ENGINE.md. */
#ifndef CYRINX_SESSION_INTERNAL_H
#define CYRINX_SESSION_INTERNAL_H

#include "cyrinx/cyrinx_session.h"

typedef struct session_peer {
    bool used;
    uint64_t handle;
    uint32_t wire_id;
    uint16_t nonce;
    uint16_t caps_hash;
    uint8_t version_min;
    uint8_t version_max;
    uint8_t security;
    uint8_t flags;
    uint32_t beacons;             /* beacons heard, saturating */
    uint64_t observed_at;         /* tick of the last published observation */
    uint64_t observed_generation; /* generation of that publication */
    uint64_t last_heard;          /* tick of the last beacon: liveness, not published */
} session_peer_t;

/* The final three generations of an epoch are the shutdown reserve. */
#define GENERATION_RESERVE 3u

struct cyrinx_session_engine {
    cyrinx_session_allocator_t allocator;
    uint64_t startup_timeout_ticks;
    uint64_t cursor_lease_ticks;
    uint64_t generation_limit;
    uint32_t event_queue_capacity;
    uint64_t beacon_interval_ticks;
    uint64_t beacon_jitter_ticks;
    uint64_t peer_expiry_ticks;
    uint64_t lbt_guard_ticks;
    uint32_t service_id;

    /* Connection and message configuration (version 3). */
    uint64_t turn_lease_ticks;
    uint64_t turn_latency_ticks;
    uint64_t idle_poll_ticks;
    uint64_t link_timeout_ticks;
    uint64_t establish_retry_ticks;
    uint64_t control_airtime_ticks;
    uint64_t bulk_airtime_ticks;
    uint64_t reassembly_timeout_ticks;
    uint32_t establish_attempts;
    uint32_t association_flags;
    uint32_t max_message_bytes;
    uint32_t outbound_capacity;
    uint32_t mailbox_capacity;
    uint32_t frames_per_turn;
    uint32_t max_rounds;

    uint64_t random_state;

    /* Discovery (C3-18). */
    uint32_t local_wire_id;
    uint16_t local_nonce;
    uint64_t next_peer_handle; /* peer handles are unique within an epoch */
    uint64_t next_beacon_at;
    uint64_t busy_until;       /* listen before talk: the channel was heard busy until here */
    uint32_t deferrals;        /* consecutive beacon deferrals */
    uint64_t tx_token;         /* the transmission in flight; ordinary, 0 when none */
    uint32_t previous_wire_id; /* identity before the last renewal, to drop its echoes */
    uint16_t previous_nonce;
    uint32_t sent_wire_id[2]; /* identities of the last two beacons requested, newest first */
    uint16_t sent_nonce[2];
    uint32_t collision_count; /* collision reports in the current window */
    uint64_t collision_window_end;
    uint64_t identity_renewed_at; /* 0 when never renewed in this run */
    uint32_t admissions;          /* new peers admitted in the current window */
    uint64_t admission_window_end;
    session_peer_t peers[CYRINX_SESSION_MAX_PEERS];
    uint64_t control_rejected;
    uint64_t identity_collisions;
    uint64_t peers_ignored;
    uint64_t peers_evicted;
    uint64_t identity_suppressed;
    uint64_t last_now;

    /* Lifecycle and ordering. */
    uint64_t epoch_counter; /* last epoch issued; epochs are never reused */
    uint64_t epoch;
    uint64_t generation;
    uint32_t lifecycle;
    uint32_t lifecycle_reason;
    bool active_run;

    /* Effect tokens. A token is valid only while it is stored here. */
    uint64_t next_token;
    uint64_t open_token;     /* ordinary: valid in starting */
    uint64_t teardown_token; /* teardown: valid in stopping */
    uint64_t timer_token;    /* the armed timer, 0 when disarmed */
    uint64_t timer_deadline;
    uint64_t startup_deadline; /* 0 when not starting */

    /* Diagnostics. */
    uint64_t stale_results;
    uint64_t events_dropped;
    uint64_t observation_lost;

    /* The single observation cursor and its retained commits. */
    uint64_t next_cursor_id;
    uint64_t cursor_id; /* 0 when none */
    uint64_t cursor_lease_deadline;
    uint64_t cursor_ack_epoch;
    uint64_t cursor_ack_generation;
    uint64_t cursor_queued_epoch; /* newest commit retained for the cursor */
    uint64_t cursor_queued_generation;
    bool cursor_overflow;
    cyrinx_session_event_t *queue;
    /* Completed runs the cursor has not acknowledged, oldest first, plus the
     * most recent one; and the record of the run in progress. */
    cyrinx_session_run_record_t runs[CYRINX_SESSION_MAX_RUN_RECORDS];
    uint32_t run_count;
    cyrinx_session_run_record_t current_run;
    int32_t lifecycle_status;
    /* Shutdown-reserve probe: a copy of the state taken before an input at the
     * reserve, restored if that input would make an ordinary commit. */
    cyrinx_session_engine_t *shadow;
    bool probing;
    bool would_exhaust;
    uint32_t queue_head;
    uint32_t queue_count;

    /* Per-step scratch. */
    cyrinx_session_event_t pending;
    cyrinx_session_step_result_t *result;
    uint64_t now;
};

/* Shared helpers, defined in cyrinx_session.c. */
uint64_t session_add_ticks(uint64_t now, uint64_t ticks);
uint64_t session_issue_token(cyrinx_session_engine_t *session);
uint64_t session_jitter(cyrinx_session_engine_t *session, uint64_t span);
uint64_t session_next_random(cyrinx_session_engine_t *session);
void session_emit(cyrinx_session_engine_t *session, uint32_t kind, uint32_t flags, uint64_t token,
                  uint64_t deadline);
void session_add_change(cyrinx_session_engine_t *session, uint32_t kind, uint32_t state, uint32_t reason,
                        uint32_t detail, uint64_t handle, uint64_t value);
void session_commit(cyrinx_session_engine_t *session);
cyrinx_abi_status_t session_reject(cyrinx_session_engine_t *session, cyrinx_abi_status_t status,
                                   uint32_t reason);
session_peer_t *session_find_peer(cyrinx_session_engine_t *session, uint32_t wire_id);
struct session_beacon;
/* Admit a newcomer (PEER_FOUND) under the admission limit; NULL when refused. */
session_peer_t *session_admit_peer(cyrinx_session_engine_t *session, const struct session_beacon *beacon);

#endif /* CYRINX_SESSION_INTERNAL_H */
