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

/* What the single transmission in flight carries. */
#define SESSION_TX_NONE 0u
#define SESSION_TX_BEACON 1u
#define SESSION_TX_CONNECTION 2u

/* The connection of this epoch (C3-18): at most one at a time, kept after it
 * becomes terminal until a new one replaces it. cyrinx_session_connection.c. */
typedef struct session_connection {
    uint64_t id; /* 0 when none this epoch */
    uint32_t state;
    uint32_t reason;
    uint32_t role;
    uint32_t turn;
    uint64_t peer_handle;
    uint32_t peer_wire_id;
    uint32_t association;  /* 24-bit association id */
    uint8_t turn_sequence; /* initiator: last grant sent; responder: last grant accepted */
    bool requesting;       /* this endpoint sends association requests */
    bool accept_pending;   /* responder: an acceptance is owed */
    bool close_pending;    /* closing: CLOSE not yet sent */
    bool peer_pending;     /* initiator: the responder's last return said it has more to send */
    uint8_t tx_message;    /* wire type of this connection's transmission in flight */
    uint32_t attempts;     /* association requests sent */
    uint32_t deferrals;    /* consecutive listen-before-talk deferrals of a request */
    uint64_t next_request_at;
    uint64_t last_request_done; /* TX_DONE of the latest request, 0 when none */
    uint64_t deadline;          /* responder establishing, or closing: give up at this tick */
    uint64_t hold_until;        /* initiator: no turn transmission before this tick */
    uint64_t next_poll_at;      /* initiator: offer an idle turn at this tick */
    uint64_t reclaim_at;        /* initiator: take the turn back here; UINT64_MAX until the grant is sent */
    uint64_t granted_lease;     /* initiator: the lease of the grant in force */
    uint64_t lease_end;         /* responder: the granted turn ends here */
    uint64_t last_heard;        /* last valid message from the peer under this association */
    uint64_t adopted_at;        /* responder: when it took on the current association */
    uint64_t asked_at;          /* requester: CONNECT, the start of the attempt's lifetime */
    uint64_t reply_by;          /* requester: the last request sent can be answered until here */
    uint64_t peer_return_ticks; /* initiator: the responder's return time, from its acceptance */
    bool timing_refused;        /* responder: the initiator's lease is too short; fail once accepted */
    uint64_t end_generation;    /* the commit that published its terminal state, 0 while live */
} session_connection_t;

/* An association attempt's lifetime, the same for every endpoint: a
 * requester sends no request whose delivery could end later than this after
 * its CONNECT, and a responder remembers an attempt that ended here for this
 * long plus one latency bound, so no retry of it can arrive once forgotten. */
#define SESSION_ASSOCIATION_LIFETIME_TICKS 300000u

/* Inbound attempts that ended here, so a late retry of one never reopens it
 * after another connection has come and gone. A sender holds at most
 * SESSION_RETIRED_PER_PEER live entries (its own oldest gives way) and never
 * takes another sender's. Entries are added at most once per inbound
 * admission window (establish_retry_ticks), so the configuration is refused
 * unless ceil((lifetime + latency) / window) + SESSION_RETIRED_PER_PEER + 1
 * <= SESSION_RETIRED_ATTEMPTS: the table then never fills, whoever sends.
 * The defaults need 106. */
#define SESSION_RETIRED_PER_PEER 4u
#define SESSION_RETIRED_ATTEMPTS 128u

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
    uint32_t tx_kind;          /* SESSION_TX_*: what tx_token carries */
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

    /* Connections and turns (C3-18). */
    session_connection_t conn;
    uint32_t retired_peer[SESSION_RETIRED_ATTEMPTS]; /* with retired_association; 0 = empty */
    uint32_t retired_association[SESSION_RETIRED_ATTEMPTS];
    uint64_t retired_until[SESSION_RETIRED_ATTEMPTS]; /* the entry is free from this tick */
    uint64_t next_connection_id;                      /* unique within an epoch */
    uint64_t inbound_window_end;                      /* no new inbound association before this tick */
    uint64_t associations_ignored;
    uint64_t retired_table_full; /* inbound attempts refused for want of room to remember them */
    uint64_t turns_reclaimed;
    uint64_t turn_rejected;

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

/* Connections and turns, defined in cyrinx_session_connection.c. */
cyrinx_abi_status_t session_handle_connect(cyrinx_session_engine_t *session,
                                           const cyrinx_session_input_t *input);
cyrinx_abi_status_t session_handle_disconnect(cyrinx_session_engine_t *session,
                                              const cyrinx_session_input_t *input);
/* A received control message that is not a beacon: true when it was a
 * well-formed connection message (acted on or counted), false otherwise. */
bool session_connection_receive(cyrinx_session_engine_t *session, const uint8_t *data, size_t length);
void session_connection_tx_done(cyrinx_session_engine_t *session);
void session_connection_timer(cyrinx_session_engine_t *session);
void session_connection_pump(cyrinx_session_engine_t *session);
uint64_t session_connection_deadline(const cyrinx_session_engine_t *session);
/* A connection exists and is not terminal (identity renewal waits). */
bool session_connection_live(const cyrinx_session_engine_t *session);
/* Discovery beacons pause while a connection is live: requests already tell
 * the target this endpoint exists, and a beacon could cover an acceptance. */
bool session_connection_quiet(const cyrinx_session_engine_t *session);
/* The run is ending: a nonterminal connection becomes `state` for `reason`. */
void session_connection_end(cyrinx_session_engine_t *session, uint32_t state, uint32_t reason);
/* A beacon was heard from `wire_id` with this security mechanism and version
 * range: checked against a live connection to it whether or not discovery
 * admitted or updated an observation. */
void session_connection_offer(cyrinx_session_engine_t *session, uint32_t wire_id, uint8_t security,
                              uint8_t version_min, uint8_t version_max);
/* The live cursor's lease has run out at the current input's `now`. */
bool session_cursor_expired(const cyrinx_session_engine_t *session);
/* An ended connection whose outcome the live cursor has not acknowledged. */
bool session_connection_outcome_unseen(const cyrinx_session_engine_t *session);
void session_connection_view(const cyrinx_session_engine_t *session, cyrinx_session_snapshot_t *out);

#endif /* CYRINX_SESSION_INTERNAL_H */
