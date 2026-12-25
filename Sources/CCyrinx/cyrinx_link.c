/* Cyrinx 3.0 live link. See cyrinx/cyrinx_link.h and docs/LIVE_LINK.md.
 *
 * Layout of this file:
 *   1. wire formats of the link's own messages (frame envelope, control
 *      messages, data fragments);
 *   2. the context, its bounded queues and the real-time entry points;
 *   3. the engine executor: steps, effects, the observation cursor;
 *   4. the stand-in for role election, association and transfers;
 *   5. the transmit scheduler and the receive path;
 *   6. service and the public worker calls.
 *
 * Index arithmetic. Every sample position is below CYRINX_LINK_MAX_POSITION
 * (2^62): the real-time entry points refuse a call that would pass it, so a
 * position plus a frame, a margin or a tick conversion cannot wrap. Tick
 * deadlines are formed with add_ticks, which saturates.
 */
#include "cyrinx/cyrinx_link.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include "cyrinx/cyrinx_batch.h"
#include "cyrinx/cyrinx_bulk.h"
#include "cyrinx/cyrinx_control.h"
#include "cyrinx/cyrinx_profiles.h"
#include "cyrinx/cyrinx_session.h"
#include "cyrinx/cyrinx_stream_rx.h"
#include "cyrinx_control_rx_internal.h"
#include "cyrinx_session_internal.h"
#include "cyrinx_session_wire.h"
#include "cyrinx_stream_rx_internal.h"
#include "cyrinx_stream_tx_internal.h"

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "64-bit atomics must be lock-free");
_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "32-bit atomics must be lock-free");
_Static_assert(sizeof(cyrinx_link_config_t) == CYRINX_LINK_CONFIG_V1_SIZE, "link config v1 size");
_Static_assert(offsetof(cyrinx_link_config_t, random_seed) == 32, "link config v1 layout");
_Static_assert(offsetof(cyrinx_link_config_t, beacon_interval_ticks) == 64, "link config v1 layout");
_Static_assert(offsetof(cyrinx_link_config_t, self_gate_margin_samples) == 136, "link config v1 layout");
_Static_assert(offsetof(cyrinx_link_config_t, allocator) == 152, "link config v1 layout");
_Static_assert(offsetof(cyrinx_link_config_t, second_rx_profile_id) == 160, "link config v1 layout");
_Static_assert(offsetof(cyrinx_link_config_t, reserved1) == 168, "link config v1 layout");
_Static_assert(sizeof(cyrinx_link_event_t) == CYRINX_LINK_EVENT_V1_SIZE, "link event v1 size");
_Static_assert(offsetof(cyrinx_link_event_t, sequence) == 56, "link event v1 layout");
_Static_assert(offsetof(cyrinx_link_event_t, sha256) == 136, "link event v1 layout");
_Static_assert(sizeof(cyrinx_link_mailbox_entry_t) == CYRINX_LINK_MAILBOX_ENTRY_V1_SIZE,
               "link mailbox entry v1 size");
_Static_assert(offsetof(cyrinx_link_mailbox_entry_t, transfer) == 16, "link mailbox entry v1 layout");
_Static_assert(offsetof(cyrinx_link_mailbox_entry_t, sha256) == 48, "link mailbox entry v1 layout");
_Static_assert(sizeof(cyrinx_link_snapshot_t) == CYRINX_LINK_SNAPSHOT_V1_SIZE, "link snapshot v1 size");
_Static_assert(offsetof(cyrinx_link_snapshot_t, tick) == 32, "link snapshot v1 layout");

#define MAX_POSITION (1ull << 62)
#define NO_END UINT64_MAX

/* Defaults (docs/LIVE_LINK.md). */
#define DEFAULT_MAX_MESSAGE_BYTES 4096u
#define DEFAULT_OUTBOUND 4u
#define DEFAULT_MAILBOX 4u
#define DEFAULT_EVENTS 64u
#define DEFAULT_COMMANDS 16u
#define DEFAULT_CONNECT_ATTEMPTS 8u
/* The pace of the compact control sound, chosen in simulation (docs/LIVE_LINK.md). */
#define COMPACT_BEACON_INTERVAL 2000u
#define COMPACT_BEACON_JITTER 6000u
#define COMPACT_CONNECT_TIMEOUT 4000u
#define COMPACT_TURN_GUARD 150u
#define COMPACT_RESPONDER_HOLDOFF 20000u /* only a check that the peer is there: it speaks up by itself */
#define DEFAULT_BEACON_INTERVAL 10000u
#define DEFAULT_BEACON_JITTER 10000u
#define DEFAULT_PEER_EXPIRY 90000u
#define DEFAULT_CONNECT_TIMEOUT 16000u
#define DEFAULT_ESTABLISH_TIMEOUT 150000u
#define DEFAULT_RECEIPT_TIMEOUT 20000u
#define DEFAULT_REASSEMBLY_TIMEOUT 60000u
#define DEFAULT_TURN_GUARD 500u
/* Captured audio that waits while the worker is busy: a hard frame can take a slow phone seconds to
 * decode, all within one service call. As much as the engine allows for between a frame's end and its
 * delivery: a turn offered longer ago than that may have been taken back, so older sound is better lost. */
#define INGRESS_SAMPLES (ENGINE_TURN_LATENCY / 1000u * CYRINX_LINK_SAMPLE_RATE)
#define DEFAULT_RESPONDER_HOLDOFF 8000u
#define DEFAULT_SELF_GATE_MARGIN 9600u
#define DEFAULT_LEAD_IN 4800u
#define DEFAULT_GAP 2400u
#define DEFAULT_TAIL 2400u
#define MAX_DURATION_TICKS (1ull << 40)

/* Engine settings the link fixes (docs/LIVE_LINK.md). */
#define ENGINE_MAX_CAPACITY 7u    /* outbound_capacity + mailbox_capacity must be at most 14 */
#define ENGINE_FRAMES_PER_TURN 4u /* bulk frames per turn, so per acknowledgement */
#define ENGINE_MAX_ROUNDS 16u     /* reliable: turns spent on one message */
/* When a data frame follows another, its chirp is found within this time of the other's end: the silence
 * between the two, the chirp, and the receiver's search and service interval. */
#define FOLLOWS_TICKS 750u
#define ENGINE_TURN_LATENCY 3000u /* frame end to delivery, including decode and service delay */
#define AIRTIME_MARGIN_TICKS 250u /* added to every computed airtime bound */
#define MAX_TURN_LEASE (255u * 256u)

/* Transmitter sizing: the engine requests one transmission at a time. */
#define TX_QUEUE_MESSAGES 8u
#define TX_PREPARED_SLOTS 2u
#define MAX_RX_LOOPS 64u
#define HEARD_CONTROL 8u    /* recent control frames remembered */
#define CONTROL_REPORTS 16u /* control events taken from the receiver at a time */
/* A control frame may be timed by a later path than the bulk frame that follows it: at most the control
 * receiver's refinement window. */
#define CONTROL_TIMING_SLACK 2400u
#define DEFAULT_SILENCE 7200u /* the default tail and lead-in together */
/* Longest the control receiver takes to report a frame after its last sample: one correlation block,
 * the refinement window and the service interval. */
#define CONTROL_REPORT_DELAY 24000u
/* Samples the channel is held at a time while it is not known yet whether a chirp is only an echo: until it
 * is located, at most two chirp lengths (0.26 s). */
#define UNSURE_STEP 2400u
/* The latest a device may play what it was handed and still have its own sound told from a peer's by
 * carrier sense: half a second. */
#define MAX_PLAYOUT_DELAY 24000u
/* A located chirp from 20 ms before the place of our own data frame to this long after it is that frame's, or
 * its echo's. A peer's that began there would lie under our own for nearly all its length. */
#define OWN_DATA_SPAN 9600u
/* How long after our own control frame a bulk chirp may still come from it: half a second. Between two phones
 * echoes of a frame were found up to 189 ms after its end. A peer can begin so soon too, so what follows the
 * chirp is looked at (follows_own_control). */
#define OWN_RINGING 24000u
/* How far from where it is expected a chirp may start and still be our own: what a receiver's first
 * estimate of the start can be off by, and 20 ms for a delay that has changed since it was measured. */
#define OWN_SOUND_SLACK (CYRINX_STREAM_RX_PEAK_SEARCH_LAGS + 960u)
/* How far clocks_apart may be off, 100 ms: half the default margin of the gate for our own sound. */
#define CLOCKS_SLACK 4800
#define MAX_PENDING_INPUTS 8u
#define MAX_BULK_RX 2u
/* A link that listens for STURDY_PROFILE also listens for SHORT_PROFILE, the same signal a third as long,
 * and sends the last few blocks of a message in it to a peer that does too. */
#define STURDY_PROFILE 14u
#define SHORT_PROFILE 17u
/* It listens for this one as well, in which STURDY_PROFILE's band carries four times as much, and sends in it
 * to such a peer, if STURDY_PROFILE is its own, what does not fit in one of those. */
#define FAST_PROFILE 16u
/* It does so only while it hears the peer's control frames this clearly, and the last FAST_HEARD of them
 * about equally so: when one of the devices moves, the measurement moves too, and the sound that breaks first
 * is this one. In 22 simulated rooms, 68 of the 77 sounds these limits allow arrived with most of their
 * blocks, and 17 of the 54 others. With 15 and 0.6 dB it was 49 of 52, but a phone lying still in a garage,
 * which heard the other at 14.5 to 15.2 dB, seldom sent one, though every one it sent since arrived whole. */
#define FAST_FROM_DB 14.0
#define FAST_STEADY_DB 1.5
#define FAST_HEARD 4u
#define FAST_HEARD_MIN 2u
/* A link whose own frames are of another, denser profile than STURDY_PROFILE begins a message in that one
 * when it hears the peer less clearly than OWN_FROM_DB; equally clear frames (OWN_STEADY_DB) may be as weak
 * as OWN_STEADY_FROM_DB. A frame that breaks costs about as much time as the sturdy ones take longer, so
 * this asks for even odds only. */
#define OWN_FROM_DB 14.0
#define OWN_STEADY_FROM_DB 10.0
#define OWN_STEADY_DB 0.6
#define READ_HISTORY 8u
#define PAIR_HISTORY_MARGIN 24576u /* above the receiver's own minimum and slack beside the frame */
#define MAX_XFERS (CYRINX_SESSION_MAX_TRANSFERS + 4u)

/* ======================================================================
 * 1. Wire format of the frame bearer's control envelope (big-endian)
 * ====================================================================== */

/* On the frame bearer an engine control message travels as the first bytes of
 * a bulk frame's payload:
 *   0  0xC7
 *   1  kind: 1 engine control
 *   2  body length, u16 (at most CYRINX_SESSION_CONTROL_MAX)
 *   4  body
 *   4+len  CRC-32 (zlib) of bytes 0..4+len
 * A frame whose first byte is not 0xC7 is an engine bulk frame: every block
 * of one starts with the engine's data-block header, whose first byte is
 * 0x29 or 0x2A (docs/SESSION_MESSAGES.md), so the two cannot be confused. */
#define ENVELOPE_MAGIC 0xC7u
#define KIND_ENGINE 1u
#define BLOCK_BYTES CYRINX_LINK_BLOCK_BYTES

static void put16(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)v;
}
static void put32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}
static uint32_t get16(const uint8_t *p) {
    return ((uint32_t)p[0] << 8) | p[1];
}
static uint32_t get32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

/* ======================================================================
 * 2. Context
 * ====================================================================== */

enum { CMD_START = 1, CMD_STOP = 2, CMD_SEND = 3, CMD_CANCEL = 4, CMD_DISCONNECT = 5 };

typedef struct command {
    uint32_t kind;
    uint32_t flags;
    uint64_t id;
    uint64_t arg;
    uint32_t length;
    uint8_t *payload; /* max_message_bytes of storage, owned by the slot */
} command_t;

enum { TX_ENGINE = 1, TX_BULK = 2 };

/* A control effect whose bytes the engine keeps until they are read. */
static bool text_class(uint32_t control_class) {
    return control_class == CYRINX_CONTROL_CLASS_TEXT || control_class == CYRINX_CONTROL_CLASS_LONG_TEXT;
}

/* One effect waiting for the channel, in the order the engine emitted it. */
typedef struct pending_tx {
    uint32_t kind;
    uint32_t length;
    uint32_t control_class;
    uint32_t profile_id; /* TX_BULK */
    uint64_t epoch;
    uint64_t token;
    uint64_t connection;                       /* engine connection it was composed under, 0 for none */
    uint64_t start_by;                         /* last tick it may start, 0 for any (the responder's lease) */
    bool obsolete;                             /* that connection has ended: never play it */
    uint8_t bytes[CYRINX_SESSION_CONTROL_MAX]; /* TX_ENGINE; a bulk frame is read when it is sent */
} pending_tx_t;

typedef struct inflight {
    uint64_t handle; /* stream_tx message, 0 when the entry is free */
    uint32_t kind;
    uint32_t content; /* see interval_t */
    uint64_t epoch;
    uint64_t token;
    uint64_t transfer; /* TX_BULK: the link transfer whose segments it carries, 0 when that ended */
} inflight_t;

/* The link's view of one engine transfer record: what it needs to report the
 * engine's commits as link events. */
typedef struct xfer {
    uint32_t used;
    uint32_t direction;
    uint32_t state; /* last state reported */
    uint32_t outcome;
    uint32_t reason;
    uint32_t flags; /* CYRINX_LINK_SEND_* */
    uint32_t message_id;
    uint32_t segments_total;
    uint32_t segments_done;
    uint32_t claim_pending; /* inbound: received, waiting for a link mailbox slot */
    uint32_t has_sha;
    uint32_t reserved;
    uint64_t id; /* link transfer id */
    uint64_t engine_id;
    uint64_t command;
    uint64_t bytes;
    uint64_t sample_first;
    uint64_t sample_end;
    uint64_t connection; /* the connection it belongs to, which may have been replaced since */
    uint64_t peer;
    uint32_t peer_wire;
    uint32_t on_air; /* one of its frames is playing: sample_end is still behind it */
    uint8_t sha[32];
} xfer_t;

typedef struct mailbox {
    uint32_t used;
    uint32_t length;
    uint32_t peer_wire;
    uint32_t reserved;
    uint64_t transfer;
    uint64_t connection; /* the one it arrived on */
    uint64_t peer;
    uint8_t sha[32];
    uint8_t *data;
} mailbox_t;

typedef struct interval {
    uint64_t first;
    uint64_t end;   /* NO_END while open */
    uint64_t sound; /* own transmissions: where the chirp was handed out, NO_END if only silence was */
    uint32_t used;
    uint32_t content; /* own transmissions: content_of its control message or its frame's first block */
    uint32_t bulk;    /* own transmissions: a data frame, not a control one */
    uint32_t reserved;
} interval_t;

typedef struct connection {
    uint32_t state; /* CYRINX_LINK_CONNECTION_*, 0 when none */
    uint32_t role;
    uint32_t peer_wire;
    uint32_t reserved;
    uint64_t id;        /* link connection id */
    uint64_t engine_id; /* the engine's connection id */
    uint64_t peer_handle;
} connection_t;

/* The SEND being applied, bound to the transfer record its commit creates. */
typedef struct pending_send {
    uint32_t active;
    uint32_t flags;
    uint64_t command;
    uint8_t sha[32];
} pending_send_t;

/* One bulk receiver: the profile it decodes and that profile's sizes. */
typedef struct bulk_rx {
    cyrinx_link_t *link; /* the owner, for the receiver's callback */
    cyrinx_stream_rx_t *rx;
    cyrinx_combine_store *failed; /* blocks it could not read, to add up with their next copies */
    uint64_t frame_samples;
    uint64_t least_samples; /* the shortest frame it reads, SHORT_PROFILE included */
    uint32_t profile_id;
    uint32_t payload_cap;
    uint32_t blocks;
    uint32_t index;     /* its place in link->bulk */
    uint64_t cut_start; /* the last bulk frame that a gap cut off: its chirp */
    uint64_t cut_end;   /* and where it ends, 0 for none */
} bulk_rx_t;

/* Two receive profiles: a frame one receiver found and could not read a block
 * of, until the other receiver has had its turn at the same chirp. */
typedef struct unread {
    cyrinx_stream_rx_event_t event;
    bool waiting;
    bool control; /* it was a control frame, as far as the control receiver then knew */
} unread_t;

/* Two receive profiles: a frame already handled, and by which receiver. */
typedef struct frame_span {
    uint64_t start;
    uint64_t end; /* 0 when the entry is free */
    uint32_t receiver;
    bool read; /* a block of it was valid */
} frame_span_t;

/* What carrier sense has found. SHORT: a chirp that may still prove to be a control frame. LONG: a bulk
 * frame, as far as anyone can tell. */
enum { CARRIER_NONE = 0, CARRIER_SHORT = 1, CARRIER_LONG = 2 };

enum { CTL_IDLE = 0, CTL_ARMED = 1, CTL_DONE = 2 };

/* One capture channel's high-pass filter (without_rumble): what it carries from sample to sample. */
typedef struct highpass {
    double z1;
    double z2;
} highpass_t;

struct cyrinx_link {
    cyrinx_link_config_t cfg;
    cyrinx_link_allocator_t alloc;
    int has_alloc;
    cyrinx_session_allocator_t session_alloc;
    cyrinx_stream_rx_allocator_t rx_alloc;

    cyrinx_profile_v2_t tx_profile;
    cyrinx_profile_v2_t short_profile;  /* SHORT_PROFILE, when short_payload is not 0 */
    uint32_t short_payload;             /* its frame's bytes; 0: not used by this link */
    cyrinx_profile_v2_t sturdy_profile; /* STURDY_PROFILE, when sturdy_payload is not 0 */
    uint32_t sturdy_payload;            /* its frame's bytes; 0: no better than this link's own */
    cyrinx_profile_v2_t fast_profile;   /* FAST_PROFILE, listened for when short_payload is not 0 */
    uint32_t fast_payload;              /* its frame's bytes; 0: not sent by this link */
    double heard_db[FAST_HEARD];        /* how clearly the peer's last control frames came, */
    uint32_t heard_count;               /* of so many, */
    uint32_t heard_from;                /* and from which device */
    uint64_t tx_frame_samples;
    uint64_t rx_frame_samples; /* the longest receive profile's */
    uint64_t rx_least_samples; /* the shortest one's, SHORT_PROFILE included */
    uint32_t tx_payload;       /* this link's own profile's, as is tx_blocks */
    uint32_t tx_payload_cap;   /* the largest one it sends */
    uint32_t rx_payload_cap;   /* the largest receive profile's, as is rx_blocks */
    uint32_t rx_blocks;
    uint32_t tx_blocks;
    uint64_t control_frame_samples; /* MFSK: one beacon-class frame */
    uint64_t control_max_samples;   /* MFSK: one frame of the longest class the engine uses */

    cyrinx_session_engine_t *engine;
    cyrinx_stream_tx_t *tx;
    bulk_rx_t bulk[MAX_BULK_RX]; /* the first bulk_count are in use */
    uint32_t bulk_count;
    cyrinx_control_rx_t *crx;

    highpass_t highpass[CYRINX_STREAM_RX_MAX_CHANNELS]; /* capture-owned */

    /* Shared with the real-time roles. */
    _Atomic uint64_t captured;
    _Atomic uint64_t rendered;
    _Atomic uint64_t rx_overflows;
    _Atomic uint32_t ctl_state;
    _Atomic uint32_t ctl_cancel;
    _Atomic uint64_t ctl_total;     /* control samples rendered so far */
    _Atomic uint64_t ctl_first_pub; /* render clock of an armed frame's first sample, plus one; 0 before */
    float *ctl_pcm;
    uint64_t ctl_capacity;
    uint64_t ctl_len;      /* written by the worker before arming */
    uint64_t ctl_start_by; /* so is this: last link sample it may start at, 0 for any */
    uint64_t ctl_pos;      /* render-owned while armed */
    uint64_t ctl_first;    /* render-owned, published by CTL_DONE */
    uint64_t ctl_end;
    pending_tx_t ctl_item; /* worker-owned: what is armed */
    uint64_t ctl_transfer; /* the link transfer whose short text that is, 0 for none */
    uint32_t ctl_content;  /* see interval_t */

    /* Worker state. */
    uint64_t now;
    uint8_t *frame_buf;  /* tx payload */
    uint8_t *rx_payload; /* rx payload */
    uint8_t *rx_validity;
    uint64_t next_command_id;
    uint64_t next_transfer_id;
    uint64_t next_connection_id;

    command_t *commands;
    uint32_t cmd_head, cmd_count;
    uint8_t *command_storage;

    cyrinx_link_event_t *events;
    uint32_t ev_head, ev_count;
    uint64_t ev_sequence;
    uint64_t ev_lost_unreported;

    mailbox_t *mailbox;
    xfer_t xfers[MAX_XFERS];
    pending_send_t pending_send;
    uint64_t claiming; /* engine transfer id of the CLAIM being applied */

    pending_tx_t pending[CYRINX_LINK_MAX_PENDING_TX];
    uint32_t pend_head, pend_count;
    inflight_t inflight[TX_QUEUE_MESSAGES];
    interval_t history[CYRINX_LINK_TX_HISTORY];
    uint32_t hist_next;
    interval_t heard[HEARD_CONTROL]; /* control frames read, our own heard back too */
    interval_t rung;         /* follows_own_control: the last chirp asked about, `bulk` if a frame follows */
    interval_t peer_control; /* the last one that was the connected peer's */
    interval_t read_bulk;    /* the last bulk frame read, in part or whole */
    uint32_t heard_next;
    /* Control events waiting to be handled in order with the bulk frames. */
    cyrinx_control_rx_event_t reports[CONTROL_REPORTS];
    uint32_t report_count;
    uint32_t report_next;

