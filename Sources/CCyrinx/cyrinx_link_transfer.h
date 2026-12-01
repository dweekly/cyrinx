/* The live link's stand-in for role election, association and message
 * transfer (docs/LIVE_LINK.md). Internal: included once, by cyrinx_link.c,
 * after the context, the engine executor and the transmit helpers it uses, so
 * every function here stays static. It is in its own file because it is meant
 * to be replaced when the session engine takes these over (plan C3-18, C3-19,
 * C3-22).
 *
 * What cyrinx_link.c calls here:
 *   conn_live, try_elect, conn_end        election and the connection's end
 *   apply_send, apply_cancel              the send and cancel commands
 *   handle_link_bytes, beacon_heard       a received control message
 *   handle_data_frame                     a received bulk frame of kind data
 *   data_first_sample, data_frame_done    the transmitter's events for a fragment
 *   link_message_done                     a CONNECT, ACCEPT or RECEIPT was rendered
 *   pump_message, holds_beacons           turn-taking for messages and beacons
 *   transfer_timers                       connection, receipt and reassembly deadlines
 */
#ifndef CYRINX_LINK_TRANSFER_H
#define CYRINX_LINK_TRANSFER_H

/* Empty unless cyrinx_link.c includes it: tools that parse every header in the
 * target on its own (the API inventory) must see nothing here. */
#ifdef CYRINX_LINK_TRANSFER_INCLUDED_BY_LINK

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
    link->decided_count = 0;
    emit_connection(link, CYRINX_LINK_REASON_NONE);
    if (role == CYRINX_LINK_ROLE_INITIATOR) {
        /* The same token for a repeated election against the same peer, so a
         * responder that went active on an ACCEPT we never heard answers it. */
        if (link->last_token_peer != peer_wire || link->last_token == 0) {
            link->last_token = (uint32_t)(splitmix(&link->rng) & 0xFFFFu) | 1u;
            link->last_token_peer = peer_wire;
        }
        link->conn.token = link->last_token;
        send_connect(link);
    } else {
        link->conn.deadline = add_ticks(link->now, link->cfg.establish_timeout_ticks);
    }
}

static bool outbound_rendering(const cyrinx_link_t *link) {
    for (uint32_t i = 0; i < link->cfg.outbound_capacity; i++) {
        if (link->outbound[i].state == OUT_RENDERING) {
            return true;
        }
    }
    return false;
}

