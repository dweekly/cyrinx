/* Cyrinx 3.0 session engine: the context shared by the engine's source files
 * (internal). See cyrinx/cyrinx_session.h and docs/SESSION_ENGINE.md. */
#ifndef CYRINX_SESSION_INTERNAL_H
#define CYRINX_SESSION_INTERNAL_H

#include "cyrinx/cyrinx_session.h"
#include "cyrinx_session_wire.h"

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
    uint64_t first_heard; /* tick it first entered the table, kept when it leaves and comes back: later
                           * than a peer's last sign of life when it may be that peer, restarted */
    uint64_t last_heard;  /* tick of the last beacon: liveness, not published */
    bool report_due;      /* publish its next beacon: a connection failed since its last report */
} session_peer_t;

/* What the single transmission in flight carries. */
#define SESSION_TX_NONE 0u
#define SESSION_TX_BEACON 1u
#define SESSION_TX_CONNECTION 2u
#define SESSION_TX_TRANSFER 3u /* an announcement or a bulk frame (C3-19) */
#define SESSION_TX_BUNDLE 4u   /* messages of both kinds in one frame */

/* Segment bitmaps: one bit per segment of a message (SESSION_MAX_SEGMENTS). */
#define SESSION_SEGMENT_WORDS 16u

/* One transfer record (C3-19). cyrinx_session_transfer.c. */
typedef struct session_transfer {
    uint64_t id; /* 0: free; unique for the engine's lifetime */
    uint64_t connection;
    uint32_t direction;
    uint32_t state;
    uint32_t outcome;
    uint32_t reason;
    uint32_t flags; /* CYRINX_SESSION_SEND_* and CYRINX_SESSION_TRANSFER_IN_MAILBOX */
    uint32_t length;
    uint32_t segment_bytes;
    uint32_t segments;
    uint32_t done; /* outbound: segments rendered; inbound: segments held */
    uint32_t rounds;
    uint32_t starved; /* responder turns too short to send in after asking for a full one */
    uint32_t profile_id;
    uint32_t block_bytes;
    uint32_t blocks_per_frame;
    bool text;           /* outbound: sent whole as a short text */
    uint32_t slot;       /* outbound or mailbox slot of its bytes */
    uint16_t message_id; /* 0 until the message is first planned for a turn */
    uint8_t digest[4];
    uint64_t end_epoch;      /* the commit of its last published change: the record is */
    uint64_t end_generation; /* not reused before the live cursor acknowledged it */
    uint64_t exhaust_at;     /* rounds spent: it ends here unless a receipt comes first (C3-22) */
    bool grace_given;        /* rounds spent: the peer was given one more turn for a late receipt */
} session_transfer_t;

/* Message state: outbound progress of the head of the queue, the one inbound
 * message being reassembled, and their counters. */
