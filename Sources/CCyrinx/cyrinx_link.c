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

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include "cyrinx/cyrinx_batch.h"
#include "cyrinx/cyrinx_bulk.h"
#include "cyrinx/cyrinx_control.h"
#include "cyrinx/cyrinx_profiles.h"
#include "cyrinx/cyrinx_session.h"
#include "cyrinx/cyrinx_stream_rx.h"
#include "cyrinx/cyrinx_stream_tx.h"
#include "cyrinx_session_wire.h"

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "64-bit atomics must be lock-free");
_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "32-bit atomics must be lock-free");
_Static_assert(sizeof(cyrinx_link_config_t) == CYRINX_LINK_CONFIG_V1_SIZE, "link config v1 size");
_Static_assert(offsetof(cyrinx_link_config_t, random_seed) == 32, "link config v1 layout");
_Static_assert(offsetof(cyrinx_link_config_t, beacon_interval_ticks) == 64, "link config v1 layout");
_Static_assert(offsetof(cyrinx_link_config_t, self_gate_margin_samples) == 136, "link config v1 layout");
_Static_assert(offsetof(cyrinx_link_config_t, allocator) == 152, "link config v1 layout");
_Static_assert(offsetof(cyrinx_link_config_t, reserved0) == 160, "link config v1 layout");
_Static_assert(sizeof(cyrinx_link_event_t) == CYRINX_LINK_EVENT_V1_SIZE, "link event v1 size");
_Static_assert(offsetof(cyrinx_link_event_t, sequence) == 56, "link event v1 layout");
_Static_assert(offsetof(cyrinx_link_event_t, sha256) == 136, "link event v1 layout");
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
#define DEFAULT_CONNECT_ATTEMPTS 3u
#define DEFAULT_BEACON_INTERVAL 10000u
#define DEFAULT_BEACON_JITTER 10000u
#define DEFAULT_PEER_EXPIRY 90000u
#define DEFAULT_CONNECT_TIMEOUT 16000u
#define DEFAULT_ESTABLISH_TIMEOUT 60000u
#define DEFAULT_RECEIPT_TIMEOUT 20000u
#define DEFAULT_REASSEMBLY_TIMEOUT 12000u
#define DEFAULT_TURN_GUARD 500u
#define DEFAULT_RESPONDER_HOLDOFF 6000u
#define DEFAULT_SELF_GATE_MARGIN 9600u
#define DEFAULT_LEAD_IN 4800u
#define DEFAULT_GAP 2400u
#define DEFAULT_TAIL 2400u
#define MAX_DURATION_TICKS (1ull << 40)

/* Transmitter sizing: every fragment of one message, plus control frames. */
#define TX_QUEUE_MESSAGES (CYRINX_LINK_MAX_FRAGMENTS + 8u)
#define TX_PREPARED_SLOTS 2u
#define MAX_RX_LOOPS 64u
#define MAX_PENDING_INPUTS 8u

/* ======================================================================
 * 1. Wire formats (link version 1; big-endian multi-byte fields)
 * ====================================================================== */

/* Frame envelope: the first bytes of a bulk frame's payload.
 *   0  0xC7
 *   1  kind: 1 engine control, 2 link control, 3 data fragment
 * Control kinds continue
 *   2  body length, u16 (at most CYRINX_SESSION_CONTROL_MAX)
 *   4  body
 *   4+len  CRC-32 (zlib) of bytes 0..4+len
 * A data fragment continues with the header documented at encode_fragment. */
#define ENVELOPE_MAGIC 0xC7u
#define KIND_ENGINE 1u
#define KIND_LINK 2u
#define KIND_DATA 3u
#define FRAGMENT_HEADER 34u
#define BLOCK_BYTES 256u

/* Link control messages, at most CYRINX_LINK_CONTROL_MAX bytes so that they
 * fit the MFSK bearer's beacon slot. The first byte never equals the engine
 * wire's first byte (0x11), which is how a receiver tells them apart.
 *   CONNECT  C1 sender u32, target u32, nonce u16, token u16, crc16   15 B
 *   ACCEPT   C2 sender u32, target u32, token u16, crc16              13 B
 *   RECEIPT  C3 sender u32, transfer u16, status u8, count u8,
 *            mask u32, crc16                                          15 B */
#define MSG_CONNECT 0xC1u
#define MSG_ACCEPT 0xC2u
#define MSG_RECEIPT 0xC3u
#define CONNECT_SIZE 15u
#define ACCEPT_SIZE 13u
#define RECEIPT_SIZE 15u

#define RECEIPT_COMPLETE 1u
#define RECEIPT_PARTIAL 2u
#define RECEIPT_REFUSED 3u
#define RECEIPT_INTEGRITY 4u

#define FLAG_RECEIPT 1u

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

typedef struct link_msg {
    uint32_t type;
    uint32_t sender;
    uint32_t target;
    uint32_t nonce;
    uint32_t token;
    uint32_t transfer;
    uint32_t status;
    uint32_t count;
    uint32_t mask;
} link_msg_t;

static size_t encode_link_msg(const link_msg_t *m, uint8_t *out) {
    size_t n = 0;
    out[n++] = (uint8_t)m->type;
    put32(out + n, m->sender);
    n += 4;
    if (m->type == MSG_CONNECT || m->type == MSG_ACCEPT) {
        put32(out + n, m->target);
        n += 4;
    }
    if (m->type == MSG_CONNECT) {
        put16(out + n, m->nonce);
        n += 2;
    }
    if (m->type == MSG_CONNECT || m->type == MSG_ACCEPT) {
        put16(out + n, m->token);
        n += 2;
    } else {
        put16(out + n, m->transfer);
        n += 2;
        out[n++] = (uint8_t)m->status;
        out[n++] = (uint8_t)m->count;
        put32(out + n, m->mask);
        n += 4;
    }
    put16(out + n, session_crc16(out, n));
    return n + 2;
}

static bool decode_link_msg(const uint8_t *in, size_t len, link_msg_t *m) {
    if (in == NULL || len < 1) {
        return false;
    }
    size_t want = in[0] == MSG_CONNECT   ? CONNECT_SIZE
                  : in[0] == MSG_ACCEPT  ? ACCEPT_SIZE
                  : in[0] == MSG_RECEIPT ? RECEIPT_SIZE
                                         : 0;
    if (want == 0 || len != want || get16(in + want - 2) != session_crc16(in, want - 2)) {
        return false;
    }
    memset(m, 0, sizeof(*m));
    m->type = in[0];
    m->sender = get32(in + 1);
    if (m->type == MSG_RECEIPT) {
        m->transfer = get16(in + 5);
        m->status = in[7];
        m->count = in[8];
        m->mask = get32(in + 9);
        return m->sender != 0 && m->count >= 1 && m->count <= CYRINX_LINK_MAX_FRAGMENTS;
    }
    m->target = get32(in + 5);
    if (m->type == MSG_CONNECT) {
        m->nonce = get16(in + 9);
        m->token = get16(in + 11);
    } else {
        m->token = get16(in + 9);
    }
    return m->sender != 0 && m->target != 0;
}

/* Data fragment header, bytes 0..33 of the frame payload:
 *   0  0xC7          1  kind 3        2  flags (bit 0: receipt requested)
 *   3  fragment index                 4  fragment count     5  zero
 *   6  sender wire id, u32           10  target wire id, u32
 *  14  transfer number, u16          16  message length, u32
 *  20  message CRC-32, u32           24  fragment offset, u32
 *  28  fragment length, u16          30  zero, u16
 *  32  CRC-16 of bytes 0..31
 * then the fragment's bytes and a CRC-32 of them. The header lies in the
 * frame's first 256-byte block, so a frame whose later blocks were lost still
 * says which transfer and fragment it was. */
typedef struct fragment {
    uint32_t flags;
    uint32_t index;
    uint32_t count;
    uint32_t sender;
    uint32_t target;
    uint32_t transfer;
    uint32_t message_length;
    uint32_t message_crc;
    uint32_t offset;
    uint32_t length;
} fragment_t;

static bool decode_fragment_header(const uint8_t *p, fragment_t *f) {
    if (p[0] != ENVELOPE_MAGIC || p[1] != KIND_DATA || get16(p + 32) != session_crc16(p, 32)) {
        return false;
    }
    f->flags = p[2];
    f->index = p[3];
    f->count = p[4];
    f->sender = get32(p + 6);
    f->target = get32(p + 10);
    f->transfer = get16(p + 14);
    f->message_length = get32(p + 16);
    f->message_crc = get32(p + 20);
    f->offset = get32(p + 24);
    f->length = get16(p + 28);
    return p[5] == 0 && get16(p + 30) == 0 && f->count >= 1 && f->count <= CYRINX_LINK_MAX_FRAGMENTS &&
           f->index < f->count && f->sender != 0 && f->transfer != 0;
}

/* ======================================================================
 * 2. Context
 * ====================================================================== */

enum { CMD_START = 1, CMD_STOP = 2, CMD_SEND = 3, CMD_CANCEL = 4 };

typedef struct command {
    uint32_t kind;
    uint32_t flags;
    uint64_t id;
    uint64_t arg;
    uint32_t length;
    uint8_t *payload; /* max_message_bytes of storage, owned by the slot */
} command_t;

enum { TX_ENGINE = 1, TX_LINK = 2, TX_DATA = 3 };

typedef struct pending_tx {
    uint32_t kind;
    uint32_t length;
    uint32_t control_class;
    uint32_t link_type; /* MSG_* for TX_LINK */
    uint64_t epoch;
    uint64_t token;
    uint8_t bytes[CYRINX_SESSION_CONTROL_MAX];
} pending_tx_t;

typedef struct inflight {
    uint64_t handle; /* stream_tx message, 0 when the entry is free */
    uint32_t kind;
    uint32_t link_type;
    uint32_t slot; /* TX_DATA: outbound slot */
    uint32_t fragment;
    uint64_t epoch;
    uint64_t token;
} inflight_t;

enum {
    OUT_FREE = 0,
    OUT_ACCEPTED,
    OUT_RENDERING, /* fragments handed to the transmitter */
    OUT_AWAITING
};

typedef struct outbound {
    uint32_t state;
    uint32_t flags;
    uint64_t transfer;
    uint64_t command;
    uint64_t order;
    uint32_t wire_no;
    uint32_t length;
    uint32_t crc;
    uint32_t fragments;
    uint32_t completed;
    uint32_t cancelled;
    uint32_t cancel_requested;
    uint32_t started; /* RENDERING event emitted */
    uint64_t sample_first;
    uint64_t sample_end;
    uint64_t deadline;
    uint8_t sha[32];
    uint8_t *data;
} outbound_t;

typedef struct mailbox {
    uint32_t used;
    uint32_t length;
    uint64_t transfer;
    uint8_t *data;
} mailbox_t;