static void outbound_terminal(cyrinx_link_t *link, outbound_t *o, uint32_t outcome, uint32_t reason,
                              uint32_t mask) {
    emit_outbound(link, o, CYRINX_LINK_TRANSFER_TERMINAL, outcome, reason, mask);
    o->state = OUT_FREE;
    if (link->conn.close_pending && !outbound_rendering(link)) {
        link->conn.close_pending = 0;
        emit_connection(link, link->conn.close_reason); /* after its last transfer's outcome */
    }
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
        link->conn.state = state; /* admission closes now */
        if (outbound_rendering(link)) {
            link->conn.close_pending = 1;
            link->conn.close_reason = reason;
        } else {
            emit_connection(link, reason);
        }
    }
    link->conn.connect_inflight = 0;
    link->conn.accept_pending = 0;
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
    slot->admitted_at = link->now;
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
        bool known = cmd->arg != 0 && cmd->arg <= link->next_transfer_id &&
                     !(link->reasm.active && cmd->arg == link->reasm.transfer);
        emit_reject(link, cmd->id, known ? CYRINX_STATUS_ERR_STATE : CYRINX_STATUS_ERR_NOT_FOUND,
                    known ? CYRINX_LINK_REASON_ALREADY_TERMINAL : CYRINX_LINK_REASON_UNKNOWN_TRANSFER);
        return;
    }
    if (o->state == OUT_ACCEPTED) {
        outbound_terminal(link, o, CYRINX_LINK_OUTCOME_CANCELLED, CYRINX_LINK_REASON_CANCEL_BEFORE_RENDER, 0);
    } else if (o->state == OUT_AWAITING) {
        link->quiet_until = 0; /* its receipt no longer holds the channel */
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
        uint32_t mask = m->mask;
        bool valid = (mask & ~full) == 0 && m->status >= RECEIPT_COMPLETE && m->status <= RECEIPT_INTEGRITY &&
                     (m->status != RECEIPT_COMPLETE || mask == full) &&
                     (m->status != RECEIPT_PARTIAL || mask != full);
        if (!valid) {
            link->stats.frames_ignored++; /* malformed: the send keeps waiting */
            return;
        }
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
    if (link->decided_count == 16u) {
        memmove(link->decided, link->decided + 1, 15u * sizeof(link->decided[0]));
        link->decided_count = 15u;
    }
    link->decided[link->decided_count++] = r->wire_no;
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
    for (uint32_t i = 0; i < link->decided_count; i++) {
        if (link->decided[i] == f->transfer && !(r->active && r->wire_no == f->transfer)) {
            link->stats.frames_ignored++; /* a repeat of a message already decided */
            return;
        }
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
    /* Wait for the frames still to come, as well as the usual timeout. */
    uint64_t remaining = (uint64_t)(f->count - 1u - f->index) * samples_to_ticks(link->rx_frame_samples);
    r->deadline = add_ticks(add_ticks(link->now, link->cfg.reassembly_timeout_ticks), remaining);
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

static void data_first_sample(cyrinx_link_t *link, uint32_t slot, uint64_t first) {
    outbound_t *o = &link->outbound[slot];
    if (!o->started) {
        o->started = 1;
        o->sample_first = first;
        emit_outbound(link, o, CYRINX_LINK_TRANSFER_RENDERING, CYRINX_LINK_OUTCOME_NONE,
                      CYRINX_LINK_REASON_NONE, 0);
    }
}

/* One fragment is terminal in the transmitter: completed (ok, ending at
 * completed_end) or cancelled after rendering [first, rendered_end), or before
 * any sample when rendered_end is 0. */
static void data_frame_done(cyrinx_link_t *link, uint32_t slot, bool ok, uint64_t first,
                            uint64_t rendered_end, uint64_t completed_end) {
    outbound_t *o = &link->outbound[slot];
    if (o->state != OUT_RENDERING) {
        return;
    }
    if (ok) {
        o->completed++;
        o->sample_end = completed_end;
    } else {
        o->cancelled++;
        if (rendered_end != 0) {
            o->sample_end = rendered_end;
            if (!o->started) {
                o->sample_first = first;
            }
        }
    }
    if (o->completed + o->cancelled >= o->fragments) {
        outbound_rendered(link, o);
    }
}

static void link_message_done(cyrinx_link_t *link, uint32_t link_type, bool ok) {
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

static void transfer_timers(cyrinx_link_t *link) {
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

/* A CONNECT, ACCEPT or RECEIPT from either bearer. */
static void handle_link_bytes(cyrinx_link_t *link, const uint8_t *body, size_t len) {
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
}

/* After a failed election, a peer's next beacon starts another (the engine
 * reports a known peer again only every half expiry). */
static void beacon_heard(cyrinx_link_t *link, const session_beacon_t *beacon) {
    if (link->lifecycle == CYRINX_SESSION_LIFECYCLE_RUNNING && !conn_live(link) &&
        link->candidate_wire == 0 && beacon->service == link->cfg.service_id && beacon->sender != 0) {
        link->candidate_wire = beacon->sender;
        link->candidate_nonce = beacon->nonce;
        link->candidate_handle = 0;
        try_elect(link);
    }
}

/* A bulk frame whose envelope is not a control message; block 0 decoded. */
static void handle_data_frame(cyrinx_link_t *link, const uint8_t *p, uint64_t payload_bytes, uint32_t blocks,
                              uint64_t airtime_ticks) {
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
    channel_activity(link, more ? airtime_ticks : 0);
    engine_control_received(link, NULL, 0, more ? airtime_ticks : 0);
    handle_fragment(link, &f, p, payload_bytes, link->rx_validity, blocks);
}

/* Start the oldest accepted message when this endpoint holds the turn. True
 * when a message started or is waiting for its turn (it goes before any
 * beacon). */
static bool pump_message(cyrinx_link_t *link) {
    uint32_t best = oldest_accepted(link);
    if (link->conn.state == CYRINX_LINK_CONNECTION_ACTIVE && !link->reasm.active &&
        !outbound_in_flight(link) && best != UINT32_MAX) {
        uint64_t holdoff = link->conn.role == CYRINX_LINK_ROLE_RESPONDER ? link->cfg.responder_holdoff_ticks
                                                                         : link->cfg.turn_guard_ticks;
        uint64_t since = link->last_activity;
        if (link->conn.role == CYRINX_LINK_ROLE_RESPONDER && link->outbound[best].admitted_at > since) {
            since = link->outbound[best].admitted_at; /* the initiator may be starting too */
        }
        if (link->now >= add_ticks(since, holdoff)) {
            start_burst(link, best);
        }
        return true;
    }
    return false;
}

/* While connected, an engine beacon waits until the channel has been quiet for
 * longer than the responder's holdoff and nothing is in flight. */
static bool holds_beacons(const cyrinx_link_t *link) {
    return link->conn.state == CYRINX_LINK_CONNECTION_ACTIVE &&
           (link->reasm.active || outbound_in_flight(link) ||
            link->now < add_ticks(link->last_activity, link->cfg.responder_holdoff_ticks +
                                                           link->cfg.responder_holdoff_ticks / 2u));
}

#endif /* CYRINX_LINK_TRANSFER_INCLUDED_BY_LINK */
#endif /* CYRINX_LINK_TRANSFER_H */