typedef struct session_messages {
    session_transfer_t transfers[CYRINX_SESSION_MAX_TRANSFERS];
    uint64_t next_transfer_id;
    uint16_t next_message_id; /* last message id used on this connection */
    bool outbound_used[CYRINX_SESSION_MAX_OUTBOUND];
    bool mailbox_used[CYRINX_SESSION_MAX_OUTBOUND];
    /* Outbound: the head message and this turn's plan for it. */
    uint64_t head;                          /* transfer id the bitmaps below describe */
    uint64_t sent[SESSION_SEGMENT_WORDS];   /* rendered at least once */
    uint64_t plan[SESSION_SEGMENT_WORDS];   /* still to send in this turn */
    uint64_t flight[SESSION_SEGMENT_WORDS]; /* carried by the frame on the air */
    uint64_t acked[SESSION_SEGMENT_WORDS];  /* reliable: segments the receiver acknowledged */
    uint64_t owed[SESSION_SEGMENT_WORDS];   /* reliable: known repairs no frame has carried since */
    uint32_t repair_next;                   /* repairs are chosen from here on, in turn */
    uint32_t repair_from;                   /* where this round's choice began, for a plan replaced */
    bool short_sent;                        /* a short frame carried some of it (session_set_short_frame) */
    bool short_lost;                        /* and then something had to go again: no more of them */
    bool own_broke;                         /* one of the host's own frames broke on this message */
    bool chosen;                            /* whether the head begins in sturdy frames was decided */
    bool sturdy;                            /* the host's own frames bring too little: no more of them */
    uint32_t own_frames;                    /* the host's own frames played since that was last judged, */
    uint64_t own[SESSION_SEGMENT_WORDS];    /* the segments they carried, */
    uint64_t listed[SESSION_SEGMENT_WORDS]; /* and those that acknowledgements since said anything about */
    bool own_flight;                        /* the frame on the air is one of them */
    uint64_t settled_at;                    /* tick at which a receipt or refusal last arrived */
    uint64_t delivered_at;                  /* tick at which one that needs a receipt last came */
    bool ack_seen;                          /* reliable: an acknowledgement arrived since the last plan */
    bool loss_proven;                       /* reliable: every frame was decoded and a segment is missing */
    bool planned;                           /* the head's plan for this turn is made */
    bool announce_due;                      /* announce before this turn's frames */
    uint32_t turn_frames;                   /* frames sent in this turn */
    bool turn_planned;                      /* a message was planned in this turn */
    bool asked_full;                        /* responder: the last turn was returned too short to send in */
    bool turn_bulk;                         /* a bulk frame or its announcement went out in this turn */
    bool turn_traffic;                      /* anything sent for a transfer in this turn */
    bool deferred;                          /* the head waited for a fuller turn in this one (counted once) */
    bool announce_only;                     /* this turn's round asks first and planned nothing never sent */
    bool broken;          /* the peer heard the last frame and could not read it (session_transfer_broken) */
    bool tail;            /* this round may put the announcement and the turn in the last block */
    bool unasked;         /* this round repeats blocks although no acknowledgement asked for them */
    bool acked_this_turn; /* receiver: this turn's acknowledgement went out */
    bool grace_this_turn; /* the head's grace turn was granted from this turn */
    bool refill;          /* an acknowledgement came before that round's first frame */
    uint64_t boundary_at; /* no new message is announced before this tick: a last frame may be decoding */
    uint64_t decoded_by;  /* the head's last data frame, taken or not, is decoded by this tick or never */
    /* The transmission in flight. */
    uint64_t tx_transfer;
    uint8_t tx_message; /* SESSION_WIRE_ANNOUNCE, _DATA, _TEXT or _ACK */
    bool tx_receipt;    /* a bundle in flight: an acknowledgement is in it, beside tx_message */
    uint32_t tx_frame_length;
    /* Inbound: the announced message being reassembled. */
    bool rx_valid;
    session_announce_t rx;
    uint32_t rx_segments;
    uint64_t rx_held[SESSION_SEGMENT_WORDS];
    bool early; /* none is, but the buffer and rx_held have blocks of early_message (keep_early) */
    uint16_t early_message;
    uint64_t early_at; /* the newest of them */
    uint32_t early_block_bytes;
    uint32_t early_profile;
    uint64_t rx_transfer;     /* its record, 0 until a block was admitted */
    uint64_t rx_last_at;      /* its newest announcement or block */
    uint32_t rx_repeats;      /* announcements repeated since its newest block */
    uint32_t rx_reminders;    /* turns since then that brought nothing of it */
    bool rx_seen;             /* a message was announced on this connection */
    uint16_t rx_last_message; /* the newest one announced, and the shape of its blocks */
    uint32_t rx_last_segments;
    uint32_t rx_last_segment_bytes;
    /* Receiver of a reliable message (C3-22): an acknowledgement is owed, and
     * the last reliable message that ended here, so its receipt (or refusal)
     * can be repeated for a sender that did not hear it. */
    bool ack_due;
    bool ack_again;    /* the turn that carried one got no answer: it goes along with the next */
    uint32_t ack_sent; /* fragments of this turn's acknowledgement already sent */
    bool done_valid;
    bool done_refused;
    uint16_t done_message;
    uint8_t done_digest[4];
    /* Diagnostics. */
    uint64_t messages_rejected;
    uint64_t blocks_duplicate;
    uint64_t acks_conflicting;
    uint64_t acks_rejected;
} session_messages_t;