    /* Engine executor. */
    uint64_t cursor;
    uint64_t epoch;
    uint32_t lifecycle;
    uint64_t timer_token;
    uint64_t timer_deadline;
    uint32_t local_wire;
    uint32_t local_nonce;
    uint32_t closing; /* CLOSE_BEARER waiting for the transmitter to drain */
    uint64_t close_epoch;
    uint64_t close_token;
    cyrinx_session_input_t pending_inputs[MAX_PENDING_INPUTS];
    uint32_t pending_input_count;

    connection_t conn;
    uint64_t candidate_handle; /* a peer to CONNECT to, 0 when none */
    bool candidate_usable;     /* its beacon said that it would accept */
    uint32_t connect_due;      /* a peer was found or refreshed with no live connection */
    uint32_t auto_connect;     /* CONNECT to reported peers: set by start, cleared by disconnect */
    cyrinx_link_rx_filter_t rx_filter;
    void *rx_filter_context;

    /* Two receive profiles (worker). */
    unread_t unread[MAX_BULK_RX]; /* by receiver: it stops at such a frame, so there is one at most */
    uint32_t last_reader; /* the receiver that last read a frame not our own: the peer's profile, as far as
                             known */
    frame_span_t handled[READ_HISTORY];
    uint32_t handled_next;

    /* Channel state. */
    uint64_t busy_until;    /* tick before which nothing starts */
    uint64_t sensed_chirp;  /* a sound whose start was found begins here ... */
    uint64_t sensed_until;  /* ... and nothing starts before this tick either, until it is read */
    uint64_t capture_now;   /* capture position when this service call read the clock */
    uint64_t last_activity; /* tick of the last frame heard, carrier or own transmission end */
    uint64_t own_delay;     /* samples from handing out our own sound to hearing it, NO_END: not known */
    int64_t clocks_apart;   /* what the capture clock shows more than the render clock (track_clocks) */
    int64_t apart_low[2];   /* least and most of that seen in this second [0] and the one before [1] */
    int64_t apart_high[2];
    uint64_t apart_since; /* tick at which this second began */
    uint32_t carrier;     /* CARRIER_*: a foreign frame is being received */

    cyrinx_link_snapshot_t stats; /* counters; prefix and derived fields filled by snapshot */
    cyrinx_link_event_t discard;  /* where an event that finds the queue full is written */
    uint32_t in_step;             /* engine_step is running: further inputs are queued */
    uint64_t open_capture_pos;    /* capture position when the bearer opened: older frames are ignored */
    uint64_t current_command;     /* the START or STOP being applied, for the events it causes */
    uint64_t stop_command;        /* the STOP whose close is still draining */
    cyrinx_abi_status_t service_status; /* first worker failure in this service call */
};

/* ---------------- Small helpers ---------------- */

static uint64_t add_ticks(uint64_t a, uint64_t b) {
    return a > UINT64_MAX - b ? UINT64_MAX : a + b;
}

static void *link_alloc(const cyrinx_link_allocator_t *alloc, int has_alloc, size_t size) {
    void *p = has_alloc ? alloc->allocate(alloc->context, size) : malloc(size);
    if (p != NULL) {
        memset(p, 0, size);
    }
    return p;
}

static void link_free(cyrinx_link_t *link, void *p) {
    if (p == NULL) {
        return;
    }
    if (link->has_alloc) {
        link->alloc.release(link->alloc.context, p);
    } else {
        free(p);
    }
}

static void *rx_allocate(void *user, size_t bytes) {
    const cyrinx_link_allocator_t *a = (const cyrinx_link_allocator_t *)user;
    return a->allocate(a->context, bytes);
}

static void rx_deallocate(void *user, void *pointer, size_t bytes) {
    (void)bytes;
    const cyrinx_link_allocator_t *a = (const cyrinx_link_allocator_t *)user;
    a->release(a->context, pointer);
}

static bool profile_sizes(const cyrinx_profile_v2_t *profile, uint64_t *frame_samples, uint64_t *payload) {
    cyrinx_profile_v2_t copy = *profile;
    uint8_t byte = 0;
    float sample = 0.0f;
    cyrinx_batch_result_t result;
    memset(&result, 0, sizeof(result));
    result.struct_size = CYRINX_BATCH_RESULT_V1_SIZE;
    result.abi_version = CYRINX_BATCH_RESULT_ABI_VERSION;
    if (cyrinx_batch_encode_v2(&copy, &byte, 0, &sample, 0, &result) != CYRINX_STATUS_ERR_BUFFER_TOO_SMALL) {
        return false;
    }
    *frame_samples = result.logical_frame_samples;
    *payload = result.payload_bytes_required;
    return true;
}

/* The sizes of a profile the link can use: the engine's bulk frames are 1 to 64
 * whole blocks. */
static bool link_sizes(const cyrinx_profile_v2_t *profile, uint64_t *frame_samples, uint64_t *payload) {
    return profile_sizes(profile, frame_samples, payload) && *payload % BLOCK_BYTES == 0 &&
           *payload >= BLOCK_BYTES && *payload <= (uint64_t)CYRINX_SESSION_MAX_BLOCKS * BLOCK_BYTES;
}

static uint64_t samples_to_ticks(uint64_t samples) {
    return samples / CYRINX_LINK_SAMPLES_PER_TICK;
}

/* ---------------- Events ---------------- */

/* Queue the pending loss report when a slot is free. */
static void flush_lost(cyrinx_link_t *link) {
    if (link->ev_lost_unreported == 0 || link->ev_count == link->cfg.event_capacity) {
        return;
    }
    cyrinx_link_event_t *lost = &link->events[(link->ev_head + link->ev_count) % link->cfg.event_capacity];
    memset(lost, 0, sizeof(*lost));
    lost->struct_size = CYRINX_LINK_EVENT_V1_SIZE;
    lost->abi_version = CYRINX_LINK_ABI_VERSION;
    lost->kind = CYRINX_LINK_EVENT_EVENTS_LOST;
    lost->sequence = ++link->ev_sequence;
    lost->tick = link->now;
    lost->value = link->ev_lost_unreported;
    link->ev_lost_unreported = 0;
    link->ev_count++;
}

static cyrinx_link_event_t *event_new(cyrinx_link_t *link, uint32_t kind) {
    flush_lost(link);
    if (link->ev_count == link->cfg.event_capacity) {
        link->stats.events_dropped++;
        link->ev_lost_unreported++;
        memset(&link->discard, 0, sizeof(link->discard));
        return &link->discard; /* written and thrown away */
    }
    cyrinx_link_event_t *e = &link->events[(link->ev_head + link->ev_count) % link->cfg.event_capacity];
    memset(e, 0, sizeof(*e));
    e->struct_size = CYRINX_LINK_EVENT_V1_SIZE;
    e->abi_version = CYRINX_LINK_ABI_VERSION;
    e->kind = kind;
    e->sequence = ++link->ev_sequence;
    e->tick = link->now;
    e->local_wire_id = link->local_wire;
    link->ev_count++;
    return e;
}

static cyrinx_link_event_t *emit_reject(cyrinx_link_t *link, uint64_t command, int32_t status,
                                        uint32_t reason) {
    cyrinx_link_event_t *e = event_new(link, CYRINX_LINK_EVENT_COMMAND_REJECTED);
    e->command = command;
    e->status = status;
    e->reason = reason;
    return e;
}

static cyrinx_link_event_t *emit_connection(cyrinx_link_t *link, uint32_t reason) {
    cyrinx_link_event_t *e = event_new(link, CYRINX_LINK_EVENT_CONNECTION);
    e->connection = link->conn.id;
    e->state = link->conn.state;
    e->role = link->conn.role;
    e->reason = reason;
    e->peer_wire_id = link->conn.peer_wire;
    e->peer = link->conn.peer_handle;
    return e;
}

/* ======================================================================
 * Real-time entry points
 * ====================================================================== */

/* Second-order Butterworth high-pass at 500 Hz for 48,000 samples a second, bilinear transform: with
 * k = tan(pi 500 / 48000) and n = 1 + sqrt(2) k + k^2, B0 = 1 / n, A1 = 2 (k^2 - 1) / n and
 * A2 = (1 - sqrt(2) k + k^2) / n. It takes 24 dB from 125 Hz and 0.02 dB from 2,000 Hz. */
#define HIGHPASS_B0 0.9547740306615091
#define HIGHPASS_A1 (-1.9075016260460764)
#define HIGHPASS_A2 0.91159449659996
#define HIGHPASS_FRAMES 256u /* filtered at a time, on the stack */
/* Smaller is taken for silence, 180 dB below full scale. In silence without any noise the filter would ring
 * on, fainter and fainter, until a receiver took its own rounding errors for a chirp. */
#define HIGHPASS_QUIET 1e-9

/* What the microphones hear without the rumble far below our chirps. The receivers compare a chirp
 * with all the sound in its time, so a fan or a car could hide it from them without covering it. A sample
 * that is no number passes as it is (the receivers know what to do with it) and leaves the filter alone. */
static void without_rumble(cyrinx_link_t *link, const float *in, float *out, size_t frames) {
    const uint32_t channels = link->cfg.channel_count;
    for (uint32_t c = 0; c < channels; c++) {
        highpass_t state = link->highpass[c];
        for (size_t i = c; i < frames * channels; i += channels) {
            const double x = in[i];
            if (!isfinite(x)) {
                out[i] = in[i];
                continue;
            }
            const double scaled = HIGHPASS_B0 * x;
            const double y = scaled + state.z1;
            state.z1 = -2.0 * scaled - HIGHPASS_A1 * y + state.z2;
            state.z2 = scaled - HIGHPASS_A2 * y;
            out[i] = fabs(y) < HIGHPASS_QUIET ? 0.0f : (float)y;
        }
        if (fabs(state.z1) < HIGHPASS_QUIET && fabs(state.z2) < HIGHPASS_QUIET) {
            state = (highpass_t){0.0, 0.0};
        }
        link->highpass[c] = state;
    }
}

/* A few frames for every receiver. Whether all had room. */
static bool push_filtered(cyrinx_link_t *link, const float *interleaved, size_t frames) {
    bool taken = true;
    for (uint32_t r = 0; r < link->bulk_count; r++) {
        taken =
            cyrinx_stream_rx_push(link->bulk[r].rx, interleaved, frames) != CYRINX_STATUS_ERR_BUSY && taken;
    }
    return (link->crx == NULL ||
            cyrinx_control_rx_push(link->crx, interleaved, frames) != CYRINX_STATUS_ERR_BUSY) &&
           taken;
}

