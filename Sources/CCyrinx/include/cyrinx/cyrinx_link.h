/* Cyrinx 3.0 live link (experimental): one context that joins the session
 * engine (cyrinx_session.h), the streaming transmitter (cyrinx_stream_tx.h),
 * the streaming receiver (cyrinx_stream_rx.h) and, for the MFSK bearer, the
 * control receiver (cyrinx_control.h), and executes the engine's effects.
 * docs/LIVE_LINK.md has the full description, the bearer airtimes and what
 * has and has not been shown. An app on a Mac or on Android can use the
 * SoundMessenger library instead (docs/MESSAGING.md), which wraps this.
 *
 * First use. scratch/message_times/message_times.c is a small whole program.
 *   1. cyrinx_link_config_init, then set tx_profile_id, rx_profile_id and
 *      random_seed, which have no default. A Mac sends 12 and a phone 14. Set
 *      second_rx_profile_id too, so that this end hears both.
 *   2. cyrinx_link_create, then cyrinx_link_start. Start only queues a command.
 *   3. From the audio callbacks, all the time: cyrinx_link_push_capture with
 *      what the microphone heard and cyrinx_link_render for the speaker. The
 *      link's clock counts these samples, so without them nothing happens.
 *   4. On one other thread, about every 10 ms: cyrinx_link_service, then
 *      cyrinx_link_poll_event until it returns CYRINX_STATUS_ERR_NOT_FOUND.
 *   5. The link finds another device and connects by itself. After a
 *      CONNECTION event with state ACTIVE, call cyrinx_link_send.
 *   6. A TRANSFER event with state TERMINAL ends each message. When its
 *      outcome is RECEIVED, take the bytes with cyrinx_link_claim. When it is
 *      RECEIPT_CONFIRMED, a receipt said that the other device holds the
 *      message you sent. Receipts can be forged.
 * Both ends must use the same bearer and control_geometry. They do not
 * negotiate them, and the default changed on 2026-12-24.
 *
 * What it does. The engine owns the protocol: the transport lifecycle,
 * discovery, association and role election, half-duplex turns, message
 * segmentation, reassembly and reliable delivery with selective
 * retransmission (docs/SESSION_ENGINE.md, docs/SESSION_MESSAGES.md). The link
 * executes the engine's effects and feeds it what it hears: OPEN_BEARER and
 * CLOSE_BEARER act on the streaming contexts, ARM_TIMER is kept on the link's
 * sample clock, TX_CONTROL and TX_BULK go to the transmitter in the order the
 * engine emitted them (TX_DONE when the last sample was handed to the sink),
 * every decoded control message becomes CONTROL_RECEIVED and every decoded
 * bulk frame BULK_RECEIVED with its per-block CRC results. When the engine
 * reports a peer, the link asks it to CONNECT; each send is the engine's
 * SEND, reliable unless CYRINX_LINK_SEND_BEST_EFFORT is set. The link reads
 * outcomes from the engine's commits, CLAIMs each received message into its
 * own mailbox, and reports them as the events below. It keeps no protocol
 * state of its own beyond that mapping.
 *
 * Clock. Time is the link's sample clock: the larger of the sample frames
 * pushed to push_capture (gaps included) and the samples rendered by render,
 * divided by CYRINX_LINK_SAMPLES_PER_TICK (1 ms at 48 kHz). The link never
 * reads a wall clock. Two links driven with the same samples, calls and seeds
 * produce byte-identical events.
 *
 * Threads. Three roles:
 *   - capture (real-time safe): cyrinx_link_push_capture and
 *     cyrinx_link_declare_gap. One thread at a time. They take out what lies
 *     below 500 Hz (rumble would hide frames from the receivers), copy PCM into
 *     the receivers' rings and advance a counter; no allocation, lock, wait,
 *     logging, FFT, decode or application code.
 *   - render (real-time safe): cyrinx_link_render. One thread at a time. It
 *     copies prepared PCM (or writes silence) and advances a counter, under the
 *     same restrictions.
 *   - worker: every other call, one at a time. They may come from different
 *     threads if each call has returned, and is visible to the next thread,
 *     before the next one begins, as under a mutex or in a Swift actor. The
 *     worker may run concurrently with the two real-time roles.
 * create and destroy are exclusive: no other call may be in progress or
 * follow destroy.
 *
 * Commands and events. cyrinx_link_start, _stop, _send, _send_on and _cancel only
 * enqueue a command on a bounded queue (CYRINX_STATUS_ERR_BUSY when full);
 * cyrinx_link_service applies queued commands in order, so admission happens
 * in the same order as every other input. Every outcome is reported as an
 * event on a bounded queue read with cyrinx_link_poll_event. A complete
 * inbound message is held in a bounded mailbox until cyrinx_link_claim takes
 * it; losing events never loses a mailbox entry.
 *
 * Memory. The link allocates only in create, through the injected allocator
 * when one is given (it is also passed to the session engine and the
 * receiver). The transmitter and the control receiver take no allocator and
 * use the C library's at create. After create the link allocates nothing
 * itself; the transmitter's prepare and the receivers' decode allocate
 * transient memory from the system allocator on the worker, as their headers
 * say.
 *
 * Unauthenticated. Peers, roles, connections and receipts are unauthenticated
 * (docs/CYRINX_3_SEMANTIC_CONTRACT.md 2.2 and 6.4); docs/SESSION_MESSAGES.md
 * lists what an unauthenticated peer can still do.
 */