/* The connection of this epoch (C3-18): at most one at a time, kept after it
 * becomes terminal until a new one replaces it. cyrinx_session_connection.c. */
/* How much later than at once a repeated acceptance may start; its requester
 * holds off that much longer. A busy channel and the time between two calls
 * of the engine come out of it. */
#define SESSION_ACCEPT_ROOM_TICKS 512u

/* What an application is given a moment for: to answer a message, to send the next one after an outcome, or
 * the first one after connecting. */
enum { SESSION_REPLY_ANSWER, SESSION_REPLY_NEXT, SESSION_REPLY_FIRST, SESSION_REPLY_KINDS };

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
    bool last_request;     /* requester: the request on the air or sent last is the final one */
    bool accept_pending;   /* responder: an acceptance is owed */
    bool close_pending;    /* closing: CLOSE not yet sent */
    bool peer_pending;     /* initiator: the responder's last return said it has more to send */
    bool peer_short;       /* initiator: and that a short lease holds it */
    uint8_t tx_message;    /* wire type of this connection's transmission in flight */
    uint32_t attempts;     /* association requests sent */
    uint8_t answered;      /* the newest request taken to answer (responder) or answered (initiator) */
    uint8_t accepting;     /* responder: the request our last acceptance answered */
    bool accept_sent;      /* responder: an acceptance of this attempt was played: its initiator may speak */
    uint32_t deferrals;    /* consecutive listen-before-talk deferrals of a request */
    uint64_t next_request_at;
    uint64_t last_request_done; /* TX_DONE of the latest request, 0 when none */
    uint64_t deadline;          /* responder establishing, or closing: give up at this tick */
    uint64_t close_after;       /* no CLOSE before this tick: our last acknowledgement may be decoding */
    uint64_t opened_at;         /* it became active at this tick */
    /* The wait for the application began at this tick, by a clock that may be behind. */
    uint64_t reply_from;
    uint64_t reply_until; /* the application may be about to answer it (awaiting_reply) */
    uint32_t reply_kind;  /* what it may be about to say, SESSION_REPLY_... */
    uint32_t replies_missed[SESSION_REPLY_KINDS]; /* so many times in a row it did not */
    uint64_t hold_until;        /* no turn transmission before this tick; a responder's message may go */
    uint64_t next_poll_at;      /* initiator: offer an idle turn at this tick */
    bool peer_reads_short;      /* it said so in its request or acceptance, */
    bool peer_reads_dense;      /* and this */
    uint32_t own_skip;          /* so many more messages go without the host's own frames: those broke, */
    uint32_t own_failures;      /* so many messages in a row that tried them */
    uint64_t lent_at;           /* initiator: when the grant had gone out */
    uint64_t reclaim_at;        /* initiator: take the turn back here; UINT64_MAX until the grant is sent */
    uint64_t granted_lease;     /* initiator: the lease of the grant in force */
    uint64_t lease_end;         /* responder: the granted turn ends here */
    uint64_t turn_began;        /* our turn began: the peer's handover was decoded; UINT64_MAX: reclaimed */
    uint64_t handed_at;         /* our latest handover (grant or return) was requested */
    uint64_t answers_after;     /* what arrives after this tick was composed after that handover */
    uint32_t unanswered;        /* initiator: turns reclaimed since the last return */
    uint64_t numbers_from;      /* initiator: the next block of turn numbers starts no earlier */
    uint64_t last_heard;        /* last valid message from the peer under this association */
    uint64_t target_heard;      /* requester: last beacon or request from the peer asked, observed or not */
    uint64_t adopted_at;        /* responder: when it took on the current association */
    uint64_t asked_for;         /* responder: when it took the newest request to answer */
    uint64_t asked_at;          /* requester: CONNECT, the start of the attempt's lifetime */
    uint64_t reply_by;          /* requester: the last request sent can be answered until here */
    uint64_t peer_return_ticks; /* initiator: the responder's return time, from its acceptance */
    bool timing_refused;        /* responder: the pairing's timing is refused; fail once accepted */
    bool refusal_stated;        /* responder: the acceptance states SESSION_WIRE_TIMING_REFUSED */
    uint64_t peer_lease_ticks;  /* responder: the initiator's longest lease, from its request */
    uint64_t end_generation;    /* the commit that published its terminal state, 0 while live */
    bool returned_along;        /* responder: a data frame returned the turn, and nothing was heard since */
    bool unread;                /* responder: then asks for a turn, as a frame could not be read */
    uint64_t floor_from;        /* responder: may speak without a grant from here on; 0 when it may not */
    struct {
        uint64_t at;       /* a sound was reported here */
        uint64_t before;   /* and floor_from, or an initiator's reclaim_at, was this until then */
    } put_off[8];          /* since that was set, oldest first; one lost only makes us wait longer */
    uint32_t puts;         /* entries used */
    bool spoke_up;         /* responder: this turn was taken that way */
    uint64_t expect_until; /* initiator, in its own turn: a frame announced to it may last until here */
    uint64_t expect_by;    /* and its last frame until here */
    uint64_t reclaim_by;   /* initiator: the latest reclaim_at can be put off to, when the lease is over */
    uint64_t partial_from; /* initiator: took a turn back early: until here the peer may still be using it */
    uint8_t speak_ups;     /* responder: times it did since it last heard the peer */
    /* Whether the peer is still there (docs/SESSION_ENGINE.md, "Asking a doubted peer"). */
    uint64_t vouched_at; /* the peer sent a question then or later (vouch) */
    uint64_t
        doubted_at;     /* since hearing the peer, a device that may be it, restarted, was heard here; or 0 */
    uint64_t answer_by; /* responder: when an answer to its last transmission is overdue */
    uint32_t questions; /* played since hearing the peer, and not answered in time */
    bool asking;        /* a responder's return on the air is a question, or a turn lent to a doubted peer */
    bool returned_idle; /* responder: the last return said nothing is waiting */
    bool data_turn;     /* initiator: this turn carried a transfer: grant a full lease at once */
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
    uint32_t text_max_bytes; /* 0: no short texts */
    uint64_t text_airtime_ticks;
    uint32_t short_profile_id; /* session_set_short_frame; 0: none */
    uint32_t short_block_bytes;
    uint32_t short_blocks;
    uint32_t sturdy_profile_id; /* session_set_sturdy_frame; 0: none */
    uint32_t sturdy_blocks;
    bool prefer_sturdy;            /* session_prefer_sturdy */
    bool reads_dense;              /* session_set_reads_dense */
    uint64_t sturdy_airtime_ticks; /* of a sturdy frame, when shorter than bulk_airtime_ticks, or 0 */
    uint64_t follows_ticks;        /* session_set_follows; 0: a frame is only known once it is read */
    bool unread; /* nothing of the frame reported next could be read (session_frame_unread) */

    uint64_t random_state;

    /* Discovery (C3-18). */
    uint32_t local_wire_id;
    uint16_t local_nonce;
    uint64_t next_peer_handle; /* peer handles are unique within an epoch */
    uint64_t next_beacon_at;
    uint64_t busy_until;   /* listen before talk: the channel was heard busy until here */
    uint64_t peer_heard;   /* see session_peer_heard */
    uint64_t sensed_until; /* a sound is coming in that the host cannot read yet, until about here */
    uint64_t heard_in_tx;  /* the same, for what was heard since our last frame was handed over */
    uint32_t greeted_by;   /* the sender of the last frame heard, if that was the beacon of a peer who knew
                              nobody; else 0 */
    bool greeting_crossed; /* that greeting may have crossed our own last one */
    uint64_t
        sought_until;     /* a greeting that crossed our own last one, sent knowing nobody, arrives by here */
    uint32_t deferrals;   /* consecutive beacon deferrals */
    uint64_t beaconed_at; /* the last beacon went out, or did not; 0 before the first */
    uint64_t others_until;  /* two other endpoints are taken to be connected until here */
    uint64_t others_heard;  /* the last grant or return between two others, */
    uint32_t others_sender; /* and its addresses; 0 when none */
    uint32_t others_target;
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
    struct {
        uint32_t wire_id; /* 0 for none */
        uint64_t first_heard;
    } lost_peers[CYRINX_SESSION_MAX_PEERS]; /* the devices that left the table last, newest first */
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
    session_assoc_t kept_request; /* waits for the last connection's end to be acknowledged; type 0: none */
    uint64_t kept_at;             /* when it was received */
    uint64_t associations_ignored;
    uint64_t retired_table_full; /* inbound attempts refused for want of room to remember them */
    uint64_t turns_reclaimed;
    uint64_t turn_rejected;

    /* Messages (C3-19). The arena holds, in order: the reassembly buffer
     * (max_message_bytes), the frame on the air (SESSION_MAX_FRAME_BYTES),
     * outbound_capacity outbound slots and mailbox_capacity mailbox slots.
     * The shutdown-reserve probe copies it with the rest of the state. */
    session_messages_t msg;
    uint8_t *arena;
    uint8_t *shadow_arena;
    size_t arena_bytes;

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

    /* Per-step ceilings (CYRINX_SESSION_MAX_EFFECTS and _CHANGES unless a
     * test lowered them) and whether this step reached one. */
    uint32_t max_effects;
    uint32_t max_changes;
    bool output_overflow;
    cyrinx_session_effect_t scratch_effect; /* written instead of an effect over the ceiling */

    /* Per-step scratch. */
    cyrinx_session_event_t pending;
    cyrinx_session_step_result_t *result;
    uint64_t now;
};