cyrinx_abi_status_t cyrinx_link_push_capture(cyrinx_link_t *link, const float *interleaved, size_t frames) {
    if (link == NULL || (interleaved == NULL && frames != 0)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    uint64_t pos = atomic_load_explicit(&link->captured, memory_order_relaxed);
    if ((uint64_t)frames > MAX_POSITION - pos) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    const uint32_t channels = link->cfg.channel_count;
    float filtered[HIGHPASS_FRAMES * CYRINX_STREAM_RX_MAX_CHANNELS];
    bool taken = true;
    size_t done = 0;
    do { /* once without frames too: that hands over a gap still pending */
        const size_t count = frames - done < HIGHPASS_FRAMES ? frames - done : HIGHPASS_FRAMES;
        if (count > 0) {
            without_rumble(link, interleaved + done * channels, filtered, count);
        }
        taken = push_filtered(link, filtered, count) && taken;
        done += count;
    } while (done < frames);
    const cyrinx_abi_status_t status = taken ? CYRINX_STATUS_OK : CYRINX_STATUS_ERR_BUSY;
    if (status != CYRINX_STATUS_OK) {
        atomic_fetch_add_explicit(&link->rx_overflows, 1, memory_order_relaxed);
    }
    atomic_store_explicit(&link->captured, pos + frames, memory_order_release);
    return status;
}

cyrinx_abi_status_t cyrinx_link_declare_gap(cyrinx_link_t *link, uint64_t missing_frames) {
    if (link == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    uint64_t pos = atomic_load_explicit(&link->captured, memory_order_relaxed);
    if (missing_frames > MAX_POSITION - pos) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    memset(link->highpass, 0, sizeof(link->highpass)); /* what follows is another sound */
    cyrinx_abi_status_t status = CYRINX_STATUS_OK;
    for (uint32_t r = 0; r < link->bulk_count; r++) {
        if (cyrinx_stream_rx_declare_gap(link->bulk[r].rx, missing_frames) == CYRINX_STATUS_ERR_BUSY) {
            status = CYRINX_STATUS_ERR_BUSY;
        }
    }
    if (link->crx != NULL &&
        cyrinx_control_rx_declare_gap(link->crx, missing_frames) == CYRINX_STATUS_ERR_BUSY) {
        status = CYRINX_STATUS_ERR_BUSY;
    }
    atomic_store_explicit(&link->captured, pos + missing_frames, memory_order_release);
    return status;
}

cyrinx_abi_status_t cyrinx_link_render(cyrinx_link_t *link, float *out, size_t sample_count) {
    if (link == NULL || (out == NULL && sample_count != 0)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    uint64_t pos = atomic_load_explicit(&link->rendered, memory_order_relaxed);
    if ((uint64_t)sample_count > MAX_POSITION - pos) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    size_t done = 0;
    while (done < sample_count) {
        size_t left = sample_count - done;
        if (link->crx != NULL && atomic_load_explicit(&link->ctl_state, memory_order_acquire) == CTL_ARMED) {
            /* An MFSK control frame is armed: it owns the output until its
             * last sample (or a cancellation) and the transmitter is idle. */
            bool late = false;
            if (link->ctl_pos <= link->cfg.lead_in_samples && link->ctl_start_by != 0) {
                /* Nothing but silence has played: may the frame still start? */
                uint64_t captured = atomic_load_explicit(&link->captured, memory_order_acquire);
                uint64_t now = captured > pos + done ? captured : pos + done;
                late = now > link->ctl_start_by + link->ctl_pos;
            }
            if (link->ctl_pos == 0) {
                link->ctl_first = pos + done;
            }
            if (link->ctl_pos == 0 && !late) {
                atomic_store_explicit(&link->ctl_first_pub, pos + done + 1u, memory_order_release);
            }
            uint64_t remain = link->ctl_len - link->ctl_pos;
            if (late || atomic_load_explicit(&link->ctl_cancel, memory_order_acquire) != 0) {
                remain = 0;
            }
            size_t n = remain < left ? (size_t)remain : left;
            if (n > 0) {
                memcpy(out + done, link->ctl_pcm + link->ctl_pos, n * sizeof(float));
                link->ctl_pos += n;
                done += n;
            }
            if (n == remain) {
                link->ctl_end = pos + done;
                atomic_fetch_add_explicit(&link->ctl_total, link->ctl_pos, memory_order_relaxed);
                atomic_store_explicit(&link->ctl_state, CTL_DONE, memory_order_release);
            }
            continue;
        }
        uint64_t offset = atomic_load_explicit(&link->ctl_total, memory_order_relaxed);
        (void)cyrinx_internal_stream_tx_render(link->tx, out + done, left, offset, &link->captured);
        done = sample_count;
    }
    atomic_store_explicit(&link->rendered, pos + sample_count, memory_order_release);
    return CYRINX_STATUS_OK;
}

/* ======================================================================
 * 3. Engine executor
 * ====================================================================== */

static void handle_commit(cyrinx_link_t *link, const cyrinx_session_event_t *ev);
static void link_on_stopping(cyrinx_link_t *link, uint32_t reason);

static void input_init(cyrinx_session_input_t *in, uint32_t kind, uint64_t now) {
    memset(in, 0, sizeof(*in));
    in->struct_size = CYRINX_SESSION_INPUT_V3_SIZE;
    in->abi_version = CYRINX_SESSION_ABI_VERSION;
    in->kind = kind;
    in->now = now;
}

static void execute_effects(cyrinx_link_t *link, const cyrinx_session_step_result_t *result);

static void drain_cursor(cyrinx_link_t *link) {
    cyrinx_session_event_t commit;
    for (uint32_t guard = 0; guard < CYRINX_SESSION_MAX_EVENT_QUEUE + 1u; guard++) {
        memset(&commit, 0, sizeof(commit));
        commit.struct_size = CYRINX_SESSION_EVENT_V2_SIZE;
        commit.abi_version = CYRINX_SESSION_ABI_VERSION;
        cyrinx_abi_status_t st = cyrinx_session_peek_event(link->engine, link->cursor, &commit);
        cyrinx_session_step_result_t result;
        memset(&result, 0, sizeof(result));
        result.struct_size = CYRINX_SESSION_STEP_RESULT_V3_SIZE;
        result.abi_version = CYRINX_SESSION_ABI_VERSION;
        cyrinx_session_input_t in;
        if (st == CYRINX_STATUS_OK) {
            handle_commit(link, &commit);
            input_init(&in, CYRINX_SESSION_INPUT_ACKNOWLEDGE, link->now);
            in.handle = link->cursor;
            in.epoch = commit.epoch;
            in.value = commit.generation;
            if (cyrinx_session_step(link->engine, &in, &result) == CYRINX_STATUS_OK) {
                execute_effects(link, &result); /* an acknowledgement can re-arm the timer */
            }
            continue;
        }
        if (st == CYRINX_STATUS_ERR_STATE) {
            /* Overflow cannot happen while every commit is drained at once;
             * if it does, rebase and say that observations were lost. */
            cyrinx_session_snapshot_t snap;
            memset(&snap, 0, sizeof(snap));
            snap.struct_size = CYRINX_SESSION_SNAPSHOT_V3_SIZE;
            snap.abi_version = CYRINX_SESSION_ABI_VERSION;
            input_init(&in, CYRINX_SESSION_INPUT_REBASE, link->now);
            in.handle = link->cursor;
            in.output = &snap;
            if (cyrinx_session_step(link->engine, &in, &result) == CYRINX_STATUS_OK) {
                execute_effects(link, &result);
            }
            cyrinx_link_event_t *e = event_new(link, CYRINX_LINK_EVENT_EVENTS_LOST);
            e->value = 0;
        }
        break;
    }
}

/* One engine step plus everything it causes; effect results that need a
 * further step are queued and run here, in order, without recursion. */
static void queue_input(cyrinx_link_t *link, const cyrinx_session_input_t *in);

/* What the first input's step returned. */
typedef struct step_out {
    uint32_t reason;
    uint32_t disposition;
    uint64_t handle;
    uint64_t value;
} step_out_t;

static cyrinx_abi_status_t engine_step(cyrinx_link_t *link, const cyrinx_session_input_t *first,
                                       step_out_t *out) {
    if (link->in_step) {
        queue_input(link, first); /* reached from inside a step: run after it, in order */
        return CYRINX_STATUS_OK;
    }
    link->in_step = 1;
    cyrinx_session_step_result_t result;
    cyrinx_abi_status_t first_status = CYRINX_STATUS_OK;
    link->pending_inputs[0] = *first;
    link->pending_input_count = 1;
    uint32_t index = 0;
    while (index < link->pending_input_count) {
        cyrinx_session_input_t in = link->pending_inputs[index++];
        in.now = link->now;
        memset(&result, 0, sizeof(result));
        result.struct_size = CYRINX_SESSION_STEP_RESULT_V3_SIZE;
        result.abi_version = CYRINX_SESSION_ABI_VERSION;
        cyrinx_abi_status_t st = cyrinx_session_step(link->engine, &in, &result);
        if (index == 1) {
            first_status = st;
            if (out != NULL) {
                out->reason = result.reason;
                out->disposition = result.disposition;
                out->handle = result.handle;
                out->value = result.value;
            }
        }
        if (st == CYRINX_STATUS_OK) {
            execute_effects(link, &result);
        }
        drain_cursor(link);
    }
    link->pending_input_count = 0;
    link->in_step = 0;
    return first_status;
}

static void queue_input(cyrinx_link_t *link, const cyrinx_session_input_t *in) {
    if (link->pending_input_count < MAX_PENDING_INPUTS) {
        link->pending_inputs[link->pending_input_count++] = *in;
    }
}

static bool pending_push(cyrinx_link_t *link, const pending_tx_t *item, bool at_head) {
    if (link->pend_count == CYRINX_LINK_MAX_PENDING_TX) {
        return false;
    }
    if (at_head) {
        link->pend_head = (link->pend_head + CYRINX_LINK_MAX_PENDING_TX - 1u) % CYRINX_LINK_MAX_PENDING_TX;
        link->pending[link->pend_head] = *item;
    } else {
        link->pending[(link->pend_head + link->pend_count) % CYRINX_LINK_MAX_PENDING_TX] = *item;
    }
    link->pend_count++;
    return true;
}

static bool engine_snapshot(const cyrinx_link_t *link, cyrinx_session_snapshot_t *snap) {
    memset(snap, 0, sizeof(*snap));
    snap->struct_size = CYRINX_SESSION_SNAPSHOT_V3_SIZE;
    snap->abi_version = CYRINX_SESSION_ABI_VERSION;
    return cyrinx_session_snapshot(link->engine, snap) == CYRINX_STATUS_OK;
}

static void execute_effects(cyrinx_link_t *link, const cyrinx_session_step_result_t *result) {
    for (uint32_t i = 0; i < result->effect_count && i < CYRINX_SESSION_MAX_EFFECTS; i++) {
        const cyrinx_session_effect_t *fx = &result->effects[i];
        cyrinx_session_input_t in;
        cyrinx_session_snapshot_t snap;
        pending_tx_t item;
        switch (fx->kind) {
        case CYRINX_SESSION_EFFECT_OPEN_BEARER:
            /* The streaming contexts exist for the link's whole life and the
             * audio is the host's: opening is acknowledging. */
            link->epoch = fx->epoch;
            link->open_capture_pos = atomic_load_explicit(&link->captured, memory_order_acquire);
            link->own_delay = NO_END;                   /* the audio device may be another one now */
            memset(&link->conn, 0, sizeof(link->conn)); /* the last run's connection is not this run's */
            input_init(&in, CYRINX_SESSION_INPUT_EFFECT_RESULT, link->now);
            in.epoch = fx->epoch;
            in.token = fx->token;
            in.status = CYRINX_STATUS_OK;
            queue_input(link, &in);
            break;
        case CYRINX_SESSION_EFFECT_CLOSE_BEARER:
            /* Cancel everything queued and finish the close once the
             * transmitter has drained (service checks). */
            link_on_stopping(link, CYRINX_LINK_REASON_STOPPED);
            link->closing = 1;
            link->close_epoch = fx->epoch;
            link->close_token = fx->token;
            break;
        case CYRINX_SESSION_EFFECT_ARM_TIMER:
            link->timer_token = fx->token;
            link->timer_deadline = fx->deadline;
            break;
        case CYRINX_SESSION_EFFECT_DISARM_TIMER:
            link->timer_token = 0;
            break;
        case CYRINX_SESSION_EFFECT_TX_CONTROL:
        case CYRINX_SESSION_EFFECT_TX_BULK:
            memset(&item, 0, sizeof(item));
            item.epoch = fx->epoch;
            item.token = fx->token;
            item.connection = engine_snapshot(link, &snap) ? snap.connection.id : 0;
            if (fx->deadline != 0) {
                /* The airtime bounds the engine plans with include the guard. */
                item.start_by = add_ticks(fx->deadline, link->cfg.turn_guard_ticks);
            }
            if (fx->kind == CYRINX_SESSION_EFFECT_TX_CONTROL) {
                item.kind = TX_ENGINE;
                item.length =
                    fx->length <= CYRINX_SESSION_CONTROL_MAX ? fx->length : CYRINX_SESSION_CONTROL_MAX;
                item.control_class = fx->control_class;
                if (text_class(fx->control_class)) {
                    item.length = fx->length; /* read when it is sent */
                } else {
                    memcpy(item.bytes, fx->control, item.length);
                }
            } else {
                item.kind = TX_BULK;
                item.length = fx->length;
                item.profile_id = fx->profile_id;
            }
            if (!pending_push(link, &item, false)) {
                input_init(&in, CYRINX_SESSION_INPUT_TX_DONE, link->now);
                in.epoch = fx->epoch;
                in.token = fx->token;
                in.status = CYRINX_STATUS_ERR_BUSY;
                queue_input(link, &in);
            }
            break;
        default:
            break;
        }
    }
}

/* ---------------- Engine commits to link events ---------------- */

/* Whether a peer observation says that a CONNECT to it can succeed: it accepts, without security, our
 * version. */
static bool peer_usable(const cyrinx_session_change_t *c) {
    return (c->detail & SESSION_BEACON_FLAG_ACCEPTING) != 0 && ((c->detail >> 8) & 0xFFu) == 0 &&
           (c->state >> 4) <= SESSION_WIRE_VERSION && (c->state & 0xFu) >= SESSION_WIRE_VERSION;
}

static bool conn_live(const cyrinx_link_t *link) {
    return link->conn.state == CYRINX_LINK_CONNECTION_ESTABLISHING ||
           link->conn.state == CYRINX_LINK_CONNECTION_ACTIVE;
}

/* The link's reason for a session-engine reason. */
static uint32_t map_reason(uint32_t reason) {
    switch (reason) {
    case CYRINX_SESSION_REASON_NONE:
        return CYRINX_LINK_REASON_NONE;
    case CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT:
    case CYRINX_SESSION_REASON_LINK_TIMEOUT:
    case CYRINX_SESSION_REASON_REASSEMBLY_TIMEOUT:
        return CYRINX_LINK_REASON_TIMEOUT;
    case CYRINX_SESSION_REASON_RETRIES_EXHAUSTED:
        return CYRINX_LINK_REASON_RETRIES_EXHAUSTED;
    case CYRINX_SESSION_REASON_NOT_ACTIVE:
    case CYRINX_SESSION_REASON_CONNECTION_UNKNOWN:
        return CYRINX_LINK_REASON_NOT_CONNECTED;
    case CYRINX_SESSION_REASON_REMOTE_REFUSED:
        return CYRINX_LINK_REASON_REMOTE_REFUSED;
    case CYRINX_SESSION_REASON_LOCAL_CLOSE:
    case CYRINX_SESSION_REASON_STOP_REQUESTED:
    case CYRINX_SESSION_REASON_TRANSPORT_STOPPED:
    case CYRINX_SESSION_REASON_RUN_ENDED:
        return CYRINX_LINK_REASON_STOPPED;
    case CYRINX_SESSION_REASON_TRANSPORT_FATAL:
    case CYRINX_SESSION_REASON_STARTUP_FAILED:
    case CYRINX_SESSION_REASON_STARTUP_TIMEOUT:
    case CYRINX_SESSION_REASON_TEARDOWN_FAILED:
        return CYRINX_LINK_REASON_TRANSPORT_FAILED;
    case CYRINX_SESSION_REASON_CANCEL_BEFORE_RENDER:
        return CYRINX_LINK_REASON_CANCEL_BEFORE_RENDER;
    case CYRINX_SESSION_REASON_CANCEL_DURING_RENDER:
        return CYRINX_LINK_REASON_CANCEL_DURING_RENDER;
    case CYRINX_SESSION_REASON_CANCEL_AFTER_RENDER:
        return CYRINX_LINK_REASON_CANCEL_AFTER_RENDER;
    case CYRINX_SESSION_REASON_SUPERSEDED:
        return CYRINX_LINK_REASON_SUPERSEDED;
    case CYRINX_SESSION_REASON_MAILBOX_FULL:
        return CYRINX_LINK_REASON_MAILBOX_FULL;
    case CYRINX_SESSION_REASON_INTEGRITY:
        return CYRINX_LINK_REASON_INTEGRITY;
    case CYRINX_SESSION_REASON_TOO_LARGE:
        return CYRINX_LINK_REASON_TOO_LARGE;
    case CYRINX_SESSION_REASON_QUEUE_FULL:
        return CYRINX_LINK_REASON_QUEUE_FULL;
    case CYRINX_SESSION_REASON_TRANSFER_UNKNOWN:
        return CYRINX_LINK_REASON_UNKNOWN_TRANSFER;
    case CYRINX_SESSION_REASON_CONNECTION_ENDED:
        return CYRINX_LINK_REASON_CONNECTION_ENDED;
    case CYRINX_SESSION_REASON_BLOCK_CONFLICT:
        return CYRINX_LINK_REASON_BLOCK_CONFLICT;
    case CYRINX_SESSION_REASON_REMOTE_CLOSE:
        return CYRINX_LINK_REASON_REMOTE_CLOSE;
    case CYRINX_SESSION_REASON_LIFECYCLE_STATE:
        return CYRINX_LINK_REASON_LIFECYCLE;
    default:
        return CYRINX_LINK_REASON_ENGINE;
    }
}

static xfer_t *xfer_by_engine(cyrinx_link_t *link, uint64_t engine_id) {
    for (uint32_t i = 0; i < MAX_XFERS; i++) {
        if (link->xfers[i].used && link->xfers[i].engine_id == engine_id) {
            return &link->xfers[i];
        }
    }
    return NULL;
}

static xfer_t *xfer_by_id(cyrinx_link_t *link, uint64_t id) {
    for (uint32_t i = 0; i < MAX_XFERS; i++) {
        if (link->xfers[i].used && link->xfers[i].id == id && id != 0) {
            return &link->xfers[i];
        }
    }
    return NULL;
}

static xfer_t *xfer_new(cyrinx_link_t *link) {
    for (uint32_t i = 0; i < MAX_XFERS; i++) {
        if (!link->xfers[i].used) {
            memset(&link->xfers[i], 0, sizeof(link->xfers[i]));
            link->xfers[i].used = 1;
            return &link->xfers[i];
        }
    }
    return NULL;
}

static void emit_transfer(cyrinx_link_t *link, const xfer_t *x) {
    cyrinx_link_event_t *e = event_new(link, CYRINX_LINK_EVENT_TRANSFER);
    e->transfer = x->id;
    e->command = x->command;
    e->connection = x->connection;
    e->direction = x->direction;
    e->state = x->state;
    e->outcome = x->outcome;
    e->reason = x->reason;
    e->peer_wire_id = x->peer_wire;
    e->peer = x->peer;
    e->fragments_total = x->segments_total;
    e->fragments_valid = x->segments_done;
    if (x->segments_total > 0 && x->segments_total <= 32 && x->segments_done == x->segments_total) {
        e->fragment_mask = x->segments_total == 32 ? UINT32_MAX : (1u << x->segments_total) - 1u;
    }
    e->bytes = x->bytes;
    e->sample_first = x->sample_first;
    e->sample_end = x->sample_end;
    e->value = x->message_id;
    if (x->has_sha) {
        memcpy(e->sha256, x->sha, 32);
    }
}

/* How clearly the peer's last control frames were heard, and how many they are: 0 if one has no measure. */
static uint32_t heard_range(const cyrinx_link_t *link, double *lowest, double *highest) {
    const uint32_t count = link->heard_count < FAST_HEARD ? link->heard_count : FAST_HEARD;
    *lowest = link->heard_db[0];
    *highest = link->heard_db[0];
    for (uint32_t i = 0; i < count; i++) {
        if (!isfinite(link->heard_db[i])) {
            return 0;
        }
        *lowest = fmin(*lowest, link->heard_db[i]);
        *highest = fmax(*highest, link->heard_db[i]);
    }
    return count;
}

/* Whether to begin messages in sturdy frames, by how the peer's last control frames were heard. */
static bool prefers_sturdy(const cyrinx_link_t *link) {
    const bool fast = link->fast_payload != 0;
    if (!fast && link->cfg.control_geometry != CYRINX_CONTROL_GEOMETRY_COMPACT) {
        return false; /* the others are not measured, and report 0 dB */
    }
    double lowest;
    double highest;
    if (heard_range(link, &lowest, &highest) < FAST_HEARD_MIN) {
        return fast; /* the fast frame is the exception, a link's own frame the rule */
    }
    const double spread = highest - lowest;
    if (fast) {
        return lowest < FAST_FROM_DB || spread >= FAST_STEADY_DB;
    }
    return lowest < (spread < OWN_STEADY_DB ? OWN_STEADY_FROM_DB : OWN_FROM_DB);
}

/* The control frames heard from now on are this device's: what was measured on another one says nothing. */
static void heard_other(cyrinx_link_t *link, uint32_t wire_id) {
    if (wire_id == 0 || wire_id == link->heard_from) {
        return;
    }
    if (link->heard_from != 0) {
        link->heard_count = 0;
        session_prefer_sturdy(link->engine, prefers_sturdy(link));
    }
    link->heard_from = wire_id;
}

/* The engine's connection view, for the peer's wire id. */
static uint32_t engine_peer_wire(const cyrinx_link_t *link, uint64_t connection) {
    cyrinx_session_snapshot_t snap;
    if (!engine_snapshot(link, &snap) || snap.connection.id != connection) {
        return 0;
    }
    return snap.connection.peer_wire_id;
}

/* A connection ended while one of its frames was still waiting for the
 * channel. The channel can stay busy without limit, so the frame could play
 * long after its peer forgot the connection, and be taken for part of a later
 * one that drew the same association id (#263). Beacons belong to no
 * connection, and a CLOSE still tells the peer something true. */
static void retire_pending(cyrinx_link_t *link, uint64_t connection) {
    for (uint32_t i = 0; i < link->pend_count; i++) {
        pending_tx_t *item = &link->pending[(link->pend_head + i) % CYRINX_LINK_MAX_PENDING_TX];
        uint32_t type = item->kind == TX_ENGINE && !text_class(item->control_class) ? item->bytes[0] & 0x0Fu
                                                                                    : SESSION_WIRE_DATA;
        if (item->connection == connection && type != SESSION_WIRE_BEACON && type != SESSION_WIRE_CLOSE) {
            item->obsolete = true;
        }
    }
}

static void commit_connection(cyrinx_link_t *link, const cyrinx_session_change_t *c) {
    uint32_t state;
    switch (c->state) {
    case CYRINX_SESSION_CONNECTION_ESTABLISHING:
        state = CYRINX_LINK_CONNECTION_ESTABLISHING;
        break;
    case CYRINX_SESSION_CONNECTION_ACTIVE:
        state = CYRINX_LINK_CONNECTION_ACTIVE;
        break;
    case CYRINX_SESSION_CONNECTION_CLOSED:
        state = CYRINX_LINK_CONNECTION_CLOSED;
        break;
    case CYRINX_SESSION_CONNECTION_FAILED:
        state = CYRINX_LINK_CONNECTION_FAILED;
        break;
    default:
        return; /* closing, degraded, recovering: no link state of their own */
    }
    if (c->handle != link->conn.engine_id || link->conn.id == 0) {
        memset(&link->conn, 0, sizeof(link->conn));
        link->conn.id = ++link->next_connection_id;
        link->conn.engine_id = c->handle;
        link->conn.peer_handle = c->value;
        link->conn.peer_wire = engine_peer_wire(link, c->handle);
    }
    if (link->conn.peer_wire == 0) {
        link->conn.peer_wire = engine_peer_wire(link, c->handle);
    }
    heard_other(link, link->conn.peer_wire);
    link->conn.state = state;
    link->conn.role = c->detail;
    if (state == CYRINX_LINK_CONNECTION_CLOSED || state == CYRINX_LINK_CONNECTION_FAILED) {
        retire_pending(link, c->handle);
        link->heard_count = 0; /* the devices may lie elsewhere by the next one */
        session_prefer_sturdy(link->engine, prefers_sturdy(link));
    }
    emit_connection(link, map_reason(c->reason))->value = c->reason; /* the engine's own reason */
}

static void commit_transfer_info(cyrinx_link_t *link, const cyrinx_session_change_t *c) {
    xfer_t *x = xfer_by_engine(link, c->handle);
    if (x == NULL) {
        x = xfer_new(link);
        if (x == NULL) {
            return; /* cannot happen: the engine holds at most 16 records */
        }
        x->engine_id = c->handle;
        x->id = ++link->next_transfer_id;
        x->direction = c->state == CYRINX_SESSION_DIRECTION_OUTBOUND ? CYRINX_LINK_DIRECTION_OUTBOUND
                                                                     : CYRINX_LINK_DIRECTION_INBOUND;
        x->connection = link->conn.id;
        x->peer = link->conn.peer_handle;
        x->peer_wire = link->conn.peer_wire;
        link->stats.transfers_started++;
        if (x->direction == CYRINX_LINK_DIRECTION_OUTBOUND && link->pending_send.active) {
            x->command = link->pending_send.command;
            x->flags = link->pending_send.flags;
            memcpy(x->sha, link->pending_send.sha, 32);
            x->has_sha = 1;
            link->pending_send.active = 0;
        }
    }
    x->message_id = c->detail & 0xFFFFu;
    x->bytes = (uint32_t)c->value;
}

static void commit_transfer(cyrinx_link_t *link, const cyrinx_session_change_t *c) {
    xfer_t *x = xfer_by_engine(link, c->handle);
    if (x == NULL) {
        return;
    }
    uint32_t outcome = (c->detail >> 8) & 0xFFu;
    bool in_mailbox = ((c->detail >> 16) & 1u) != 0;
    x->segments_done = (uint32_t)c->value;
    x->segments_total = (uint32_t)(c->value >> 32);
    x->reason = map_reason(c->reason);
    if (c->state != CYRINX_SESSION_TRANSFER_TERMINAL) {
        if (c->state != x->state) {
            x->state = c->state;
            emit_transfer(link, x);
        }
        return;
    }
    if (x->direction == CYRINX_LINK_DIRECTION_INBOUND && outcome == CYRINX_SESSION_OUTCOME_RECEIVED) {
        if (in_mailbox) {
            x->claim_pending = 1; /* reported once it is in the link's mailbox */
            return;
        }
        if (link->claiming == x->engine_id) {
            return; /* our own CLAIM republished the record; process_claims reports it */
        }
        /* Discarded by the engine (the run stopped) before the link took it. */
        x->claim_pending = 0;
        outcome = CYRINX_SESSION_OUTCOME_FAILED;
        x->reason = CYRINX_LINK_REASON_STOPPED;
    }
    if (x->on_air) {
        /* Ended while one of its frames was still playing (a frame already
         * handed to the sink is not cut): what had been rendered so far. */
        uint64_t rendered = atomic_load_explicit(&link->rendered, memory_order_acquire);
        uint64_t first = atomic_load_explicit(&link->ctl_first_pub, memory_order_acquire);
        bool waiting = x->sample_first == 0 && x->id == link->ctl_transfer;
        if (waiting && first != 0) {
            x->sample_first = first - 1u; /* a short text's own first sample */
        }
        if (!waiting || first != 0) { /* else not one sample of it had played */
            x->sample_end = rendered > x->sample_first ? rendered : x->sample_first + 1u;
        }
        x->on_air = 0;
    }
    x->state = CYRINX_LINK_TRANSFER_TERMINAL;
    x->outcome = outcome;
    emit_transfer(link, x);
    x->used = 0;
}

static void link_on_stopping(cyrinx_link_t *link, uint32_t reason) {
    (void)reason;
    link->candidate_handle = 0;
    link->connect_due = 0;
    (void)cyrinx_stream_tx_flush(link->tx, NULL);
    if (link->crx != NULL && atomic_load_explicit(&link->ctl_state, memory_order_acquire) == CTL_ARMED) {
        atomic_store_explicit(&link->ctl_cancel, 1, memory_order_release);
    }
    link->pend_count = 0;
    link->pend_head = 0;
}

static void handle_commit(cyrinx_link_t *link, const cyrinx_session_event_t *ev) {
    for (uint32_t i = 0; i < ev->change_count && i < CYRINX_SESSION_MAX_CHANGES; i++) {
        const cyrinx_session_change_t *c = &ev->changes[i];
        cyrinx_link_event_t *e;
        switch (c->kind) {
        case CYRINX_SESSION_CHANGE_LIFECYCLE:
            link->lifecycle = c->state;
            e = event_new(link, CYRINX_LINK_EVENT_LIFECYCLE);
            e->state = c->state;
            e->reason = c->reason;
            e->value = c->handle; /* epoch */
            e->command = link->current_command;
            if (c->state == CYRINX_SESSION_LIFECYCLE_STOPPED) {
                link->local_wire = 0;
                link->local_nonce = 0;
            }
            break;
        case CYRINX_SESSION_CHANGE_LOCAL_IDENTITY:
            link->local_wire = (uint32_t)c->value;
            link->local_nonce = c->detail;
            break;
        case CYRINX_SESSION_CHANGE_PEER_FOUND:
        case CYRINX_SESSION_CHANGE_PEER_UPDATED:
            if (c->kind == CYRINX_SESSION_CHANGE_PEER_FOUND) {
                e = event_new(link, CYRINX_LINK_EVENT_PEER_FOUND);
                e->peer = c->handle;
                e->peer_wire_id = (uint32_t)c->value;
                e->value = (c->value >> 32) & 0xFFFFu;
            }
            if (!conn_live(link) && (!link->connect_due || (!link->candidate_usable && peer_usable(c)))) {
                /* CONNECT once this step is over. Of several the first usable one is kept: it may be the one
                 * whose beacon ended an attempt to reach a silent peer. */
                link->candidate_handle = c->handle;
                link->candidate_usable = peer_usable(c);
                link->connect_due = 1;
            }
            break;
        case CYRINX_SESSION_CHANGE_PEER_LOST:
            e = event_new(link, CYRINX_LINK_EVENT_PEER_LOST);
            e->peer = c->handle;
            e->peer_wire_id = (uint32_t)c->value;
            e->reason = c->reason;
            if (link->candidate_handle == c->handle) {
                link->candidate_handle = 0;
                link->connect_due = 0;
            }
            break;
        case CYRINX_SESSION_CHANGE_CONNECTION:
            commit_connection(link, c);
            break;
        case CYRINX_SESSION_CHANGE_TRANSFER_INFO:
            commit_transfer_info(link, c);
            break;
        case CYRINX_SESSION_CHANGE_TRANSFER:
            commit_transfer(link, c);
            break;
        default:
            break;
        }
    }
}

/* ======================================================================
 * 5. Transmit scheduler and receive path
 * ====================================================================== */

/* What a transmission is known by when it is heard again. No two devices send the same: a message carries
 * its sender or the direction it goes in. Never 0, which stands for nothing that can be compared. */
static uint32_t content_of(const uint8_t *data, size_t length) {
    const uint32_t sum = length > 0 ? cyrinx_bulk_crc32(data, length) : 0;
    return sum != 0 || length == 0 ? sum : 1u;
}

/* The capture clock at the moment the render clock shows `rendered`, as far as known. */
static uint64_t as_captured(const cyrinx_link_t *link, uint64_t rendered) {
    if (rendered == NO_END) {
        return NO_END;
    }
    const int64_t at = (int64_t)rendered + link->clocks_apart; /* both are below 2^62 */
    return at > 0 ? (uint64_t)at : 0;
}

static void history_open(cyrinx_link_t *link, uint64_t first, const inflight_t *f) {
    link->history[link->hist_next].first = first;
    link->history[link->hist_next].end = NO_END;
    link->history[link->hist_next].sound = first; /* the transmitter reports the frame, not its lead-in */
    link->history[link->hist_next].used = 1;
    link->history[link->hist_next].content = f->content;
    link->history[link->hist_next].bulk = f->kind == TX_BULK ? 1u : 0u;
    link->hist_next = (link->hist_next + 1u) % CYRINX_LINK_TX_HISTORY;
}

static void history_close(cyrinx_link_t *link, uint64_t first, uint64_t end, uint64_t sound,
                          uint32_t content) {
    for (uint32_t i = 0; i < CYRINX_LINK_TX_HISTORY; i++) {
        if (link->history[i].used && link->history[i].end == NO_END && link->history[i].first == first) {
            link->history[i].end = end;
            return;
        }
    }
    link->history[link->hist_next].first = first;
    link->history[link->hist_next].end = end;
    link->history[link->hist_next].sound = sound;
    link->history[link->hist_next].used = 1;
    link->history[link->hist_next].content = content;
    link->history[link->hist_next].bulk = 0; /* a data frame was opened when it began */
    link->hist_next = (link->hist_next + 1u) % CYRINX_LINK_TX_HISTORY;
}

/* True when [first, end) of the capture clock overlaps one of our own
 * transmissions widened by the margin. */
static bool self_gated(const cyrinx_link_t *link, uint64_t first, uint64_t end) {
    uint64_t m = link->cfg.self_gate_margin_samples;
    if (link->crx != NULL) {
        /* An MFSK frame being rendered is ours from its first sample on. */
        uint64_t pub = atomic_load_explicit(&((cyrinx_link_t *)link)->ctl_first_pub, memory_order_acquire);
        if (pub != 0) {
            const uint64_t from = as_captured(link, pub - 1u);
            if (end > (from > m ? from - m : 0)) {
                return true;
            }
        }
    }
    for (uint32_t i = 0; i < CYRINX_LINK_TX_HISTORY; i++) {
        const interval_t *h = &link->history[i];
        if (!h->used) {
            continue;
        }
        const uint64_t from = as_captured(link, h->first), to = as_captured(link, h->end);
        uint64_t lo = from > m ? from - m : 0;
        uint64_t hi = to == NO_END ? NO_END : to + m;
        if (first < hi && end > lo) {
            return true;
        }
    }
    return false;
}

/* True when a bulk chirp found at `start` belongs to a control frame we read, a peer's or our own; *out_end
 * is where a real one can start. The control and bulk signals share frequencies, so the bulk receiver
 * sometimes takes one, or the echo after it, for its chirp. A sender leaves its tail and lead-in between
 * frames; what is found early in that silence is an echo. (The peer's padding is not known: this uses the
 * shorter of our own and the default, which allows for a sender that skipped its lead-in.) */
static bool in_heard_control(const cyrinx_link_t *link, uint64_t start, uint64_t *out_end) {
    uint64_t silence = (uint64_t)link->cfg.tail_samples + link->cfg.lead_in_samples;
    silence = silence < DEFAULT_SILENCE ? silence : DEFAULT_SILENCE;
    for (uint32_t i = 0; i < HEARD_CONTROL; i++) {
        const interval_t *h = &link->heard[i];
        if (h->used && start + CYRINX_BULK_CHIRP_LEN > h->first &&
            start + CONTROL_TIMING_SLACK < h->end + silence) {
            *out_end = h->end + silence - CONTROL_TIMING_SLACK;
            return true;
        }
    }
    return false;
}

/* The same for a bulk chirp that is only being located: wherever it is finally found. */
static bool surely_in_heard_control(const cyrinx_link_t *link, uint64_t chirp) {
    uint64_t unused = 0;
    return in_heard_control(link, chirp, &unused) &&
           in_heard_control(link, chirp + CYRINX_STREAM_RX_PEAK_SEARCH_LAGS, &unused);
}

/* True when the control receiver's own chirp, wherever it is finally found, lies in the silence right after
 * a control frame it has just decoded, and is faint. A clear one is a device that has not heard the frame.
 * Between two phones such echoes were found up to 133 ms after the end, at most a sixth above the detection
 * threshold, where every frame that could be read was at almost four times it (docs/LIVE_LINK.md). One that
 * is ignored while it is being located may still prove to begin up to 189 ms after the end. The same goes
 * for one inside a bulk frame that has just been read, or right after it, but such a frame is long, and
 * another device may well have started meanwhile: until the chirp is located, *out_unsure tells to wait for
 * that. */
static bool echo_of_heard_frame(const cyrinx_link_t *link, uint64_t chirp, bool located, bool *out_unsure) {
    if (cyrinx_internal_control_rx_clear(link->crx)) {
        return false;
    }
    for (uint32_t i = 0; i <= HEARD_CONTROL; i++) {
        const interval_t *h = i < HEARD_CONTROL ? &link->heard[i] : &link->read_bulk;
        if (h->used && chirp >= h->first &&
            chirp + CYRINX_STREAM_RX_PEAK_SEARCH_LAGS < h->end + DEFAULT_SILENCE) {
            *out_unsure = i == HEARD_CONTROL && !located;
            return !*out_unsure;
        }
    }
    return false;
}

/* True when the peer sent a whole control frame inside the `frame` samples that a bulk frame from `start`
 * would have taken: it cannot send both at once, so the chirp was something else, such as our own frame
 * before it, still ringing in the room or late out of the speaker. (A third device's real bulk frame is given
 * up too: it is not for us, but the channel may then read as free before it ends.) */
static bool peer_spoke_since(const cyrinx_link_t *link, uint64_t start, uint64_t frame, uint64_t *out_end) {
    const interval_t *h = &link->peer_control;
    if (!h->used || h->first <= start || h->end > start + frame) {
        return false;
    }
    *out_end = h->end;
    return true;
}

static bool transmitter_busy(cyrinx_link_t *link) {
    for (uint32_t i = 0; i < TX_QUEUE_MESSAGES; i++) {
        if (link->inflight[i].handle != 0) {
            return true;
        }
    }
    return link->crx != NULL && atomic_load_explicit(&link->ctl_state, memory_order_acquire) != CTL_IDLE;
}

static inflight_t *inflight_free_entry(cyrinx_link_t *link) {
    for (uint32_t i = 0; i < TX_QUEUE_MESSAGES; i++) {
        if (link->inflight[i].handle == 0) {
            return &link->inflight[i];
        }
    }
    return NULL;
}

static uint64_t message_transfer(const cyrinx_link_t *link, uint32_t message_id) {
    if (message_id == 0) {
        return 0;
    }
    for (uint32_t i = 0; i < MAX_XFERS; i++) {
        const xfer_t *x = &link->xfers[i];
        if (x->used && x->direction == CYRINX_LINK_DIRECTION_OUTBOUND && x->message_id == message_id) {
            return x->id;
        }
    }
    return 0;
}

/* The outbound transfer a bulk frame carries, from the engine's own header on
 * its first block. */
static uint64_t frame_transfer(const cyrinx_link_t *link, const uint8_t *frame) {
    session_block_t header;
    return session_block_decode(frame, &header) == SESSION_WIRE_DATA
               ? message_transfer(link, header.message_id)
               : 0;
}

/* The message id of the short text a control frame carries, alone or in a
 * bundle; 0 when it carries none. */
static uint32_t text_message(const uint8_t *bytes, uint32_t length) {
    session_part_t parts[SESSION_BUNDLE_PARTS] = {{bytes, length}};
    uint32_t bundled = session_bundle_decode(bytes, length, parts);
    for (uint32_t i = 0; i < (bundled == 0 ? 1u : bundled); i++) {
        if ((parts[i].data[0] & 0x0Fu) == SESSION_WIRE_TEXT && parts[i].length > SESSION_WIRE_TEXT_OVERHEAD) {
            return get16(parts[i].data + 4);
        }
    }
    return 0;
}

/* Hand one engine transmission to the bearer. */
/* The last sample of the item's last starting tick, 0 for any. Checked again
 * where its first sample is rendered: the worker may stall in between. */
static uint64_t last_start(const pending_tx_t *item) {
    return item->start_by == 0 ? 0 : (item->start_by + 1u) * CYRINX_LINK_SAMPLES_PER_TICK - 1u;
}

static bool transmit(cyrinx_link_t *link, const pending_tx_t *item) {
    link->stats.transmissions++;
    if (item->kind == TX_ENGINE && link->crx != NULL) {
        const bool text = text_class(item->control_class);
        uint32_t cls = text || item->control_class == CYRINX_CONTROL_CLASS_CAPABILITY
                           ? item->control_class
                           : CYRINX_CONTROL_CLASS_BEACON;
        const uint8_t *bytes = item->bytes;
        uint8_t body[CYRINX_SESSION_TEXT_MAX];
        if (text) {
            uint64_t got = 0;
            if (cyrinx_session_read_tx(link->engine, item->epoch, item->token, body, sizeof(body), &got) !=
                    CYRINX_STATUS_OK ||
                got != item->length) {
                return false;
            }
            bytes = body;
        }
        size_t written = 0;
        if (cyrinx_control_encode(link->cfg.control_geometry, cls, bytes, item->length,
                                  link->ctl_pcm + link->cfg.lead_in_samples,
                                  (size_t)(link->ctl_capacity - link->cfg.lead_in_samples),
                                  &written) != CYRINX_STATUS_OK) {
            return false;
        }
        memset(link->ctl_pcm, 0, link->cfg.lead_in_samples * sizeof(float));
        uint64_t total = link->cfg.lead_in_samples + (uint64_t)written;
        uint64_t tail = link->ctl_capacity - total < link->cfg.tail_samples ? link->ctl_capacity - total
                                                                            : link->cfg.tail_samples;
        memset(link->ctl_pcm + total, 0, (size_t)tail * sizeof(float));
        link->ctl_item = *item;
        link->ctl_transfer = message_transfer(link, text_message(bytes, item->length));
        link->ctl_content = content_of(bytes, item->length);
        xfer_t *owner = xfer_by_id(link, link->ctl_transfer);
        if (owner != NULL) {
            owner->on_air = 1;
        }
        link->ctl_len = total + tail;
        link->ctl_start_by = last_start(item);
        link->ctl_pos = 0;
        atomic_store_explicit(&link->ctl_first_pub, 0, memory_order_relaxed);
        atomic_store_explicit(&link->ctl_cancel, 0, memory_order_relaxed);
        atomic_store_explicit(&link->ctl_state, CTL_ARMED, memory_order_release);
        return true;
    }
    inflight_t *f = inflight_free_entry(link);
    if (f == NULL) {
        return false;
    }
    uint8_t *p = link->frame_buf;
    size_t length;
    const cyrinx_profile_v2_t *profile = &link->tx_profile;
    memset(p, 0, link->tx_payload_cap);
    if (item->kind == TX_ENGINE) {
        p[0] = ENVELOPE_MAGIC;
        p[1] = KIND_ENGINE;
        put16(p + 2, item->length);
        memcpy(p + 4, item->bytes, item->length);
        put32(p + 4 + item->length, cyrinx_bulk_crc32(p, 4u + item->length));
        length = 8u + item->length;
    } else {
        /* The engine's frame for this profile, read while its effect is in
         * flight; its length must be this profile's whole payload. */
        uint64_t got = 0;
        uint32_t payload = link->tx_payload;
        if (link->short_payload != 0 && item->profile_id == SHORT_PROFILE) {
            profile = &link->short_profile;
            payload = link->short_payload;
        } else if (link->sturdy_payload != 0 && item->profile_id == STURDY_PROFILE) {
            profile = &link->sturdy_profile;
            payload = link->sturdy_payload;
        } else if (link->fast_payload != 0 && item->profile_id == FAST_PROFILE) {
            profile = &link->fast_profile;
            payload = link->fast_payload;
        } else if (item->profile_id != link->cfg.tx_profile_id) {
            return false;
        }
        if (item->length != payload ||
            cyrinx_session_read_tx(link->engine, item->epoch, item->token, p, link->tx_payload_cap, &got) !=
                CYRINX_STATUS_OK ||
            got != payload) {
            return false;
        }
        length = (size_t)got;
    }
    uint64_t handle = 0;
    if (cyrinx_internal_stream_tx_enqueue(link->tx, profile, p, length, last_start(item), &handle) !=
        CYRINX_STATUS_OK) {
        return false;
    }
    memset(f, 0, sizeof(*f));
    f->handle = handle;
    f->kind = item->kind;
    /* Not of a message's envelope: over data that ends in its own CRC-32 another says little. */
    f->content = item->kind == TX_ENGINE ? content_of(item->bytes, item->length) : content_of(p, BLOCK_BYTES);
    f->epoch = item->epoch;
    f->token = item->token;
    f->transfer = item->kind == TX_BULK ? frame_transfer(link, p) : 0;
    return true;
}

static void transmit_done(cyrinx_link_t *link, uint64_t epoch, uint64_t token, bool ok) {
    cyrinx_session_input_t in;
    input_init(&in, CYRINX_SESSION_INPUT_TX_DONE, link->now);
    in.epoch = epoch;
    in.token = token;
    in.status = ok ? CYRINX_STATUS_OK : CYRINX_STATUS_ERR_STATE;
    (void)engine_step(link, &in, NULL);
}

static bool channel_clear(const cyrinx_link_t *link) {
    return !link->carrier && link->now >= link->busy_until && link->now >= link->sensed_until;
}

/* Hand the engine's oldest waiting transmission to the bearer. The engine
 * decides what to send and when (turns); the link only waits while a foreign
 * frame is being received or within the guard after one. */
static void pump_transmit(cyrinx_link_t *link) {
    while (link->pend_count > 0) {
        /* Dropped even while the channel is busy: the engine sends nothing
         * else until this frame is reported done. A responder's frame that
         * waited past its lease would play in the initiator's turn. */
        pending_tx_t item = link->pending[link->pend_head];
        if (!item.obsolete && (item.start_by == 0 || link->now <= item.start_by)) {
            break;
        }
        link->pend_head = (link->pend_head + 1u) % CYRINX_LINK_MAX_PENDING_TX;
        link->pend_count--;
        transmit_done(link, item.epoch, item.token, false);
    }
    if (link->closing || link->lifecycle != CYRINX_SESSION_LIFECYCLE_RUNNING || transmitter_busy(link) ||
        !channel_clear(link) || link->pend_count == 0) {
        return;
    }
    pending_tx_t item = link->pending[link->pend_head];
    link->pend_head = (link->pend_head + 1u) % CYRINX_LINK_MAX_PENDING_TX;
    link->pend_count--;
    if (!transmit(link, &item)) {
        transmit_done(link, item.epoch, item.token, false);
    }
}

/* stream_tx clock position to the link's render clock. Valid while no MFSK
 * control frame can have played since the message (see docs/LIVE_LINK.md). */
static uint64_t tx_to_link(cyrinx_link_t *link, uint64_t tx_position) {
    return tx_position + atomic_load_explicit(&link->ctl_total, memory_order_relaxed);
}

static void handle_tx_event(cyrinx_link_t *link, const cyrinx_stream_tx_event_t *ev) {
    inflight_t *f = NULL;
    for (uint32_t i = 0; i < TX_QUEUE_MESSAGES; i++) {
        if (link->inflight[i].handle == ev->message) {
            f = &link->inflight[i];
            break;
        }
    }
    if (f == NULL) {
        return;
    }
    if (ev->kind == CYRINX_STREAM_TX_EVENT_FIRST_SAMPLE) {
        uint64_t first = tx_to_link(link, ev->sample_index);
        history_open(link, first, f);
        xfer_t *owner = xfer_by_id(link, f->transfer);
        if (owner != NULL) {
            owner->sample_first = owner->sample_first == 0 ? first : owner->sample_first;
            owner->on_air = 1;
        }
        return;
    }
    if (ev->kind != CYRINX_STREAM_TX_EVENT_COMPLETED && ev->kind != CYRINX_STREAM_TX_EVENT_CANCELLED) {
        return;
    }
    bool ok = ev->kind == CYRINX_STREAM_TX_EVENT_COMPLETED;
    uint64_t first = tx_to_link(link, ev->rendered_first);
    /* A completed frame ends with its tail. */
    uint64_t end = ok ? tx_to_link(link, ev->sample_index) : first + ev->rendered_count;
    if (ev->rendered_count > 0) {
        history_close(link, first, end, first, f->content);
        link->last_activity = link->now;
        xfer_t *owner = xfer_by_id(link, f->transfer);
        if (owner != NULL) {
            owner->sample_end = end;
            owner->on_air = 0;
        }
    }
    inflight_t entry = *f;
    f->handle = 0;
    transmit_done(link, entry.epoch, entry.token, ok);
}

static void poll_transmitter(cyrinx_link_t *link) {
    cyrinx_stream_tx_event_t ev;
    for (uint32_t guard = 0; guard < TX_QUEUE_MESSAGES * CYRINX_STREAM_TX_EVENTS_PER_MESSAGE; guard++) {
        memset(&ev, 0, sizeof(ev));
        ev.struct_size = CYRINX_STREAM_TX_EVENT_V1_SIZE;
        ev.abi_version = CYRINX_STREAM_TX_EVENT_ABI_VERSION;
        if (cyrinx_stream_tx_poll_event(link->tx, &ev) != CYRINX_STATUS_OK) {
            break;
        }
        handle_tx_event(link, &ev);
    }
    if (link->crx != NULL && atomic_load_explicit(&link->ctl_state, memory_order_acquire) == CTL_DONE) {
        pending_tx_t item = link->ctl_item;
        bool ok = link->ctl_pos == link->ctl_len;
        if (link->ctl_end > link->ctl_first) {
            /* Cancelled or dropped in its lead-in, it made no sound. */
            const bool sounded = link->ctl_pos > link->cfg.lead_in_samples;
            history_close(link, link->ctl_first, link->ctl_end,
                          sounded ? link->ctl_first + link->cfg.lead_in_samples : NO_END, link->ctl_content);
            link->last_activity = link->now;
        }
        xfer_t *owner = xfer_by_id(link, link->ctl_transfer);
        if (owner != NULL) {
            if (link->ctl_end > link->ctl_first) {
                owner->sample_first = owner->sample_first == 0 ? link->ctl_first : owner->sample_first;
                owner->sample_end = link->ctl_end;
            }
            owner->on_air = 0;
        }
        atomic_store_explicit(&link->ctl_first_pub, 0, memory_order_relaxed);
        atomic_store_explicit(&link->ctl_state, CTL_IDLE, memory_order_release);
        transmit_done(link, item.epoch, item.token, ok);
    }
}

static void channel_activity(cyrinx_link_t *link, uint64_t airtime_ticks) {
    uint64_t hold = airtime_ticks > link->cfg.turn_guard_ticks ? airtime_ticks : link->cfg.turn_guard_ticks;
    uint64_t until = add_ticks(link->now, hold);
    link->busy_until = until > link->busy_until ? until : link->busy_until;
    link->last_activity = link->now;
}

/* A sound that began at `chirp` has only been sensed. What an earlier one was given stays. */
static void channel_sensed(cyrinx_link_t *link, uint64_t chirp, uint64_t airtime_ticks) {
    link->busy_until = link->sensed_until > link->busy_until ? link->sensed_until : link->busy_until;
    link->sensed_chirp = chirp;
    link->sensed_until = add_ticks(link->now, airtime_ticks);
    link->last_activity = link->now;
}

/* The frame from sample `start` to `end` has been read. The time the channel was held for that very sound,
 * and for no other, is over: only the guard is left of it, counted from the end. */
static void channel_read(cyrinx_link_t *link, uint64_t start, uint64_t end) {
    const uint64_t apart =
        start > link->sensed_chirp ? start - link->sensed_chirp : link->sensed_chirp - start;
    if (apart <= CYRINX_STREAM_RX_PEAK_SEARCH_LAGS) {
        link->sensed_until = 0;
    }
    const uint64_t passed = link->capture_now > end ? samples_to_ticks(link->capture_now - end) : 0;
    const uint64_t guard = link->cfg.turn_guard_ticks;
    const uint64_t until = add_ticks(link->now, passed < guard ? guard - passed : 0);
    link->busy_until = until > link->busy_until ? until : link->busy_until;
    link->last_activity = link->now;
}

static void engine_control_received(cyrinx_link_t *link, const uint8_t *data, size_t len,
                                    uint64_t airtime_ticks) {
    if (link->lifecycle != CYRINX_SESSION_LIFECYCLE_RUNNING) {
        return;
    }
    cyrinx_session_input_t in;
    input_init(&in, CYRINX_SESSION_INPUT_CONTROL_RECEIVED, link->now);
    in.epoch = link->epoch;
    in.data = data;
    in.data_len = len;
    in.arg0 = airtime_ticks > UINT32_MAX ? UINT32_MAX : (uint32_t)airtime_ticks;
    (void)engine_step(link, &in, NULL);
}

/* The own transmission that a chirp at `start` begins, NULL when it is not known to be our own: one that
 * starts where our sound is heard, by the delay measured on this run's own beacons. The receiver then waits
 * past the end of the self gate, because the frame ends that much later too. Only the start counts: any
 * other chirp, also one inside our transmission, may be a device that sends at the same time. */
static const interval_t *own_transmission(const cyrinx_link_t *link, uint64_t start) {
    for (uint32_t i = 0; i < CYRINX_LINK_TX_HISTORY && link->own_delay != NO_END; i++) {
        const interval_t *h = &link->history[i];
        if (!h->used || h->sound == NO_END) {
            continue;
        }
        const uint64_t heard = as_captured(link, h->sound) + link->own_delay;
        if (start + OWN_SOUND_SLACK >= heard && start <= heard + OWN_SOUND_SLACK) {
            return h;
        }
    }
    return NULL;
}

/* The same for a bulk receiver's chirp. With two receive profiles the receiver of the other profile stays
 * pending on every own frame, so until the delay is known one of up to the margin is assumed. */
static bool own_bulk_chirp(const cyrinx_link_t *link, uint64_t start) {
    if (link->own_delay != NO_END || link->bulk_count < 2) {
        return own_transmission(link, start) != NULL;
    }
    const uint64_t late = (uint64_t)link->cfg.lead_in_samples + link->cfg.self_gate_margin_samples;
    for (uint32_t i = 0; i < CYRINX_LINK_TX_HISTORY; i++) {
        const interval_t *h = &link->history[i];
        const uint64_t first = as_captured(link, h->first);
        if (h->used && h->sound != NO_END && start + CYRINX_STREAM_RX_PEAK_SEARCH_LAGS >= first &&
            start <= first + late) {
            return true;
        }
    }
    return false;
}

/* Where our own control frame whose chirp was found at `chirp` ends as heard, 0 when it is not what the
 * receiver awaits. The receiver tries the lengths a frame can have in turn, so a frame of which it awaits
 * more than ours is long is another device's, or our own and damaged. */
static uint64_t own_control_end(const cyrinx_link_t *link, uint64_t chirp, uint64_t awaited) {
    const interval_t *h = own_transmission(link, chirp);
    if (h == NULL || h->end == NO_END || h->end - h->sound <= link->cfg.tail_samples) {
        return 0;
    }
    const uint64_t length = h->end - h->sound - link->cfg.tail_samples;
    return awaited <= length ? chirp + length : 0;
}

static bool own_beacon(const cyrinx_link_t *link, const session_beacon_t *beacon) {
    return beacon->sender == link->local_wire && beacon->nonce == link->local_nonce;
}

/* Whether a frame that was read at `start` is one we sent. Its bytes show it, wherever it lies: a peer's
 * answer may overlap our own sound's place when that is not known well. If it is ours and may have been
 * heard directly, note how late. `content` is 0 when it could not be read or is more than we take: then
 * only its place is left. */
static bool own_frame(cyrinx_link_t *link, uint32_t content, uint64_t start, uint64_t end) {
    if (content == 0) {
        return self_gated(link, start, end);
    }
    const int64_t margin = link->cfg.self_gate_margin_samples;
    const int64_t longest = margin > (int64_t)MAX_PLAYOUT_DELAY ? margin : (int64_t)MAX_PLAYOUT_DELAY;
    int64_t late = INT64_MAX; /* of the last one that can have been heard here */
    bool own = false;
    for (uint32_t i = 0; i <= CYRINX_LINK_TX_HISTORY; i++) {
        uint64_t sound = NO_END;
        if (i < CYRINX_LINK_TX_HISTORY) {
            const interval_t *h = &link->history[i];
            sound = h->used && h->content == content ? h->sound : NO_END;
        } else if (link->crx != NULL && link->ctl_content == content) {
            /* A control frame whose tail is still being rendered is not in the history yet. */
            const uint64_t pub = atomic_load_explicit(&link->ctl_first_pub, memory_order_acquire);
            sound = pub != 0 ? pub - 1u + link->cfg.lead_in_samples : NO_END;
        }
        if (sound == NO_END) {
            continue;
        }
        own = true;
        const int64_t behind = (int64_t)start - (int64_t)as_captured(link, sound);
        if (behind >= -(int64_t)CYRINX_STREAM_RX_PEAK_SEARCH_LAGS && behind <= longest && behind < late) {
            late = behind;
        }
    }
    if (late != INT64_MAX && start >= link->open_capture_pos) {
        link->own_delay = late > 0 ? (uint64_t)late : 0;
    }
    return own;
}

/* Ticks from this service call's clock reading until the capture reaches `end`, rounded up. */
static uint64_t ticks_until(const cyrinx_link_t *link, uint64_t end) {
    return end > link->capture_now ? samples_to_ticks(end - link->capture_now - 1u) + 1u : 0u;
}

/* The airtime to report with a frame that has been read, so that the engine's clock less this is never
 * before the frame began. Capture that runs beside the worker can complete a frame past the clock this
 * pass reads by. */
static uint64_t airtime_heard(const cyrinx_link_t *link, uint64_t start, uint64_t end) {
    uint64_t air = samples_to_ticks(end - start);
    uint64_t ahead = ticks_until(link, end);
    return air > ahead ? air - ahead : 0u;
}

/* An engine control message. A beacon with our wire id and our nonce is our
 * own echo; the same id with another nonce is a collision the engine must
 * see. Other own messages heard back are recognized by the engine (the
 * direction bit of message ids, the association's sender). */
static void engine_message(cyrinx_link_t *link, const uint8_t *body, size_t len, uint64_t airtime_ticks) {
    session_beacon_t beacon;
    if (session_beacon_decode(body, len, &beacon) && own_beacon(link, &beacon)) {
        link->stats.self_frames_by_id++;
        return;
    }
    /* An empty message would read as sound still to come. */
    engine_control_received(link, body, len, len > 0 ? airtime_ticks : 0);
}

/* A frame that carries nothing for this link: still channel activity, and over. */
static void foreign_frame(cyrinx_link_t *link, uint64_t *counter) {
    (*counter)++;
    channel_activity(link, 0);
    engine_control_received(link, NULL, 0, 0);
}

/* An engine bulk frame: every block with its CRC result, bounded before the
 * engine reads a byte. */
static void bulk_frame(cyrinx_link_t *link, const cyrinx_stream_rx_event_t *ev, uint32_t blocks,
                       uint64_t airtime_ticks) {
    channel_read(link, ev->frame_start_sample, ev->frame_end_sample);
    if (link->lifecycle != CYRINX_SESSION_LIFECYCLE_RUNNING) {
        return;
    }
    if (link->rx_filter != NULL) {
        link->rx_filter(link->rx_filter_context, link->rx_payload, link->rx_validity, blocks, BLOCK_BYTES);
    }
    uint32_t bad = 0;
    for (uint32_t i = 0; i < blocks; i++) {
        bad += link->rx_validity[i] == 0 ? 1u : 0u;
    }
    if (bad > 0) {
        link->stats.fragments_damaged++;
    }
    cyrinx_session_input_t in;
    input_init(&in, CYRINX_SESSION_INPUT_BULK_RECEIVED, link->now);
    in.epoch = link->epoch;
    in.data = link->rx_payload;
    in.data_len = (uint64_t)blocks * BLOCK_BYTES;
    in.aux = link->rx_validity;
    in.aux_len = blocks;
    in.arg0 = airtime_ticks > UINT32_MAX ? UINT32_MAX : (uint32_t)airtime_ticks;
    in.arg1 = BLOCK_BYTES;
    in.value = ev->profile_id;
    (void)engine_step(link, &in, NULL);
}

/* The control receiver has found a chirp, no earlier than *out_from, and is locating or awaiting its
 * frame. */
static bool control_pending(const cyrinx_link_t *link, uint64_t *out_from) {
    cyrinx_control_rx_snapshot_t c;
    memset(&c, 0, sizeof(c));
    c.struct_size = CYRINX_CONTROL_RX_SNAPSHOT_V1_SIZE;
    c.abi_version = CYRINX_CONTROL_RX_SNAPSHOT_ABI_VERSION;
    if (cyrinx_control_rx_snapshot(link->crx, &c) != CYRINX_STATUS_OK ||
        c.state == CYRINX_CONTROL_RX_STATE_SEARCHING) {
        return false;
    }
    *out_from = c.search_position;
    return true;
}

/* Whether a frame without a valid block is a control frame that a bulk receiver mistook for one of its
 * own. The longest control frames outlast a bulk frame, so theirs may still be arriving; the control
 * receiver holds the channel then. */
static bool mistaken_control(const cyrinx_link_t *link, const cyrinx_stream_rx_event_t *ev) {
    uint64_t pending_from = 0, control_end = 0;
    return link->crx != NULL &&
           ((control_pending(link, &pending_from) && pending_from < ev->frame_end_sample) ||
            in_heard_control(link, ev->frame_start_sample, &control_end));
}

/* Whether a bulk chirp found at `chirp` lies in our own control frame as heard back, or in what the room
 * makes of it for OWN_RINGING after that. Taken for a peer's data frame, that would keep us quiet for as long
 * as one lasts. */
static bool rings_after_own_control(const cyrinx_link_t *link, uint64_t chirp) {
    for (uint32_t i = 0; i < CYRINX_LINK_TX_HISTORY && link->own_delay != NO_END; i++) {
        const interval_t *h = &link->history[i];
        if (!h->used || h->bulk != 0 || h->sound == NO_END || h->end == NO_END) {
            continue;
        }
        const uint64_t from = as_captured(link, h->sound) + link->own_delay;
        const uint64_t end = as_captured(link, h->end) + link->own_delay - link->cfg.tail_samples;
        if (chirp + CYRINX_STREAM_RX_PEAK_SEARCH_LAGS >= from && chirp < end + OWN_RINGING) {
            return true;
        }
    }
    return false;
}

/* What to make of such a chirp: 0 if nothing but it was heard, 1 if a data frame follows it, whose sender had
 * not heard our frame, and -1 as long as that is not known. */
static int follows_own_control(cyrinx_link_t *link, uint32_t r, uint64_t chirp) {
    if (link->rung.used == 0 || link->rung.first != chirp || link->rung.content != r) {
        const int found = cyrinx_internal_stream_rx_has_symbols(link->bulk[r].rx, chirp);
        if (found < 0) {
            return found;
        }
        memset(&link->rung, 0, sizeof(link->rung));
        link->rung.used = 1;
        link->rung.first = chirp;
        link->rung.content = r;
        link->rung.bulk = (uint32_t)found;
    }
    return (int)link->rung.bulk;
}

/* Such a chirp once it is known that no data frame follows it. */
static bool nothing_follows_own(cyrinx_link_t *link, uint32_t r, uint64_t chirp, uint64_t *out_resume) {
    if (!rings_after_own_control(link, chirp) || follows_own_control(link, r, chirp) != 0) {
        return false;
    }
    *out_resume = chirp + CYRINX_BULK_CHIRP_LEN;
    return true;
}

/* A frame receiver `r` found, with its payload and validity in the link's buffers. `control`: without a
 * valid block it is taken for a control frame. */
static void handle_frame(cyrinx_link_t *link, uint32_t r, const cyrinx_stream_rx_event_t *ev, bool control) {
    link->stats.frames_received++;
    const uint8_t *p = link->rx_payload;
    const uint32_t len = get16(p + 2);
    if (link->rx_validity[0] == CYRINX_COMBINE_ADDED && p[0] == ENVELOPE_MAGIC) {
        link->rx_validity[0] = 0; /* maybe an earlier message, at this one's time */
    }
    /* A block read by adding up copies may be one of another frame: it doesn't say which frame this is. */
    const bool first = link->rx_validity[0] == 1;
    const bool envelope = first && p[0] == ENVELOPE_MAGIC;
    /* On the MFSK bearer control messages do not come in bulk frames. */
    const bool message = envelope && link->crx == NULL && p[1] == KIND_ENGINE &&
                         len <= CYRINX_SESSION_CONTROL_MAX &&
                         get32(p + 4 + len) == cyrinx_bulk_crc32(p, 4u + len);
    const uint32_t content = message ? content_of(p + 4, len) : first ? content_of(p, BLOCK_BYTES) : 0;
    /* Without the first block, a later one still says who sent it. */
    bool peers = false;
    for (uint32_t i = 0; content == 0 && i < ev->blocks_total && i < link->bulk[r].blocks; i++) {
        peers = peers || (link->rx_validity[i] == 1 &&
                          session_transfer_from_peer(link->engine, p + (size_t)i * BLOCK_BYTES));
    }
    if (!peers && own_frame(link, content, ev->frame_start_sample, ev->frame_end_sample)) {
        link->stats.self_frames_gated++;
        return;
    }
    if (ev->frame_start_sample < link->open_capture_pos) {
        link->stats.frames_ignored++; /* began before this run's bearer opened */
        return;
    }
    uint64_t air = airtime_heard(link, ev->frame_start_sample, ev->frame_end_sample);
    uint32_t blocks = ev->blocks_total < link->bulk[r].blocks ? ev->blocks_total : link->bulk[r].blocks;
    uint32_t valid = 0;
    for (uint32_t i = 0; i < blocks; i++) {
        valid += link->rx_validity[i] != 0 ? 1u : 0u;
    }
    if (valid == 0 && control) {
        link->stats.frames_ignored++;
        return;
    }
    uint64_t unused;
    if (valid == 0 && nothing_follows_own(link, r, ev->frame_start_sample, &unused)) {
        return; /* nobody sent one */
    }
    if (valid == 0 && link->peer_control.used && ev->frame_start_sample >= link->peer_control.end) {
        session_frame_unread(link->engine); /* the one reported next */
    }
    if (ev->status != CYRINX_STATUS_OK || blocks == 0 || ev->payload_bytes < (uint64_t)blocks * BLOCK_BYTES) {
        foreign_frame(link, &link->stats.frames_unparsed);
        return;
    }
    if (valid > 0) {
        link->read_bulk =
            (interval_t){.first = ev->frame_start_sample, .end = ev->frame_end_sample, .used = 1};
    }
    if (envelope) {
        if (!message) {
            foreign_frame(link, &link->stats.frames_unparsed);
            return;
        }
        channel_read(link, ev->frame_start_sample, ev->frame_end_sample);
        engine_message(link, p + 4, len, air);
        return;
    }
    /* Nothing to read may be no frame at all, so it does not hold the channel for as long again. If it was
     * the peer's and another follows, that one is sensed. */
    bulk_frame(link, ev, blocks, valid > 0 ? air : 0u);
}

static void note_failure(cyrinx_link_t *link, cyrinx_abi_status_t status) {
    if (link->service_status == CYRINX_STATUS_OK) {
        link->service_status = status;
    }
}

/* Take what the control receiver has, remembering where each frame lay. False when it holds more than
 * fits, so the caller must come again. */
static bool collect_control(cyrinx_link_t *link) {
    link->report_count = 0;
    link->report_next = 0;
    if (link->crx == NULL) {
        return true;
    }
    for (uint32_t loop = 0; loop < MAX_RX_LOOPS; loop++) {
        cyrinx_abi_status_t st = cyrinx_control_rx_process(link->crx);
        if (st != CYRINX_STATUS_OK && st != CYRINX_STATUS_ERR_BUSY) {
            note_failure(link, st);
        }
        for (uint32_t guard = 0; guard <= CYRINX_CONTROL_RX_MAX_QUEUED_EVENTS; guard++) {
            if (link->report_count == CONTROL_REPORTS) {
                return false;
            }
            cyrinx_control_rx_event_t *cev = &link->reports[link->report_count];
            memset(cev, 0, sizeof(*cev));
            cev->struct_size = CYRINX_CONTROL_RX_EVENT_SIZE;
            cev->abi_version = CYRINX_CONTROL_RX_EVENT_ABI_VERSION;
            if (cyrinx_control_rx_drain(link->crx, cev) != CYRINX_STATUS_OK) {
                break;
            }
            if (cev->kind != CYRINX_CONTROL_RX_EVENT_MESSAGE) {
                continue;
            }
            link->heard[link->heard_next].first = cev->frame_start_sample;
            link->heard[link->heard_next].end = cev->frame_end_sample;
            link->heard[link->heard_next].used = 1;
            link->heard_next = (link->heard_next + 1u) % HEARD_CONTROL;
            link->report_count++;
        }
        if (st != CYRINX_STATUS_ERR_BUSY) {
            break;
        }
    }
    return true;
}

static int32_t hundredths(double db) {
    return (int32_t)lround(100.0 * fmin(fmax(db, -1000.0), 1000.0));
}

static void note_clarity(cyrinx_link_t *link, double snr_db) {
    link->heard_db[link->heard_count++ % FAST_HEARD] = snr_db;
    double lowest;
    double highest;
    if (heard_range(link, &lowest, &highest) > 0) {
        link->stats.heard_least_cdb = hundredths(lowest);
        link->stats.heard_most_cdb = hundredths(highest);
    }
    if (link->sturdy_payload != 0) {
        session_prefer_sturdy(link->engine, prefers_sturdy(link));
    }
}

/* Handle the collected control frames that ended at or before `until`. */
static void handle_control(cyrinx_link_t *link, uint64_t until) {
    while (link->report_next < link->report_count &&
           link->reports[link->report_next].frame_end_sample <= until) {
        const cyrinx_control_rx_event_t *cev = &link->reports[link->report_next++];
        link->stats.control_received++;
        if (cev->frame_start_sample < link->open_capture_pos) {
            link->stats.frames_ignored++; /* began before this run's bearer opened */
            continue;
        }
        uint32_t len = cev->payload_len <= CYRINX_CONTROL_MAX_PAYLOAD_BYTES &&
                               cev->payload_len <= CYRINX_SESSION_TEXT_MAX
                           ? cev->payload_len
                           : 0;
        if (own_frame(link, content_of(cev->payload, len), cev->frame_start_sample, cev->frame_end_sample)) {
            link->stats.self_frames_gated++;
            continue;
        }
        channel_read(link, cev->frame_start_sample, cev->frame_end_sample);
        uint64_t heard = session_peer_heard(link->engine);
        /* Before the message is handled, since what goes out in answer is chosen there. */
        const bool connected = link->conn.state == CYRINX_LINK_CONNECTION_ACTIVE;
        if (connected && session_from_peer(link->engine, cev->payload, len)) {
            note_clarity(link, cev->effective_snr_db);
        }
        engine_message(link, cev->payload, len,
                       airtime_heard(link, cev->frame_start_sample, cev->frame_end_sample));
        session_beacon_t beacon;
        if (link->conn.state != CYRINX_LINK_CONNECTION_ACTIVE &&
            session_beacon_decode(cev->payload, len, &beacon)) {
            heard_other(link, beacon.sender); /* most likely the one it will connect to */
            note_clarity(link, cev->effective_snr_db);
        }
        if (session_peer_heard(link->engine) != heard) {
            link->peer_control.first = cev->frame_start_sample;
            link->peer_control.end = cev->frame_end_sample;
            link->peer_control.used = 1;
            if (!connected) {
                note_clarity(link, cev->effective_snr_db);
            }
        }
    }
}

/* ---- Two receive profiles ----
 *
 * The desk profiles share a chirp, so both receivers find every frame and the
 * one with the wrong profile decodes no valid block of it. That says nothing
 * about the frame, so:
 *   - a frame with a valid block is handled at once, as with one receiver, and
 *     the other receiver skips it (or what it made of it is dropped);
 *   - a frame without one waits, and so does the receiver that found it, until
 *     the other receiver is past its chirp or could not read it either. Then
 *     the result of the receiver that last read the peer is handled, and the
 *     other's is dropped. So what an unreadable frame does is what it would
 *     have done with that receiver alone, only later when the other receiver's
 *     frame is longer.
 * A receiver already takes a chirp inside a frame it delivered, with no valid
 * block, as an echo; `handled` applies the same rule across receivers. */

static bool same_chirp(uint64_t a, uint64_t b) {
    return (a > b ? a - b : b - a) <= CYRINX_STREAM_RX_PEAK_SEARCH_LAGS;
}

/* Whether `start` is the chirp of, or inside, a frame handled for the other receiver. */
static bool inside_handled(const cyrinx_link_t *link, uint32_t r, uint64_t start) {
    for (uint32_t i = 0; i < READ_HISTORY; i++) {
        const frame_span_t *h = &link->handled[i];
        if (h->end != 0 && h->receiver != r &&
            (same_chirp(start, h->start) ||
             (start >= h->start && start + CYRINX_STREAM_RX_WINDOW_LEAD_SAMPLES < h->end))) {
            return true;
        }
    }
    return false;
}

/* Whether the other receiver already read the frame of this chirp. */
static bool read_by_other(const cyrinx_link_t *link, uint32_t r, uint64_t start) {
    for (uint32_t i = 0; i < READ_HISTORY; i++) {
        const frame_span_t *h = &link->handled[i];
        if (h->end != 0 && h->read && h->receiver != r && same_chirp(start, h->start)) {
            return true;
        }
    }
    return false;
}

static void remember_handled(cyrinx_link_t *link, uint32_t r, const cyrinx_stream_rx_event_t *ev, bool read) {
    frame_span_t *h = &link->handled[link->handled_next];
    link->handled_next = (link->handled_next + 1u) % READ_HISTORY;
    h->start = ev->frame_start_sample;
    h->end = ev->frame_end_sample;
    h->receiver = r;
    h->read = read;
}

/* The other receiver did not read this frame either. */
static void handle_unread(cyrinx_link_t *link, uint32_t r) {
    unread_t *u = &link->unread[r];
    u->waiting = false;
    if (r != link->last_reader) {
        return; /* it says nothing about a frame of the peer's profile */
    }
    handle_control(link, u->event.frame_end_sample);
    memset(link->rx_payload, 0, link->rx_payload_cap);
    memset(link->rx_validity, 0, link->rx_blocks);
    /* A gap since then may have made the control receiver forget what it was receiving. */
    const bool control = u->control || mistaken_control(link, &u->event);
    if (!control) {
        /* What a control frame was mistaken for has no length of its own to remember. */
        remember_handled(link, r, &u->event, false);
    }
    handle_frame(link, r, &u->event, control);
}

static void frame_of_two(cyrinx_link_t *link, uint32_t r, const cyrinx_stream_rx_event_t *ev) {
    if (ev->status != CYRINX_STATUS_OK || ev->blocks_ok == 0) {
        link->unread[r].event = *ev;
        link->unread[r].control = mistaken_control(link, ev);
        link->unread[r].waiting = true; /* settled in this pass or a later one */
        return;
    }
    if (read_by_other(link, r, ev->frame_start_sample)) {
        return; /* two profiles alike enough to read one frame: once is enough */
    }
    remember_handled(link, r, ev, true);
    cyrinx_internal_stream_rx_read_elsewhere(link->bulk[r == 0 ? 1 : 0].rx, ev->frame_start_sample,
                                             ev->frame_end_sample);
    handle_control(link, ev->frame_end_sample);
    uint64_t own = link->stats.self_frames_gated + link->stats.self_frames_by_id;
    handle_frame(link, r, ev, false);
    if (link->stats.self_frames_gated + link->stats.self_frames_by_id == own) {
        link->last_reader = r; /* the peer's profile, not this end's own heard back */
    }
}

/* Handle or drop every waiting frame the other receiver is done with, and let
 * the receivers that have none go on. Returns whether one was stopped. Of two
 * waiting frames the earlier can always be settled, so both never wait for
 * each other. */
static bool settle_unread(cyrinx_link_t *link) {
    for (uint32_t r = 0; r < link->bulk_count; r++) {
        uint32_t other = r == 0 ? 1u : 0u;
        unread_t *u = &link->unread[r];
        if (!u->waiting) {
            continue;
        }
        uint64_t start = u->event.frame_start_sample;
        if (inside_handled(link, r, start)) {
            u->waiting = false;
        } else if (link->unread[other].waiting &&
                   same_chirp(link->unread[other].event.frame_start_sample, start)) {
            handle_unread(link, r); /* one of the two counts, whichever receiver comes first */
            handle_unread(link, other);
        } else if (!cyrinx_internal_stream_rx_may_read(link->bulk[other].rx, start)) {
            handle_unread(link, r);
        }
    }
    bool released = false;
    for (uint32_t r = 0; r < link->bulk_count; r++) {
        if (!link->unread[r].waiting && cyrinx_internal_stream_rx_release(link->bulk[r].rx)) {
            released = true;
        }
    }
    return released;
}

/* Drain the oldest event of receiver `r` into the link's buffers. */
static cyrinx_abi_status_t drain_bulk(cyrinx_link_t *link, uint32_t r, cyrinx_stream_rx_event_t *ev) {
    memset(ev, 0, sizeof(*ev));
    ev->struct_size = CYRINX_STREAM_RX_EVENT_V1_SIZE;
    ev->abi_version = CYRINX_STREAM_RX_EVENT_ABI_VERSION;
    /* No byte or validity flag of an earlier frame can reach the engine. */
    memset(link->rx_payload, 0, link->rx_payload_cap);
    memset(link->rx_validity, 0, link->rx_blocks);
    cyrinx_abi_status_t st = cyrinx_stream_rx_drain(link->bulk[r].rx, ev, link->rx_payload,
                                                    link->rx_payload_cap, link->rx_validity, link->rx_blocks);
    if (st != CYRINX_STATUS_OK && st != CYRINX_STATUS_ERR_NOT_FOUND) {
        note_failure(link, st);
    }
    return st;
}

/* The receiver whose oldest queued frame ended first, or bulk_count when no
 * frame is queued. Gap events on the way are discarded, as with one receiver. */
static uint32_t earliest_frame(cyrinx_link_t *link) {
    uint32_t best = link->bulk_count;
    uint64_t best_end = 0;
    for (uint32_t r = 0; r < link->bulk_count; r++) {
        cyrinx_stream_rx_event_t ev;
        cyrinx_abi_status_t st;
        do { /* with no buffers a gap is removed and a frame only looked at */
            memset(&ev, 0, sizeof(ev));
            ev.struct_size = CYRINX_STREAM_RX_EVENT_V1_SIZE;
            ev.abi_version = CYRINX_STREAM_RX_EVENT_ABI_VERSION;
            st = cyrinx_stream_rx_drain(link->bulk[r].rx, &ev, NULL, 0, NULL, 0);
        } while (st == CYRINX_STATUS_OK);
        if (st == CYRINX_STATUS_ERR_BUFFER_TOO_SMALL &&
            (best == link->bulk_count || ev.frame_end_sample < best_end)) {
            best = r;
            best_end = ev.frame_end_sample;
        }
    }
    return best;
}

/* Two receive profiles: whether a pending chirp of receiver `r` is the start,
 * or an echo of the start, of a frame the other receiver's result was handled
 * for, and so no sign of another device. */
static bool known_chirp(const cyrinx_link_t *link, uint32_t r, uint64_t start) {
    for (uint32_t i = 0; i < READ_HISTORY; i++) {
        const frame_span_t *h = &link->handled[i];
        if (h->end != 0 && h->receiver != r && start + CYRINX_STREAM_RX_PEAK_SEARCH_LAGS >= h->start &&
            start < h->start + CYRINX_BULK_CHIRP_LEN + CYRINX_BULK_GUARD) {
            return true;
        }
    }
    return false;
}

/* Whether the chirp located at `chirp` is that of our own data frame, heard back. Decoding it would take a
 * phone up to half a second, just when its next frame is due. For a peer's to be taken for it, more audio
 * must have been lost since our last control frame was heard than the data frame is long, and by the right
 * amount. */
static bool own_data_chirp(const cyrinx_link_t *link, uint64_t chirp, uint64_t *out_resume) {
    for (uint32_t i = 0; i < CYRINX_LINK_TX_HISTORY && link->own_delay != NO_END; i++) {
        const interval_t *h = &link->history[i];
        if (!h->used || h->bulk == 0 || h->sound == NO_END) {
            continue;
        }
        const uint64_t heard = as_captured(link, h->sound) + link->own_delay;
        if (chirp + 960u >= heard && chirp <= heard + OWN_DATA_SPAN) {
            *out_resume = chirp + CYRINX_BULK_CHIRP_LEN;
            return true;
        }
    }
    return false;
}

/* Where to search on from when the bulk chirp that `bulk` found at `chirp` is known not to be a bulk frame:
 * it lies in a control frame that was read, whoever sent it, or the peer has sent one since. False when it
 * may be one. It may not have been tried yet even as the shortest frame, which the peer can have sent before
 * the control frame. And lying where we expect our own sound shows nothing in general: the place can be wrong
 * by as much audio as was lost, and the frame would be lost. An own control frame that nobody could read only
 * costs time. Only at the start of our own data frame does the place count (own_data_chirp). */
static bool false_chirp(const bulk_rx_t *bulk, uint64_t chirp, uint64_t *out_resume) {
    return in_heard_control(bulk->link, chirp, out_resume) ||
           peer_spoke_since(bulk->link, chirp, bulk->least_samples, out_resume) ||
           own_data_chirp(bulk->link, chirp, out_resume) ||
           nothing_follows_own(bulk->link, (uint32_t)(bulk - bulk->link->bulk), chirp, out_resume);
}

/* The bulk receiver, before it gives up a frame that a gap in the capture cut off. A false chirp is
 * looked past, so that the audio behind it is still searched. Otherwise the peer goes on sending what
 * can no longer be received; note until when, because with a control receiver the channel was held only as
 * for a control frame. (A frame that began before this run counts too: it fills the channel.) */
static bool on_cut_frame(void *context, uint64_t chirp, bool located, uint64_t *out_resume) {
    bulk_rx_t *bulk = context;
    cyrinx_link_t *link = bulk->link;
    uint64_t resume = 0;
    if (false_chirp(bulk, chirp, &resume)) {
        *out_resume = resume;
        return located;
    }
    if (chirp + link->rx_frame_samples > bulk->cut_end) {
        bulk->cut_start = chirp;
        bulk->cut_end = chirp + link->rx_frame_samples;
    }
    return false;
}

/* After the receivers' frames have been handled: the frame that a gap cut off for one receiver may be
 * one the other had just read whole, and then there is nothing more to wait for. */
static void hold_cut_frame(cyrinx_link_t *link) {
    uint64_t end = 0;
    for (uint32_t r = 0; r < link->bulk_count; r++) {
        bulk_rx_t *b = &link->bulk[r];
        if (b->cut_end > end && !own_bulk_chirp(link, b->cut_start) &&
            !(link->bulk_count > 1 && known_chirp(link, r, b->cut_start))) {
            end = b->cut_end;
        }
        b->cut_end = 0;
    }
    uint64_t air = ticks_until(link, end);
    if (air > 0) {
        channel_activity(link, air);
        engine_control_received(link, NULL, 0, air);
    }
}

/* Look past false chirps at once: a real frame may already have started. A chirp that is not located yet
 * is left alone, because its position can still move, and so is a receiver that is `busy` and has more to
 * do first. True when a receiver was sent on. */
static bool dismiss_false_chirps(cyrinx_link_t *link, const bool *busy) {
    bool dismissed = false;
    for (uint32_t r = 0; r < link->bulk_count && link->crx != NULL; r++) {
        uint64_t chirp = 0, resume = 0;
        if (!busy[r] && cyrinx_internal_stream_rx_located(link->bulk[r].rx, &chirp) &&
            false_chirp(&link->bulk[r], chirp, &resume)) {
            cyrinx_internal_stream_rx_dismiss(link->bulk[r].rx, resume);
            dismissed = true;
        }
        /* As in peer_spoke_since, for chirps already tried as the shorter frames: only the longest is left.
         */
        const interval_t *h = &link->peer_control;
        if (!busy[r] && h->used &&
            cyrinx_internal_stream_rx_dismiss_waiting(link->bulk[r].rx, h->first, h->end)) {
            dismissed = true;
        }
    }
    return dismissed;
}

static void poll_bulk(cyrinx_link_t *link) {
    cyrinx_stream_rx_event_t ev;
    for (uint32_t loop = 0; loop < MAX_RX_LOOPS; loop++) {
        bool again = false;
        bool busy[MAX_BULK_RX] = {false};
        for (uint32_t r = 0; r < link->bulk_count; r++) {
            cyrinx_abi_status_t st = cyrinx_stream_rx_process(link->bulk[r].rx);
            if (st == CYRINX_STATUS_ERR_BUSY) {
                busy[r] = true;
                again = true;
            } else if (st != CYRINX_STATUS_OK) {
                note_failure(link, st);
            }
        }
        for (uint32_t guard = 0; guard <= link->bulk_count * CYRINX_STREAM_RX_MAX_QUEUED_EVENTS; guard++) {
            uint32_t r = link->bulk_count == 1 ? 0 : earliest_frame(link);
            if (r == link->bulk_count || drain_bulk(link, r, &ev) != CYRINX_STATUS_OK) {
                break;
            }
            if (ev.kind != CYRINX_STREAM_RX_EVENT_FRAME) {
                continue;
            }
            if (link->bulk_count == 1) {
                handle_control(link, ev.frame_end_sample);
                handle_frame(link, r, &ev, mistaken_control(link, &ev));
            } else {
                frame_of_two(link, r, &ev);
            }
        }
        if (link->bulk_count > 1 && settle_unread(link)) {
            again = true;
        }
        if (link->bulk_count == 1 || !(busy[0] || busy[1])) {
            hold_cut_frame(link); /* else the frame that explains the cut may still be to come */
        }
        if (dismiss_false_chirps(link, busy)) {
            again = true;
        }
        if (!again) {
            break;
        }
    }
}

/* The control receiver is run, and what it heard noted, before a bulk frame is handled: that decides
 * whether a bulk chirp was one, and the engine must be told of frames in the order they were sent, not
 * the order in which the receivers finish. */
static void poll_receivers(cyrinx_link_t *link) {
    for (uint32_t loop = 0; loop < MAX_RX_LOOPS; loop++) {
        const bool all = collect_control(link);
        poll_bulk(link);
        handle_control(link, UINT64_MAX);
        if (all) {
            break;
        }
    }
}

/* Carrier sense: a receiver has found a preamble that is not ours and is
 * waiting for the rest of the frame. With a control receiver, a chirp the bulk
 * receiver finds may prove to be a control frame. Until the control receiver
 * has had time to say so, the channel is held for a control frame's length and
 * then a little at a time; after that it is taken for a bulk frame. */
static void sense_carrier(cyrinx_link_t *link) {
    const uint64_t pos = atomic_load_explicit(&link->captured, memory_order_acquire);
    bool bulk = false;    /* a preamble was found: being located or awaiting its frame */
    bool sure = false;    /* a preamble that is no echo, as far as can be told */
    bool ringing = false; /* one that may be what follows_own_control is about */
    bool settled = false; /* one of them has outlasted any control frame */
    uint64_t end = 0;     /* where the last such frame ends */
    /* A frame may be a short one: so long at first, and then a little at a time. */
    const uint64_t awaited_bulk = link->short_payload != 0 ? link->rx_least_samples : link->rx_frame_samples;
    uint64_t control_chirp = 0, awaited = 0;
    bool control =
        link->crx != NULL && cyrinx_internal_control_rx_candidate(link->crx, &control_chirp, &awaited);
    const uint64_t own_end = control ? own_control_end(link, control_chirp, awaited) : 0;
    /* Taken for a new sound, an echo would hold back the answer to the frame it follows. */
    bool unsure = false;
    control = control && own_end == 0 && !echo_of_heard_frame(link, control_chirp, awaited != 0, &unsure);
    sure = control && !unsure;
    uint64_t first = control ? control_chirp : NO_END, last = control ? control_chirp : 0;
    for (uint32_t r = 0; r < link->bulk_count; r++) {
        uint64_t chirp = 0;
        /* Every one the receiver knows of: a real frame may have begun behind a false start. */
        for (uint32_t i = 0; cyrinx_internal_stream_rx_candidate(link->bulk[r].rx, i, &chirp); i++) {
            if (surely_in_heard_control(link, chirp) || own_bulk_chirp(link, chirp) ||
                (chirp >= control_chirp && chirp < own_end) ||
                (link->bulk_count > 1 && known_chirp(link, r, chirp))) {
                continue;
            }
            const int follows =
                rings_after_own_control(link, chirp) ? follows_own_control(link, r, chirp) : 1;
            if (follows == 0) {
                continue;
            }
            unsure = unsure || follows < 0;
            ringing = ringing || follows < 0;
            sure = sure || follows > 0;
            bulk = true;
            first = chirp < first ? chirp : first;
            last = chirp > last ? chirp : last;
            if (link->crx == NULL || pos >= chirp + link->control_max_samples + CONTROL_REPORT_DELAY) {
                settled = true;
                end = chirp + awaited_bulk > end ? chirp + awaited_bulk : end;
            }
        }
    }
    unsure = unsure && !sure;
    uint32_t sensed = settled ? CARRIER_LONG : (bulk || control ? CARRIER_SHORT : CARRIER_NONE);
    if (sensed != CARRIER_NONE && (transmitter_busy(link) || self_gated(link, pos, pos + 1u))) {
        sensed = CARRIER_NONE; /* our own signal, or too close to it to tell */
    }
    uint64_t air = 0;
    if (sensed > link->carrier) {
        if (link->pend_count > 0 && link->carrier == CARRIER_NONE) {
            link->stats.carrier_deferrals++; /* something was ready to go and now waits */
        }
        air = samples_to_ticks(sensed == CARRIER_LONG ? link->rx_frame_samples
                               : unsure               ? UNSURE_STEP
                                                      : link->control_frame_samples);
        if (sensed == CARRIER_LONG && link->crx != NULL) {
            /* part of the frame has already gone by */
            air = ticks_until(link, end);
            air = air > 0 ? air : 1u;
        }
    } else if (sensed != CARRIER_NONE && link->crx != NULL && link->now >= link->busy_until &&
               link->now >= link->sensed_until) {
        /* still going on: the engine must know */
        air = samples_to_ticks(unsure ? UNSURE_STEP : CONTROL_REPORT_DELAY);
    }
    if (air > 0) {
        if (last - first <= CYRINX_STREAM_RX_PEAK_SEARCH_LAGS) {
            channel_sensed(link, first, air);
        } else {
            /* As long as the channel is held: an engine that thinks it over sooner would answer. */
            air = air > link->cfg.turn_guard_ticks ? air : link->cfg.turn_guard_ticks;
            channel_activity(link, air);
        }
        /* What may only be our own frame ringing: the engine would wait for the peer once more. */
        if (!ringing || sure) {
            engine_control_received(link, NULL, 0, air);
        }
    }
    if (sensed != CARRIER_NONE) {
        link->last_activity = link->now;
    }
    link->carrier = sensed;
}

/* ======================================================================
 * 6. Service and public worker calls
 * ====================================================================== */

static void apply_send(cyrinx_link_t *link, command_t *cmd) {
    /* arg: the only connection it may go to, or 0 for whichever is active. */
    if (link->conn.state != CYRINX_LINK_CONNECTION_ACTIVE || (cmd->arg != 0 && cmd->arg != link->conn.id)) {
        emit_reject(link, cmd->id, CYRINX_STATUS_ERR_STATE, CYRINX_LINK_REASON_NOT_CONNECTED);
        return;
    }
    if (cmd->length == 0) {
        emit_reject(link, cmd->id, CYRINX_STATUS_ERR_INVALID_ARGUMENT, CYRINX_LINK_REASON_TOO_LARGE)->value =
            CYRINX_SESSION_REASON_TOO_LARGE; /* the engine carries no empty message */
        return;
    }
    memset(&link->pending_send, 0, sizeof(link->pending_send));
    link->pending_send.active = 1;
    link->pending_send.command = cmd->id;
    link->pending_send.flags = cmd->flags;
    cyrinx_sha256(cmd->payload, cmd->length, link->pending_send.sha);
    cyrinx_session_input_t in;
    input_init(&in, CYRINX_SESSION_INPUT_SEND, link->now);
    in.handle = link->conn.engine_id;
    in.data = cmd->payload;
    in.data_len = cmd->length;
    const bool fast = link->fast_payload != 0 && session_peer_reads_dense(link->engine);
    in.arg0 = fast ? FAST_PROFILE : link->cfg.tx_profile_id;
    in.arg1 = (cmd->flags & CYRINX_LINK_SEND_BEST_EFFORT) != 0 ? 0u : CYRINX_SESSION_SEND_RELIABLE;
    in.value = ((uint64_t)BLOCK_BYTES << 32) | (fast ? link->fast_payload / BLOCK_BYTES : link->tx_blocks);
    step_out_t out;
    memset(&out, 0, sizeof(out));
    cyrinx_abi_status_t st = engine_step(link, &in, &out);
    link->pending_send.active = 0;
    if (st != CYRINX_STATUS_OK) {
        emit_reject(link, cmd->id, st, map_reason(out.reason))->value = out.reason;
    }
}

static void apply_cancel(cyrinx_link_t *link, command_t *cmd) {
    xfer_t *x = xfer_by_id(link, cmd->arg);
    if (x == NULL || x->direction != CYRINX_LINK_DIRECTION_OUTBOUND) {
        bool known = x == NULL && cmd->arg != 0 && cmd->arg <= link->next_transfer_id;
        emit_reject(link, cmd->id, known ? CYRINX_STATUS_ERR_STATE : CYRINX_STATUS_ERR_NOT_FOUND,
                    known ? CYRINX_LINK_REASON_ALREADY_TERMINAL : CYRINX_LINK_REASON_UNKNOWN_TRANSFER);
        return;
    }
    cyrinx_session_input_t in;
    input_init(&in, CYRINX_SESSION_INPUT_CANCEL, link->now);
    in.handle = x->engine_id;
    step_out_t out;
    memset(&out, 0, sizeof(out));
    cyrinx_abi_status_t st = engine_step(link, &in, &out);
    if (st != CYRINX_STATUS_OK) {
        emit_reject(link, cmd->id, st, map_reason(out.reason))->value = out.reason;
    }
}

/* Close the connection through the engine: it cancels this end's open
 * transfers and tells the peer in its next turn. The link then stops asking
 * for connections until the next start; the engine still answers a peer's
 * request. */
static void apply_disconnect(cyrinx_link_t *link, command_t *cmd) {
    if (!conn_live(link)) {
        emit_reject(link, cmd->id, CYRINX_STATUS_ERR_STATE, CYRINX_LINK_REASON_NOT_CONNECTED);
        return;
    }
    cyrinx_session_input_t in;
    input_init(&in, CYRINX_SESSION_INPUT_DISCONNECT, link->now);
    in.handle = link->conn.engine_id;
    step_out_t out;
    memset(&out, 0, sizeof(out));
    cyrinx_abi_status_t st = engine_step(link, &in, &out);
    if (st != CYRINX_STATUS_OK) {
        emit_reject(link, cmd->id, st, map_reason(out.reason))->value = out.reason;
        return;
    }
    link->auto_connect = 0;
    link->connect_due = 0;
}

/* Ask the engine to associate with the peer it reported, when there is no
 * live connection. Both endpoints may ask; the engine elects the roles. */
static void maybe_connect(cyrinx_link_t *link) {
    const int due = link->connect_due;
    link->connect_due = 0; /* also when the peer connected first: by the end of that, the report is old */
    if (!due || !link->auto_connect || link->lifecycle != CYRINX_SESSION_LIFECYCLE_RUNNING ||
        conn_live(link) || link->candidate_handle == 0) {
        return;
    }
    cyrinx_session_input_t in;
    input_init(&in, CYRINX_SESSION_INPUT_CONNECT, link->now);
    in.handle = link->candidate_handle;
    (void)engine_step(link, &in, NULL); /* refused while the engine is busy: a later report retries */
}

/* Move each message the engine received into the link's mailbox, oldest
 * first, while a slot is free; report it there. */
static void process_claims(cyrinx_link_t *link) {
    for (uint32_t pass = 0; pass < MAX_XFERS; pass++) {
        xfer_t *x = NULL;
        for (uint32_t i = 0; i < MAX_XFERS; i++) {
            xfer_t *c = &link->xfers[i];
            if (c->used && c->claim_pending && (x == NULL || c->id < x->id)) {
                x = c;
            }
        }
        mailbox_t *slot = NULL;
        for (uint32_t i = 0; x != NULL && i < link->cfg.mailbox_capacity; i++) {
            if (!link->mailbox[i].used) {
                slot = &link->mailbox[i];
                break;
            }
        }
        if (x == NULL || slot == NULL) {
            return;
        }
        memset(slot->data, 0, link->cfg.max_message_bytes); /* no byte of an earlier message survives */
        cyrinx_session_input_t in;
        input_init(&in, CYRINX_SESSION_INPUT_CLAIM, link->now);
        in.handle = x->engine_id;
        in.output = slot->data;
        in.value = link->cfg.max_message_bytes;
        step_out_t out;
        memset(&out, 0, sizeof(out));
        link->claiming = x->engine_id;
        cyrinx_abi_status_t st = engine_step(link, &in, &out);
        link->claiming = 0;
        x->claim_pending = 0;
        x->state = CYRINX_LINK_TRANSFER_TERMINAL;
        if (st == CYRINX_STATUS_OK && out.value >= 1 && out.value <= link->cfg.max_message_bytes) {
            slot->used = 1;
            slot->length = (uint32_t)out.value;
            slot->transfer = x->id;
            slot->connection = x->connection;
            slot->peer = x->peer;
            slot->peer_wire = x->peer_wire;
            x->bytes = out.value;
            cyrinx_sha256(slot->data, slot->length, x->sha);
            memcpy(slot->sha, x->sha, sizeof(slot->sha));
            x->has_sha = 1;
            x->outcome = CYRINX_LINK_OUTCOME_RECEIVED;
            x->reason = CYRINX_LINK_REASON_NONE;
        } else {
            memset(slot->data, 0, link->cfg.max_message_bytes);
            x->outcome = CYRINX_LINK_OUTCOME_FAILED;
            x->reason = st == CYRINX_STATUS_OK ? CYRINX_LINK_REASON_ENGINE : map_reason(out.reason);
        }
        emit_transfer(link, x);
        x->used = 0;
    }
}

static void apply_commands(cyrinx_link_t *link) {
    uint32_t count = link->cmd_count;
    for (uint32_t i = 0; i < count; i++) {
        command_t *cmd = &link->commands[link->cmd_head];
        link->cmd_head = (link->cmd_head + 1u) % link->cfg.command_capacity;
        link->cmd_count--;
        cyrinx_session_input_t in;
        step_out_t out;
        memset(&out, 0, sizeof(out));
        cyrinx_abi_status_t st;
        switch (cmd->kind) {
        case CMD_START:
        case CMD_STOP:
            if (cmd->kind == CMD_STOP) {
                /* Stopping empties the engine's mailbox, and the senders may already have their receipts. */
                process_claims(link);
            }
            input_init(&in, cmd->kind == CMD_START ? CYRINX_SESSION_INPUT_START : CYRINX_SESSION_INPUT_STOP,
                       link->now);
            link->current_command = cmd->id;
            st = engine_step(link, &in, &out);
            link->current_command = 0;
            if (st != CYRINX_STATUS_OK) {
                emit_reject(link, cmd->id, st, CYRINX_LINK_REASON_LIFECYCLE)->value = out.reason;
            } else if (out.disposition == CYRINX_SESSION_DISPOSITION_NO_CHANGE ||
                       out.disposition == CYRINX_SESSION_DISPOSITION_JOINED) {
                /* Already in (or on the way to) the requested state: say so. */
                cyrinx_link_event_t *e = event_new(link, CYRINX_LINK_EVENT_LIFECYCLE);
                e->state = link->lifecycle;
                e->value = link->epoch;
                e->command = cmd->id;
            }
            if (cmd->kind == CMD_START && st == CYRINX_STATUS_OK) {
                link->auto_connect = 1;
            }
            if (cmd->kind == CMD_STOP && link->closing && link->stop_command == 0) {
                link->stop_command = cmd->id; /* answered again by the deferred `stopped` */
            }
            break;
        case CMD_SEND:
            apply_send(link, cmd);
            break;
        case CMD_CANCEL:
            apply_cancel(link, cmd);
            break;
        case CMD_DISCONNECT:
            apply_disconnect(link, cmd);
            break;
        default:
            break;
        }
    }
}

static void run_timers(cyrinx_link_t *link) {
    if (link->timer_token != 0 && link->now >= link->timer_deadline) {
        cyrinx_session_input_t in;
        input_init(&in, CYRINX_SESSION_INPUT_TIMER_FIRED, link->now);
        in.token = link->timer_token;
        link->timer_token = 0;
        (void)engine_step(link, &in, NULL);
    }
}

static void finish_close(cyrinx_link_t *link) {
    if (!link->closing || transmitter_busy(link)) {
        return;
    }
    link->closing = 0;
    cyrinx_session_input_t in;
    input_init(&in, CYRINX_SESSION_INPUT_EFFECT_RESULT, link->now);
    in.epoch = link->close_epoch;
    in.token = link->close_token;
    in.status = CYRINX_STATUS_OK;
    link->current_command = link->stop_command;
    (void)engine_step(link, &in, NULL);
    link->current_command = 0;
    link->stop_command = 0;
}

/* Follow how far the capture clock is ahead of the render clock. They run together, but either misses
 * samples that nobody can count: a gap of unknown length in the capture, or an output that stopped asking
 * for sound. Then every own sound lies elsewhere in the capture than its render position says, and the
 * place where we expect it would be where the peer's answers are. One side may also only be late and catch
 * up, so a difference counts when none of the last one to two seconds was near the one we go by. */
static void track_clocks(cyrinx_link_t *link, uint64_t captured, uint64_t rendered) {
    const int64_t apart = (int64_t)captured - (int64_t)rendered;
    if (link->now - link->apart_since >= 1000u) {
        link->apart_low[1] = link->apart_low[0];
        link->apart_high[1] = link->apart_high[0];
        link->apart_low[0] = link->apart_high[0] = apart;
        link->apart_since = link->now;
    }
    link->apart_low[0] = apart < link->apart_low[0] ? apart : link->apart_low[0];
    link->apart_high[0] = apart > link->apart_high[0] ? apart : link->apart_high[0];
    const int64_t low = link->apart_low[0] < link->apart_low[1] ? link->apart_low[0] : link->apart_low[1];
    const int64_t high =
        link->apart_high[0] > link->apart_high[1] ? link->apart_high[0] : link->apart_high[1];
    if (link->clocks_apart < low - CLOCKS_SLACK || link->clocks_apart > high + CLOCKS_SLACK) {
        link->clocks_apart = low + (high - low) / 2;
    }
}

cyrinx_abi_status_t cyrinx_link_service(cyrinx_link_t *link) {
    if (link == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    uint64_t cap = atomic_load_explicit(&link->captured, memory_order_acquire);
    uint64_t ren = atomic_load_explicit(&link->rendered, memory_order_acquire);
    uint64_t now = samples_to_ticks(cap > ren ? cap : ren);
    link->now = now > link->now ? now : link->now;
    link->capture_now = cap;
    track_clocks(link, cap, ren);
    link->service_status = CYRINX_STATUS_OK;

    poll_transmitter(link);
    poll_receivers(link);
    sense_carrier(link);
    apply_commands(link);
    run_timers(link);
    maybe_connect(link);
    process_claims(link);
    finish_close(link);
    pump_transmit(link);
    uint64_t prepared = 0;
    for (uint32_t i = 0; i < TX_QUEUE_MESSAGES; i++) {
        cyrinx_abi_status_t st = cyrinx_stream_tx_prepare(link->tx, &prepared);
        if (st != CYRINX_STATUS_OK) {
            if (st != CYRINX_STATUS_ERR_NOT_FOUND && st != CYRINX_STATUS_ERR_BUSY) {
                note_failure(link, st); /* the frame stays unprepared; a later call retries */
            }
            break;
        }
    }
    return link->service_status;
}

static cyrinx_abi_status_t push_command(cyrinx_link_t *link, uint32_t kind, uint32_t flags, uint64_t arg,
                                        const uint8_t *payload, size_t length, uint64_t *out_command) {
    if (link->cmd_count == link->cfg.command_capacity) {
        return CYRINX_STATUS_ERR_BUSY;
    }
    command_t *cmd = &link->commands[(link->cmd_head + link->cmd_count) % link->cfg.command_capacity];
    cmd->kind = kind;
    cmd->flags = flags;
    cmd->arg = arg;
    cmd->length = (uint32_t)length;
    if (length > 0) {
        memcpy(cmd->payload, payload, length);
    }
    cmd->id = ++link->next_command_id;
    link->cmd_count++;
    if (out_command != NULL) {
        *out_command = cmd->id;
    }
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_link_start(cyrinx_link_t *link, uint64_t *out_command) {
    if (link == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    return push_command(link, CMD_START, 0, 0, NULL, 0, out_command);
}

cyrinx_abi_status_t cyrinx_link_stop(cyrinx_link_t *link, uint64_t *out_command) {
    if (link == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    return push_command(link, CMD_STOP, 0, 0, NULL, 0, out_command);
}

static cyrinx_abi_status_t push_send(cyrinx_link_t *link, uint64_t connection, const uint8_t *payload,
                                     size_t length, uint32_t flags, uint64_t *out_command) {
    if (link == NULL || (payload == NULL && length != 0) || length > link->cfg.max_message_bytes ||
        (flags & ~CYRINX_LINK_SEND_BEST_EFFORT) != 0) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    return push_command(link, CMD_SEND, flags, connection, payload, length, out_command);
}

cyrinx_abi_status_t cyrinx_link_send(cyrinx_link_t *link, const uint8_t *payload, size_t length,
                                     uint32_t flags, uint64_t *out_command) {
    return push_send(link, 0, payload, length, flags, out_command);
}

cyrinx_abi_status_t cyrinx_link_send_on(cyrinx_link_t *link, uint64_t connection, const uint8_t *payload,
                                        size_t length, uint32_t flags, uint64_t *out_command) {
    if (connection == 0) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    return push_send(link, connection, payload, length, flags, out_command);
}

cyrinx_abi_status_t cyrinx_link_cancel(cyrinx_link_t *link, uint64_t transfer, uint64_t *out_command) {
    if (link == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    return push_command(link, CMD_CANCEL, 0, transfer, NULL, 0, out_command);
}

cyrinx_abi_status_t cyrinx_link_disconnect(cyrinx_link_t *link, uint64_t *out_command) {
    if (link == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    return push_command(link, CMD_DISCONNECT, 0, 0, NULL, 0, out_command);
}

cyrinx_abi_status_t cyrinx_link_poll_event(cyrinx_link_t *link, cyrinx_link_event_t *out_event) {
    if (link == NULL || !cyrinx_abi_accepts(out_event, CYRINX_LINK_EVENT_V1_SIZE, CYRINX_LINK_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    if (link->ev_count == 0) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    memcpy(out_event, &link->events[link->ev_head], CYRINX_LINK_EVENT_V1_SIZE);
    link->ev_head = (link->ev_head + 1u) % link->cfg.event_capacity;
    link->ev_count--;
    flush_lost(link);
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_link_claim(cyrinx_link_t *link, uint64_t transfer, uint8_t *out, size_t capacity,
                                      size_t *out_length) {
    if (link == NULL || (out == NULL && capacity != 0)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    for (uint32_t i = 0; i < link->cfg.mailbox_capacity; i++) {
        mailbox_t *m = &link->mailbox[i];
        if (!m->used || m->transfer != transfer || transfer == 0) {
            continue;
        }
        if (out_length != NULL) {
            *out_length = m->length;
        }
        if (capacity < m->length) {
            return CYRINX_STATUS_ERR_BUFFER_TOO_SMALL;
        }
        if (m->length > 0) {
            memcpy(out, m->data, m->length);
        }
        m->used = 0;
        m->transfer = 0;
        return CYRINX_STATUS_OK;
    }
    return CYRINX_STATUS_ERR_NOT_FOUND;
}

static const mailbox_t *oldest_message(const cyrinx_link_t *link) {
    const mailbox_t *oldest = NULL;
    for (uint32_t i = 0; i < link->cfg.mailbox_capacity; i++) {
        const mailbox_t *m = &link->mailbox[i];
        if (m->used && (oldest == NULL || m->transfer < oldest->transfer)) {
            oldest = m; /* transfer ids only grow, so the smallest is the oldest */
        }
    }
    return oldest;
}

cyrinx_abi_status_t cyrinx_link_mailbox_peek(const cyrinx_link_t *link, uint64_t *out_transfer,
                                             size_t *out_length) {
    if (link == NULL || out_transfer == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    const mailbox_t *oldest = oldest_message(link);
    if (oldest == NULL) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    *out_transfer = oldest->transfer;
    if (out_length != NULL) {
        *out_length = oldest->length;
    }
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_link_mailbox_peek_entry(const cyrinx_link_t *link,
                                                   cyrinx_link_mailbox_entry_t *out_entry) {
    if (link == NULL ||
        !cyrinx_abi_accepts(out_entry, CYRINX_LINK_MAILBOX_ENTRY_V1_SIZE, CYRINX_LINK_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    const mailbox_t *oldest = oldest_message(link);
    if (oldest == NULL) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    cyrinx_link_mailbox_entry_t entry;
    memset(&entry, 0, sizeof(entry));
    entry.struct_size = CYRINX_LINK_MAILBOX_ENTRY_V1_SIZE;
    entry.abi_version = CYRINX_LINK_ABI_VERSION;
    entry.peer_wire_id = oldest->peer_wire;
    entry.transfer = oldest->transfer;
    entry.connection = oldest->connection;
    entry.peer = oldest->peer;
    entry.length = oldest->length;
    memcpy(entry.sha256, oldest->sha, sizeof(entry.sha256));
    memcpy(out_entry, &entry, CYRINX_LINK_MAILBOX_ENTRY_V1_SIZE);
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_link_set_rx_filter(cyrinx_link_t *link, cyrinx_link_rx_filter_t filter,
                                              void *context) {
    if (link == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    link->rx_filter = filter;
    link->rx_filter_context = filter != NULL ? context : NULL;
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_link_snapshot(const cyrinx_link_t *link, cyrinx_link_snapshot_t *out) {
    if (link == NULL || !cyrinx_abi_accepts(out, CYRINX_LINK_SNAPSHOT_V1_SIZE, CYRINX_LINK_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_link_snapshot_t s = link->stats;
    s.struct_size = CYRINX_LINK_SNAPSHOT_V1_SIZE;
    s.abi_version = CYRINX_LINK_ABI_VERSION;
    s.lifecycle = link->lifecycle;
    s.connection_state = link->conn.state;
    s.role = link->conn.role;
    s.local_wire_id = link->local_wire;
    s.peer_wire_id = link->conn.peer_wire;
    s.tick = link->now;
    s.captured_samples = atomic_load_explicit(&((cyrinx_link_t *)link)->captured, memory_order_acquire);
    s.rendered_samples = atomic_load_explicit(&((cyrinx_link_t *)link)->rendered, memory_order_acquire);
    s.receiver_overflows = atomic_load_explicit(&((cyrinx_link_t *)link)->rx_overflows, memory_order_relaxed);
    uint32_t mailbox = 0;
    for (uint32_t i = 0; i < link->cfg.mailbox_capacity; i++) {
        mailbox += link->mailbox[i].used ? 1u : 0u;
    }
    s.mailbox_count = mailbox;
    cyrinx_session_snapshot_t es;
    memset(&es, 0, sizeof(es));
    es.struct_size = CYRINX_SESSION_SNAPSHOT_V3_SIZE;
    es.abi_version = CYRINX_SESSION_ABI_VERSION;
    if (cyrinx_session_snapshot(link->engine, &es) == CYRINX_STATUS_OK) {
        s.engine_control_rejected = es.control_rejected;
    }
    cyrinx_stream_tx_snapshot_t ts;
    memset(&ts, 0, sizeof(ts));
    ts.struct_size = CYRINX_STREAM_TX_SNAPSHOT_V1_SIZE;
    ts.abi_version = CYRINX_STREAM_TX_SNAPSHOT_ABI_VERSION;
    if (cyrinx_stream_tx_snapshot(link->tx, &ts) == CYRINX_STATUS_OK) {
        s.render_underruns = ts.underrun_samples;
    }
    memcpy(out, &s, CYRINX_LINK_SNAPSHOT_V1_SIZE);
    return CYRINX_STATUS_OK;
}

/* ---------------- Create and destroy ---------------- */

void cyrinx_link_config_init(cyrinx_link_config_t *config) {
    if (config == NULL) {
        return;
    }
    memset(config, 0, sizeof(*config));
    config->struct_size = CYRINX_LINK_CONFIG_V1_SIZE;
    config->abi_version = CYRINX_LINK_CONFIG_ABI_VERSION;
    config->bearer = CYRINX_LINK_BEARER_MFSK;
    config->channel_count = 1;
    config->control_geometry = CYRINX_CONTROL_GEOMETRY_COMPACT;
    config->max_message_bytes = DEFAULT_MAX_MESSAGE_BYTES;
    config->outbound_capacity = DEFAULT_OUTBOUND;
    config->mailbox_capacity = DEFAULT_MAILBOX;
    config->event_capacity = DEFAULT_EVENTS;
    config->command_capacity = DEFAULT_COMMANDS;
    config->connect_attempts = DEFAULT_CONNECT_ATTEMPTS;
    config->peer_expiry_ticks = DEFAULT_PEER_EXPIRY;
    config->establish_timeout_ticks = DEFAULT_ESTABLISH_TIMEOUT;
    config->receipt_timeout_ticks = DEFAULT_RECEIPT_TIMEOUT;
    config->reassembly_timeout_ticks = DEFAULT_REASSEMBLY_TIMEOUT;
    config->self_gate_margin_samples = DEFAULT_SELF_GATE_MARGIN;
    config->lead_in_samples = DEFAULT_LEAD_IN;
    config->gap_samples = DEFAULT_GAP;
    config->tail_samples = DEFAULT_TAIL;
}

/* A pace left at 0 follows the control sound: greetings, retries and pauses
 * that suit a 4-second frame are far too slow for one of 0.64 s. */
static void set_pace(cyrinx_link_config_t *c) {
    const bool compact =
        c->bearer == CYRINX_LINK_BEARER_MFSK && c->control_geometry == CYRINX_CONTROL_GEOMETRY_COMPACT;
    if (c->beacon_interval_ticks == 0) {
        c->beacon_interval_ticks = compact ? COMPACT_BEACON_INTERVAL : DEFAULT_BEACON_INTERVAL;
    }
    if (c->beacon_jitter_ticks == 0) {
        c->beacon_jitter_ticks = compact ? COMPACT_BEACON_JITTER : DEFAULT_BEACON_JITTER;
    }
    if (c->connect_timeout_ticks == 0) {
        c->connect_timeout_ticks = compact ? COMPACT_CONNECT_TIMEOUT : DEFAULT_CONNECT_TIMEOUT;
    }
    if (c->turn_guard_ticks == 0) {
        c->turn_guard_ticks = compact ? COMPACT_TURN_GUARD : DEFAULT_TURN_GUARD;
    }
    if (c->responder_holdoff_ticks == 0) {
        c->responder_holdoff_ticks = compact ? COMPACT_RESPONDER_HOLDOFF : DEFAULT_RESPONDER_HOLDOFF;
    }
}

static bool in_range(uint64_t v, uint64_t lo, uint64_t hi) {
    return v >= lo && v <= hi;
}

static bool config_valid(const cyrinx_link_config_t *c) {
    if (c->reserved0 != 0 || c->reserved1 != 0 || c->random_seed == 0 ||
        (c->second_rx_profile_id != 0 && c->second_rx_profile_id == c->rx_profile_id)) {
        return false;
    }
    if ((c->bearer != CYRINX_LINK_BEARER_FRAME && c->bearer != CYRINX_LINK_BEARER_MFSK) ||
        (c->channel_count != 1 && c->channel_count != 2) || c->service_id > 0xFFFFu) {
        return false;
    }
    if (!in_range(c->max_message_bytes, 1, CYRINX_LINK_MAX_MESSAGE_BYTES) ||
        !in_range(c->outbound_capacity, 1, CYRINX_LINK_MAX_OUTBOUND) ||
        !in_range(c->mailbox_capacity, 1, CYRINX_LINK_MAX_MAILBOX) ||
        !in_range(c->event_capacity, 1, CYRINX_LINK_MAX_EVENTS) ||
        !in_range(c->command_capacity, 1, CYRINX_LINK_MAX_COMMANDS) ||
        !in_range(c->connect_attempts, 1, 16)) {
        return false;
    }
    const uint64_t durations[] = {
        c->beacon_interval_ticks,    c->beacon_jitter_ticks,     c->peer_expiry_ticks,
        c->connect_timeout_ticks,    c->establish_timeout_ticks, c->receipt_timeout_ticks,
        c->reassembly_timeout_ticks, c->turn_guard_ticks,        c->responder_holdoff_ticks};
    for (size_t i = 0; i < sizeof(durations) / sizeof(durations[0]); i++) {
        if (!in_range(durations[i], 1, MAX_DURATION_TICKS)) {
            return false;
        }
    }
    return c->lead_in_samples <= CYRINX_STREAM_TX_MAX_PAD_SAMPLES &&
           c->gap_samples <= CYRINX_STREAM_TX_MAX_PAD_SAMPLES &&
           c->tail_samples <= CYRINX_STREAM_TX_MAX_PAD_SAMPLES && c->self_gate_margin_samples <= 480000u;
}

/* The turn lease in ticks: an announcement, the frames of a full turn, two
 * acknowledgement fragments and the return. When the configured silence limit
 * is too short for that, shorten it until this configuration's own checks hold
 * (config_v3_valid and judge_timing in the session engine), down to a turn with
 * one bulk frame. When nothing fits, the full lease goes to the engine, whose
 * own check then decides. */
static uint64_t turn_lease(uint64_t control_air, uint64_t bulk_air, uint64_t silence, uint64_t idle_poll) {
    uint64_t full = 3u * control_air + (uint64_t)ENGINE_FRAMES_PER_TURN * bulk_air;
    full = (full + SESSION_WIRE_LEASE_UNIT - 1u) / SESSION_WIRE_LEASE_UNIT * SESSION_WIRE_LEASE_UNIT;
    if (full > MAX_TURN_LEASE) {
        full = MAX_TURN_LEASE;
    }
    uint64_t least = 3u * control_air + bulk_air;
    for (uint64_t lease = full; lease >= least; lease -= SESSION_WIRE_LEASE_UNIT) {
        uint64_t turn = lease + ENGINE_TURN_LATENCY;
        if (3u * turn + control_air < silence && idle_poll + 2u * turn < silence &&
            turn + ENGINE_TURN_LATENCY + CYRINX_SESSION_MAX_IDLE_POLL_TICKS + control_air < silence) {
            return lease;
        }
    }
    return full;
}

static cyrinx_abi_status_t lookup_profile(uint32_t id, cyrinx_profile_v2_t *out) {
    memset(out, 0, sizeof(*out));
    out->struct_size = CYRINX_PROFILE_V2_SIZE;
    out->abi_version = CYRINX_PROFILE_V2_ABI_VERSION;
    cyrinx_abi_status_t st = cyrinx_profile_v2_get_by_id_all(id, out);
    if (st != CYRINX_STATUS_OK) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    return out->sample_rate == CYRINX_LINK_SAMPLE_RATE ? CYRINX_STATUS_OK : CYRINX_STATUS_ERR_UNSUPPORTED;
}

void cyrinx_link_destroy(cyrinx_link_t *link) {
    if (link == NULL) {
        return;
    }
    cyrinx_session_destroy(link->engine);
    cyrinx_stream_tx_destroy(link->tx);
    for (uint32_t r = 0; r < link->bulk_count; r++) {
        cyrinx_stream_rx_destroy(link->bulk[r].rx);
    }
    cyrinx_control_rx_destroy(link->crx);
    if (link->mailbox != NULL) {
        for (uint32_t i = 0; i < link->cfg.mailbox_capacity; i++) {
            link_free(link, link->mailbox[i].data);
        }
    }
    for (uint32_t r = 0; r < MAX_BULK_RX; r++) {
        link_free(link, link->bulk[r].failed);
    }
    link_free(link, link->mailbox);
    link_free(link, link->commands);
    link_free(link, link->command_storage);
    link_free(link, link->events);
    link_free(link, link->frame_buf);
    link_free(link, link->rx_payload);
    link_free(link, link->rx_validity);
    link_free(link, link->ctl_pcm);
    link_free(link, link);
}

cyrinx_abi_status_t cyrinx_link_create(const cyrinx_link_config_t *requested, cyrinx_link_t **out_link) {
    if (out_link == NULL ||
        !cyrinx_abi_accepts(requested, CYRINX_LINK_CONFIG_V1_SIZE, CYRINX_LINK_CONFIG_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_link_config_t paced = *requested;
    set_pace(&paced);
    const cyrinx_link_config_t *config = &paced;
    if (!config_valid(config)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    if (config->allocator != NULL &&
        (config->allocator->allocate == NULL || config->allocator->release == NULL)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_profile_v2_t tx_profile;
    cyrinx_profile_v2_t rx_profile[MAX_BULK_RX];
    bulk_rx_t bulk[MAX_BULK_RX];
    memset(bulk, 0, sizeof(bulk));
    bulk[0].profile_id = config->rx_profile_id;
    bulk[1].profile_id = config->second_rx_profile_id;
    uint32_t bulk_count = config->second_rx_profile_id != 0 ? 2u : 1u;
    cyrinx_abi_status_t st = lookup_profile(config->tx_profile_id, &tx_profile);
    for (uint32_t r = 0; r < bulk_count && st == CYRINX_STATUS_OK; r++) {
        st = lookup_profile(bulk[r].profile_id, &rx_profile[r]);
    }
    if (st != CYRINX_STATUS_OK) {
        return st;
    }
    uint64_t tx_frame = 0, tx_payload = 0, rx_frame = 0, rx_least = UINT64_MAX, rx_payload = 0;
    bool sizes_ok = link_sizes(&tx_profile, &tx_frame, &tx_payload);
    for (uint32_t r = 0; r < bulk_count && sizes_ok; r++) {
        uint64_t payload = 0;
        sizes_ok = link_sizes(&rx_profile[r], &bulk[r].frame_samples, &payload);
        bulk[r].payload_cap = (uint32_t)payload;
        bulk[r].blocks = (uint32_t)(payload / BLOCK_BYTES);
        rx_frame = bulk[r].frame_samples > rx_frame ? bulk[r].frame_samples : rx_frame;
        bulk[r].least_samples = bulk[r].frame_samples;
        rx_least = bulk[r].frame_samples < rx_least ? bulk[r].frame_samples : rx_least;
        rx_payload = payload > rx_payload ? payload : rx_payload;
    }
    if (!sizes_ok) {
        return CYRINX_STATUS_ERR_UNSUPPORTED;
    }
    cyrinx_profile_v2_t short_profile, fast_profile;
    uint64_t short_frame = 0, short_payload = 0, fast_frame = 0, fast_payload = 0;
    if (config->bearer == CYRINX_LINK_BEARER_MFSK &&
        (config->rx_profile_id == STURDY_PROFILE || config->second_rx_profile_id == STURDY_PROFILE)) {
        st = lookup_profile(SHORT_PROFILE, &short_profile);
        if (st != CYRINX_STATUS_OK || !link_sizes(&short_profile, &short_frame, &short_payload)) {
            return CYRINX_STATUS_ERR_INTERNAL;
        }
        st = lookup_profile(FAST_PROFILE, &fast_profile);
        if (st != CYRINX_STATUS_OK || !link_sizes(&fast_profile, &fast_frame, &fast_payload)) {
            return CYRINX_STATUS_ERR_INTERNAL;
        }
        bulk_rx_t *family = &bulk[config->rx_profile_id == STURDY_PROFILE ? 0u : 1u];
        family->frame_samples = fast_frame;
        family->payload_cap = (uint32_t)fast_payload;
        family->blocks = (uint32_t)(fast_payload / BLOCK_BYTES);
        rx_frame = fast_frame > rx_frame ? fast_frame : rx_frame;
        rx_payload = fast_payload > rx_payload ? fast_payload : rx_payload;
        rx_least = short_frame < rx_least ? short_frame : rx_least;
        bulk[config->rx_profile_id == STURDY_PROFILE ? 0u : 1u].least_samples = short_frame;
    }
    uint64_t control_samples = 0;
    uint64_t control_max_samples = 0;
    if (config->bearer == CYRINX_LINK_BEARER_MFSK &&
        (cyrinx_control_frame_samples(config->control_geometry, CYRINX_CONTROL_CLASS_BEACON,
                                      &control_samples) != CYRINX_STATUS_OK ||
         cyrinx_control_frame_samples(config->control_geometry, CYRINX_CONTROL_CLASS_CAPABILITY,
                                      &control_max_samples) != CYRINX_STATUS_OK)) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    /* Only the compact control geometry has the classes for short texts. */
    const uint64_t control_classes_samples = control_max_samples;
    uint64_t text_samples = 0;
    if (config->bearer == CYRINX_LINK_BEARER_MFSK &&
        config->control_geometry == CYRINX_CONTROL_GEOMETRY_COMPACT &&
        cyrinx_control_frame_samples(config->control_geometry, CYRINX_CONTROL_CLASS_LONG_TEXT,
                                     &text_samples) != CYRINX_STATUS_OK) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    control_max_samples = text_samples > control_max_samples ? text_samples : control_max_samples;

    cyrinx_link_allocator_t alloc;
    memset(&alloc, 0, sizeof(alloc));
    int has_alloc = config->allocator != NULL;
    if (has_alloc) {
        alloc = *config->allocator;
    }
    cyrinx_link_t *link = link_alloc(&alloc, has_alloc, sizeof(*link));
    if (link == NULL) {
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    link->alloc = alloc;
    link->has_alloc = has_alloc;
    link->cfg = *config;
    link->cfg.allocator = NULL;
    link->tx_profile = tx_profile;
    if (short_payload != 0) {
        link->short_profile = short_profile;
        link->short_payload = (uint32_t)short_payload;
        link->fast_profile = fast_profile;
        link->fast_payload = config->tx_profile_id == STURDY_PROFILE ? (uint32_t)fast_payload : 0u;
        const cyrinx_profile_v2_t *sturdy = &rx_profile[config->rx_profile_id == STURDY_PROFILE ? 0u : 1u];
        uint64_t sturdy_frame = 0, sturdy_payload = 0;
        if (!link_sizes(sturdy, &sturdy_frame, &sturdy_payload)) {
            cyrinx_link_destroy(link);
            return CYRINX_STATUS_ERR_INTERNAL;
        }
        if (link->fast_payload != 0 || sturdy_payload < tx_payload) {
            link->sturdy_profile = *sturdy;
            link->sturdy_payload = (uint32_t)sturdy_payload;
        }
    }
    memcpy(link->bulk, bulk, sizeof(bulk));
    link->bulk_count = bulk_count;
    link->tx_frame_samples = tx_frame;
    link->rx_frame_samples = rx_frame;
    link->rx_least_samples = rx_least;
    link->tx_payload = (uint32_t)tx_payload;
    link->tx_payload_cap = link->fast_payload > link->tx_payload ? link->fast_payload : link->tx_payload;
    link->rx_payload_cap = (uint32_t)rx_payload;
    link->rx_blocks = (uint32_t)(rx_payload / BLOCK_BYTES);
    link->tx_blocks = (uint32_t)(tx_payload / BLOCK_BYTES);
    link->control_frame_samples = control_samples;
    link->control_max_samples = control_max_samples;
    atomic_init(&link->captured, 0);
    atomic_init(&link->rendered, 0);
    atomic_init(&link->rx_overflows, 0);
    atomic_init(&link->ctl_state, CTL_IDLE);
    atomic_init(&link->ctl_cancel, 0);
    atomic_init(&link->ctl_total, 0);
    atomic_init(&link->ctl_first_pub, 0);

    const cyrinx_link_config_t *c = &link->cfg;
    bool ok = true;
#define ALLOC(field, size)                                                                                   \
    do {                                                                                                     \
        if (ok) {                                                                                            \
            link->field = link_alloc(&link->alloc, link->has_alloc, (size));                                 \
            ok = link->field != NULL;                                                                        \
        }                                                                                                    \
    } while (0)
    ALLOC(frame_buf, link->tx_payload_cap);
    ALLOC(rx_payload, link->rx_payload_cap);
    ALLOC(rx_validity, link->rx_blocks);
    for (uint32_t r = 0; r < bulk_count; r++) {
        ALLOC(bulk[r].failed, sizeof(cyrinx_combine_store));
    }
    ALLOC(commands, (size_t)c->command_capacity * sizeof(command_t));
    ALLOC(command_storage, (size_t)c->command_capacity * c->max_message_bytes);
    ALLOC(events, (size_t)c->event_capacity * sizeof(cyrinx_link_event_t));
    ALLOC(mailbox, (size_t)c->mailbox_capacity * sizeof(mailbox_t));
    if (ok) {
        for (uint32_t i = 0; i < c->command_capacity; i++) {
            link->commands[i].payload = link->command_storage + (size_t)i * c->max_message_bytes;
        }
        for (uint32_t i = 0; ok && i < c->mailbox_capacity; i++) {
            ALLOC(mailbox[i].data, c->max_message_bytes);
        }
    }
    if (ok && c->bearer == CYRINX_LINK_BEARER_MFSK) {
        link->ctl_capacity = control_max_samples + c->lead_in_samples + c->tail_samples;
        ALLOC(ctl_pcm, (size_t)link->ctl_capacity * sizeof(float));
    }
#undef ALLOC
    if (!ok) {
        cyrinx_link_destroy(link);
        return CYRINX_STATUS_ERR_INTERNAL;
    }

    /* Session engine. Airtime bounds come from the bearer and the profiles:
     * the longest frame of any profile sent or received, plus the
     * transmitter's padding, the turn guard and a margin. */
    uint64_t pad_ticks = samples_to_ticks((uint64_t)c->lead_in_samples + c->tail_samples + c->gap_samples) +
                         c->turn_guard_ticks + AIRTIME_MARGIN_TICKS;
    uint64_t frame_ticks = samples_to_ticks(tx_frame > rx_frame ? tx_frame : rx_frame) + 1u;
    uint64_t bulk_air = frame_ticks + pad_ticks;
    uint64_t control_air = c->bearer == CYRINX_LINK_BEARER_MFSK
                               ? samples_to_ticks(control_classes_samples) + 1u + pad_ticks
                               : bulk_air;
    uint64_t lease =
        turn_lease(control_air, bulk_air, c->establish_timeout_ticks, c->responder_holdoff_ticks);
    cyrinx_session_config_t sc;
    cyrinx_session_config_init_v3(&sc);
    sc.random_seed = c->random_seed;
    sc.cursor_lease_ticks = MAX_DURATION_TICKS; /* the link drains and acknowledges every commit */
    sc.beacon_interval_ticks = c->beacon_interval_ticks;
    sc.beacon_jitter_ticks = c->beacon_jitter_ticks; /* the engine refuses less than a quarter interval */
    sc.peer_expiry_ticks = c->peer_expiry_ticks;
    sc.lbt_guard_ticks = c->turn_guard_ticks;
    sc.service_id = c->service_id;
    sc.turn_lease_ticks = lease;
    sc.turn_latency_ticks = ENGINE_TURN_LATENCY;
    sc.idle_poll_ticks = c->responder_holdoff_ticks;
    sc.link_timeout_ticks = c->establish_timeout_ticks;
    sc.establish_retry_ticks = c->connect_timeout_ticks;
    sc.control_airtime_ticks = control_air;
    sc.bulk_airtime_ticks = bulk_air;
    sc.reassembly_timeout_ticks = c->reassembly_timeout_ticks;
    sc.establish_attempts = c->connect_attempts;
    sc.association_flags = CYRINX_SESSION_ACCEPT_INBOUND;
    sc.max_message_bytes = c->max_message_bytes;
    sc.outbound_capacity =
        c->outbound_capacity < ENGINE_MAX_CAPACITY ? c->outbound_capacity : ENGINE_MAX_CAPACITY;
    sc.mailbox_capacity =
        c->mailbox_capacity < ENGINE_MAX_CAPACITY ? c->mailbox_capacity : ENGINE_MAX_CAPACITY;
    sc.frames_per_turn = ENGINE_FRAMES_PER_TURN;
    sc.max_rounds = ENGINE_MAX_ROUNDS;
    if (text_samples > 0) {
        uint64_t text_air = samples_to_ticks(text_samples) + 1u + pad_ticks;
        sc.text_max_bytes = CYRINX_SESSION_TEXT_MAX;
        sc.text_airtime_ticks = text_air < bulk_air ? text_air : bulk_air;
        sc.association_flags |= CYRINX_SESSION_SPEAK_UP | CYRINX_SESSION_BUNDLE;
    }
    if (has_alloc) {
        link->session_alloc.allocate = alloc.allocate;
        link->session_alloc.release = alloc.release;
        link->session_alloc.context = alloc.context;
        sc.allocator = &link->session_alloc;
    }
    st = cyrinx_session_create(&sc, &link->engine);
    if (st != CYRINX_STATUS_OK) {
        cyrinx_link_destroy(link);
        return st == CYRINX_STATUS_ERR_INVALID_ARGUMENT ? CYRINX_STATUS_ERR_INVALID_ARGUMENT
                                                        : CYRINX_STATUS_ERR_INTERNAL;
    }
    if (config->bearer == CYRINX_LINK_BEARER_MFSK) {
        /* The peer leaves as much between two frames as this link would, if it is set up alike. */
        session_set_follows(link->engine,
                            FOLLOWS_TICKS + config->turn_guard_ticks + samples_to_ticks(config->gap_samples));
    }
    if (short_payload != 0) {
        session_set_reads_dense(link->engine, true); /* the receiver of the short one reads it too */
        session_set_short_frame(link->engine, SHORT_PROFILE, BLOCK_BYTES, link->short_payload / BLOCK_BYTES);
    }
    if (link->sturdy_payload != 0) {
        /* A link that sends the dense frame too has these as its own. */
        session_set_sturdy_frame(link->engine, STURDY_PROFILE, link->sturdy_payload / BLOCK_BYTES,
                                 link->fast_payload != 0 ? samples_to_ticks(tx_frame) + 1u + pad_ticks : 0u);
        session_prefer_sturdy(link->engine, prefers_sturdy(link)); /* until the peer is heard */
    }

    /* Transmitter. */
    cyrinx_stream_tx_config_t tc;
    memset(&tc, 0, sizeof(tc));
    tc.struct_size = CYRINX_STREAM_TX_CONFIG_V1_SIZE;
    tc.abi_version = CYRINX_STREAM_TX_CONFIG_ABI_VERSION;
    tc.max_queue_messages = TX_QUEUE_MESSAGES;
    tc.prepared_slots = TX_PREPARED_SLOTS;
    tc.max_queue_bytes = (uint64_t)TX_QUEUE_MESSAGES * link->tx_payload_cap;
    if (tc.max_queue_bytes > CYRINX_STREAM_TX_MAX_QUEUE_BYTES) {
        tc.max_queue_bytes = CYRINX_STREAM_TX_MAX_QUEUE_BYTES;
    }
    tc.lead_in_samples = c->lead_in_samples;
    tc.gap_samples = c->gap_samples;
    tc.transition_gap_samples = c->gap_samples;
    tc.tail_samples = c->tail_samples;
    st = cyrinx_stream_tx_create(&tc, &link->tx);
    if (st != CYRINX_STATUS_OK) {
        cyrinx_link_destroy(link);
        return st;
    }

    /* Bulk receivers. */
    cyrinx_stream_rx_config_t rc;
    memset(&rc, 0, sizeof(rc));
    rc.struct_size = CYRINX_STREAM_RX_CONFIG_V1_SIZE;
    rc.abi_version = CYRINX_STREAM_RX_CONFIG_ABI_VERSION;
    rc.channel_count = c->channel_count;
    rc.ingress_capacity_frames = INGRESS_SAMPLES;
    if (bulk_count > 1) {
        /* A receiver that waits for the other takes in audio meanwhile, for up
         * to the difference between the two frame lengths. */
        rc.history_capacity_frames = rx_frame + PAIR_HISTORY_MARGIN;
    }
    if (has_alloc) {
        link->rx_alloc.allocate = rx_allocate;
        link->rx_alloc.deallocate = rx_deallocate;
        link->rx_alloc.user = &link->alloc;
    }
    for (uint32_t r = 0; r < bulk_count; r++) {
        const cyrinx_profile_v2_t *listen[3] = {&rx_profile[r], &link->short_profile, &link->fast_profile};
        const bool family = link->short_payload != 0 && bulk[r].profile_id == STURDY_PROFILE;
        /* The first two are for phones, which move: a frame of theirs with blocks missing is decoded again
         * following its echoes, which took the slowest phone at most 2.6 s, less than INGRESS_SAMPLES. The
         * dense one is only sent where nothing gets lost. */
        st = cyrinx_internal_stream_rx_create_shapes(listen, family ? 3u : 1u, family ? 3u : 0u, &rc,
                                                     has_alloc ? &link->rx_alloc : NULL, &link->bulk[r].rx);
        if (st != CYRINX_STATUS_OK) {
            cyrinx_link_destroy(link);
            return st;
        }
        cyrinx_internal_stream_rx_set_store(link->bulk[r].rx, link->bulk[r].failed);
        if (bulk_count > 1) {
            cyrinx_internal_stream_rx_pair(link->bulk[r].rx);
        }
    }

    if (c->bearer == CYRINX_LINK_BEARER_MFSK) {
        for (uint32_t r = 0; r < bulk_count; r++) {
            link->bulk[r].link = link;
            link->bulk[r].index = r;
            cyrinx_internal_stream_rx_on_cut(link->bulk[r].rx, on_cut_frame, &link->bulk[r]);
        }
        cyrinx_control_rx_config_t cc;
        memset(&cc, 0, sizeof(cc));
        cc.struct_size = CYRINX_CONTROL_RX_CONFIG_V1_SIZE;
        cc.abi_version = CYRINX_CONTROL_RX_CONFIG_ABI_VERSION;
        cc.geometry_id = c->control_geometry;
        cc.channel_count = c->channel_count;
        cc.ingress_capacity_frames = INGRESS_SAMPLES;
        cc.class_mask = (1u << CYRINX_CONTROL_CLASS_BEACON) | (1u << CYRINX_CONTROL_CLASS_CAPABILITY);
        if (text_samples > 0) {
            cc.class_mask |= CYRINX_CONTROL_CLASS_MASK_TEXT;
        }
        st = cyrinx_control_rx_create(&cc, &link->crx);
        if (st != CYRINX_STATUS_OK) {
            cyrinx_link_destroy(link);
            return st;
        }
    }

    /* The link's single observation cursor on the engine. */
    cyrinx_session_snapshot_t snap;
    memset(&snap, 0, sizeof(snap));
    snap.struct_size = CYRINX_SESSION_SNAPSHOT_V3_SIZE;
    snap.abi_version = CYRINX_SESSION_ABI_VERSION;
    cyrinx_session_input_t in;
    input_init(&in, CYRINX_SESSION_INPUT_SUBSCRIBE, 0);
    in.output = &snap;
    cyrinx_session_step_result_t result;
    memset(&result, 0, sizeof(result));
    result.struct_size = CYRINX_SESSION_STEP_RESULT_V3_SIZE;
    result.abi_version = CYRINX_SESSION_ABI_VERSION;
    if (cyrinx_session_step(link->engine, &in, &result) != CYRINX_STATUS_OK) {
        cyrinx_link_destroy(link);
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    link->cursor = result.handle;
    link->lifecycle = CYRINX_SESSION_LIFECYCLE_STOPPED;
    *out_link = link;
    return CYRINX_STATUS_OK;
}