#ifndef CYRINX_LINK_H
#define CYRINX_LINK_H

#include "cyrinx_base.h"

#ifdef __cplusplus
extern "C" {
#endif

#define CYRINX_LINK_ABI_VERSION 1u

/* ---------------- Declared limits ---------------- */
#define CYRINX_LINK_SAMPLE_RATE 48000u
#define CYRINX_LINK_SAMPLES_PER_TICK 48u     /* one tick is 1 ms at 48 kHz */
#define CYRINX_LINK_MAX_MESSAGE_BYTES 65536u /* ceiling of max_message_bytes */
#define CYRINX_LINK_MAX_OUTBOUND 16u         /* accepted outbound messages not yet terminal */
#define CYRINX_LINK_MAX_MAILBOX 16u          /* received messages not yet claimed */
#define CYRINX_LINK_MAX_COMMANDS 64u         /* queued commands */
#define CYRINX_LINK_MAX_EVENTS 256u          /* queued events */
#define CYRINX_LINK_MAX_PENDING_TX 32u       /* transmissions waiting for the channel */
#define CYRINX_LINK_TX_HISTORY 16u           /* own transmissions remembered for the receive gate */
#define CYRINX_LINK_BLOCK_BYTES 256u         /* block size of the profiles the link uses */

/* ---------------- Bearer mapping ---------------- */
/* The engine's control messages (beacons, association, turns,
 * announcements, acknowledgements) each travel as one frame of the transmit
 * profile: 3.97 s of airtime with desk profile 12, 4.22 s with 14. Received
 * by the bulk receiver. This was the default until 2026-12-24. An end that
 * uses it does not hear the control messages of one that uses MFSK. */
#define CYRINX_LINK_BEARER_FRAME 1u
/* The engine's control messages travel on the control bearer
 * (cyrinx_control.h), in the class the engine names (beacon, 16-byte slot,
 * capability, 64-byte slot, or at COMPACT one of the two text classes): a
 * beacon is 1.13 s at S120_K45, 2.09 s at S240_K165, 3.05 s at S360_K285 and
 * 0.64 s at COMPACT, which is not MFSK but is chosen the same way, by
 * control_geometry. Received by a control receiver. Messages still travel in
 * bulk frames, with one exception: at COMPACT a message of up to 238 bytes
 * goes inside one control frame of 0.81 or 1.15 s, in place of an
 * announcement and a bulk frame (docs/SESSION_MESSAGES.md, "Short texts").
 * Which profile the bulk frames use: see tx_profile_id. */
#define CYRINX_LINK_BEARER_MFSK 2u

/* ---------------- Allocator ---------------- */
/* Called only from create (allocate) and destroy or a failed create
 * (release). NULL selects the C library's malloc and free. */
typedef struct cyrinx_link_allocator {
    void *(*allocate)(void *context, size_t size);
    void (*release)(void *context, void *pointer);
    void *context;
} cyrinx_link_allocator_t;

/* ---------------- Configuration ---------------- */
#define CYRINX_LINK_CONFIG_ABI_VERSION 1u
#define CYRINX_LINK_CONFIG_V1_SIZE 176u

/* Durations are in ticks. cyrinx_link_config_init writes the defaults
 * (docs/LIVE_LINK.md lists them); start from it and change what you need.
 * Create refuses a zero duration, capacity or attempt count, except in the
 * five fields that set the pace: beacon_interval_ticks, beacon_jitter_ticks,
 * connect_timeout_ticks, turn_guard_ticks and responder_holdoff_ticks. There
 * zero, which init writes, means the value that suits the control sound
 * chosen. beacon_jitter_ticks is passed to the engine unchanged, which
 * requires at least a quarter of beacon_interval_ticks. */
typedef struct cyrinx_link_config {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t bearer; /* CYRINX_LINK_BEARER_* */
    /* The registered v2 profile this endpoint sends data with. With the MFSK bearer, and if it listens for
     * profile 14, it also sends some of a message with the shorter 17 or the sturdier 14, to a
     * peer that says it reads them (docs/SESSION_MESSAGES.md, "The short data frame"). */
    uint32_t tx_profile_id;
    uint32_t rx_profile_id;            /* registered v2 profile this endpoint receives; a second one can be
                                        * set in second_rx_profile_id */
    uint32_t channel_count;            /* capture channels: 1, or 2 interleaved (primary first) */
    uint32_t control_geometry;         /* CYRINX_CONTROL_GEOMETRY_* (used only by the MFSK bearer) */
    uint32_t service_id;               /* 16-bit service id carried in beacons */
    uint64_t random_seed;              /* nonzero; distinct per endpoint (engine identity) */
    uint32_t max_message_bytes;        /* 1..CYRINX_LINK_MAX_MESSAGE_BYTES; the engine also refuses a
                                        * message needing more than 1,024 segments or 64 frames */
    uint32_t outbound_capacity;        /* 1..CYRINX_LINK_MAX_OUTBOUND; the engine holds at most 7 */
    uint32_t mailbox_capacity;         /* 1..CYRINX_LINK_MAX_MAILBOX; the engine holds at most 7 */
    uint32_t event_capacity;           /* 1..CYRINX_LINK_MAX_EVENTS */
    uint32_t command_capacity;         /* 1..CYRINX_LINK_MAX_COMMANDS */
    uint32_t connect_attempts;         /* engine establish_attempts: association requests before failing */
    uint64_t beacon_interval_ticks;    /* passed to the engine */
    uint64_t beacon_jitter_ticks;      /* passed to the engine */
    uint64_t peer_expiry_ticks;        /* passed to the engine */
    uint64_t connect_timeout_ticks;    /* engine establish_retry_ticks: spacing of association requests */
    uint64_t establish_timeout_ticks;  /* engine link_timeout_ticks: silence that fails a connection */
    uint64_t receipt_timeout_ticks;    /* unused since the engine carries messages; must be nonzero */
    uint64_t reassembly_timeout_ticks; /* engine reassembly_timeout_ticks: no new block, nor a repeated
                                        * announcement, this long ends an inbound message */
    uint64_t turn_guard_ticks;         /* quiet time after channel activity before any transmission; also
                                        * the engine's lbt_guard_ticks */
    uint64_t
        responder_holdoff_ticks; /* engine idle_poll_ticks: how often the initiator offers an idle turn */
    uint32_t self_gate_margin_samples; /* around own transmissions, each side: unreadable frames are ours */
    uint32_t lead_in_samples;          /* transmitter silence before a frame from idle */
    uint32_t gap_samples;              /* transmitter silence between back-to-back frames */
    uint32_t tail_samples;             /* transmitter silence after every frame */
    const cyrinx_link_allocator_t *allocator;
    /* A second registered v2 profile this endpoint also receives, or 0 for
     * none; it must differ from rx_profile_id. Occupies part of what was the
     * zero reserved0, so a caller built before it existed selects none. Each
     * frame is counted and delivered once, whichever profile it uses
     * (docs/LIVE_LINK.md, "Listening for two profiles"). */
    CYRINX_ALIGN8 uint32_t second_rx_profile_id;
    uint32_t reserved0; /* must be zero */
    uint64_t reserved1; /* must be zero */
} cyrinx_link_config_t;

/* Write the defaults (docs/LIVE_LINK.md), including the ABI prefix. Bearer
 * MFSK with the COMPACT control frame, which also turns short texts on;
 * profiles 0 (tx_profile_id and rx_profile_id must be set), mono,
 * random_seed 0 (must be set). Both ends need the same bearer and geometry. */
CYRINX_API void cyrinx_link_config_init(cyrinx_link_config_t *config);

/* ---------------- Events ---------------- */
#define CYRINX_LINK_EVENT_LIFECYCLE                                                                          \
    1u /* state: cyrinx_session_lifecycle_t; reason: cyrinx_session_reason_t */
#define CYRINX_LINK_EVENT_PEER_FOUND 2u       /* peer, peer_wire_id; value: nonce */
#define CYRINX_LINK_EVENT_PEER_LOST 3u        /* peer, peer_wire_id; reason: cyrinx_session_reason_t */
#define CYRINX_LINK_EVENT_CONNECTION 4u       /* connection, state, role, reason, peer_wire_id */
#define CYRINX_LINK_EVENT_TRANSFER 5u         /* transfer, direction, state, outcome, reason, evidence */
#define CYRINX_LINK_EVENT_COMMAND_REJECTED 6u /* command, status, reason */
#define CYRINX_LINK_EVENT_EVENTS_LOST 7u      /* value: events dropped since the previous report */

#define CYRINX_LINK_CONNECTION_ESTABLISHING 1u
#define CYRINX_LINK_CONNECTION_ACTIVE 2u
#define CYRINX_LINK_CONNECTION_CLOSED 3u
#define CYRINX_LINK_CONNECTION_FAILED 4u

#define CYRINX_LINK_ROLE_NONE 0u
#define CYRINX_LINK_ROLE_INITIATOR 1u /* the engine's initiator: holds the turn first */
/* The engine's responder: transmits inside granted turns, and with the COMPACT control frame also without
 * one on a quiet channel (docs/SESSION_ENGINE.md, "Speaking up"). */
#define CYRINX_LINK_ROLE_RESPONDER 2u

#define CYRINX_LINK_DIRECTION_OUTBOUND 1u
#define CYRINX_LINK_DIRECTION_INBOUND 2u

/* Transfer states (contract section 6). */
#define CYRINX_LINK_TRANSFER_ACCEPTED 1u
#define CYRINX_LINK_TRANSFER_RENDERING 2u /* scheduled; both positions are 0 until a frame starts */
#define CYRINX_LINK_TRANSFER_RENDERED 3u  /* sample_first..sample_end: every frame and tail */
#define CYRINX_LINK_TRANSFER_AWAITING_RECEIPT 4u
#define CYRINX_LINK_TRANSFER_RECEIVING 5u /* inbound: first valid block admitted */
#define CYRINX_LINK_TRANSFER_TERMINAL 6u

/* Terminal outcomes. */
#define CYRINX_LINK_OUTCOME_NONE 0u
#define CYRINX_LINK_OUTCOME_BEST_EFFORT_COMPLETE 1u /* outbound, best effort: every sample rendered */
#define CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED                                                                \
    2u                                  /* outbound: the peer's receipt says its mailbox holds all of it     \
                                         */
#define CYRINX_LINK_OUTCOME_RECEIVED 3u /* inbound: complete, CRC-valid, in the mailbox */
#define CYRINX_LINK_OUTCOME_PARTIAL 4u  /* some segments arrived (fragments_valid of fragments_total) */
#define CYRINX_LINK_OUTCOME_FAILED 5u
#define CYRINX_LINK_OUTCOME_CANCELLED 6u
#define CYRINX_LINK_OUTCOME_UNCONFIRMED                                                                      \
    7u /* outbound, reliable: sent in full, no receipt and no proof of loss before it ended                  \
        */

/* Reasons for a terminal outcome, a rejection or a connection end. */
#define CYRINX_LINK_REASON_NONE 0u
#define CYRINX_LINK_REASON_TIMEOUT 1u           /* association, link silence or reassembly timeout */
#define CYRINX_LINK_REASON_NOT_CONNECTED 2u     /* no active connection, or the one asked for has ended */
#define CYRINX_LINK_REASON_REMOTE_INCOMPLETE 3u /* not produced since the engine carries messages */
#define CYRINX_LINK_REASON_REMOTE_REFUSED 4u    /* its mailbox was full, or it gave up on it */
#define CYRINX_LINK_REASON_STOPPED 5u           /* the transport stopped */
#define CYRINX_LINK_REASON_TRANSPORT_FAILED 6u  /* the transport failed */
#define CYRINX_LINK_REASON_CANCEL_BEFORE_RENDER 7u
#define CYRINX_LINK_REASON_CANCEL_DURING_RENDER 8u
#define CYRINX_LINK_REASON_CANCEL_AFTER_RENDER 9u
#define CYRINX_LINK_REASON_SUPERSEDED 10u       /* inbound: the peer started another message */
#define CYRINX_LINK_REASON_MAILBOX_FULL 11u     /* inbound: complete but no mailbox slot */
#define CYRINX_LINK_REASON_INTEGRITY 12u        /* inbound: every segment held, message digest wrong */
#define CYRINX_LINK_REASON_TOO_LARGE 13u        /* send: empty, or larger than the engine accepts */
#define CYRINX_LINK_REASON_QUEUE_FULL 14u       /* send: outbound_capacity reached */
#define CYRINX_LINK_REASON_UNKNOWN_TRANSFER 15u /* cancel: no such outbound transfer */
#define CYRINX_LINK_REASON_ALREADY_TERMINAL 16u /* cancel: the transfer had already ended */
#define CYRINX_LINK_REASON_LIFECYCLE 17u        /* the engine refused the command; status says why */
#define CYRINX_LINK_REASON_RENDER_FAILED 18u    /* the transmitter could not render a frame */
#define CYRINX_LINK_REASON_RETRIES_EXHAUSTED                                                                 \
    19u /* reliable: the engine's round limit passed without a receipt */
#define CYRINX_LINK_REASON_CONNECTION_ENDED 20u /* the connection ended before the transfer did */
#define CYRINX_LINK_REASON_BLOCK_CONFLICT 21u   /* inbound: a held block arrived again with other bytes */
#define CYRINX_LINK_REASON_REMOTE_CLOSE 22u     /* the peer closed the connection */
#define CYRINX_LINK_REASON_ENGINE 23u           /* another session-engine reason; see docs/LIVE_LINK.md */

/* Send flags. */
#define CYRINX_LINK_SEND_BEST_EFFORT 1u /* complete at the last rendered sample; no receipt requested */

#define CYRINX_LINK_EVENT_V1_SIZE 168u

typedef struct cyrinx_link_event {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t kind;      /* CYRINX_LINK_EVENT_* */
    int32_t status;     /* COMMAND_REJECTED: the cause; otherwise CYRINX_STATUS_OK */
    uint32_t state;     /* kind-specific state */
    uint32_t reason;    /* CYRINX_LINK_REASON_* (or a session reason for LIFECYCLE, PEER_LOST) */
    uint32_t outcome;   /* TRANSFER at TERMINAL: CYRINX_LINK_OUTCOME_* */
    uint32_t direction; /* TRANSFER: CYRINX_LINK_DIRECTION_* */
    uint32_t role;      /* CONNECTION: CYRINX_LINK_ROLE_* */
    uint32_t peer_wire_id;
    uint32_t local_wire_id;
    uint32_t fragments_total; /* TRANSFER: the engine's segments of the message (0 when unknown) */
    uint32_t fragments_valid; /* TRANSFER: segments done: outbound sent (acknowledged when reliable),
                               * inbound held */
    uint32_t fragment_mask;   /* TRANSFER: all ones (up to 32 segments) when every segment is done,
                               * otherwise 0: the engine does not publish which ones */
    uint64_t sequence;        /* 1, 2, ... in queue order */
    uint64_t tick;            /* link tick when the event was made */
    uint64_t command;         /* the command the event answers, 0 when none */
    uint64_t transfer;        /* link-wide transfer id, never reused; 0 when none */
    uint64_t connection;      /* link-wide connection id, never reused; 0 when none */
    uint64_t peer;            /* the engine's peer handle, 0 when none */
    uint64_t bytes;           /* TRANSFER: message length when known */
    uint64_t sample_first;    /* TRANSFER: first rendered sample (link render clock) */
    uint64_t sample_end;      /* TRANSFER: one past the last rendered sample */
    uint64_t value;           /* kind-specific: TRANSFER: the engine's message id; CONNECTION: the
                               * engine's cyrinx_session_reason_t; COMMAND_REJECTED: the engine's
                               * reason when it refused */
    uint8_t sha256[32];       /* TRANSFER: SHA-256 of the message when the link has all of it */
} cyrinx_link_event_t;

/* ---------------- Snapshot ---------------- */
#define CYRINX_LINK_SNAPSHOT_V1_SIZE 176u

typedef struct cyrinx_link_snapshot {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t lifecycle;        /* cyrinx_session_lifecycle_t */
    uint32_t connection_state; /* CYRINX_LINK_CONNECTION_*, 0 when there is no connection */
    uint32_t role;
    uint32_t local_wire_id;
    uint32_t peer_wire_id;
    uint32_t mailbox_count;
    uint64_t tick;
    uint64_t captured_samples; /* sample frames pushed or declared missing */
    uint64_t rendered_samples;
    uint64_t frames_received;    /* bulk frames found, each once whatever the number of receive profiles */
    uint64_t control_received;   /* control messages the control receiver delivered */
    uint64_t self_frames_gated;  /* own frames dropped: known by their bytes, or place if unreadable */
    uint64_t self_frames_by_id;  /* own frames that passed the gate and were dropped by sender id */
    uint64_t frames_unparsed;    /* frames with no valid header, or of a foreign format */
    uint64_t fragments_damaged;  /* bulk frames with at least one block that failed its CRC */
    uint64_t frames_ignored;     /* well-formed frames not for this link's connection */
    uint64_t events_dropped;     /* events lost to a full event queue */
    uint64_t receiver_overflows; /* capture pushes the receivers could not store in full */
    uint64_t transmissions;      /* frames or control messages handed to the transmitter */
    uint64_t engine_control_rejected; /* from the engine snapshot */
    uint64_t carrier_deferrals;       /* transmissions held because a frame was being received */
    uint64_t render_underruns;        /* transmitter underrun samples */
    uint64_t transfers_started;       /* outbound and inbound transfers created */
    /* How clearly the peer's last control sounds came (up to four, with the compact control sound): the least
     * and the greatest effective_snr_db, in hundredths. A link that can choose between two long data sounds
     * goes by these. Both 0 before the first, and kept after the connection ends. */
    int32_t heard_least_cdb;
    int32_t heard_most_cdb;
} cyrinx_link_snapshot_t;

/* ---------------- Entry points ---------------- */
typedef struct cyrinx_link cyrinx_link_t;

/* Validate the configuration, look up the profiles in the whole registry
 * (cyrinx_profile_v2_get_by_id_all), and create every context. Errors:
 * INVALID_ARGUMENT (bad configuration), NOT_FOUND (unknown profile or
 * geometry), UNSUPPORTED (a profile not at 48 kHz, or whose payload is not
 * 1 to 64 blocks of CYRINX_LINK_BLOCK_BYTES), INTERNAL (allocation failure).
 * *out_link is written only on success. */
CYRINX_API cyrinx_abi_status_t cyrinx_link_create(const cyrinx_link_config_t *config,
                                                  cyrinx_link_t **out_link);

/* Release everything. NULL is a no-op. No other call may be in progress. */
CYRINX_API void cyrinx_link_destroy(cyrinx_link_t *link);

/* Capture role, real-time safe. `frames` sample frames of interleaved PCM
 * (channel_count floats each). Returns OK, CYRINX_STATUS_ERR_BUSY when a
 * receiver dropped samples (recorded by it as overflow gaps with exact
 * ranges), or INVALID_ARGUMENT for a NULL link or NULL samples with nonzero
 * frames, or a count that would carry the capture clock past 2^62. */
CYRINX_API cyrinx_abi_status_t cyrinx_link_push_capture(cyrinx_link_t *link, const float *interleaved,
                                                        size_t frames);

/* Capture role, real-time safe. Declare missing_frames lost before the next
 * pushed sample (zero: a break in continuity). Same errors as push_capture. */
CYRINX_API cyrinx_abi_status_t cyrinx_link_declare_gap(cyrinx_link_t *link, uint64_t missing_frames);

/* Render role, real-time safe. Write exactly sample_count mono samples.
 * INVALID_ARGUMENT for a NULL link, or NULL out with a nonzero count, or a
 * count that would carry the render clock past 2^62 (nothing written). */
CYRINX_API cyrinx_abi_status_t cyrinx_link_render(cyrinx_link_t *link, float *out, size_t sample_count);

/* Worker. Enqueue a command; on success *out_command (when non-NULL) receives
 * its id. A rejection and a lifecycle change carry the id of the command that
 * caused them; a send's transfer events carry the send's id. A successful
 * cancel is seen on the transfer it ends (the terminal event names the
 * transfer and the send's id, not the cancel's). CYRINX_STATUS_ERR_BUSY when
 * the command queue is full; INVALID_ARGUMENT for NULL link or payload with a
 * nonzero length, a payload over max_message_bytes, or unknown flags.
 *
 * Messages in the mailbox can still be claimed after a stop. Claim what is
 * there before you call cyrinx_link_stop: a message for which the mailbox had
 * no room is moved into it as the stop is carried out, and is lost if there is
 * still none, even when its sender has been told that it was delivered. */
CYRINX_API cyrinx_abi_status_t cyrinx_link_start(cyrinx_link_t *link, uint64_t *out_command);
CYRINX_API cyrinx_abi_status_t cyrinx_link_stop(cyrinx_link_t *link, uint64_t *out_command);
CYRINX_API cyrinx_abi_status_t cyrinx_link_send(cyrinx_link_t *link, const uint8_t *payload, size_t length,
                                                uint32_t flags, uint64_t *out_command);
/* cyrinx_link_send, but only on `connection` (cyrinx_link_event_t.connection of
 * the CONNECTION event that reported it active). Connections change inside
 * service, so whether that one is still the active one is decided when service
 * applies the command: the send is rejected (ERR_STATE, NOT_CONNECTED) when it
 * has ended, also when another connection has taken its place, so this link
 * never moves a message to a replacement. Connection ids belong to one link
 * object: another object's id means nothing here. This does not prove who
 * receives the sound: anyone can hear it, and frames name their connection only
 * by an unauthenticated 24-bit number. Also INVALID_ARGUMENT for connection 0. */
CYRINX_API cyrinx_abi_status_t cyrinx_link_send_on(cyrinx_link_t *link, uint64_t connection,
                                                   const uint8_t *payload, size_t length, uint32_t flags,
                                                   uint64_t *out_command);
CYRINX_API cyrinx_abi_status_t cyrinx_link_cancel(cyrinx_link_t *link, uint64_t transfer,
                                                  uint64_t *out_command);
/* Close the current connection through the engine's DISCONNECT: this end's
 * open transfers end cancelled, the connection goes closing and then closed
 * once the engine has told the peer (or after one turn lease). The link then
 * stops asking for new connections until the next start; the engine still
 * answers a peer that asks. Rejected (NOT_CONNECTED) with no live connection;
 * a rejected disconnect changes nothing. */
CYRINX_API cyrinx_abi_status_t cyrinx_link_disconnect(cyrinx_link_t *link, uint64_t *out_command);

/* Worker. Do everything that is due: apply queued commands, execute the
 * engine's effects, process the receivers and turn what they decoded into
 * inputs, run the timers, and hand transmissions to the transmitter. The work
 * of one call is bounded by the configured capacities. Returns OK, or the
 * first failure a context reported during the call (for example
 * CYRINX_STATUS_ERR_INTERNAL when the transmitter could not prepare a frame);
 * the rest of the call still ran, and the call may be repeated. */
CYRINX_API cyrinx_abi_status_t cyrinx_link_service(cyrinx_link_t *link);

/* Worker. Read the oldest event (struct_size and abi_version preset by the
 * caller). CYRINX_STATUS_ERR_NOT_FOUND when there is none. */
CYRINX_API cyrinx_abi_status_t cyrinx_link_poll_event(cyrinx_link_t *link, cyrinx_link_event_t *out_event);

/* Worker. Take a received message out of the mailbox: copies it to out and
 * frees its slot. NOT_FOUND for a transfer that is not in the mailbox (never
 * received, or already claimed), BUFFER_TOO_SMALL (the entry stays; *out_length
 * receives the size) when capacity is short. */
CYRINX_API cyrinx_abi_status_t cyrinx_link_claim(cyrinx_link_t *link, uint64_t transfer, uint8_t *out,
                                                 size_t capacity, size_t *out_length);

/* Worker. The oldest message in the mailbox: its transfer id and length.
 * NOT_FOUND when the mailbox is empty. This finds a message whose events were
 * lost to a full event queue, so it can still be claimed. Read-only. */
CYRINX_API cyrinx_abi_status_t cyrinx_link_mailbox_peek(const cyrinx_link_t *link, uint64_t *out_transfer,
                                                        size_t *out_length);

#define CYRINX_LINK_MAILBOX_ENTRY_V1_SIZE 80u

/* A received message waiting to be claimed. The connection and peer are the
 * ones this link recorded when it arrived, which may have ended or been
 * replaced since. */
typedef struct cyrinx_link_mailbox_entry {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t peer_wire_id; /* unauthenticated: what the sender calls itself */
    uint32_t reserved0;
    uint64_t transfer;
    uint64_t connection;
    uint64_t peer;
    uint64_t length;
    uint8_t sha256[32];
} cyrinx_link_mailbox_entry_t;

/* Worker. cyrinx_link_mailbox_peek with the connection and peer the message
 * came from (struct_size and abi_version preset by the caller), so that a
 * program does not have to have read its events to know. NOT_FOUND when the
 * mailbox is empty. Read-only. */
CYRINX_API cyrinx_abi_status_t cyrinx_link_mailbox_peek_entry(const cyrinx_link_t *link,
                                                              cyrinx_link_mailbox_entry_t *out_entry);

/* Test hook, worker. When set, called for every bulk frame the link is about
 * to hand to the engine, after decode: payload holds blocks * block_bytes
 * bytes and validity one byte per block (nonzero: the block's CRC passed).
 * The hook may change both, to model a block the decoder rejected. NULL
 * clears it. Not for production use: it exists so tests can inject block
 * loss after the real decoder. */
typedef void (*cyrinx_link_rx_filter_t)(void *context, uint8_t *payload, uint8_t *validity, uint32_t blocks,
                                        uint32_t block_bytes);
CYRINX_API cyrinx_abi_status_t cyrinx_link_set_rx_filter(cyrinx_link_t *link, cyrinx_link_rx_filter_t filter,
                                                         void *context);

/* Worker. Write the counters (struct_size and abi_version preset). */
CYRINX_API cyrinx_abi_status_t cyrinx_link_snapshot(const cyrinx_link_t *link,
                                                    cyrinx_link_snapshot_t *out_snapshot);

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_LINK_H */