/* Shared helpers, defined in cyrinx_session.c. */
uint64_t session_add_ticks(uint64_t now, uint64_t ticks);
uint64_t session_issue_token(cyrinx_session_engine_t *session);
/* A frame of ours is being handed over: the token its TX_DONE will name. */
void session_begin_tx(cyrinx_session_engine_t *session);
uint64_t session_jitter(cyrinx_session_engine_t *session, uint64_t span);
uint64_t session_next_random(cyrinx_session_engine_t *session);
/* Request an effect; returns it for the caller to fill in (a scratch effect,
 * never NULL, when the step's ceiling is reached: the step then fails). */
cyrinx_session_effect_t *session_emit(cyrinx_session_engine_t *session, uint32_t kind, uint32_t flags,
                                      uint64_t token, uint64_t deadline);
void session_add_change(cyrinx_session_engine_t *session, uint32_t kind, uint32_t state, uint32_t reason,
                        uint32_t detail, uint64_t handle, uint64_t value);
void session_commit(cyrinx_session_engine_t *session);
cyrinx_abi_status_t session_reject(cyrinx_session_engine_t *session, cyrinx_abi_status_t status,
                                   uint32_t reason);
session_peer_t *session_find_peer(cyrinx_session_engine_t *session, uint32_t wire_id);
uint32_t session_peer_count(const cyrinx_session_engine_t *session);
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
void session_connection_tx_done(cyrinx_session_engine_t *session, int32_t status);
/* Returns the peer whose arrival ended the connection, or NULL. */
session_peer_t *session_connection_timer(cyrinx_session_engine_t *session);
void session_connection_pump(cyrinx_session_engine_t *session);
uint64_t session_connection_deadline(const cyrinx_session_engine_t *session);
/* A connection exists and is not terminal (identity renewal waits). */
bool session_connection_live(const cyrinx_session_engine_t *session);
uint64_t session_start_by(const cyrinx_session_engine_t *session, uint64_t airtime);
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
/* A beacon was heard from `other`, observed just now. Ends an attempt to connect to a peer that seems to be
 * gone (two requests unanswered, and silent for two of the longest beacon intervals), or a connection whose
 * peer went silent before `other` was first heard and has stayed so for longer than a turn, so that the host
 * can turn to the one that is there: a device that restarts comes back under a new wire id, and the old one
 * would otherwise be waited for until the association lifetime or link timeout ends. Returns whether it did;
 * the caller then reports `other` again, so that the host knows which peer to turn to. */