typedef struct reassembly {
    uint32_t active;
    uint32_t wire_no;
    uint32_t peer;
    uint32_t flags;
    uint32_t count;
    uint32_t message_length;
    uint32_t message_crc;
    uint32_t mask_valid;
    uint64_t transfer; /* 0 until the first valid fragment is admitted */
    uint64_t deadline;
    uint8_t *data;
} reassembly_t;

typedef struct interval {
    uint64_t first;
    uint64_t end; /* NO_END while open */
    uint32_t used;
    uint32_t reserved;
} interval_t;

enum { CONN_NONE = 0 };

typedef struct connection {
    uint32_t state; /* CYRINX_LINK_CONNECTION_*, CONN_NONE */
    uint32_t role;
    uint32_t local_wire;
    uint32_t local_nonce;
    uint32_t peer_wire;
    uint32_t peer_nonce;
    uint32_t token;
    uint32_t attempts;
    uint32_t connect_inflight; /* a CONNECT is queued or rendering */
    uint32_t accept_pending;   /* responder: ACCEPT queued or rendering */
    uint64_t id;
    uint64_t peer_handle;
    uint64_t deadline;
} connection_t;

enum { CTL_IDLE = 0, CTL_ARMED = 1, CTL_DONE = 2 };

struct cyrinx_link {
    cyrinx_link_config_t cfg;
    cyrinx_link_allocator_t alloc;
    int has_alloc;
    cyrinx_session_allocator_t session_alloc;
    cyrinx_stream_rx_allocator_t rx_alloc;

    cyrinx_profile_v2_t tx_profile;
    cyrinx_profile_v2_t rx_profile;
    uint64_t tx_frame_samples;
    uint64_t rx_frame_samples;
    uint32_t tx_payload_cap;
    uint32_t rx_payload_cap;
    uint32_t rx_blocks;
    uint32_t fragment_cap;
    uint32_t rx_fragment_cap;       /* the peer's fragment size: our receive profile's capacity */
    uint64_t control_frame_samples; /* MFSK: one beacon-class frame */

    cyrinx_session_engine_t *engine;
    cyrinx_stream_tx_t *tx;
    cyrinx_stream_rx_t *rx;
    cyrinx_control_rx_t *crx;

    /* Shared with the real-time roles. */
    _Atomic uint64_t captured;
    _Atomic uint64_t rendered;
    _Atomic uint64_t rx_overflows;
    _Atomic uint32_t ctl_state;
    _Atomic uint32_t ctl_cancel;
    _Atomic uint64_t ctl_total; /* control samples rendered so far */
    float *ctl_pcm;
    uint64_t ctl_capacity;
    uint64_t ctl_len;   /* written by the worker before arming */
    uint64_t ctl_pos;   /* render-owned while armed */
    uint64_t ctl_first; /* render-owned, published by CTL_DONE */
    uint64_t ctl_end;
    pending_tx_t ctl_item; /* worker-owned: what is armed */

    /* Worker state. */
    uint64_t now;
    uint64_t rng;
    uint8_t *frame_buf;  /* tx payload */
    uint8_t *rx_payload; /* rx payload */
    uint8_t *rx_validity;
    uint64_t next_command_id;
    uint64_t next_transfer_id;
    uint64_t next_connection_id;
    uint64_t next_order;
    uint32_t next_wire_no;

    command_t *commands;
    uint32_t cmd_head, cmd_count;
    uint8_t *command_storage;

    cyrinx_link_event_t *events;
    uint32_t ev_head, ev_count;
    uint64_t ev_sequence;
    uint64_t ev_lost_unreported;

    outbound_t *outbound;
    mailbox_t *mailbox;
    reassembly_t reasm;
    uint32_t last_inbound_wire_no; /* suppresses a repeat of a finished transfer */
    uint32_t last_inbound_peer;

    pending_tx_t pending[CYRINX_LINK_MAX_PENDING_TX];
    uint32_t pend_head, pend_count;
    inflight_t inflight[TX_QUEUE_MESSAGES];
    interval_t history[CYRINX_LINK_TX_HISTORY];
    uint32_t hist_next;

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
    uint32_t candidate_wire; /* the peer chosen for election, 0 when none */
    uint32_t candidate_nonce;
    uint64_t candidate_handle;

    /* Channel state. */
    uint64_t busy_until;    /* tick before which nothing starts */
    uint64_t last_activity; /* tick of the last frame heard, carrier or own transmission end */
    uint64_t quiet_until;   /* hold non-response transmissions while a response is due */
    uint32_t carrier;       /* a foreign frame is being received */

    cyrinx_link_snapshot_t stats; /* counters; prefix and derived fields filled by snapshot */
    cyrinx_link_event_t discard;  /* where an event that finds the queue full is written */
    uint32_t in_step;             /* engine_step is running: further inputs are queued */
};

/* ---------------- Small helpers ---------------- */

static uint64_t add_ticks(uint64_t a, uint64_t b) {
    return a > UINT64_MAX - b ? UINT64_MAX : a + b;
}