bool session_connection_other_heard(cyrinx_session_engine_t *session, const session_peer_t *other);
/* The live cursor's lease has run out at the current input's `now`. */
bool session_cursor_expired(const cyrinx_session_engine_t *session);
/* An ended connection whose outcome the live cursor has not acknowledged. */
bool session_connection_outcome_unseen(const cyrinx_session_engine_t *session);
void session_connection_view(const cyrinx_session_engine_t *session, cyrinx_session_snapshot_t *out);
/* A valid message under the current association arrived: the peer is alive. */
void session_connection_heard(cyrinx_session_engine_t *session);
/* Counts the frames taken as the connected peer's. */
uint64_t session_peer_heard(const cyrinx_session_engine_t *session);
/* Whether a control message, not handled yet, is the connected peer's. */
bool session_from_peer(const cyrinx_session_engine_t *session, const uint8_t *data, size_t length);
/* Responder: the initiator showed that it heard our acceptance. */
bool session_connection_confirmable(const cyrinx_session_engine_t *session);
void session_connection_confirm(cyrinx_session_engine_t *session);
/* The peer's message was announced: in the initiator's own turn its frames may follow. */
void session_connection_announced(cyrinx_session_engine_t *session);
/* A frame was read, with all that is in it: the application may be about to say something. */
void session_connection_await_reply(cyrinx_session_engine_t *session);
/* A frame of it was read, and more of it may follow, or not. */
void session_connection_frame_read(cyrinx_session_engine_t *session, bool more);
/* Initiator, in its own turn: until when it sends nothing. */
uint64_t session_connection_held_until(const session_connection_t *conn);

/* Messages, defined in cyrinx_session_transfer.c. */
#define SESSION_MAX_FRAME_BYTES ((size_t)CYRINX_SESSION_MAX_BLOCKS * SESSION_MAX_BLOCK_BYTES)
size_t session_arena_bytes(uint32_t max_message_bytes, uint32_t outbound_capacity, uint32_t mailbox_capacity);
cyrinx_abi_status_t session_handle_send(cyrinx_session_engine_t *session,
                                        const cyrinx_session_input_t *input);
cyrinx_abi_status_t session_handle_cancel(cyrinx_session_engine_t *session,
                                          const cyrinx_session_input_t *input);
cyrinx_abi_status_t session_handle_claim(cyrinx_session_engine_t *session,
                                         const cyrinx_session_input_t *input);
/* A received control message that is neither a beacon nor a connection
 * message: true when it was a well-formed message announcement. */
bool session_transfer_receive_control(cyrinx_session_engine_t *session, const uint8_t *data, size_t length);
/* Whether this valid data block is one the peer sent on the current connection. */
bool session_transfer_from_peer(const cyrinx_session_engine_t *session, const uint8_t *block);
/* One bulk frame whose geometry the caller has already bounded. */
void session_transfer_receive_bulk(cyrinx_session_engine_t *session, const uint8_t *data,
                                   const uint8_t *valid, uint32_t blocks, uint32_t block_bytes,
                                   uint32_t profile);
/* A turn began for this endpoint. */
void session_transfer_turn_started(cyrinx_session_engine_t *session);
void session_transfer_turn_renewed(cyrinx_session_engine_t *session);
/* Request this endpoint's next transfer transmission if one fits in `budget`
 * ticks of airtime; true when one was requested. */
bool session_transfer_transmit(cyrinx_session_engine_t *session, uint64_t budget);
/* A data frame came in of which nothing could be read, and none was expected. A responder may have spoken up,
 * and its announcement was in there: an initiator that has the turn lends it soon. Or an initiator lent its
 * turn in there: a responder asks for one, which shortens the wait for its answer. Unless something follows.
 */