static uint64_t splitmix(uint64_t *state) {
    uint64_t z = (*state += 0x9E3779B97F4A7C15ull);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    return z ^ (z >> 31);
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

static uint64_t samples_to_ticks(uint64_t samples) {
    return samples / CYRINX_LINK_SAMPLES_PER_TICK;
}

/* ---------------- Events ---------------- */

static cyrinx_link_event_t *event_new(cyrinx_link_t *link, uint32_t kind) {
    cyrinx_link_event_t *discard = &link->discard;
    if (link->ev_count == link->cfg.event_capacity) {
        link->stats.events_dropped++;
        link->ev_lost_unreported++;
        memset(discard, 0, sizeof(*discard));
        return discard; /* written and thrown away */
    }
    if (link->ev_lost_unreported > 0 && link->ev_count + 1 < link->cfg.event_capacity) {
        cyrinx_link_event_t *lost =
            &link->events[(link->ev_head + link->ev_count) % link->cfg.event_capacity];
        memset(lost, 0, sizeof(*lost));
        lost->struct_size = CYRINX_LINK_EVENT_V1_SIZE;
        lost->abi_version = CYRINX_LINK_ABI_VERSION;
        lost->kind = CYRINX_LINK_EVENT_EVENTS_LOST;
        lost->sequence = ++link->ev_sequence;
        lost->tick = link->now;
        lost->value = link->ev_lost_unreported;
        link->ev_lost_unreported = 0;
        link->ev_count++;
    } else if (link->ev_lost_unreported > 0) {
        link->stats.events_dropped++;
        link->ev_lost_unreported++;
        memset(discard, 0, sizeof(*discard));
        return discard;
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

static void emit_connection(cyrinx_link_t *link, uint32_t reason) {
    cyrinx_link_event_t *e = event_new(link, CYRINX_LINK_EVENT_CONNECTION);
    e->connection = link->conn.id;
    e->state = link->conn.state;
    e->role = link->conn.role;
    e->reason = reason;
    e->peer_wire_id = link->conn.peer_wire;
    e->peer = link->conn.peer_handle;
    e->local_wire_id = link->conn.local_wire;
}

static void emit_outbound(cyrinx_link_t *link, const outbound_t *o, uint32_t state, uint32_t outcome,
                          uint32_t reason, uint32_t mask) {
    cyrinx_link_event_t *e = event_new(link, CYRINX_LINK_EVENT_TRANSFER);
    e->transfer = o->transfer;
    e->command = o->command;
    e->connection = link->conn.id;
    e->direction = CYRINX_LINK_DIRECTION_OUTBOUND;
    e->state = state;
    e->outcome = outcome;
    e->reason = reason;
    e->peer_wire_id = link->conn.peer_wire;
    e->fragments_total = o->fragments;
    e->fragment_mask = mask;
    e->fragments_valid = (uint32_t)__builtin_popcount(mask);
    e->bytes = o->length;
    e->sample_first = o->sample_first;
    e->sample_end = o->sample_end;
    e->value = o->wire_no;
    memcpy(e->sha256, o->sha, 32);
}

static void emit_inbound(cyrinx_link_t *link, uint32_t state, uint32_t outcome, uint32_t reason,
                         const uint8_t *sha) {
    const reassembly_t *r = &link->reasm;
    cyrinx_link_event_t *e = event_new(link, CYRINX_LINK_EVENT_TRANSFER);
    e->transfer = r->transfer;
    e->connection = link->conn.id;
    e->direction = CYRINX_LINK_DIRECTION_INBOUND;
    e->state = state;
    e->outcome = outcome;
    e->reason = reason;
    e->peer_wire_id = r->peer;
    e->fragments_total = r->count;
    e->fragment_mask = r->mask_valid;
    e->fragments_valid = (uint32_t)__builtin_popcount(r->mask_valid);
    e->bytes = r->message_length;
    e->value = r->wire_no;
    if (sha != NULL) {
        memcpy(e->sha256, sha, 32);
    }
}

/* ======================================================================
 * Real-time entry points
 * ====================================================================== */

cyrinx_abi_status_t cyrinx_link_push_capture(cyrinx_link_t *link, const float *interleaved, size_t frames) {
    if (link == NULL || (interleaved == NULL && frames != 0)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    uint64_t pos = atomic_load_explicit(&link->captured, memory_order_relaxed);
    if ((uint64_t)frames > MAX_POSITION - pos) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_abi_status_t status = CYRINX_STATUS_OK;
    if (cyrinx_stream_rx_push(link->rx, interleaved, frames) == CYRINX_STATUS_ERR_BUSY) {
        status = CYRINX_STATUS_ERR_BUSY;
    }
    if (link->crx != NULL &&
        cyrinx_control_rx_push(link->crx, interleaved, frames) == CYRINX_STATUS_ERR_BUSY) {
        status = CYRINX_STATUS_ERR_BUSY;
    }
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
    cyrinx_abi_status_t status = CYRINX_STATUS_OK;
    if (cyrinx_stream_rx_declare_gap(link->rx, missing_frames) == CYRINX_STATUS_ERR_BUSY) {
        status = CYRINX_STATUS_ERR_BUSY;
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
            if (link->ctl_pos == 0) {
                link->ctl_first = pos + done;
            }
            uint64_t remain = link->ctl_len - link->ctl_pos;
            if (atomic_load_explicit(&link->ctl_cancel, memory_order_acquire) != 0) {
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
        (void)cyrinx_stream_tx_render(link->tx, out + done, left);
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
    in->struct_size = CYRINX_SESSION_INPUT_V2_SIZE;
    in->abi_version = CYRINX_SESSION_ABI_VERSION;
    in->kind = kind;
    in->now = now;
}

static void drain_cursor(cyrinx_link_t *link) {
    cyrinx_session_event_t commit;
    for (uint32_t guard = 0; guard < CYRINX_SESSION_MAX_EVENT_QUEUE + 1u; guard++) {
        memset(&commit, 0, sizeof(commit));
        commit.struct_size = CYRINX_SESSION_EVENT_V2_SIZE;
        commit.abi_version = CYRINX_SESSION_ABI_VERSION;
        cyrinx_abi_status_t st = cyrinx_session_peek_event(link->engine, link->cursor, &commit);
        cyrinx_session_step_result_t result;
        memset(&result, 0, sizeof(result));
        result.struct_size = CYRINX_SESSION_STEP_RESULT_V2_SIZE;
        result.abi_version = CYRINX_SESSION_ABI_VERSION;
        cyrinx_session_input_t in;
        if (st == CYRINX_STATUS_OK) {
            handle_commit(link, &commit);
            input_init(&in, CYRINX_SESSION_INPUT_ACKNOWLEDGE, link->now);
            in.handle = link->cursor;
            in.epoch = commit.epoch;
            in.value = commit.generation;
            (void)cyrinx_session_step(link->engine, &in, &result);
            continue;
        }
        if (st == CYRINX_STATUS_ERR_STATE) {
            /* Overflow cannot happen while every commit is drained at once;
             * if it does, rebase and say that observations were lost. */
            cyrinx_session_snapshot_t snap;
            memset(&snap, 0, sizeof(snap));
            snap.struct_size = CYRINX_SESSION_SNAPSHOT_V2_SIZE;
            snap.abi_version = CYRINX_SESSION_ABI_VERSION;
            input_init(&in, CYRINX_SESSION_INPUT_REBASE, link->now);
            in.handle = link->cursor;
            in.output = &snap;
            (void)cyrinx_session_step(link->engine, &in, &result);
            cyrinx_link_event_t *e = event_new(link, CYRINX_LINK_EVENT_EVENTS_LOST);
            e->value = 0;
        }
        break;
    }
}

static void execute_effects(cyrinx_link_t *link, const cyrinx_session_step_result_t *result);

/* One engine step plus everything it causes; effect results that need a
 * further step are queued and run here, in order, without recursion. */
static void queue_input(cyrinx_link_t *link, const cyrinx_session_input_t *in);

static cyrinx_abi_status_t engine_step(cyrinx_link_t *link, const cyrinx_session_input_t *first,
                                       uint32_t *out_reason) {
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
        result.struct_size = CYRINX_SESSION_STEP_RESULT_V2_SIZE;
        result.abi_version = CYRINX_SESSION_ABI_VERSION;
        cyrinx_abi_status_t st = cyrinx_session_step(link->engine, &in, &result);
        if (index == 1) {
            first_status = st;
            if (out_reason != NULL) {
                *out_reason = result.reason;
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

static void execute_effects(cyrinx_link_t *link, const cyrinx_session_step_result_t *result) {
    for (uint32_t i = 0; i < result->effect_count && i < CYRINX_SESSION_MAX_EFFECTS; i++) {
        const cyrinx_session_effect_t *fx = &result->effects[i];
        cyrinx_session_input_t in;
        switch (fx->kind) {
        case CYRINX_SESSION_EFFECT_OPEN_BEARER:
            /* The streaming contexts exist for the link's whole life and the
             * audio is the host's: opening is acknowledging. */
            link->epoch = fx->epoch;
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
        case CYRINX_SESSION_EFFECT_TX_CONTROL: {
            pending_tx_t item;
            memset(&item, 0, sizeof(item));
            item.kind = TX_ENGINE;
            item.length = fx->length <= CYRINX_SESSION_CONTROL_MAX ? fx->length : CYRINX_SESSION_CONTROL_MAX;
            item.control_class = fx->control_class;
            item.epoch = fx->epoch;
            item.token = fx->token;
            memcpy(item.bytes, fx->control, item.length);
            if (!pending_push(link, &item, false)) {
                input_init(&in, CYRINX_SESSION_INPUT_TX_DONE, link->now);
                in.epoch = fx->epoch;
                in.token = fx->token;
                in.status = CYRINX_STATUS_ERR_BUSY;
                queue_input(link, &in);
            }
            break;
        }
        default:
            break;
        }
    }
}

/* ======================================================================
 * 4. Stand-in for role election, association and transfers
 * ====================================================================== */

static bool tuple_greater(uint32_t nonce_a, uint32_t wire_a, uint32_t nonce_b, uint32_t wire_b) {
    return nonce_a != nonce_b ? nonce_a > nonce_b : wire_a > wire_b;
}

static void queue_link_msg(cyrinx_link_t *link, const link_msg_t *m, bool response) {
    pending_tx_t item;
    memset(&item, 0, sizeof(item));
    item.kind = TX_LINK;
    item.link_type = m->type;
    item.control_class = CYRINX_CONTROL_CLASS_BEACON;
    item.length = (uint32_t)encode_link_msg(m, item.bytes);
    if (!pending_push(link, &item, response)) {
        link->stats.frames_ignored++; /* nothing to send it with; the timeouts recover */
    }
}

static void send_connect(cyrinx_link_t *link) {
    link_msg_t m;
    memset(&m, 0, sizeof(m));
    m.type = MSG_CONNECT;
    m.sender = link->conn.local_wire;
    m.target = link->conn.peer_wire;
    m.nonce = link->conn.local_nonce;
    m.token = link->conn.token;
    link->conn.attempts++;
    link->conn.connect_inflight = 1;
    link->conn.deadline = 0; /* armed when the CONNECT has been rendered */
    queue_link_msg(link, &m, false);
}

static void send_accept(cyrinx_link_t *link) {
    link_msg_t m;
    memset(&m, 0, sizeof(m));
    m.type = MSG_ACCEPT;
    m.sender = link->conn.local_wire;
    m.target = link->conn.peer_wire;
    m.token = link->conn.token;
    link->conn.accept_pending = 1;
    queue_link_msg(link, &m, true);
}

static void send_receipt(cyrinx_link_t *link, uint32_t wire_no, uint32_t status, uint32_t count,
                         uint32_t mask) {
    link_msg_t m;
    memset(&m, 0, sizeof(m));
    m.type = MSG_RECEIPT;
    m.sender = link->conn.local_wire != 0 ? link->conn.local_wire : link->local_wire;
    m.transfer = wire_no;
    m.status = status;
    m.count = count;
    m.mask = mask;
    queue_link_msg(link, &m, true);
}

static bool conn_live(const cyrinx_link_t *link) {
    return link->conn.state == CYRINX_LINK_CONNECTION_ESTABLISHING ||
           link->conn.state == CYRINX_LINK_CONNECTION_ACTIVE;
}

static void conn_open(cyrinx_link_t *link, uint32_t peer_wire, uint32_t peer_nonce, uint64_t handle,
                      uint32_t role) {
    memset(&link->conn, 0, sizeof(link->conn));
    link->conn.id = ++link->next_connection_id;
    link->conn.state = CYRINX_LINK_CONNECTION_ESTABLISHING;
    link->conn.role = role;
    link->conn.local_wire = link->local_wire;
    link->conn.local_nonce = link->local_nonce;
    link->conn.peer_wire = peer_wire;
    link->conn.peer_nonce = peer_nonce;
    link->conn.peer_handle = handle;
    emit_connection(link, CYRINX_LINK_REASON_NONE);
    if (role == CYRINX_LINK_ROLE_INITIATOR) {
        link->conn.token = (uint32_t)(splitmix(&link->rng) & 0xFFFFu) | 1u;
        send_connect(link);
    } else {
        link->conn.deadline = add_ticks(link->now, link->cfg.establish_timeout_ticks);
    }
}

static void outbound_terminal(cyrinx_link_t *link, outbound_t *o, uint32_t outcome, uint32_t reason,
                              uint32_t mask) {
    emit_outbound(link, o, CYRINX_LINK_TRANSFER_TERMINAL, outcome, reason, mask);
    o->state = OUT_FREE;
}

/* Ends the reassembly and wipes its buffer, so no byte of one message can
 * reach a later one, whatever a peer sends next. */
static void inbound_clear(cyrinx_link_t *link) {
    uint32_t used = link->reasm.message_length <= link->cfg.max_message_bytes ? link->reasm.message_length
                                                                              : link->cfg.max_message_bytes;
    memset(link->reasm.data, 0, used);
    link->reasm.message_length = 0;
    link->reasm.active = 0;
    link->reasm.transfer = 0;
    link->reasm.mask_valid = 0;
}

/* End every transfer and the connection: stop (immediate close) or a
 * connection failure. */
static void conn_end(cyrinx_link_t *link, uint32_t state, uint32_t reason) {
    for (uint32_t i = 0; i < link->cfg.outbound_capacity; i++) {
        outbound_t *o = &link->outbound[i];
        if (o->state == OUT_FREE) {
            continue;
        }
        if (o->state == OUT_RENDERING) {
            /* Cancelled in the transmitter; the outcome follows its events. */
            o->cancel_requested = 1;
            continue;
        }
        uint32_t why = o->state == OUT_ACCEPTED ? CYRINX_LINK_REASON_CANCEL_BEFORE_RENDER
                                                : CYRINX_LINK_REASON_CANCEL_AFTER_RENDER;
        if (state == CYRINX_LINK_CONNECTION_FAILED) {
            outbound_terminal(link, o, CYRINX_LINK_OUTCOME_FAILED, reason, 0);
        } else {
            outbound_terminal(link, o, CYRINX_LINK_OUTCOME_CANCELLED, why, 0);
        }
    }
    if (link->reasm.active && link->reasm.transfer != 0) {
        emit_inbound(link, CYRINX_LINK_TRANSFER_TERMINAL,
                     state == CYRINX_LINK_CONNECTION_FAILED ? CYRINX_LINK_OUTCOME_PARTIAL
                                                            : CYRINX_LINK_OUTCOME_CANCELLED,
                     reason, NULL);
    }
    inbound_clear(link);
    if (conn_live(link)) {
        link->conn.state = state;
        emit_connection(link, reason);
    }
    link->conn.connect_inflight = 0;
    link->conn.accept_pending = 0;
}

static void link_on_stopping(cyrinx_link_t *link, uint32_t reason) {
    conn_end(link, CYRINX_LINK_CONNECTION_CLOSED, reason);
    link->candidate_wire = 0;
    link->quiet_until = 0;
    (void)cyrinx_stream_tx_flush(link->tx, NULL);
    if (link->crx != NULL && atomic_load_explicit(&link->ctl_state, memory_order_acquire) == CTL_ARMED) {
        atomic_store_explicit(&link->ctl_cancel, 1, memory_order_release);
    }
    link->pend_count = 0;
    link->pend_head = 0;
}

/* Elect against the candidate peer when there is no live connection. */
static void try_elect(cyrinx_link_t *link) {
    if (link->lifecycle != CYRINX_SESSION_LIFECYCLE_RUNNING || conn_live(link) || link->candidate_wire == 0 ||
        link->local_wire == 0) {
        return;
    }
    uint32_t role =
        tuple_greater(link->local_nonce, link->local_wire, link->candidate_nonce, link->candidate_wire)
            ? CYRINX_LINK_ROLE_INITIATOR
            : CYRINX_LINK_ROLE_RESPONDER;
    conn_open(link, link->candidate_wire, link->candidate_nonce, link->candidate_handle, role);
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
            if (c->state == CYRINX_SESSION_LIFECYCLE_FAILED) {
                conn_end(link, CYRINX_LINK_CONNECTION_FAILED, CYRINX_LINK_REASON_TRANSPORT_FAILED);
            }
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
        case CYRINX_SESSION_CHANGE_PEER_UPDATED: {
            uint32_t wire = (uint32_t)c->value;
            uint32_t nonce = (uint32_t)((c->value >> 32) & 0xFFFFu);
            if (c->kind == CYRINX_SESSION_CHANGE_PEER_FOUND) {
                e = event_new(link, CYRINX_LINK_EVENT_PEER_FOUND);
                e->peer = c->handle;
                e->peer_wire_id = wire;
                e->value = nonce;
            }
            if (link->candidate_wire == 0 || link->candidate_wire == wire) {
                link->candidate_wire = wire;
                link->candidate_nonce = nonce;
                link->candidate_handle = c->handle;
            }
            try_elect(link);
            break;
        }
        case CYRINX_SESSION_CHANGE_PEER_LOST:
            e = event_new(link, CYRINX_LINK_EVENT_PEER_LOST);
            e->peer = c->handle;
            e->peer_wire_id = (uint32_t)c->value;
            e->reason = c->reason;
            if (link->candidate_wire == (uint32_t)c->value) {
                link->candidate_wire = 0; /* an established connection keeps its own liveness */
            }
            break;
        default:
            break;
        }
    }
}

/* ---------------- Outbound ---------------- */

static outbound_t *outbound_by_transfer(cyrinx_link_t *link, uint64_t transfer) {
    for (uint32_t i = 0; i < link->cfg.outbound_capacity; i++) {
        if (link->outbound[i].state != OUT_FREE && link->outbound[i].transfer == transfer) {
            return &link->outbound[i];
        }
    }
    return NULL;
}

static void apply_send(cyrinx_link_t *link, command_t *cmd) {
    if (link->conn.state != CYRINX_LINK_CONNECTION_ACTIVE) {
        emit_reject(link, cmd->id, CYRINX_STATUS_ERR_STATE, CYRINX_LINK_REASON_NOT_CONNECTED);
        return;
    }
    outbound_t *slot = NULL;
    for (uint32_t i = 0; i < link->cfg.outbound_capacity; i++) {
        if (link->outbound[i].state == OUT_FREE) {
            slot = &link->outbound[i];
            break;
        }
    }
    if (slot == NULL) {
        emit_reject(link, cmd->id, CYRINX_STATUS_ERR_BUSY, CYRINX_LINK_REASON_QUEUE_FULL);
        return;
    }
    uint8_t *data = slot->data;
    memset(slot, 0, sizeof(*slot));
    slot->data = data;
    memcpy(slot->data, cmd->payload, cmd->length);
    slot->state = OUT_ACCEPTED;
    slot->flags = cmd->flags;
    slot->transfer = ++link->next_transfer_id;
    slot->command = cmd->id;
    slot->order = ++link->next_order;
    slot->length = cmd->length;
    slot->crc = cyrinx_bulk_crc32(slot->data, cmd->length);
    cyrinx_sha256(slot->data, cmd->length, slot->sha);
    slot->fragments = cmd->length == 0 ? 1u : (cmd->length + link->fragment_cap - 1u) / link->fragment_cap;
    link->next_wire_no = (link->next_wire_no % 0xFFFFu) + 1u;
    slot->wire_no = link->next_wire_no;
    link->stats.transfers_started++;
    emit_outbound(link, slot, CYRINX_LINK_TRANSFER_ACCEPTED, CYRINX_LINK_OUTCOME_NONE,
                  CYRINX_LINK_REASON_NONE, 0);
}

static void apply_cancel(cyrinx_link_t *link, command_t *cmd) {
    outbound_t *o = outbound_by_transfer(link, cmd->arg);
    if (o == NULL) {
        bool known = cmd->arg != 0 && cmd->arg <= link->next_transfer_id;
        emit_reject(link, cmd->id, known ? CYRINX_STATUS_ERR_STATE : CYRINX_STATUS_ERR_NOT_FOUND,
                    known ? CYRINX_LINK_REASON_ALREADY_TERMINAL : CYRINX_LINK_REASON_UNKNOWN_TRANSFER);
        return;
    }
    if (o->state == OUT_ACCEPTED) {
        outbound_terminal(link, o, CYRINX_LINK_OUTCOME_CANCELLED, CYRINX_LINK_REASON_CANCEL_BEFORE_RENDER, 0);
    } else if (o->state == OUT_AWAITING) {
        outbound_terminal(link, o, CYRINX_LINK_OUTCOME_CANCELLED, CYRINX_LINK_REASON_CANCEL_AFTER_RENDER, 0);
    } else {
        o->cancel_requested = 1;
        for (uint32_t i = 0; i < TX_QUEUE_MESSAGES; i++) {
            inflight_t *f = &link->inflight[i];
            if (f->handle != 0 && f->kind == TX_DATA && &link->outbound[f->slot] == o) {
                (void)cyrinx_stream_tx_cancel(link->tx, f->handle);
            }
        }
    }
}

/* All of a message's fragments are terminal in the transmitter. */
static void outbound_rendered(cyrinx_link_t *link, outbound_t *o) {
    if (o->cancelled > 0) {
        uint32_t why = o->sample_end > o->sample_first ? CYRINX_LINK_REASON_CANCEL_DURING_RENDER
                                                       : CYRINX_LINK_REASON_CANCEL_BEFORE_RENDER;
        if (!o->cancel_requested) {
            outbound_terminal(link, o, CYRINX_LINK_OUTCOME_FAILED, CYRINX_LINK_REASON_RENDER_FAILED, 0);
        } else {
            outbound_terminal(link, o, CYRINX_LINK_OUTCOME_CANCELLED, why, 0);
        }
        return;
    }
    emit_outbound(link, o, CYRINX_LINK_TRANSFER_RENDERED, CYRINX_LINK_OUTCOME_NONE, CYRINX_LINK_REASON_NONE,
                  0);
    if (o->cancel_requested) {
        outbound_terminal(link, o, CYRINX_LINK_OUTCOME_CANCELLED, CYRINX_LINK_REASON_CANCEL_AFTER_RENDER, 0);
    } else if (o->flags & CYRINX_LINK_SEND_BEST_EFFORT) {
        outbound_terminal(link, o, CYRINX_LINK_OUTCOME_BEST_EFFORT_COMPLETE, CYRINX_LINK_REASON_NONE, 0);
    } else {
        o->state = OUT_AWAITING;
        o->deadline = add_ticks(link->now, link->cfg.receipt_timeout_ticks);
        link->quiet_until = o->deadline;
        emit_outbound(link, o, CYRINX_LINK_TRANSFER_AWAITING_RECEIPT, CYRINX_LINK_OUTCOME_NONE,
                      CYRINX_LINK_REASON_NONE, 0);
    }
}

static void handle_receipt(cyrinx_link_t *link, const link_msg_t *m) {
    if (link->conn.state != CYRINX_LINK_CONNECTION_ACTIVE || m->sender != link->conn.peer_wire) {
        link->stats.frames_ignored++;
        return;
    }
    for (uint32_t i = 0; i < link->cfg.outbound_capacity; i++) {
        outbound_t *o = &link->outbound[i];
        if (o->state != OUT_AWAITING || o->wire_no != m->transfer || o->fragments != m->count) {
            continue;
        }
        uint32_t full = o->fragments == 32u ? 0xFFFFFFFFu : ((1u << o->fragments) - 1u);
        uint32_t mask = m->mask & full;
        link->quiet_until = 0;
        if (m->status == RECEIPT_COMPLETE && mask == full) {
            outbound_terminal(link, o, CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED, CYRINX_LINK_REASON_NONE, mask);
        } else if (m->status == RECEIPT_REFUSED) {
            outbound_terminal(link, o, CYRINX_LINK_OUTCOME_FAILED, CYRINX_LINK_REASON_REMOTE_REFUSED, mask);
        } else if (m->status == RECEIPT_PARTIAL && mask != 0) {
            outbound_terminal(link, o, CYRINX_LINK_OUTCOME_PARTIAL, CYRINX_LINK_REASON_NONE, mask);
        } else if (m->status == RECEIPT_INTEGRITY) {
            outbound_terminal(link, o, CYRINX_LINK_OUTCOME_FAILED, CYRINX_LINK_REASON_INTEGRITY, mask);
        } else {
            outbound_terminal(link, o, CYRINX_LINK_OUTCOME_FAILED, CYRINX_LINK_REASON_REMOTE_INCOMPLETE,
                              mask);
        }
        return;
    }
    link->stats.frames_ignored++; /* a late or repeated receipt */
}

/* ---------------- Inbound ---------------- */

/* The verdict on the current inbound message: everything the sender will
 * send has been heard (its last fragment) or the reassembly timer ran out. */
static void inbound_verdict(cyrinx_link_t *link, uint32_t reason) {
    reassembly_t *r = &link->reasm;
    uint32_t full = r->count == 32u ? 0xFFFFFFFFu : ((1u << r->count) - 1u);
    uint32_t status = RECEIPT_PARTIAL;
    if (r->mask_valid == full) {
        if (cyrinx_bulk_crc32(r->data, r->message_length) != r->message_crc) {
            status = RECEIPT_INTEGRITY;
            emit_inbound(link, CYRINX_LINK_TRANSFER_TERMINAL, CYRINX_LINK_OUTCOME_FAILED,
                         CYRINX_LINK_REASON_INTEGRITY, NULL);
        } else {
            mailbox_t *slot = NULL;
            for (uint32_t i = 0; i < link->cfg.mailbox_capacity; i++) {
                if (!link->mailbox[i].used) {
                    slot = &link->mailbox[i];
                    break;
                }
            }
            if (slot == NULL) {
                status = RECEIPT_REFUSED;
                emit_inbound(link, CYRINX_LINK_TRANSFER_TERMINAL, CYRINX_LINK_OUTCOME_FAILED,
                             CYRINX_LINK_REASON_MAILBOX_FULL, NULL);
            } else {
                uint8_t sha[32];
                slot->used = 1;
                slot->transfer = r->transfer;
                slot->length = r->message_length;
                memcpy(slot->data, r->data, r->message_length);
                cyrinx_sha256(slot->data, r->message_length, sha);
                status = RECEIPT_COMPLETE;
                emit_inbound(link, CYRINX_LINK_TRANSFER_TERMINAL, CYRINX_LINK_OUTCOME_RECEIVED,
                             CYRINX_LINK_REASON_NONE, sha);
            }
        }
    } else if (r->transfer != 0) {
        emit_inbound(link, CYRINX_LINK_TRANSFER_TERMINAL, CYRINX_LINK_OUTCOME_PARTIAL, reason, NULL);
    }
    if ((r->flags & FLAG_RECEIPT) && reason != CYRINX_LINK_REASON_SUPERSEDED) {
        send_receipt(link, r->wire_no, status, r->count, r->mask_valid);
    }
    link->last_inbound_wire_no = r->wire_no;
    link->last_inbound_peer = r->peer;
    inbound_clear(link);
}

static void handle_fragment(cyrinx_link_t *link, const fragment_t *f, const uint8_t *payload,
                            uint64_t payload_bytes, const uint8_t *validity, uint32_t blocks) {
    reassembly_t *r = &link->reasm;
    if (link->conn.state != CYRINX_LINK_CONNECTION_ACTIVE || f->sender != link->conn.peer_wire ||
        f->target != link->conn.local_wire) {
        link->stats.frames_ignored++;
        return;
    }
    /* Geometry before anything is stored: the sender cut the message into
     * fragments of the capacity of its transmit profile, which is our receive
     * profile, so every fragment's place is fixed by its index and the
     * accepted fragments cover exactly [0, message_length). */
    uint32_t cap = link->rx_fragment_cap;
    uint32_t expected_count =
        f->message_length == 0 ? 1u : (uint32_t)(((uint64_t)f->message_length + cap - 1u) / cap);
    uint64_t expected_offset = (uint64_t)f->index * cap;
    uint64_t expected_length = 0;
    if (expected_offset <= f->message_length) {
        expected_length = f->index + 1u < f->count ? cap : f->message_length - expected_offset;
    }
    if (f->message_length > link->cfg.max_message_bytes || f->count != expected_count ||
        f->count > CYRINX_LINK_MAX_FRAGMENTS || f->offset != expected_offset ||
        expected_offset > f->message_length || f->length != expected_length ||
        (uint64_t)FRAGMENT_HEADER + f->length + 4u > payload_bytes) {
        link->stats.frames_ignored++;
        return;
    }
    if (!r->active && f->transfer == link->last_inbound_wire_no && f->sender == link->last_inbound_peer) {
        link->stats.frames_ignored++; /* a repeat of a message already decided */
        return;
    }
    bool same = r->active && r->wire_no == f->transfer && r->peer == f->sender;
    if (same && (r->count != f->count || r->message_length != f->message_length ||
                 r->message_crc != f->message_crc)) {
        link->stats.frames_ignored++;
        return;
    }
    if (r->active && !same) {
        inbound_verdict(link, CYRINX_LINK_REASON_SUPERSEDED);
    }
    if (!r->active) {
        memset(r->data, 0, link->cfg.max_message_bytes);
        r->active = 1;
        r->wire_no = f->transfer;
        r->peer = f->sender;
        r->flags = f->flags;
        r->count = f->count;
        r->message_length = f->message_length;
        r->message_crc = f->message_crc;
        r->mask_valid = 0;
        r->transfer = 0;
    }
    /* Intact only if every block holding the fragment decoded and its CRC
     * matches. */
    uint64_t end = (uint64_t)FRAGMENT_HEADER + f->length + 4u;
    bool intact = true;
    for (uint64_t b = 0; b * BLOCK_BYTES < end; b++) {
        if (b >= blocks || validity[b] == 0) {
            intact = false;
            break;
        }
    }
    if (intact) {
        intact = get32(payload + FRAGMENT_HEADER + f->length) ==
                 cyrinx_bulk_crc32(payload + FRAGMENT_HEADER, f->length);
    }
    if (intact && (r->mask_valid & (1u << f->index)) != 0) {
        /* A repeat of a stored fragment: never overwrites it. One that differs
         * is refused and counted. */
        if (memcmp(r->data + f->offset, payload + FRAGMENT_HEADER, f->length) != 0) {
            link->stats.frames_ignored++;
        }
        return;
    }
    if (intact) {
        memcpy(r->data + f->offset, payload + FRAGMENT_HEADER, f->length);
        bool first = r->mask_valid == 0;
        r->mask_valid |= 1u << f->index;
        if (first) {
            r->transfer = ++link->next_transfer_id;
            link->stats.transfers_started++;
            emit_inbound(link, CYRINX_LINK_TRANSFER_RECEIVING, CYRINX_LINK_OUTCOME_NONE,
                         CYRINX_LINK_REASON_NONE, NULL);
        }
    } else {
        link->stats.fragments_damaged++;
    }
    r->deadline = add_ticks(link->now, link->cfg.reassembly_timeout_ticks);
    uint32_t full = r->count == 32u ? 0xFFFFFFFFu : ((1u << r->count) - 1u);
    if (r->mask_valid == full || f->index + 1u == f->count) {
        inbound_verdict(link, CYRINX_LINK_REASON_NONE);
    }
}

/* ---------------- Control messages ---------------- */

static void handle_link_msg(cyrinx_link_t *link, const link_msg_t *m) {
    connection_t *c = &link->conn;
    if (m->type == MSG_RECEIPT) {
        handle_receipt(link, m);
        return;
    }
    if (m->target != link->local_wire || link->lifecycle != CYRINX_SESSION_LIFECYCLE_RUNNING) {
        link->stats.frames_ignored++;
        return;
    }
    if (m->type == MSG_CONNECT) {
        if (!tuple_greater(m->nonce, m->sender, link->local_nonce, link->local_wire)) {
            link->stats.frames_ignored++; /* contradicts the election: we are the initiator */
            return;
        }
        if (c->state == CYRINX_LINK_CONNECTION_ACTIVE && c->peer_wire == m->sender) {
            if (c->token == m->token && c->role == CYRINX_LINK_ROLE_RESPONDER) {
                send_accept(link); /* our ACCEPT was lost: repeat it */
            } else {
                link->stats.frames_ignored++;
            }
            return;
        }
        if (conn_live(link) && c->peer_wire != m->sender) {
            link->stats.frames_ignored++; /* one connection at a time */
            return;
        }
        if (!conn_live(link) || c->role != CYRINX_LINK_ROLE_RESPONDER) {
            if (conn_live(link)) {
                conn_end(link, CYRINX_LINK_CONNECTION_FAILED, CYRINX_LINK_REASON_SUPERSEDED);
            }
            conn_open(link, m->sender, m->nonce,
                      link->candidate_wire == m->sender ? link->candidate_handle : 0,
                      CYRINX_LINK_ROLE_RESPONDER);
        }
        c->token = m->token;
        c->peer_nonce = m->nonce;
        c->deadline = 0;
        if (!c->accept_pending) {
            send_accept(link);
        }
        return;
    }
    if (m->type == MSG_ACCEPT) {
        if (c->state == CYRINX_LINK_CONNECTION_ESTABLISHING && c->role == CYRINX_LINK_ROLE_INITIATOR &&
            m->sender == c->peer_wire && m->token == c->token) {
            c->state = CYRINX_LINK_CONNECTION_ACTIVE;
            c->deadline = 0;
            link->quiet_until = 0;
            emit_connection(link, CYRINX_LINK_REASON_NONE);
        } else {
            link->stats.frames_ignored++;
        }
    }
}

/* ======================================================================
 * 5. Transmit scheduler and receive path
 * ====================================================================== */

static void history_open(cyrinx_link_t *link, uint64_t first) {
    link->history[link->hist_next].first = first;
    link->history[link->hist_next].end = NO_END;
    link->history[link->hist_next].used = 1;
    link->hist_next = (link->hist_next + 1u) % CYRINX_LINK_TX_HISTORY;
}

static void history_close(cyrinx_link_t *link, uint64_t first, uint64_t end) {
    for (uint32_t i = 0; i < CYRINX_LINK_TX_HISTORY; i++) {
        if (link->history[i].used && link->history[i].end == NO_END && link->history[i].first == first) {
            link->history[i].end = end;
            return;
        }
    }
    link->history[link->hist_next].first = first;
    link->history[link->hist_next].end = end;
    link->history[link->hist_next].used = 1;
    link->hist_next = (link->hist_next + 1u) % CYRINX_LINK_TX_HISTORY;
}

/* True when [first, end) of the capture clock overlaps one of our own
 * transmissions widened by the margin. */
static bool self_gated(const cyrinx_link_t *link, uint64_t first, uint64_t end) {
    uint64_t m = link->cfg.self_gate_margin_samples;
    for (uint32_t i = 0; i < CYRINX_LINK_TX_HISTORY; i++) {
        const interval_t *h = &link->history[i];
        if (!h->used) {
            continue;
        }
        uint64_t lo = h->first > m ? h->first - m : 0;
        uint64_t hi = h->end == NO_END ? NO_END : h->end + m;
        if (first < hi && end > lo) {
            return true;
        }
    }
    return false;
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

static cyrinx_abi_status_t enqueue_frame(cyrinx_link_t *link, size_t length, uint64_t *handle) {
    return cyrinx_stream_tx_enqueue(link->tx, &link->tx_profile, link->frame_buf, length, handle);
}

/* Hand one control message to the bearer. */
static bool transmit_control(cyrinx_link_t *link, const pending_tx_t *item) {
    link->stats.transmissions++;
    if (link->crx != NULL) {
        size_t written = 0;
        if (cyrinx_control_encode(link->cfg.control_geometry, CYRINX_CONTROL_CLASS_BEACON, item->bytes,
                                  item->length, link->ctl_pcm + link->cfg.lead_in_samples,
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
        link->ctl_len = total + tail;
        link->ctl_pos = 0;
        atomic_store_explicit(&link->ctl_cancel, 0, memory_order_relaxed);
        atomic_store_explicit(&link->ctl_state, CTL_ARMED, memory_order_release);
        return true;
    }
    inflight_t *f = inflight_free_entry(link);
    if (f == NULL) {
        return false;
    }
    uint8_t *p = link->frame_buf;
    p[0] = ENVELOPE_MAGIC;
    p[1] = (uint8_t)(item->kind == TX_ENGINE ? KIND_ENGINE : KIND_LINK);
    put16(p + 2, item->length);
    memcpy(p + 4, item->bytes, item->length);
    put32(p + 4 + item->length, cyrinx_bulk_crc32(p, 4u + item->length));
    uint64_t handle = 0;
    if (enqueue_frame(link, 8u + item->length, &handle) != CYRINX_STATUS_OK) {
        return false;
    }
    memset(f, 0, sizeof(*f));
    f->handle = handle;
    f->kind = item->kind;
    f->link_type = item->link_type;
    f->epoch = item->epoch;
    f->token = item->token;
    return true;
}

static void control_done(cyrinx_link_t *link, uint32_t kind, uint32_t link_type, uint64_t epoch,
                         uint64_t token, bool ok) {
    if (kind == TX_ENGINE) {
        cyrinx_session_input_t in;
        input_init(&in, CYRINX_SESSION_INPUT_TX_DONE, link->now);
        in.epoch = epoch;
        in.token = token;
        in.status = ok ? CYRINX_STATUS_OK : CYRINX_STATUS_ERR_STATE;
        (void)engine_step(link, &in, NULL);
        return;
    }
    if (link_type == MSG_CONNECT && link->conn.connect_inflight) {
        link->conn.connect_inflight = 0;
        link->conn.deadline = add_ticks(link->now, link->cfg.connect_timeout_ticks);
        link->quiet_until = link->conn.deadline;
    } else if (link_type == MSG_ACCEPT && link->conn.accept_pending) {
        link->conn.accept_pending = 0;
        if (ok && link->conn.state == CYRINX_LINK_CONNECTION_ESTABLISHING) {
            link->conn.state = CYRINX_LINK_CONNECTION_ACTIVE;
            emit_connection(link, CYRINX_LINK_REASON_NONE);
        }
    }
}

/* Start a message: every fragment goes to the transmitter at once, so the
 * frames are rendered back to back. */
static void start_burst(cyrinx_link_t *link, uint32_t slot_index) {
    outbound_t *o = &link->outbound[slot_index];
    uint32_t queued = 0;
    for (uint32_t k = 0; k < o->fragments; k++) {
        inflight_t *f = inflight_free_entry(link);
        if (f == NULL) {
            break;
        }
        uint32_t offset = k * link->fragment_cap;
        uint32_t length = o->length - offset < link->fragment_cap ? o->length - offset : link->fragment_cap;
        if (o->length == 0) {
            offset = 0;
            length = 0;
        }
        uint8_t *p = link->frame_buf;
        memset(p, 0, FRAGMENT_HEADER);
        p[0] = ENVELOPE_MAGIC;
        p[1] = KIND_DATA;
        p[2] = (uint8_t)((o->flags & CYRINX_LINK_SEND_BEST_EFFORT) ? 0u : FLAG_RECEIPT);
        p[3] = (uint8_t)k;
        p[4] = (uint8_t)o->fragments;
        put32(p + 6, link->conn.local_wire);
        put32(p + 10, link->conn.peer_wire);
        put16(p + 14, o->wire_no);
        put32(p + 16, o->length);
        put32(p + 20, o->crc);
        put32(p + 24, offset);
        put16(p + 28, length);
        put16(p + 32, session_crc16(p, 32));
        memcpy(p + FRAGMENT_HEADER, o->data + offset, length);
        put32(p + FRAGMENT_HEADER + length, cyrinx_bulk_crc32(o->data + offset, length));
        uint64_t handle = 0;
        if (enqueue_frame(link, FRAGMENT_HEADER + length + 4u, &handle) != CYRINX_STATUS_OK) {
            break;
        }
        memset(f, 0, sizeof(*f));
        f->handle = handle;
        f->kind = TX_DATA;
        f->slot = slot_index;
        f->fragment = k;
        queued++;
        link->stats.transmissions++;
    }
    o->state = OUT_RENDERING;
    if (queued < o->fragments) {
        /* The transmitter refused a frame: cancel what was queued; the
         * cancellations end the transfer as a render failure. */
        o->cancelled += o->fragments - queued;
        for (uint32_t i = 0; i < TX_QUEUE_MESSAGES; i++) {
            inflight_t *f = &link->inflight[i];
            if (f->handle != 0 && f->kind == TX_DATA && f->slot == slot_index) {
                (void)cyrinx_stream_tx_cancel(link->tx, f->handle);
            }
        }
        if (queued == 0) {
            outbound_rendered(link, o);
        }
    }
}

static bool channel_clear(const cyrinx_link_t *link) {
    return !link->carrier && link->now >= link->busy_until;
}

/* Remove the pending transmission at logical position `index`. */
static pending_tx_t pending_take(cyrinx_link_t *link, uint32_t index) {
    pending_tx_t item = link->pending[(link->pend_head + index) % CYRINX_LINK_MAX_PENDING_TX];
    for (uint32_t i = index; i + 1u < link->pend_count; i++) {
        link->pending[(link->pend_head + i) % CYRINX_LINK_MAX_PENDING_TX] =
            link->pending[(link->pend_head + i + 1u) % CYRINX_LINK_MAX_PENDING_TX];
    }
    link->pend_count--;
    return item;
}

static bool outbound_in_flight(const cyrinx_link_t *link) {
    for (uint32_t i = 0; i < link->cfg.outbound_capacity; i++) {
        if (link->outbound[i].state == OUT_AWAITING || link->outbound[i].state == OUT_RENDERING) {
            return true;
        }
    }
    return false;
}

static uint32_t oldest_accepted(const cyrinx_link_t *link) {
    uint32_t best = UINT32_MAX;
    for (uint32_t i = 0; i < link->cfg.outbound_capacity; i++) {
        if (link->outbound[i].state == OUT_ACCEPTED &&
            (best == UINT32_MAX || link->outbound[i].order < link->outbound[best].order)) {
            best = i;
        }
    }
    return best;
}

/* Choose the next transmission, highest priority first:
 *   1. the link's responses (ACCEPT, RECEIPT), which the peer is waiting for;
 *   2. the link's other control messages (CONNECT);
 *   3. the oldest accepted message, when this endpoint holds the turn;
 *   4. the engine's control messages, in the order the engine emitted them.
 * While a connection exists, an engine beacon waits until the channel has been
 * quiet for longer than the responder's holdoff and nothing is queued to
 * send, so discovery traffic cannot starve the connection; the engine then
 * receives TX_DONE later and schedules its next beacon a full interval after
 * that. Nothing starts while a foreign frame is being received or within the
 * guard after one, and nothing but a response starts while this endpoint is
 * waiting for one (quiet_until). */
static void pump_transmit(cyrinx_link_t *link) {
    if (link->closing || link->lifecycle != CYRINX_SESSION_LIFECYCLE_RUNNING || transmitter_busy(link) ||
        !channel_clear(link)) {
        return;
    }
    bool quiet = link->now < link->quiet_until;
    uint32_t pick = UINT32_MAX;
    for (uint32_t pass = 0; pass < 2 && pick == UINT32_MAX; pass++) {
        for (uint32_t i = 0; i < link->pend_count; i++) {
            const pending_tx_t *p = &link->pending[(link->pend_head + i) % CYRINX_LINK_MAX_PENDING_TX];
            bool response = p->kind == TX_LINK && (p->link_type == MSG_ACCEPT || p->link_type == MSG_RECEIPT);
            if ((pass == 0 && response) || (pass == 1 && p->kind == TX_LINK && !quiet)) {
                pick = i;
                break;
            }
        }
    }
    if (pick != UINT32_MAX) {
        pending_tx_t item = pending_take(link, pick);
        if (!transmit_control(link, &item)) {
            control_done(link, item.kind, item.link_type, item.epoch, item.token, false);
        }
        return;
    }
    if (quiet) {
        return;
    }
    bool connected = link->conn.state == CYRINX_LINK_CONNECTION_ACTIVE;
    uint32_t best = oldest_accepted(link);
    if (link->conn.state == CYRINX_LINK_CONNECTION_ACTIVE && !link->reasm.active &&
        !outbound_in_flight(link) && best != UINT32_MAX) {
        uint64_t holdoff = link->conn.role == CYRINX_LINK_ROLE_RESPONDER ? link->cfg.responder_holdoff_ticks
                                                                         : link->cfg.turn_guard_ticks;
        if (link->now >= add_ticks(link->last_activity, holdoff)) {
            start_burst(link, best);
        }
        return; /* a message waiting for its turn goes before a beacon */
    }
    for (uint32_t i = 0; i < link->pend_count; i++) {
        const pending_tx_t *p = &link->pending[(link->pend_head + i) % CYRINX_LINK_MAX_PENDING_TX];
        if (p->kind != TX_ENGINE) {
            continue;
        }
        if (connected &&
            (link->reasm.active || outbound_in_flight(link) ||
             link->now < add_ticks(link->last_activity, link->cfg.responder_holdoff_ticks +
                                                            link->cfg.responder_holdoff_ticks / 2u))) {
            return;
        }
        pending_tx_t item = pending_take(link, i);
        if (!transmit_control(link, &item)) {
            control_done(link, item.kind, item.link_type, item.epoch, item.token, false);
        }
        return;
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
        history_open(link, first);
        if (f->kind == TX_DATA) {
            outbound_t *o = &link->outbound[f->slot];
            if (!o->started) {
                o->started = 1;
                o->sample_first = first;
                emit_outbound(link, o, CYRINX_LINK_TRANSFER_RENDERING, CYRINX_LINK_OUTCOME_NONE,
                              CYRINX_LINK_REASON_NONE, 0);
            }
        }
        return;
    }
    if (ev->kind != CYRINX_STREAM_TX_EVENT_COMPLETED && ev->kind != CYRINX_STREAM_TX_EVENT_CANCELLED) {
        return;
    }
    bool ok = ev->kind == CYRINX_STREAM_TX_EVENT_COMPLETED;
    uint64_t first = tx_to_link(link, ev->rendered_first);
    uint64_t end = first + ev->rendered_count;
    if (ev->rendered_count > 0) {
        history_close(link, first, ok ? tx_to_link(link, ev->sample_index) : end);
        link->last_activity = link->now;
    }
    inflight_t entry = *f;
    f->handle = 0;
    if (entry.kind == TX_DATA) {
        outbound_t *o = &link->outbound[entry.slot];
        if (o->state != OUT_RENDERING) {
            return;
        }
        if (ok) {
            o->completed++;
            o->sample_end = tx_to_link(link, ev->sample_index);
        } else {
            o->cancelled++;
            if (ev->rendered_count > 0) {
                o->sample_end = end;
                if (!o->started) {
                    o->sample_first = first;
                }
            }
        }
        if (o->completed + o->cancelled >= o->fragments) {
            outbound_rendered(link, o);
        }
        return;
    }
    control_done(link, entry.kind, entry.link_type, entry.epoch, entry.token, ok);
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
            history_close(link, link->ctl_first, link->ctl_end);
            link->last_activity = link->now;
        }
        atomic_store_explicit(&link->ctl_state, CTL_IDLE, memory_order_release);
        control_done(link, item.kind, item.link_type, item.epoch, item.token, ok);
    }
}

static void channel_activity(cyrinx_link_t *link, uint64_t airtime_ticks) {
    uint64_t hold = airtime_ticks > link->cfg.turn_guard_ticks ? airtime_ticks : link->cfg.turn_guard_ticks;
    uint64_t until = add_ticks(link->now, hold);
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

/* A control message from either bearer. Returns false for our own. */
static void control_message(cyrinx_link_t *link, const uint8_t *body, size_t len) {
    if (len >= 1 && (body[0] == MSG_CONNECT || body[0] == MSG_ACCEPT || body[0] == MSG_RECEIPT)) {
        link_msg_t m;
        if (!decode_link_msg(body, len, &m)) {
            link->stats.frames_unparsed++;
            engine_control_received(link, NULL, 0, 0);
            return;
        }
        if (m.sender == link->local_wire || (m.sender == link->conn.local_wire && m.sender != 0)) {
            link->stats.self_frames_by_id++;
            return;
        }
        engine_control_received(link, NULL, 0, 0);
        handle_link_msg(link, &m);
        return;
    }
    session_beacon_t beacon;
    bool is_beacon = session_beacon_decode(body, len, &beacon);
    if (is_beacon && beacon.sender == link->local_wire) {
        link->stats.self_frames_by_id++;
        return;
    }
    engine_control_received(link, body, len, 0);
    /* After a failed election, a peer's next beacon starts another (the
     * engine reports a known peer again only every half expiry). */
    if (is_beacon && !conn_live(link) && link->candidate_wire == 0 &&
        beacon.service == link->cfg.service_id && beacon.sender != 0) {
        link->candidate_wire = beacon.sender;
        link->candidate_nonce = beacon.nonce;
        link->candidate_handle = 0;
        try_elect(link);
    }
}

static void handle_frame(cyrinx_link_t *link, const cyrinx_stream_rx_event_t *ev) {
    link->stats.frames_received++;
    if (self_gated(link, ev->frame_start_sample, ev->frame_end_sample)) {
        link->stats.self_frames_gated++;
        return;
    }
    uint64_t air = samples_to_ticks(ev->frame_end_sample - ev->frame_start_sample);
    const uint8_t *p = link->rx_payload;
    uint32_t blocks = ev->blocks_total < link->rx_blocks ? ev->blocks_total : link->rx_blocks;
    if (ev->status != CYRINX_STATUS_OK || blocks == 0 || link->rx_validity[0] == 0 ||
        ev->payload_bytes < BLOCK_BYTES || p[0] != ENVELOPE_MAGIC) {
        link->stats.frames_unparsed++;
        channel_activity(link, 0);
        engine_control_received(link, NULL, 0, 0);
        return;
    }
    if (p[1] == KIND_ENGINE || p[1] == KIND_LINK) {
        uint32_t len = get16(p + 2);
        if (len > CYRINX_SESSION_CONTROL_MAX || get32(p + 4 + len) != cyrinx_bulk_crc32(p, 4u + len) ||
            (p[1] == KIND_LINK && len > CYRINX_LINK_CONTROL_MAX)) {
            link->stats.frames_unparsed++;
            channel_activity(link, 0);
            engine_control_received(link, NULL, 0, 0);
            return;
        }
        channel_activity(link, 0);
        control_message(link, p + 4, len);
        return;
    }
    fragment_t f;
    if (p[1] != KIND_DATA || !decode_fragment_header(p, &f)) {
        link->stats.frames_unparsed++;
        channel_activity(link, 0);
        engine_control_received(link, NULL, 0, 0);
        return;
    }
    if (f.sender == link->local_wire || (f.sender == link->conn.local_wire && f.sender != 0)) {
        link->stats.self_frames_by_id++;
        return;
    }
    bool more = f.index + 1u < f.count;
    channel_activity(link, more ? air : 0);
    engine_control_received(link, NULL, 0, more ? air : 0);
    handle_fragment(link, &f, p, ev->payload_bytes, link->rx_validity, blocks);
}

static void poll_receivers(cyrinx_link_t *link) {
    cyrinx_stream_rx_event_t ev;
    for (uint32_t loop = 0; loop < MAX_RX_LOOPS; loop++) {
        cyrinx_abi_status_t st = cyrinx_stream_rx_process(link->rx);
        for (uint32_t guard = 0; guard <= CYRINX_STREAM_RX_MAX_QUEUED_EVENTS; guard++) {
            memset(&ev, 0, sizeof(ev));
            ev.struct_size = CYRINX_STREAM_RX_EVENT_V1_SIZE;
            ev.abi_version = CYRINX_STREAM_RX_EVENT_ABI_VERSION;
            cyrinx_abi_status_t d = cyrinx_stream_rx_drain(
                link->rx, &ev, link->rx_payload, link->rx_payload_cap, link->rx_validity, link->rx_blocks);
            if (d != CYRINX_STATUS_OK) {
                break;
            }
            if (ev.kind == CYRINX_STREAM_RX_EVENT_FRAME) {
                handle_frame(link, &ev);
            }
        }
        if (st != CYRINX_STATUS_ERR_BUSY) {
            break;
        }
    }
    if (link->crx == NULL) {
        return;
    }
    cyrinx_control_rx_event_t cev;
    for (uint32_t loop = 0; loop < MAX_RX_LOOPS; loop++) {
        cyrinx_abi_status_t st = cyrinx_control_rx_process(link->crx);
        for (uint32_t guard = 0; guard <= CYRINX_CONTROL_RX_MAX_QUEUED_EVENTS; guard++) {
            memset(&cev, 0, sizeof(cev));
            cev.struct_size = CYRINX_CONTROL_RX_EVENT_V1_SIZE;
            cev.abi_version = CYRINX_CONTROL_RX_EVENT_ABI_VERSION;
            if (cyrinx_control_rx_drain(link->crx, &cev) != CYRINX_STATUS_OK) {
                break;
            }
            if (cev.kind != CYRINX_CONTROL_RX_EVENT_MESSAGE) {
                continue;
            }
            link->stats.control_received++;
            if (self_gated(link, cev.frame_start_sample, cev.frame_end_sample)) {
                link->stats.self_frames_gated++;
                continue;
            }
            uint32_t len = cev.payload_len <= CYRINX_CONTROL_MAX_PAYLOAD_BYTES ? cev.payload_len : 0;
            channel_activity(link, 0);
            control_message(link, cev.payload, len);
        }
        if (st != CYRINX_STATUS_ERR_BUSY) {
            break;
        }
    }
}

/* Carrier sense: a receiver has found a preamble that is not ours and is
 * waiting for the rest of the frame. */
static void sense_carrier(cyrinx_link_t *link) {
    bool sensed = false;
    cyrinx_stream_rx_snapshot_t s;
    memset(&s, 0, sizeof(s));
    s.struct_size = CYRINX_STREAM_RX_SNAPSHOT_V1_SIZE;
    s.abi_version = CYRINX_STREAM_RX_SNAPSHOT_ABI_VERSION;
    if (cyrinx_stream_rx_snapshot(link->rx, &s) == CYRINX_STATUS_OK &&
        s.acquisition_state == CYRINX_STREAM_RX_STATE_FRAME_PENDING) {
        sensed = true;
    }
    if (link->crx != NULL) {
        cyrinx_control_rx_snapshot_t c;
        memset(&c, 0, sizeof(c));
        c.struct_size = CYRINX_CONTROL_RX_SNAPSHOT_V1_SIZE;
        c.abi_version = CYRINX_CONTROL_RX_SNAPSHOT_ABI_VERSION;
        if (cyrinx_control_rx_snapshot(link->crx, &c) == CYRINX_STATUS_OK &&
            c.state == CYRINX_CONTROL_RX_STATE_DECODING) {
            sensed = true;
        }
    }
    uint64_t pos = atomic_load_explicit(&link->captured, memory_order_acquire);
    if (sensed && (transmitter_busy(link) || self_gated(link, pos, pos + 1u))) {
        sensed = false; /* our own signal, or too close to it to tell */
    }
    if (sensed && !link->carrier) {
        link->stats.carrier_deferrals++;
        uint64_t air = samples_to_ticks(link->rx_frame_samples);
        channel_activity(link, air);
        engine_control_received(link, NULL, 0, air);
    }
    if (sensed) {
        link->last_activity = link->now;
    }
    link->carrier = sensed ? 1u : 0u;
}

/* ======================================================================
 * 6. Service and public worker calls
 * ====================================================================== */

static void apply_commands(cyrinx_link_t *link) {
    uint32_t count = link->cmd_count;
    for (uint32_t i = 0; i < count; i++) {
        command_t *cmd = &link->commands[link->cmd_head];
        link->cmd_head = (link->cmd_head + 1u) % link->cfg.command_capacity;
        link->cmd_count--;
        cyrinx_session_input_t in;
        uint32_t reason = 0;
        cyrinx_abi_status_t st;
        switch (cmd->kind) {
        case CMD_START:
        case CMD_STOP:
            input_init(&in, cmd->kind == CMD_START ? CYRINX_SESSION_INPUT_START : CYRINX_SESSION_INPUT_STOP,
                       link->now);
            st = engine_step(link, &in, &reason);
            if (st != CYRINX_STATUS_OK) {
                emit_reject(link, cmd->id, st, CYRINX_LINK_REASON_LIFECYCLE)->value = reason;
            }
            break;
        case CMD_SEND:
            apply_send(link, cmd);
            break;
        case CMD_CANCEL:
            apply_cancel(link, cmd);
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
    connection_t *c = &link->conn;
    if (c->state == CYRINX_LINK_CONNECTION_ESTABLISHING && c->deadline != 0 && link->now >= c->deadline) {
        if (c->role == CYRINX_LINK_ROLE_INITIATOR && c->attempts < link->cfg.connect_attempts) {
            send_connect(link);
        } else {
            uint32_t failed_peer = c->peer_wire;
            conn_end(link, CYRINX_LINK_CONNECTION_FAILED, CYRINX_LINK_REASON_TIMEOUT);
            link->quiet_until = 0;
            if (link->candidate_wire == failed_peer) {
                link->candidate_wire = 0; /* elect again when the engine next reports it */
            }
        }
    }
    for (uint32_t i = 0; i < link->cfg.outbound_capacity; i++) {
        outbound_t *o = &link->outbound[i];
        if (o->state == OUT_AWAITING && link->now >= o->deadline) {
            link->quiet_until = 0;
            outbound_terminal(link, o, CYRINX_LINK_OUTCOME_FAILED, CYRINX_LINK_REASON_TIMEOUT, 0);
        }
    }
    if (link->reasm.active && link->now >= link->reasm.deadline) {
        inbound_verdict(link, CYRINX_LINK_REASON_TIMEOUT);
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
    (void)engine_step(link, &in, NULL);
}

cyrinx_abi_status_t cyrinx_link_service(cyrinx_link_t *link) {
    if (link == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    uint64_t cap = atomic_load_explicit(&link->captured, memory_order_acquire);
    uint64_t ren = atomic_load_explicit(&link->rendered, memory_order_acquire);
    uint64_t now = samples_to_ticks(cap > ren ? cap : ren);
    link->now = now > link->now ? now : link->now;

    poll_transmitter(link);
    poll_receivers(link);
    sense_carrier(link);
    apply_commands(link);
    run_timers(link);
    finish_close(link);
    pump_transmit(link);
    uint64_t prepared = 0;
    for (uint32_t i = 0; i < TX_QUEUE_MESSAGES; i++) {
        if (cyrinx_stream_tx_prepare(link->tx, &prepared) != CYRINX_STATUS_OK) {
            break;
        }
    }
    return CYRINX_STATUS_OK;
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

cyrinx_abi_status_t cyrinx_link_send(cyrinx_link_t *link, const uint8_t *payload, size_t length,
                                     uint32_t flags, uint64_t *out_command) {
    if (link == NULL || (payload == NULL && length != 0) || length > link->cfg.max_message_bytes ||
        (flags & ~CYRINX_LINK_SEND_BEST_EFFORT) != 0) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    return push_command(link, CMD_SEND, flags, 0, payload, length, out_command);
}

cyrinx_abi_status_t cyrinx_link_cancel(cyrinx_link_t *link, uint64_t transfer, uint64_t *out_command) {
    if (link == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    return push_command(link, CMD_CANCEL, 0, transfer, NULL, 0, out_command);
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
    es.struct_size = CYRINX_SESSION_SNAPSHOT_V2_SIZE;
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
    config->bearer = CYRINX_LINK_BEARER_FRAME;
    config->channel_count = 1;
    config->control_geometry = CYRINX_CONTROL_GEOMETRY_S240_K165;
    config->max_message_bytes = DEFAULT_MAX_MESSAGE_BYTES;
    config->outbound_capacity = DEFAULT_OUTBOUND;
    config->mailbox_capacity = DEFAULT_MAILBOX;
    config->event_capacity = DEFAULT_EVENTS;
    config->command_capacity = DEFAULT_COMMANDS;
    config->connect_attempts = DEFAULT_CONNECT_ATTEMPTS;
    config->beacon_interval_ticks = DEFAULT_BEACON_INTERVAL;
    config->beacon_jitter_ticks = DEFAULT_BEACON_JITTER;
    config->peer_expiry_ticks = DEFAULT_PEER_EXPIRY;
    config->connect_timeout_ticks = DEFAULT_CONNECT_TIMEOUT;
    config->establish_timeout_ticks = DEFAULT_ESTABLISH_TIMEOUT;
    config->receipt_timeout_ticks = DEFAULT_RECEIPT_TIMEOUT;
    config->reassembly_timeout_ticks = DEFAULT_REASSEMBLY_TIMEOUT;
    config->turn_guard_ticks = DEFAULT_TURN_GUARD;
    config->responder_holdoff_ticks = DEFAULT_RESPONDER_HOLDOFF;
    config->self_gate_margin_samples = DEFAULT_SELF_GATE_MARGIN;
    config->lead_in_samples = DEFAULT_LEAD_IN;
    config->gap_samples = DEFAULT_GAP;
    config->tail_samples = DEFAULT_TAIL;
}

static bool in_range(uint64_t v, uint64_t lo, uint64_t hi) {
    return v >= lo && v <= hi;
}

static bool config_valid(const cyrinx_link_config_t *c) {
    if (!cyrinx_abi_accepts(c, CYRINX_LINK_CONFIG_V1_SIZE, CYRINX_LINK_CONFIG_ABI_VERSION)) {
        return false;
    }
    if (c->reserved0 != 0 || c->reserved1 != 0 || c->random_seed == 0) {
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
    cyrinx_stream_rx_destroy(link->rx);
    cyrinx_control_rx_destroy(link->crx);
    if (link->outbound != NULL) {
        for (uint32_t i = 0; i < link->cfg.outbound_capacity; i++) {
            link_free(link, link->outbound[i].data);
        }
    }
    if (link->mailbox != NULL) {
        for (uint32_t i = 0; i < link->cfg.mailbox_capacity; i++) {
            link_free(link, link->mailbox[i].data);
        }
    }
    link_free(link, link->reasm.data);
    link_free(link, link->outbound);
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

cyrinx_abi_status_t cyrinx_link_create(const cyrinx_link_config_t *config, cyrinx_link_t **out_link) {
    if (out_link == NULL || !config_valid(config)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    if (config->allocator != NULL &&
        (config->allocator->allocate == NULL || config->allocator->release == NULL)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_profile_v2_t tx_profile;
    cyrinx_profile_v2_t rx_profile;
    cyrinx_abi_status_t st = lookup_profile(config->tx_profile_id, &tx_profile);
    if (st == CYRINX_STATUS_OK) {
        st = lookup_profile(config->rx_profile_id, &rx_profile);
    }
    if (st != CYRINX_STATUS_OK) {
        return st;
    }
    uint64_t tx_frame = 0, tx_payload = 0, rx_frame = 0, rx_payload = 0;
    if (!profile_sizes(&tx_profile, &tx_frame, &tx_payload) ||
        !profile_sizes(&rx_profile, &rx_frame, &rx_payload) || tx_payload < BLOCK_BYTES ||
        rx_payload < BLOCK_BYTES || tx_payload > UINT32_MAX || rx_payload > UINT32_MAX) {
        return CYRINX_STATUS_ERR_UNSUPPORTED;
    }
    uint64_t fragment_cap = tx_payload - CYRINX_LINK_FRAGMENT_OVERHEAD;
    if (fragment_cap > 0xFFFFu) {
        fragment_cap = 0xFFFFu; /* the header's length field */
    }
    if ((uint64_t)config->max_message_bytes > fragment_cap * CYRINX_LINK_MAX_FRAGMENTS) {
        return CYRINX_STATUS_ERR_UNSUPPORTED;
    }
    uint64_t control_samples = 0;
    if (config->bearer == CYRINX_LINK_BEARER_MFSK &&
        cyrinx_control_frame_samples(config->control_geometry, CYRINX_CONTROL_CLASS_BEACON,
                                     &control_samples) != CYRINX_STATUS_OK) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }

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
    link->rx_profile = rx_profile;
    link->tx_frame_samples = tx_frame;
    link->rx_frame_samples = rx_frame;
    link->tx_payload_cap = (uint32_t)tx_payload;
    link->rx_payload_cap = (uint32_t)rx_payload;
    link->rx_blocks = (uint32_t)(rx_payload / BLOCK_BYTES);
    link->fragment_cap = (uint32_t)fragment_cap;
    link->rx_fragment_cap = (uint32_t)(rx_payload - CYRINX_LINK_FRAGMENT_OVERHEAD > 0xFFFFu
                                           ? 0xFFFFu
                                           : rx_payload - CYRINX_LINK_FRAGMENT_OVERHEAD);
    link->control_frame_samples = control_samples;
    link->rng = config->random_seed ^ 0x4C494E4B4C494E4Bull; /* "LINKLINK" */
    atomic_init(&link->captured, 0);
    atomic_init(&link->rendered, 0);
    atomic_init(&link->rx_overflows, 0);
    atomic_init(&link->ctl_state, CTL_IDLE);
    atomic_init(&link->ctl_cancel, 0);
    atomic_init(&link->ctl_total, 0);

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
    ALLOC(commands, (size_t)c->command_capacity * sizeof(command_t));
    ALLOC(command_storage, (size_t)c->command_capacity * c->max_message_bytes);
    ALLOC(events, (size_t)c->event_capacity * sizeof(cyrinx_link_event_t));
    ALLOC(outbound, (size_t)c->outbound_capacity * sizeof(outbound_t));
    ALLOC(mailbox, (size_t)c->mailbox_capacity * sizeof(mailbox_t));
    ALLOC(reasm.data, c->max_message_bytes);
    if (ok) {
        for (uint32_t i = 0; i < c->command_capacity; i++) {
            link->commands[i].payload = link->command_storage + (size_t)i * c->max_message_bytes;
        }
        for (uint32_t i = 0; ok && i < c->outbound_capacity; i++) {
            ALLOC(outbound[i].data, c->max_message_bytes);
        }
        for (uint32_t i = 0; ok && i < c->mailbox_capacity; i++) {
            ALLOC(mailbox[i].data, c->max_message_bytes);
        }
    }
    if (ok && c->bearer == CYRINX_LINK_BEARER_MFSK) {
        link->ctl_capacity = control_samples + c->lead_in_samples + c->tail_samples;
        ALLOC(ctl_pcm, (size_t)link->ctl_capacity * sizeof(float));
    }
#undef ALLOC
    if (!ok) {
        cyrinx_link_destroy(link);
        return CYRINX_STATUS_ERR_INTERNAL;
    }

    /* Session engine. */
    cyrinx_session_config_t sc;
    cyrinx_session_config_init_v2(&sc);
    sc.random_seed = c->random_seed;
    sc.beacon_interval_ticks = c->beacon_interval_ticks;
    sc.beacon_jitter_ticks = c->beacon_jitter_ticks >= c->beacon_interval_ticks / 4u
                                 ? c->beacon_jitter_ticks
                                 : (c->beacon_interval_ticks / 4u > 0 ? c->beacon_interval_ticks / 4u : 1u);
    sc.peer_expiry_ticks = c->peer_expiry_ticks;
    sc.lbt_guard_ticks = c->turn_guard_ticks;
    sc.service_id = c->service_id;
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

    /* Bulk receiver. */
    cyrinx_stream_rx_config_t rc;
    memset(&rc, 0, sizeof(rc));
    rc.struct_size = CYRINX_STREAM_RX_CONFIG_V1_SIZE;
    rc.abi_version = CYRINX_STREAM_RX_CONFIG_ABI_VERSION;
    rc.channel_count = c->channel_count;
    if (has_alloc) {
        link->rx_alloc.allocate = rx_allocate;
        link->rx_alloc.deallocate = rx_deallocate;
        link->rx_alloc.user = &link->alloc;
    }
    st = cyrinx_stream_rx_create(&link->rx_profile, &rc, has_alloc ? &link->rx_alloc : NULL, &link->rx);
    if (st != CYRINX_STATUS_OK) {
        cyrinx_link_destroy(link);
        return st;
    }

    if (c->bearer == CYRINX_LINK_BEARER_MFSK) {
        cyrinx_control_rx_config_t cc;
        memset(&cc, 0, sizeof(cc));
        cc.struct_size = CYRINX_CONTROL_RX_CONFIG_V1_SIZE;
        cc.abi_version = CYRINX_CONTROL_RX_CONFIG_ABI_VERSION;
        cc.geometry_id = c->control_geometry;
        cc.channel_count = c->channel_count;
        cc.class_mask = 1u << CYRINX_CONTROL_CLASS_BEACON;
        st = cyrinx_control_rx_create(&cc, &link->crx);
        if (st != CYRINX_STATUS_OK) {
            cyrinx_link_destroy(link);
            return st;
        }
    }

    /* The link's single observation cursor on the engine. */
    cyrinx_session_snapshot_t snap;
    memset(&snap, 0, sizeof(snap));
    snap.struct_size = CYRINX_SESSION_SNAPSHOT_V2_SIZE;
    snap.abi_version = CYRINX_SESSION_ABI_VERSION;
    cyrinx_session_input_t in;
    input_init(&in, CYRINX_SESSION_INPUT_SUBSCRIBE, 0);
    in.output = &snap;
    cyrinx_session_step_result_t result;
    memset(&result, 0, sizeof(result));
    result.struct_size = CYRINX_SESSION_STEP_RESULT_V2_SIZE;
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