void session_connection_unread(cyrinx_session_engine_t *session);
/* A bulk frame that ends this turn hands it over itself: write the grant or the return to `out`
 * (SESSION_WIRE_CONNECTION_SIZE bytes). False, with nothing written, when the turn stays. The frame then goes
 * out as SESSION_TX_BUNDLE. */
bool session_connection_pass_turn(cyrinx_session_engine_t *session, uint8_t *out);
/* The part of a bundle that belongs to messages, chosen without side effects:
 * an acknowledgement, a short text, or both. `ends` says that the turn has
 * nothing more to carry after them, so its hand-over may go in the same frame.
 * All false when nothing here can be bundled. */
typedef struct session_bundle {
    bool ack;
    bool text;
    bool ends;
} session_bundle_t;
session_bundle_t session_transfer_bundle(cyrinx_session_engine_t *session, uint64_t budget);
/* Writes what it chose, each message behind its length byte; returns the size. */
uint32_t session_transfer_bundle_write(cyrinx_session_engine_t *session, const session_bundle_t *bundle,
                                       uint8_t *out);
/* Hands the frame, `length` bytes in frame storage, to the host. */
void session_transfer_bundle_send(cyrinx_session_engine_t *session, uint32_t length);
uint8_t *session_transfer_frame(cyrinx_session_engine_t *session);
/* The head's rounds are spent and its peer is owed one more turn for a late
 * receipt: the initiator lends it in full. */
bool session_transfer_grace(const cyrinx_session_engine_t *session);
/* The host can also send, and receives, bulk frames of `profile_id`: the same `block_bytes` as in the long
 * ones, only `blocks` of them. A peer that said that it reads them too gets the last few blocks of a message
 * in these. Before the first input. */
void session_set_short_frame(cyrinx_session_engine_t *session, uint32_t profile_id, uint32_t block_bytes,
                             uint32_t blocks);
/* The connected peer said that it reads short frames, and with them the others a host listens for then. */
bool session_peer_reads_short(const cyrinx_session_engine_t *session);
/* The host also reads the dense frame, and says so to its peers; and whether the peer does. */
void session_set_reads_dense(cyrinx_session_engine_t *session, bool reads);
bool session_peer_reads_dense(const cyrinx_session_engine_t *session);
/* The host's own frames carry more than `blocks` blocks, but break more easily than those of `profile_id`,
 * which it can also send. A peer that reads short frames reads these too. What fits in one goes in one, and
 * so does the rest of a message once its own frames bring less than that. Block size as for short frames.
 * `airtime_ticks`: theirs, and that of the host's own frames with no more blocks, or 0 for the longest's. */
void session_set_sturdy_frame(cyrinx_session_engine_t *session, uint32_t profile_id, uint32_t blocks,
                              uint64_t airtime_ticks);
/* Whether a message begun from now on goes in sturdy frames from the start: the host does not expect its own
 * ones to arrive. */
void session_prefer_sturdy(cyrinx_session_engine_t *session, bool prefer);
/* The host reports a sound soon after it begins, and holds the channel until it ends: a frame of the peer
 * that follows another at once has been reported `ticks` after that one was read or given up, or none
 * follows. */
void session_set_follows(cyrinx_session_engine_t *session, uint64_t ticks);
/* Such a host heard a whole frame after the peer's last control message, and could read nothing of it. Called
 * just before the input that reports it. */
void session_frame_unread(cyrinx_session_engine_t *session);
/* An outcome of a message of ours arrived at this tick, and nothing is owed to the peer. */
bool session_transfer_settled(const cyrinx_session_engine_t *session);
/* The same whatever is owed, unless a message of the peer's is half received. */
bool session_transfer_judged(const cyrinx_session_engine_t *session);
/* Whether a reliable message from data frames was completed at this very tick. */
bool session_transfer_delivered(const cyrinx_session_engine_t *session);
/* The peer says or shows that it could not read the frame sent last: the next round repeats it without asking
 * first what arrived. */
void session_transfer_broken(cyrinx_session_engine_t *session);
/* Initiator: the turn it lent last got no answer. If a receipt went with it, that is owed again, since
 * silence does not tell whether it arrived. The sender takes a turn lent without one for a sound that was not
 * read. */
void session_transfer_turn_unanswered(cyrinx_session_engine_t *session);
/* A sound was heard and not read: if a message is half received, tell its sender what arrived. Whether that
 * fits beside a change of turn. */
bool session_transfer_unread(cyrinx_session_engine_t *session);
/* The application has a message under way. */
bool session_transfer_queued(const cyrinx_session_engine_t *session);
/* That, or a receipt is owed: the next turn should be a full one. */
bool session_transfer_pending(const cyrinx_session_engine_t *session);
/* The responder's wait for an answer to a frame that has just ended. */
uint64_t session_answer_ticks(const cyrinx_session_engine_t *session);
/* Something was heard on the channel, read or not (channel_heard). */
void session_connection_sound(cyrinx_session_engine_t *session);
/* The message of `airtime` just read came from neither the peer nor us. */
void session_connection_stranger(cyrinx_session_engine_t *session, uint32_t sender, uint32_t airtime);
/* A short text of the peer's, or the last data frame of a longer message, was read. */
void session_connection_message_read(cyrinx_session_engine_t *session);
/* `wire_id` was heard giving a turn to somebody else, so it is connected: ask it
 * no more. The attempt ends at once, or, as it may have accepted a request that is
 * already sent, when that can no longer be answered. The host learns of it again
 * from its next beacon, which it sends once it is free. */
void session_connection_peer_taken(cyrinx_session_engine_t *session, uint32_t wire_id);
/* `airtime` of sound still coming in that cannot be read yet, or 0: a frame was read. */
void session_connection_sensed(cyrinx_session_engine_t *session, uint32_t airtime);
/* What was heard has been read, or is over: plan what waited for that. */
void session_transfer_replan(cyrinx_session_engine_t *session);
/* Send the next part of the planned message, no acknowledgement; false when there is none. */
bool session_transfer_transmit_message(cyrinx_session_engine_t *session, uint64_t budget);
/* Whether the oldest message waiting to be sent may go in a turn nobody lent,
 * and how long it then takes: a short text, or, the first time, a message
 * whose frames all fit in one turn. A round must be left over for a turn the peer lends. */
bool session_transfer_floor_first(const cyrinx_session_engine_t *session, uint64_t *out_airtime);
/* Whether that is one short text, which a short lease has room for. */
bool session_transfer_pending_short(const cyrinx_session_engine_t *session);
void session_transfer_tx_done(cyrinx_session_engine_t *session, int32_t status);
void session_transfer_timer(cyrinx_session_engine_t *session);
/* Overdue reassembly only (applied before a received frame is decoded). */
void session_transfer_expire(cyrinx_session_engine_t *session);
uint64_t session_transfer_deadline(const cyrinx_session_engine_t *session);
/* The connection became terminal (its change is in the pending commit). */
void session_transfer_connection_ended(cyrinx_session_engine_t *session);
/* A local DISCONNECT or STOP was accepted: every nonterminal transfer is
 * cancelled now (inbound ones with `inbound_reason`). */
void session_transfer_cancel_all(cyrinx_session_engine_t *session, uint32_t inbound_reason);
/* Closing: a receipt or refusal is owed, or an acknowledgement is on the air. */
bool session_transfer_receipt_outstanding(const cyrinx_session_engine_t *session);
/* Closing: send a receipt or refusal still owed, if `budget` ticks hold it;
 * true when one was requested. */
bool session_transfer_flush_receipt(cyrinx_session_engine_t *session, uint64_t budget);
/* The run is stopping: unclaimed mailbox entries are discarded and zeroed. */
void session_transfer_run_stopping(cyrinx_session_engine_t *session);
/* A new run: every record, slot and buffer is dropped and zeroed. */
void session_transfer_reset(cyrinx_session_engine_t *session);
void session_transfer_view(const cyrinx_session_engine_t *session, cyrinx_session_snapshot_t *out);

#endif /* CYRINX_SESSION_INTERNAL_H */
