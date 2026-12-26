/* Cyrinx 3.0 session engine: manual-profile best-effort messages (C3-19)
 * and reliable delivery by selective repeat (C3-22). See
 * docs/SESSION_MESSAGES.md.
 *
 * A message is copied at acceptance into a zeroed outbound slot, cut into
 * segments that each fill one block of a bulk frame of the caller's profile
 * (block_bytes minus an 8-byte header), announced with its identity, length
 * and digest, and sent in this endpoint's turns. The receiver admits a block
 * only at the index and length the announcement implies, never overwrites a
 * held block, and reports `received` only after every segment is held, the
 * digest of the whole message matches and a mailbox slot took it. Buffers are
 * zeroed when a message starts and ends. The engine does no DSP: the host
 * names the profile's block size and frame capacity and reports each received
 * frame's per-block validity.
 *
 * Commits happen only inside input handlers (never in the transmission pump),
 * so the shutdown-reserve probe sees every one. */
#include <string.h>

#include "cyrinx/cyrinx_control.h"
#include "cyrinx_session_internal.h"
#include "cyrinx_session_wire.h"

/* At most 2^3 messages in a row go without the host's own frames before those are tried again. */
#define OWN_FAILURES_MAX 4u
#define REMINDERS_MAX 4u /* turns in a row in which a receiver says again what is missing */

typedef session_transfer_t transfer_t;

/* Message ids: 15 bits, with bit 15 naming the sender's role, so neither
 * endpoint can mistake its own transmissions, heard back, for the peer's. */
#define MESSAGE_ID_MASK 0x7FFFu
#define TEXT_CLASS_BYTES 140u /* slot of CYRINX_CONTROL_CLASS_TEXT */
/* A bundle's type byte, and its parts with their length bytes. */
#define BUNDLE_HEAD 1u
#define BUNDLE_ACK (1u + SESSION_WIRE_ACK_OVERHEAD + SESSION_ACK_SHORT_BITMAP)
#define BUNDLE_TURN (1u + SESSION_WIRE_CONNECTION_SIZE)
#define MESSAGE_FROM_INITIATOR 0x8000u
/* Fragments in one acknowledgement: at most 4 * 408 segments past the first
 * missing one are described; anything beyond is sent again. */
#define MAX_ACK_FRAGMENTS 4u

static bool terminal(const transfer_t *transfer) {
    return transfer->state == CYRINX_SESSION_TRANSFER_TERMINAL;
}

/* ---------------- Bitmaps ---------------- */

static bool bit_get(const uint64_t *map, uint32_t index) {
    return ((map[index / 64u] >> (index % 64u)) & 1u) != 0;
}

static void bit_set(uint64_t *map, uint32_t index) {
    map[index / 64u] |= 1ull << (index % 64u);
}

static uint32_t bit_count(const uint64_t *map) {
    uint32_t count = 0;
    for (uint32_t i = 0; i < SESSION_SEGMENT_WORDS; i++) {
        for (uint64_t word = map[i]; word != 0; word &= word - 1u) {
            count++;
        }
    }
    return count;
}

/* ---------------- Storage ---------------- */

size_t session_arena_bytes(uint32_t max_message_bytes, uint32_t outbound_capacity,
                           uint32_t mailbox_capacity) {
    return (size_t)max_message_bytes * (1u + outbound_capacity + mailbox_capacity) + SESSION_MAX_FRAME_BYTES;
}

static uint8_t *rx_bytes(cyrinx_session_engine_t *session) {
    return session->arena;
}

static uint8_t *frame_bytes(cyrinx_session_engine_t *session) {
    return session->arena + session->max_message_bytes;
}

static uint8_t *outbound_bytes(cyrinx_session_engine_t *session, uint32_t slot) {
    return frame_bytes(session) + SESSION_MAX_FRAME_BYTES + (size_t)slot * session->max_message_bytes;
}

static uint8_t *mailbox_bytes(cyrinx_session_engine_t *session, uint32_t slot) {
    return outbound_bytes(session, session->outbound_capacity) + (size_t)slot * session->max_message_bytes;
}

static void digest4(const uint8_t *data, uint32_t length, uint8_t out[4]) {
    uint8_t full[32];
    cyrinx_sha256(data, length, full);
    memcpy(out, full, 4);
}

/* Length of segment `index` (< segments) of a message: every segment but the
 * last is segment_bytes long. index * segment_bytes < length, so no wrap. */
static uint32_t segment_length(uint32_t length, uint32_t segment_bytes, uint32_t index) {
    uint32_t left = length - index * segment_bytes;
    return left < segment_bytes ? left : segment_bytes;
}

/* ---------------- Records ---------------- */

static transfer_t *find_transfer(cyrinx_session_engine_t *session, uint64_t id) {
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_TRANSFERS && id != 0; i++) {
        if (session->msg.transfers[i].id == id) {
            return &session->msg.transfers[i];
        }
    }
    return NULL;
}

static void publish(cyrinx_session_engine_t *session, transfer_t *transfer) {
    transfer->end_epoch = session->epoch;
    transfer->end_generation = session->generation + 1u; /* the commit being built */
    uint32_t detail = transfer->direction | (transfer->outcome << 8) |
                      ((transfer->flags & CYRINX_SESSION_TRANSFER_IN_MAILBOX) != 0 ? 1u << 16 : 0u) |
                      ((transfer->rounds & 0xFFu) << 24);
    session_add_change(session, CYRINX_SESSION_CHANGE_TRANSFER, transfer->state, transfer->reason, detail,
                       transfer->id, (uint64_t)transfer->done | ((uint64_t)transfer->segments << 32));
}

/* The immutable description, so a cursor can rebuild a record from commits. */
static void publish_info(cyrinx_session_engine_t *session, transfer_t *transfer) {
    session_add_change(session, CYRINX_SESSION_CHANGE_TRANSFER_INFO, transfer->direction, 0,
                       (uint32_t)transfer->message_id | ((transfer->flags & 0xFFFFu) << 16), transfer->id,
                       (uint64_t)transfer->length | ((uint64_t)transfer->profile_id << 32));
}

/* A record whose last change the live cursor has not acknowledged: reusing
 * it would hide that change from a cursor that rebases (contract 7.4). */
static bool unseen(const cyrinx_session_engine_t *session, const transfer_t *transfer) {
    /* A cursor whose lease has run out at this input's `now` pins nothing,
     * even before the timer has released it. */
    return session->cursor_id != 0 && !session_cursor_expired(session) &&
           (transfer->end_epoch > session->cursor_ack_epoch ||
            (transfer->end_epoch == session->cursor_ack_epoch &&
             transfer->end_generation > session->cursor_ack_generation));
}

static void set_state(cyrinx_session_engine_t *session, transfer_t *transfer, uint32_t state) {
    transfer->state = state;
    publish(session, transfer);
}

/* A free record, else the oldest terminal one not holding a mailbox entry
 * whose last change the live cursor has acknowledged. NULL when none: a
 * lagging cursor can hold the table until it acknowledges or its lease runs
 * out. */
static transfer_t *new_record(cyrinx_session_engine_t *session) {
    transfer_t *chosen = NULL;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_TRANSFERS; i++) {
        transfer_t *transfer = &session->msg.transfers[i];
        if (transfer->id == 0) {
            chosen = transfer;
            break;
        }
        if (terminal(transfer) && (transfer->flags & CYRINX_SESSION_TRANSFER_IN_MAILBOX) == 0 &&
            !unseen(session, transfer) && (chosen == NULL || transfer->id < chosen->id)) {
            chosen = transfer;
        }
    }
    if (chosen != NULL) {
        memset(chosen, 0, sizeof(*chosen));
        chosen->id = ++session->msg.next_transfer_id;
        chosen->connection = session->conn.id;
    }
    return chosen;
}

static void start_judging(session_messages_t *msg) {
    msg->own_frames = 0;
    memset(msg->own, 0, sizeof(msg->own));
    memset(msg->listed, 0, sizeof(msg->listed));
}

static void reset_head(session_messages_t *msg, uint64_t id) {
    msg->head = id;
    msg->loss_proven = false;
    memset(msg->sent, 0, sizeof(msg->sent));
    msg->short_sent = false;
    msg->short_lost = false;
    msg->sturdy = false;
    msg->broken = false;
    msg->chosen = false;
    msg->own_broke = false;
    start_judging(msg);
    memset(msg->acked, 0, sizeof(msg->acked));
    memset(msg->owed, 0, sizeof(msg->owed));
    msg->repair_next = 0;
    msg->ack_seen = false;
    memset(msg->plan, 0, sizeof(msg->plan));
    msg->planned = false;
    msg->announce_due = false;
    msg->refill = false; /* a refill belongs to the head that asked for it (#248 review) */
}

/* Terminal outcome; an outbound message's bytes are zeroed and its slot freed. */
static void finish(cyrinx_session_engine_t *session, transfer_t *transfer, uint32_t outcome,
                   uint32_t reason) {
    transfer->outcome = outcome;
    transfer->reason = reason;
    set_state(session, transfer, CYRINX_SESSION_TRANSFER_TERMINAL);
    if (transfer->direction == CYRINX_SESSION_DIRECTION_OUTBOUND) {
        if (session->msg.outbound_used[transfer->slot]) {
            memset(outbound_bytes(session, transfer->slot), 0, session->max_message_bytes);
            session->msg.outbound_used[transfer->slot] = false;
        }
        if (session->msg.head == transfer->id) {
            reset_head(&session->msg, 0);
        }
    }
}

static uint32_t cancel_reason(const transfer_t *transfer) {
    return transfer->state == CYRINX_SESSION_TRANSFER_ACCEPTED    ? CYRINX_SESSION_REASON_CANCEL_BEFORE_RENDER
           : transfer->state == CYRINX_SESSION_TRANSFER_RENDERING ? CYRINX_SESSION_REASON_CANCEL_DURING_RENDER
                                                                  : CYRINX_SESSION_REASON_CANCEL_AFTER_RENDER;
}

/* Partial when positive evidence exists for some segments, else failed. */
static uint32_t evidence_outcome(const transfer_t *transfer) {
    return transfer->done > 0 ? CYRINX_SESSION_OUTCOME_PARTIAL : CYRINX_SESSION_OUTCOME_FAILED;
}

/* Every segment was handed to the sink, or the frame on the air carries
 * those that were not. */
static bool sent_whole(const cyrinx_session_engine_t *session, const transfer_t *transfer) {
    const session_messages_t *msg = &session->msg;
    if (transfer->state == CYRINX_SESSION_TRANSFER_RENDERED ||
        transfer->state == CYRINX_SESSION_TRANSFER_AWAITING_RECEIPT) {
        return true;
    }
    if (msg->head != transfer->id || msg->tx_transfer != transfer->id) {
        return false;
    }
    for (uint32_t index = 0; index < transfer->segments; index++) {
        if (!bit_get(msg->sent, index) && !bit_get(msg->flight, index)) {
            return false;
        }
    }
    return true;
}

/* How an outbound message ends without a receipt or refusal: unconfirmed
 * when it is reliable, was sent whole and nothing proves that the receiver
 * misses a part (it may hold all of it, #220); otherwise by the evidence. */
static uint32_t unanswered_outcome(const cyrinx_session_engine_t *session, const transfer_t *transfer) {
    if (transfer->direction == CYRINX_SESSION_DIRECTION_OUTBOUND &&
        (transfer->flags & CYRINX_SESSION_SEND_RELIABLE) != 0 && sent_whole(session, transfer) &&
        (session->msg.head != transfer->id || !session->msg.loss_proven)) {
        return CYRINX_SESSION_OUTCOME_UNCONFIRMED;
    }
    return evidence_outcome(transfer);
}

static uint32_t open_outbound(const cyrinx_session_engine_t *session) {
    uint32_t open = 0;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_TRANSFERS; i++) {
        const transfer_t *transfer = &session->msg.transfers[i];
        open += transfer->id != 0 && transfer->direction == CYRINX_SESSION_DIRECTION_OUTBOUND &&
                        !terminal(transfer)
                    ? 1u
                    : 0u;
    }
    return open;
}

/* The oldest nonterminal outbound message, whatever its state. */
static transfer_t *oldest_open(cyrinx_session_engine_t *session) {
    transfer_t *oldest = NULL;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_TRANSFERS; i++) {
        transfer_t *transfer = &session->msg.transfers[i];
        if (transfer->id != 0 && transfer->direction == CYRINX_SESSION_DIRECTION_OUTBOUND &&
            !terminal(transfer) && (oldest == NULL || transfer->id < oldest->id)) {
            oldest = transfer;
        }
    }
    return oldest;
}

/* A best-effort message wholly rendered, waiting for the next reducer turn
 * to commit bestEffortComplete. */
static bool completing(const transfer_t *transfer) {
    return transfer->state == CYRINX_SESSION_TRANSFER_RENDERED &&
           (transfer->flags & CYRINX_SESSION_SEND_RELIABLE) == 0;
}

/* The oldest nonterminal outbound message with something left to send:
 * messages go one at a time, FIFO. */
static transfer_t *head_outbound(cyrinx_session_engine_t *session) {
    transfer_t *head = NULL;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_TRANSFERS; i++) {
        transfer_t *transfer = &session->msg.transfers[i];
        if (transfer->id != 0 && transfer->direction == CYRINX_SESSION_DIRECTION_OUTBOUND &&
            !terminal(transfer) && !completing(transfer) && (head == NULL || transfer->id < head->id)) {
            head = transfer;
        }
    }
    return head;
}

static bool connection_active(const cyrinx_session_engine_t *session) {
    return session->lifecycle == CYRINX_SESSION_LIFECYCLE_RUNNING && session->conn.id != 0 &&
           session->conn.state == CYRINX_SESSION_CONNECTION_ACTIVE;
}

/* Initiator: what a turn must leave before its link deadline so the peer
 * can still answer: a grant, the full lease it may lend, and the two
 * latency bounds of the grant's and the return's delivery. */
static uint64_t initiator_reserve(const cyrinx_session_engine_t *session) {
    return session->control_airtime_ticks + session->turn_lease_ticks + 2u * session->turn_latency_ticks + 1u;
}

/* Responder: the longest turn it can be lent, the shorter of its own lease
 * and the initiator's stated one. */
static uint64_t responder_lease(const cyrinx_session_engine_t *session) {
    uint64_t lent = session->conn.peer_lease_ticks;
    return lent != 0 && lent < session->turn_lease_ticks ? lent : session->turn_lease_ticks;
}

/* What this endpoint may still transmit in the turn it holds: for the
 * initiator, what its link deadline leaves after the peer's answer; for the
 * responder, the rest of the lease less a return. */
static uint64_t turn_budget(const cyrinx_session_engine_t *session) {
    const session_connection_t *conn = &session->conn;
    if (!connection_active(session) || conn->turn != CYRINX_SESSION_TURN_LOCAL) {
        return 0;
    }
    if (conn->role == CYRINX_SESSION_ROLE_INITIATOR) {
        uint64_t deadline = session_add_ticks(conn->last_heard, session->link_timeout_ticks);
        uint64_t held = session_connection_held_until(conn);
        uint64_t from = held > session->now ? held : session->now;
        uint64_t keep = session_add_ticks(from, initiator_reserve(session));
        return deadline > keep ? deadline - keep : 0;
    }
    uint64_t left = session->now < conn->lease_end ? conn->lease_end - session->now : 0;
    return left > session->control_airtime_ticks ? left - session->control_airtime_ticks : 0;
}

/* The airtime of one of the host's own bulk frames with `blocks` blocks, or of a sturdy one: that may be
 * shorter than the longest one it sends or receives. */
static uint64_t frame_airtime(const cyrinx_session_engine_t *session, uint32_t blocks) {
    return session->sturdy_airtime_ticks != 0 && blocks <= session->sturdy_blocks
               ? session->sturdy_airtime_ticks
               : session->bulk_airtime_ticks;
}

/* What a transfer's frames hold: its own ones, or sturdy ones once those are chosen for it. */
static uint32_t frame_blocks(const cyrinx_session_engine_t *session, const transfer_t *transfer) {
    return session->msg.head == transfer->id && session->msg.sturdy ? session->sturdy_blocks
                                                                    : transfer->blocks_per_frame;
}

/* Frames one full turn of this endpoint carries even while it owes one
 * acknowledgement fragment (on a lossless link it never owes more in one
 * turn): frames_per_turn, and no more than fit: for a responder, in the
 * lease it can be lent after an announcement, the acknowledgement and a
 * return; for the initiator, in a turn that begins as the peer is heard,
 * after an announcement and the acknowledgement, keeping the reserve for
 * its peer's answer. Admission and the partial-turn deferral both count
 * rounds at it, so a peer that keeps an acknowledgement owed every turn
 * cannot starve an admitted message. The frames hold `blocks` blocks. */
static uint64_t frames_per_round(const cyrinx_session_engine_t *session, uint32_t blocks) {
    uint64_t per_round = session->frames_per_turn;
    uint64_t room = 0;
    if (session->conn.role == CYRINX_SESSION_ROLE_RESPONDER) {
        uint64_t lease = responder_lease(session);
        uint64_t spent = 3u * session->control_airtime_ticks;
        room = lease > spent ? lease - spent : 0;
    } else {
        uint64_t spent = initiator_reserve(session) + 2u * session->control_airtime_ticks;
        room = session->link_timeout_ticks > spent ? session->link_timeout_ticks - spent : 0;
    }
    uint64_t fit = room / frame_airtime(session, blocks);
    return fit < per_round ? fit : per_round;
}

/* The least a turn must hold to carry the message on: a short text, or an
 * announcement and one frame. */
static uint64_t least_airtime(const cyrinx_session_engine_t *session, const transfer_t *transfer) {
    return transfer->text
               ? session->text_airtime_ticks
               : session->control_airtime_ticks + frame_airtime(session, frame_blocks(session, transfer));
}

/* A transmission that carries message bytes. */
static bool carries_data(uint8_t message) {
    return message == SESSION_WIRE_DATA || message == SESSION_WIRE_TEXT;
}

/* The frame in flight carries messages of ours, alone or in a bundle. */
static bool messages_on_air(const cyrinx_session_engine_t *session) {
    return session->tx_token != 0 &&
           (session->tx_kind == SESSION_TX_TRANSFER || session->tx_kind == SESSION_TX_BUNDLE);
}

/* ---------------- Planning a turn ---------------- */

static bool plan_empty(const session_messages_t *msg);

/* Choose what the head message sends in this turn: an announcement, then
 * the lowest segments not yet rendered, up to frames_per_turn frames (fewer
 * when the lease is shorter). Runs inside an input handler, which commits any
 * terminal outcome it publishes. A message whose rounds are spent ends here
 * and the next one is planned instead. */
static uint32_t ack_fragments(const session_messages_t *msg);
static bool ack_fits_bundle(const session_messages_t *msg);

/* Whether an acknowledgement is to go out in this turn. */
static bool ack_owed(const cyrinx_session_engine_t *session) {
    const session_messages_t *msg = &session->msg;
    return msg->ack_due && (!msg->acked_this_turn || msg->ack_sent > 0);
}

/* What the turn leaves for this endpoint's messages: acknowledgements owed
 * go first. Planning and the starvation bound use this one budget. */
static uint64_t plan_budget(const cyrinx_session_engine_t *session) {
    const session_messages_t *msg = &session->msg;
    uint64_t budget = turn_budget(session);
    /* A turn nobody lent sends no acknowledgement (pump_floor). */
    bool owes = !session->conn.spoke_up && ack_owed(session);
    uint64_t owed = owes ? (uint64_t)ack_fragments(msg) * session->control_airtime_ticks : 0u;
    return budget > owed ? budget - owed : 0u;
}

/* Plan as many unacknowledged segments of `from` as `room` allows. The scan
 * goes on where the last one stopped, so repairs that keep getting lost take
 * turns instead of the lowest holding back the rest. */
static void plan_repairs(session_messages_t *msg, const uint64_t *from, uint32_t segments, uint64_t *room) {
    uint32_t begin = msg->repair_next;
    for (uint32_t i = 0; i < segments && *room > 0; i++) {
        uint32_t index = (begin + i) % segments;
        if (bit_get(from, index) && !bit_get(msg->acked, index) && !bit_get(msg->plan, index)) {
            bit_set(msg->plan, index);
            msg->repair_next = (index + 1u) % segments;
            (*room)--;
        }
    }
}

/* An acknowledgement was used: what it leaves missing goes out now, what
 * was already owed first, and stays owed until a frame has carried it, whatever else
 * takes its place in this turn (#220). */
static void plan_informed(session_messages_t *msg, uint32_t segments, uint64_t *room) {
    plan_repairs(msg, msg->owed, segments, room);
    plan_repairs(msg, msg->sent, segments, room);
    for (uint32_t i = 0; i < SESSION_SEGMENT_WORDS; i++) {
        msg->owed[i] |= msg->sent[i] & ~msg->acked[i];
    }
}

/* Whether this message may use short frames, and `blocks` of it fit in one. */
static bool sends_short(const cyrinx_session_engine_t *session, const transfer_t *transfer) {
    return session->short_profile_id != 0 && session->conn.peer_reads_short &&
           transfer->block_bytes == session->short_block_bytes &&
           transfer->blocks_per_frame > session->short_blocks;
}

static bool fits_short_frame(const cyrinx_session_engine_t *session, const transfer_t *transfer,
                             uint32_t blocks) {
    return sends_short(session, transfer) && blocks <= session->short_blocks;
}

/* Whether this message may use sturdy frames: they need more of them, but break less easily. */
static bool sends_sturdy(const cyrinx_session_engine_t *session, const transfer_t *transfer) {
    return session->sturdy_profile_id != 0 && session->conn.peer_reads_short &&
           transfer->block_bytes == session->short_block_bytes &&
           transfer->blocks_per_frame > session->sturdy_blocks;
}

/* Whether `rounds` rounds carry so many segments in sturdy frames. */
static bool sturdy_carries(const cyrinx_session_engine_t *session, uint32_t segments, uint32_t rounds) {
    return segments <=
           (uint64_t)rounds * frames_per_round(session, session->sturdy_blocks) * session->sturdy_blocks;
}

/* A new message goes in sturdy frames from the start if the host prefers that and the rounds can carry it, or
 * if its own ones broke lately and one of those rounds may be lost. */
static bool begins_sturdy(const cyrinx_session_engine_t *session, const transfer_t *transfer) {
    return sends_sturdy(session, transfer) && transfer->segments > session->sturdy_blocks &&
           (session->prefer_sturdy || session->conn.own_skip > 0) &&
           sturdy_carries(session, transfer->segments,
                          session->max_rounds - (session->prefer_sturdy ? 0u : 1u));
}

static void choose_frames(cyrinx_session_engine_t *session, const transfer_t *transfer) {
    session_messages_t *msg = &session->msg;
    msg->chosen = true;
    msg->sturdy = begins_sturdy(session, transfer);
    if (!session->prefer_sturdy && session->conn.own_skip > 0 && sends_sturdy(session, transfer) &&
        transfer->segments > session->sturdy_blocks) {
        session->conn.own_skip--;
    }
}

/* The host's own frames brought a message through, or broke. After a break the next message goes without
 * them, after another in a row the next two, then four, and so on: what broke one frame, such as a moving
 * hand or the room, often breaks the next, but may be over later. */
static void note_own_frames(cyrinx_session_engine_t *session, bool broke) {
    session->conn.own_failures = !broke ? 0u
                                 : session->conn.own_failures < OWN_FAILURES_MAX
                                     ? session->conn.own_failures + 1u
                                     : OWN_FAILURES_MAX;
    session->conn.own_skip = broke ? 1u << (session->conn.own_failures - 1u) : 0u;
}

/* Once an acknowledgement says what the host's own frames brought: less than as many sturdy ones would have,
 * and the rest goes in those, if `later` rounds after this one can carry it, so that one may be lost. It need
 * not prove the loss: one that was composed too early only makes the rest slower. */
static void judge_frames(cyrinx_session_engine_t *session, const transfer_t *transfer, uint32_t later) {
    session_messages_t *msg = &session->msg;
    if (!msg->ack_seen || msg->own_frames == 0) {
        return;
    }
    /* Before the last segment an acknowledgement speaks of, one that none speaks of was in a part of it
     * that got lost. After it, the segments are missing. */
    uint32_t arrived = 0;
    bool in_list = false;
    for (uint32_t i = transfer->segments; i-- > 0;) {
        in_list = in_list || bit_get(msg->listed, i);
        const bool missing = in_list ? bit_get(msg->listed, i) && !bit_get(msg->acked, i) : true;
        arrived += bit_get(msg->own, i) && !missing ? 1u : 0u;
    }
    const bool broke = arrived < msg->own_frames * session->sturdy_blocks;
    if (!msg->sturdy && !(broke && msg->own_broke)) {
        note_own_frames(session, broke); /* each message counts as one break at most */
    }
    msg->own_broke = msg->own_broke || broke;
    /* When the others brought nothing at all, no round needs to be left over. */
    msg->sturdy = msg->sturdy || (broke && sturdy_carries(session, transfer->segments - bit_count(msg->acked),
                                                          later + (arrived == 0 ? 1u : 0u)));
    start_judging(msg);
}

/* Segments sent that no acknowledgement confirmed. */
static uint32_t unconfirmed(const session_messages_t *msg, uint32_t segments) {
    uint32_t count = 0;
    for (uint32_t i = 0; i < segments; i++) {
        count += bit_get(msg->sent, i) && !bit_get(msg->acked, i) ? 1u : 0u;
    }
    return count;
}

static void ensure_plan(cyrinx_session_engine_t *session) {
    session_messages_t *msg = &session->msg;
    if (session->sensed_until != 0) {
        return; /* listening: planned when that is over (session_transfer_replan) */
    }
    if (session->tx_token != 0) {
        /* A frame still on the air (a cancelled message's, say) uses the
         * turn until its TX_DONE, which plans again with what is left. */
        return;
    }
    if (session->conn.spoke_up && msg->turn_planned) {
        return; /* a turn nobody lent is over after one message, even a cancelled one */
    }
    uint64_t budget = plan_budget(session);
    for (;;) {
        transfer_t *transfer = head_outbound(session);
        /* A turn too short for it (an idle poll's lease) is returned with
         * the pending flag instead. */
        if (transfer == NULL || budget < least_airtime(session, transfer)) {
            return;
        }
        if (msg->head != transfer->id) {
            reset_head(msg, transfer->id);
        }
        if (msg->planned) {
            return;
        }
        if (transfer->message_id == 0 && session->now < msg->boundary_at) {
            /* The previous message's last frame may still be decoding: an
             * announcement now could reach the peer first and supersede it.
             * The next turn (or the timer at boundary_at) plans it. */
            return;
        }
        if (transfer->rounds >= session->max_rounds) {
            /* Rounds are spent. The peer gets one more turn without a round
             * (its receipt may be owed for a last frame it decoded after
             * returning the turn); then a receipt sent just before this
             * turn began can still be decoded within the latency bound, so
             * the message ends that much later (in the timer). */
            bool reliable_head = (transfer->flags & CYRINX_SESSION_SEND_RELIABLE) != 0;
            if (reliable_head &&
                (!transfer->grace_given || msg->grace_this_turn || session->now < msg->decoded_by)) {
                /* The grace turn counts only if it is granted once the last
                 * frame can have been decoded; an earlier one is granted but
                 * not counted (#253 review). */
                transfer->grace_given = transfer->grace_given || session->now >= msg->decoded_by;
                msg->grace_this_turn = true;
                return;
            }
            if (transfer->exhaust_at == 0) {
                transfer->exhaust_at = session_add_ticks(session->now, session->turn_latency_ticks);
            }
            return;
        }
        if (!msg->chosen) {
            choose_frames(session, transfer); /* now, by what was heard last */
        }
        /* What this turn still allows: earlier messages may have used it. */
        uint64_t frames = transfer->text ? 1u
                                         : (budget - session->control_airtime_ticks) /
                                               frame_airtime(session, frame_blocks(session, transfer));
        uint64_t left = session->frames_per_turn - msg->turn_frames;
        frames = frames < left ? frames : left;
        if (frames == 0) {
            return; /* the next turn; no round is spent */
        }
        /* A turn shorter than a full one, whatever used part of it (an
         * earlier message, acknowledgements owed, a frame on the air): start
         * here only if these frames and the message's later rounds can still
         * finish it, or a fresh turn could not either. Waiting counts a
         * starved turn, once per turn, so it cannot go on forever. */
        judge_frames(session, transfer, session->max_rounds - transfer->rounds - 1u);
        const uint32_t per_frame = frame_blocks(session, transfer);
        uint64_t unsent = transfer->segments - bit_count(msg->sent);
        uint64_t needed = (unsent + per_frame - 1u) / per_frame;
        uint64_t per_round = frames_per_round(session, per_frame);
        uint64_t later = (uint64_t)(session->max_rounds - transfer->rounds - 1u) * per_round;
        if (frames < per_round && frames + later < needed && later + per_round >= needed) {
            if (!msg->deferred) {
                msg->deferred = true;
                transfer->starved++;
                if (transfer->starved > session->max_rounds) {
                    finish(session, transfer, unanswered_outcome(session, transfer),
                           CYRINX_SESSION_REASON_RETRIES_EXHAUSTED);
                    continue;
                }
            }
            return;
        }
        uint64_t room = frames * per_frame;
        /* Segments never sent first: the rounds left were counted for them.
         * Reliable: then, after an acknowledgement, every segment it did not
         * confirm; when the last round's acknowledgement never came, only
         * repairs still owed from an earlier one (#220), with the
         * announcement asking for it again. */
        bool reliable = (transfer->flags & CYRINX_SESSION_SEND_RELIABLE) != 0;
        memset(msg->plan, 0, sizeof(msg->plan));
        for (uint32_t index = 0; index < transfer->segments && room > 0; index++) {
            if (!bit_get(msg->sent, index)) {
                bit_set(msg->plan, index);
                room--;
            }
        }
        if (transfer->text && plan_empty(msg)) {
            bit_set(msg->plan, 0); /* unanswered: sent again whole, which asks as an announcement would */
        }
        /* The same for the last few blocks of a longer message: a short frame lasts no longer than
         * the answer to an announcement alone would take. */
        const bool broken = msg->broken && !msg->ack_seen;
        msg->broken = false;
        msg->unasked = reliable && !msg->ack_seen && plan_empty(msg) &&
                       (broken || fits_short_frame(session, transfer, unconfirmed(msg, transfer->segments)));
        /* Not a third time: a peer that answered neither may not know that form. */
        msg->tail = transfer->rounds == 0 || (msg->unasked && transfer->rounds == 1u);
        if (msg->unasked) {
            plan_repairs(msg, msg->sent, transfer->segments, &room);
        }
        bool fresh = !plan_empty(msg);
        msg->repair_from = msg->repair_next;
        if (reliable && msg->ack_seen) {
            plan_informed(msg, transfer->segments, &room);
        } else if (reliable) {
            plan_repairs(msg, msg->owed, transfer->segments, &room);
        }
        transfer->rounds++;
        msg->planned = true;
        msg->turn_planned = true;
        msg->announce_due = !transfer->text && (!reliable || !msg->ack_seen || plan_empty(msg));
        msg->announce_only = msg->announce_due && !fresh;
        msg->ack_seen = false;
        if (transfer->message_id == 0) {
            /* Wire ids go only to messages that reach the air, so ids the
             * receiver never hears cannot accumulate (cancelled in the queue). */
            msg->next_message_id = (uint16_t)((msg->next_message_id % MESSAGE_ID_MASK) + 1u);
            transfer->message_id =
                (uint16_t)(msg->next_message_id |
                           (session->conn.role == CYRINX_SESSION_ROLE_INITIATOR ? MESSAGE_FROM_INITIATOR
                                                                                : 0u));
            publish_info(session, transfer);
        }
        if (transfer->state == CYRINX_SESSION_TRANSFER_ACCEPTED) {
            /* Its first transmission is scheduled in this turn (contract
             * section 6.2: rendering starts when a range is scheduled). */
            set_state(session, transfer, CYRINX_SESSION_TRANSFER_RENDERING);
        } else {
            publish(session, transfer); /* the round count changed */
        }
        return;
    }
}

void session_transfer_replan(cyrinx_session_engine_t *session) {
    ensure_plan(session);
}

/* The turn in use was lent anew: its plan stands, and what came with the grant is
 * acknowledged too. */
void session_transfer_turn_renewed(cyrinx_session_engine_t *session) {
    session->msg.acked_this_turn = session->msg.acked_this_turn && session->msg.ack_sent > 0;
}

/* A turn that arrives while a reliable message is incomplete, with nothing heard of it since our
 * last acknowledgement: what came before the turn was probably lost. Say again what is missing, or
 * its sender has to spend a turn on asking. It counts like that announcement and keeps the
 * message as long, but not without end: the sender may have dropped it. A turn taken without a grant carries
 * no acknowledgement. */
static void remind_missing(cyrinx_session_engine_t *session) {
    session_messages_t *msg = &session->msg;
    if (msg->rx_valid && msg->rx.reliable && !msg->ack_due && !session->conn.spoke_up &&
        msg->rx_reminders < REMINDERS_MAX) {
        msg->rx_reminders++;
        msg->ack_due = true;
        if (msg->rx_repeats < session->max_rounds) {
            msg->rx_repeats++;
            msg->rx_last_at = session->now;
        }
    }
}

void session_transfer_turn_started(cyrinx_session_engine_t *session) {
    session_messages_t *msg = &session->msg;
    msg->ack_due = msg->ack_due || msg->ack_again;
    msg->ack_again = false;
    msg->planned = false;
    msg->announce_due = false;
    memset(msg->plan, 0, sizeof(msg->plan));
    msg->turn_frames = 0;
    msg->turn_planned = false;
    msg->turn_traffic = false;
    msg->turn_bulk = false;
    msg->deferred = false;
    msg->refill = false;
    msg->announce_only = false;
    msg->acked_this_turn = false;
    msg->grace_this_turn = false;
    msg->ack_sent = 0;
    remind_missing(session);
    /* A responder whose turn (after acknowledgements it owes) cannot carry
     * an announcement and a frame
     * returns it with the pending flag. When the turn that follows (the
     * initiator's full grant) is still too short, the head message spends
     * a round, so a peer whose leases never fit ends it within max_rounds. */
    transfer_t *head = head_outbound(session);
    bool starved = head != NULL && session->conn.role == CYRINX_SESSION_ROLE_RESPONDER &&
                   plan_budget(session) < least_airtime(session, head);
    if (starved && msg->asked_full) {
        /* Counted apart from rounds, so one turn crowded by acknowledgements
         * owed does not spend a data round; bounded all the same. */
        head->starved++;
        if (head->starved > session->max_rounds) {
            finish(session, head, unanswered_outcome(session, head), CYRINX_SESSION_REASON_RETRIES_EXHAUSTED);
        }
    }
    msg->asked_full = starved;
    ensure_plan(session);
}

bool session_transfer_grace(const cyrinx_session_engine_t *session) {
    const session_messages_t *msg = &session->msg;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_TRANSFERS; i++) {
        const transfer_t *transfer = &msg->transfers[i];
        if (transfer->id != 0 && transfer->id == msg->head && !terminal(transfer) && msg->grace_this_turn) {
            return true;
        }
    }
    return false;
}

void session_transfer_broken(cyrinx_session_engine_t *session) {
    session_messages_t *msg = &session->msg;
    const transfer_t *transfer = find_transfer(session, msg->head);
    if (transfer == NULL || terminal(transfer) || transfer->text || msg->ack_seen) {
        return;
    }
    /* A message of several sounds is repeated whole only as far as it is known what arrived. */
    msg->broken = (transfer->rounds == 1u && msg->turn_frames <= 1u) || bit_count(msg->acked) > 0;
    msg->short_lost = msg->short_lost || msg->short_sent;
    if (msg->own_frames != 0 && !msg->sturdy) {
        if (!msg->own_broke) {
            note_own_frames(session, true);
        }
        msg->own_broke = true;
        msg->sturdy = true;
        start_judging(msg);
    }
}

void session_transfer_turn_unanswered(cyrinx_session_engine_t *session) {
    session_messages_t *msg = &session->msg;
    msg->ack_again = msg->acked_this_turn && (msg->done_valid || (msg->rx_valid && msg->rx.reliable));
}

bool session_transfer_unread(cyrinx_session_engine_t *session) {
    session_messages_t *msg = &session->msg;
    if (!msg->rx_valid || !msg->rx.reliable) {
        return false;
    }
    msg->ack_due = true;
    msg->ack_sent = 0;
    return ack_fits_bundle(msg);
}

bool session_transfer_queued(const cyrinx_session_engine_t *session) {
    return open_outbound(session) > 0;
}

bool session_transfer_settled(const cyrinx_session_engine_t *session) {
    return session->msg.settled_at != 0 && session->msg.settled_at == session->now && !session->msg.ack_due;
}

bool session_transfer_judged(const cyrinx_session_engine_t *session) {
    return session->msg.settled_at != 0 && session->msg.settled_at == session->now && !session->msg.rx_valid;
}

bool session_transfer_delivered(const cyrinx_session_engine_t *session) {
    return session->msg.delivered_at != 0 && session->msg.delivered_at == session->now;
}

bool session_transfer_pending(const cyrinx_session_engine_t *session) {
    return session_transfer_queued(session) || session->msg.ack_due;
}

bool session_transfer_floor_first(const cyrinx_session_engine_t *session, uint64_t *out_airtime) {
    const session_messages_t *msg = &session->msg;
    const transfer_t *first = NULL;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_TRANSFERS; i++) {
        const transfer_t *transfer = &msg->transfers[i];
        if (transfer->id != 0 && transfer->direction == CYRINX_SESSION_DIRECTION_OUTBOUND &&
            !terminal(transfer) && (first == NULL || transfer->id < first->id)) {
            first = transfer;
        }
    }
    if (first == NULL || first->rounds + 1u >= session->max_rounds) {
        return false;
    }
    if (first->text) {
        *out_airtime = session->text_airtime_ticks;
        return true;
    }
    const uint32_t blocks = begins_sturdy(session, first) ? session->sturdy_blocks : first->blocks_per_frame;
    const uint32_t frames = (first->segments + blocks - 1u) / blocks;
    *out_airtime = session->control_airtime_ticks + frames * frame_airtime(session, blocks);
    return first->rounds == 0 && frames <= session->frames_per_turn;
}

bool session_transfer_pending_short(const cyrinx_session_engine_t *session) {
    uint32_t texts = 0;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_TRANSFERS; i++) {
        const transfer_t *transfer = &session->msg.transfers[i];
        texts += transfer->id != 0 && transfer->text && !terminal(transfer) ? 1u : 0u;
    }
    /* Not when the turn just held was too short for the text or a receipt:
     * the peer sizes short leases by its own airtimes, and ours may be longer. */
    return session->text_max_bytes != 0 && texts == 1u && open_outbound(session) == texts &&
           !session->msg.asked_full && !session->msg.ack_due;
}

/* ---------------- Commands ---------------- */

cyrinx_abi_status_t session_handle_send(cyrinx_session_engine_t *session,
                                        const cyrinx_session_input_t *input) {
    session_messages_t *msg = &session->msg;
    uint32_t block_bytes = (uint32_t)(input->value >> 32);
    uint32_t blocks = (uint32_t)input->value;
    if (session->lifecycle != CYRINX_SESSION_LIFECYCLE_RUNNING) {
        return session_reject(session, CYRINX_STATUS_ERR_STATE, CYRINX_SESSION_REASON_LIFECYCLE_STATE);
    }
    if (session->conn.id == 0 || input->handle != session->conn.id) {
        return session_reject(session, CYRINX_STATUS_ERR_NOT_FOUND, CYRINX_SESSION_REASON_CONNECTION_UNKNOWN);
    }
    if (session->conn.state != CYRINX_SESSION_CONNECTION_ACTIVE) {
        return session_reject(session, CYRINX_STATUS_ERR_STATE, CYRINX_SESSION_REASON_NOT_ACTIVE);
    }
    if ((input->arg1 & ~CYRINX_SESSION_SEND_RELIABLE) != 0) {
        return session_reject(session, CYRINX_STATUS_ERR_INVALID_ARGUMENT, CYRINX_SESSION_REASON_NONE);
    }
    if (input->data_len == 0 || input->data_len > session->max_message_bytes) {
        return session_reject(session, CYRINX_STATUS_ERR_INVALID_ARGUMENT, CYRINX_SESSION_REASON_TOO_LARGE);
    }
    if (input->data == NULL) {
        return session_reject(session, CYRINX_STATUS_ERR_INVALID_ARGUMENT, CYRINX_SESSION_REASON_NONE);
    }
    /* A full turn must hold an announcement and a frame (and for a
     * responder its return), or this endpoint could never send. */
    if (block_bytes < SESSION_MIN_BLOCK_BYTES || block_bytes > SESSION_MAX_BLOCK_BYTES || blocks == 0 ||
        blocks > CYRINX_SESSION_MAX_BLOCKS || frames_per_round(session, blocks) == 0) {
        return session_reject(session, CYRINX_STATUS_ERR_INVALID_ARGUMENT,
                              CYRINX_SESSION_REASON_PROFILE_INVALID);
    }
    /* A receipt comes back in a turn this initiator lends: its longest
     * lease must hold the responder's acknowledgement and return (each at
     * most the responder's stated return time), or no reliable message in
     * this direction could ever be confirmed. */
    if ((input->arg1 & CYRINX_SESSION_SEND_RELIABLE) != 0 &&
        session->conn.role == CYRINX_SESSION_ROLE_INITIATOR &&
        session->turn_lease_ticks < 2u * session->conn.peer_return_ticks) {
        return session_reject(session, CYRINX_STATUS_ERR_INVALID_ARGUMENT,
                              CYRINX_SESSION_REASON_TIMING_INCOMPATIBLE);
    }
    uint32_t length = (uint32_t)input->data_len;
    bool text = length + SESSION_WIRE_TEXT_OVERHEAD <= session->text_max_bytes;
    uint32_t segment_bytes = text ? length : block_bytes - SESSION_WIRE_BLOCK_HEADER;
    uint32_t segments = (length + segment_bytes - 1u) / segment_bytes;
    uint64_t frames = (segments + blocks - 1u) / blocks;
    /* A message that cannot fit in max_rounds full turns is refused rather
     * than accepted and cut short. A responder's full turn is its own lease
     * less an announcement and a return. */
    if (segments > SESSION_MAX_SEGMENTS || frames > frames_per_round(session, blocks) * session->max_rounds) {
        return session_reject(session, CYRINX_STATUS_ERR_INVALID_ARGUMENT, CYRINX_SESSION_REASON_TOO_LARGE);
    }
    uint32_t slot = 0;
    while (slot < session->outbound_capacity && msg->outbound_used[slot]) {
        slot++;
    }
    if (slot == session->outbound_capacity || open_outbound(session) >= session->outbound_capacity) {
        return session_reject(session, CYRINX_STATUS_ERR_BUSY, CYRINX_SESSION_REASON_QUEUE_FULL);
    }
    transfer_t *transfer = new_record(session);
    if (transfer == NULL) {
        return session_reject(session, CYRINX_STATUS_ERR_BUSY, CYRINX_SESSION_REASON_QUEUE_FULL);
    }
    uint8_t *bytes = outbound_bytes(session, slot);
    memset(bytes, 0, session->max_message_bytes);
    memcpy(bytes, input->data, length);
    msg->outbound_used[slot] = true;
    memset(session->conn.replies_missed, 0, sizeof(session->conn.replies_missed)); /* it does say something */
    transfer->direction = CYRINX_SESSION_DIRECTION_OUTBOUND;
    transfer->flags = input->arg1;
    transfer->length = length;
    transfer->segment_bytes = segment_bytes;
    transfer->segments = segments;
    transfer->profile_id = input->arg0;
    transfer->block_bytes = block_bytes;
    transfer->blocks_per_frame = blocks;
    transfer->text = text;
    transfer->slot = slot;
    digest4(bytes, length, transfer->digest);
    transfer->state = CYRINX_SESSION_TRANSFER_ACCEPTED;
    publish_info(session, transfer);
    publish(session, transfer);
    ensure_plan(session); /* in a turn this endpoint already holds */
    session_commit(session);
    session->result->handle = transfer->id;
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t session_handle_cancel(cyrinx_session_engine_t *session,
                                          const cyrinx_session_input_t *input) {
    transfer_t *transfer = find_transfer(session, input->handle);
    if (transfer == NULL) {
        return session_reject(session, CYRINX_STATUS_ERR_NOT_FOUND, CYRINX_SESSION_REASON_TRANSFER_UNKNOWN);
    }
    if (transfer->direction != CYRINX_SESSION_DIRECTION_OUTBOUND) {
        return session_reject(session, CYRINX_STATUS_ERR_UNSUPPORTED, CYRINX_SESSION_REASON_UNSUPPORTED);
    }
    if (terminal(transfer)) {
        session->result->disposition = CYRINX_SESSION_DISPOSITION_NO_CHANGE; /* idempotent */
        return CYRINX_STATUS_OK;
    }
    finish(session, transfer, CYRINX_SESSION_OUTCOME_CANCELLED, cancel_reason(transfer));
    ensure_plan(session);
    session_commit(session);
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t session_handle_claim(cyrinx_session_engine_t *session,
                                         const cyrinx_session_input_t *input) {
    transfer_t *transfer = find_transfer(session, input->handle);
    if (transfer == NULL || (transfer->flags & CYRINX_SESSION_TRANSFER_IN_MAILBOX) == 0) {
        /* unknown, outbound, never received, or already claimed */
        return session_reject(session, CYRINX_STATUS_ERR_NOT_FOUND, CYRINX_SESSION_REASON_TRANSFER_UNKNOWN);
    }
    if (input->output == NULL || input->value < transfer->length) {
        session->result->value = transfer->length;
        return session_reject(session, CYRINX_STATUS_ERR_INVALID_ARGUMENT,
                              CYRINX_SESSION_REASON_BUFFER_TOO_SMALL);
    }
    uint32_t slot = transfer->slot;
    transfer->flags &= ~CYRINX_SESSION_TRANSFER_IN_MAILBOX;
    publish(session, transfer); /* the entry is gone; the outcome stands */
    session_commit(session);
    if (session->would_exhaust) {
        return CYRINX_STATUS_OK; /* the reserve sequence runs instead: nothing leaves the mailbox */
    }
    memcpy(input->output, mailbox_bytes(session, slot), transfer->length);
    memset(mailbox_bytes(session, slot), 0, session->max_message_bytes);
    session->msg.mailbox_used[slot] = false;
    session->result->value = transfer->length;
    session->result->handle = transfer->id;
    return CYRINX_STATUS_OK;
}

/* ---------------- Sending ---------------- */

/* Deterministic filler for the unused end of a block: all-zero filler
 * defeated a receiver in the 2026-11-22 research. */
static void fill(uint8_t *out, uint32_t length, uint32_t seed) {
    uint32_t x = seed * 2654435761u + 0x9E3779B9u;
    for (uint32_t i = 0; i < length; i++) {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        out[i] = (uint8_t)(x >> 24);
    }
}

static void write_announce(const cyrinx_session_engine_t *session, const transfer_t *transfer, uint8_t *out) {
    session_announce_t announce;
    memset(&announce, 0, sizeof(announce));
    announce.association = session->conn.association;
    announce.message_id = transfer->message_id;
    announce.reliable = (transfer->flags & CYRINX_SESSION_SEND_RELIABLE) != 0;
    announce.length = transfer->length;
    announce.segment_bytes = (uint8_t)transfer->segment_bytes;
    memcpy(announce.digest, transfer->digest, 4);
    session_announce_encode(&announce, (uint16_t)session->service_id, out);
}

static void transmit_announce(cyrinx_session_engine_t *session, const transfer_t *transfer) {
    session_begin_tx(session);
    session->tx_kind = SESSION_TX_TRANSFER;
    session->msg.tx_transfer = transfer->id;
    session->msg.tx_message = SESSION_WIRE_ANNOUNCE;
    cyrinx_session_effect_t *effect =
        session_emit(session, CYRINX_SESSION_EFFECT_TX_CONTROL, 0, session->tx_token,
                     session_start_by(session, session->control_airtime_ticks));
    effect->length = SESSION_WIRE_ANNOUNCE_SIZE;
    effect->control_class = CYRINX_CONTROL_CLASS_BEACON;
    write_announce(session, transfer, effect->control);
}

/* Whether the next frame is a short one: what is planned fits in one of them, or in two while the turn has
 * room for two frames, which together last less than a long one. Once a message has needed a repeat after a
 * short frame, the rest goes in long ones: those carry a few blocks several times over. A repeat that no
 * acknowledgement asked for says nothing about the frame: the announcement may have been lost with it. */
static bool short_frame(cyrinx_session_engine_t *session, const transfer_t *transfer, uint64_t frames) {
    session_messages_t *msg = &session->msg;
    if (!sends_short(session, transfer)) {
        return false;
    }
    uint64_t planned = 0;
    for (uint32_t i = 0; i < SESSION_SEGMENT_WORDS; i++) {
        msg->short_lost =
            msg->short_lost || (msg->short_sent && !msg->unasked && (msg->plan[i] & msg->sent[i]) != 0);
        planned |= msg->plan[i];
    }
    const uint32_t shorts = frames < 2u ? 1u : 2u;
    return planned != 0 && !msg->short_lost && bit_count(msg->plan) <= shorts * session->short_blocks;
}

/* The kind of the next bulk frame, for a turn with room for `frames` of them, and its blocks. */
typedef struct frame_shape {
    bool is_short;
    bool is_sturdy;
    uint32_t capacity;
} frame_shape_t;

static frame_shape_t next_frame(cyrinx_session_engine_t *session, const transfer_t *transfer,
                                uint64_t frames) {
    frame_shape_t shape = {short_frame(session, transfer, frames), false, 0};
    shape.is_sturdy = !shape.is_short && sends_sturdy(session, transfer) &&
                      (session->msg.sturdy || bit_count(session->msg.plan) <= session->sturdy_blocks);
    shape.capacity = shape.is_short    ? session->short_blocks
                     : shape.is_sturdy ? session->sturdy_blocks
                                       : transfer->blocks_per_frame;
    return shape;
}

/* Whether the padding after the message's last segment holds `count` messages, for a peer that reads them
 * there. Only in a message's first round, or after a frame the peer said it could not read: one that does not
 * know such frames reads the next round as before. */
static bool tail_holds(const cyrinx_session_engine_t *session, const transfer_t *transfer, uint32_t count) {
    const uint32_t last = segment_length(transfer->length, transfer->segment_bytes, transfer->segments - 1u);
    return session->conn.peer_reads_dense && session->msg.tail && !transfer->text &&
           transfer->segment_bytes - last >= SESSION_WIRE_TAIL(count);
}

/* Whether the announcement can go in the data frame: it carries the message whole. */
static bool announces_itself(cyrinx_session_engine_t *session, const transfer_t *transfer, uint64_t frames) {
    const uint32_t planned = bit_count(session->msg.plan);
    return frames > 0 && planned == transfer->segments && tail_holds(session, transfer, 1u) &&
           planned <= next_frame(session, transfer, frames).capacity;
}

/* Write what goes with the message's last segment, if `last` holds that: see transmit_frame. True when the
 * turn changes with this frame. */
static bool transmit_tail(cyrinx_session_engine_t *session, const transfer_t *transfer, uint8_t *last,
                          bool announce) {
    session_messages_t *msg = &session->msg;
    uint8_t announcement[SESSION_WIRE_ANNOUNCE_SIZE];
    uint8_t turn[SESSION_WIRE_CONNECTION_SIZE];
    session_part_t parts[SESSION_TAIL_PARTS];
    uint32_t count = 0;
    if (announce) {
        write_announce(session, transfer, announcement);
        parts[count++] = (session_part_t){announcement, sizeof(announcement)};
    }
    /* No best-effort message could follow at once, as it could follow no reliable one. */
    const bool ends = bit_get(msg->flight, transfer->segments - 1u) && plan_empty(msg) && !msg->refill &&
                      ((transfer->flags & CYRINX_SESSION_SEND_RELIABLE) != 0 || open_outbound(session) == 1u);
    const bool turned =
        ends && tail_holds(session, transfer, count + 1u) && session_connection_pass_turn(session, turn);
    if (turned) {
        parts[count++] = (session_part_t){turn, sizeof(turn)};
    }
    if (count > 0) {
        session_tail_encode(parts, count, last, transfer->block_bytes);
    }
    return turned;
}

/* One bulk frame: the lowest planned segments, one per block, padded to the
 * profile's frame capacity with copies of them. The bytes are copied into the
 * frame buffer now, so cancelling the message cannot change a frame on the air.
 * The turn has room for `frames`, this one included. With the message's last
 * segment go its announcement, if `announce`, and the change of turn, if nothing
 * else is left to send. */
static void transmit_frame(cyrinx_session_engine_t *session, transfer_t *transfer, uint64_t frames,
                           bool announce) {
    session_messages_t *msg = &session->msg;
    const frame_shape_t shape = next_frame(session, transfer, frames);
    const bool is_short = shape.is_short;
    const bool is_sturdy = shape.is_sturdy;
    const uint32_t capacity = shape.capacity;
    msg->short_sent = msg->short_sent || is_short;
    msg->own_flight = !is_short && !is_sturdy && sends_sturdy(session, transfer);
    const uint8_t *message = outbound_bytes(session, transfer->slot);
    uint8_t *frame = frame_bytes(session);
    memset(msg->flight, 0, sizeof(msg->flight));
    uint32_t block = 0;
    for (uint32_t i = 0; i < transfer->segments && block < capacity; i++) {
        /* The one with the announcement goes first: then it is the first to be carried again, too. */
        const uint32_t index = !announce ? i : i == 0 ? transfer->segments - 1u : i - 1u;
        if (!bit_get(msg->plan, index)) {
            continue;
        }
        msg->plan[index / 64u] &= ~(1ull << (index % 64u));
        bit_set(msg->flight, index);
        uint8_t *out = frame + (size_t)block * transfer->block_bytes;
        session_block_t header = {session->conn.association, transfer->message_id, (uint16_t)index};
        session_block_encode(&header, out);
        uint32_t length = segment_length(transfer->length, transfer->segment_bytes, index);
        memcpy(out + SESSION_WIRE_BLOCK_HEADER, message + (size_t)index * transfer->segment_bytes, length);
        fill(out + SESSION_WIRE_BLOCK_HEADER + length, transfer->segment_bytes - length,
             ((uint32_t)transfer->message_id << 16) ^ index ^ session->conn.association);
        block++;
    }
    const bool turned = transmit_tail(
        session, transfer, frame + (announce ? 0u : (size_t)(block - 1u) * transfer->block_bytes), announce);
    /* The frame lasts as long however few blocks it needs, so the rest of it carries them again: a
     * receiver that loses one copy may have another. The caller planned at least one segment. */
    for (const size_t cycle = (size_t)block * transfer->block_bytes; block < capacity; block++) {
        uint8_t *out = frame + (size_t)block * transfer->block_bytes;
        memcpy(out, out - cycle, transfer->block_bytes);
    }
    msg->tx_frame_length = capacity * transfer->block_bytes;
    msg->tx_transfer = transfer->id;
    msg->tx_message = SESSION_WIRE_DATA;
    msg->loss_proven = false; /* this frame may fill the gap */
    msg->turn_frames++;
    msg->announce_only = false; /* an acknowledgement from here on is for the next round */
    session_begin_tx(session);
    session->tx_kind = turned ? SESSION_TX_BUNDLE : SESSION_TX_TRANSFER;
    cyrinx_session_effect_t *effect =
        session_emit(session, CYRINX_SESSION_EFFECT_TX_BULK, 0, session->tx_token,
                     session_start_by(session, frame_airtime(session, capacity)));
    effect->length = msg->tx_frame_length;
    effect->profile_id = is_short    ? session->short_profile_id
                         : is_sturdy ? session->sturdy_profile_id
                                     : transfer->profile_id;
    effect->block_bytes = transfer->block_bytes;
    effect->block_count = capacity;
}

/* A short text: the message whole in one control frame. The host reads it
 * from the frame buffer, as it does a bulk frame. */
static uint32_t write_text(cyrinx_session_engine_t *session, const transfer_t *transfer, uint8_t *out) {
    session_messages_t *msg = &session->msg;
    session_announce_t announce;
    memset(&announce, 0, sizeof(announce));
    announce.association = session->conn.association;
    announce.message_id = transfer->message_id;
    announce.reliable = (transfer->flags & CYRINX_SESSION_SEND_RELIABLE) != 0;
    announce.length = transfer->length;
    size_t length = session_text_encode(&announce, outbound_bytes(session, transfer->slot),
                                        (uint16_t)session->service_id, out);
    memcpy(msg->flight, msg->plan, sizeof(msg->flight));
    memset(msg->plan, 0, sizeof(msg->plan));
    msg->own_flight = false;
    msg->tx_transfer = transfer->id;
    msg->tx_message = SESSION_WIRE_TEXT;
    msg->loss_proven = false; /* this one may arrive */
    msg->turn_frames++;
    msg->announce_only = false;
    msg->turn_traffic = true;
    return (uint32_t)length;
}

/* A control frame of `length` bytes in frame storage, in the smallest class
 * that holds it. */
static void transmit_stored(cyrinx_session_engine_t *session, uint32_t kind, uint32_t length) {
    bool small = length <= CYRINX_SESSION_CONTROL_MAX;
    session_begin_tx(session);
    session->tx_kind = kind;
    cyrinx_session_effect_t *effect = session_emit(
        session, CYRINX_SESSION_EFFECT_TX_CONTROL, 0, session->tx_token,
        session_start_by(session, small ? session->control_airtime_ticks : session->text_airtime_ticks));
    effect->length = length;
    session->msg.tx_frame_length = length;
    if (small) {
        effect->control_class = CYRINX_CONTROL_CLASS_CAPABILITY;
        memcpy(effect->control, frame_bytes(session), length);
    } else {
        effect->control_class =
            length <= TEXT_CLASS_BYTES ? CYRINX_CONTROL_CLASS_TEXT : CYRINX_CONTROL_CLASS_LONG_TEXT;
    }
}

static void transmit_text(cyrinx_session_engine_t *session, const transfer_t *transfer) {
    transmit_stored(session, SESSION_TX_TRANSFER, write_text(session, transfer, frame_bytes(session)));
}

static bool plan_empty(const session_messages_t *msg) {
    for (uint32_t i = 0; i < SESSION_SEGMENT_WORDS; i++) {
        if (msg->plan[i] != 0) {
            return false;
        }
    }
    return true;
}

/* The first segment not held, and one past the last held (0 when none). */
static void held_span(const session_messages_t *msg, uint32_t *first, uint32_t *end) {
    *first = msg->rx_segments;
    *end = 0;
    for (uint32_t index = 0; index < msg->rx_segments; index++) {
        if (!bit_get(msg->rx_held, index)) {
            *first = index < *first ? index : *first;
        } else {
            *end = index + 1u;
        }
    }
}

/* One fragment of this turn's acknowledgement (C3-22): for the reliable
 * message being received, a cumulative point (the first missing segment)
 * and a bitmap of what is held after it, in as few fragments as cover the
 * last held segment (three-byte bitmaps in the 16-byte class while two
 * suffice, else 51-byte bitmaps in the 64-byte class); for a reliable
 * message that already ended here, its receipt or refusal again. */
static uint32_t ack_bitmap(uint32_t span) {
    return span > 2u * 8u * SESSION_ACK_SHORT_BITMAP ? SESSION_ACK_LONG_BITMAP : SESSION_ACK_SHORT_BITMAP;
}

/* Segments from the first missing one to the last held. */
static uint32_t ack_span(const session_messages_t *msg) {
    uint32_t first = 0;
    uint32_t end = 0;
    held_span(msg, &first, &end);
    return end > first ? end - first : 0;
}

/* Fragments in this turn's acknowledgement (one for a receipt or refusal). */
static uint32_t ack_fragments(const session_messages_t *msg) {
    if (!msg->rx_valid || !msg->rx.reliable) {
        return 1;
    }
    uint32_t span = ack_span(msg);
    uint32_t bytes = ack_bitmap(span);
    uint32_t fragments = span == 0 ? 1u : (span + bytes * 8u - 1u) / (bytes * 8u);
    return fragments < MAX_ACK_FRAGMENTS ? fragments : MAX_ACK_FRAGMENTS;
}

/* Writes the next fragment owed and counts it as sent; 0 when nothing
 * reliable is left to acknowledge. */
static uint32_t write_ack(cyrinx_session_engine_t *session, uint8_t *out) {
    session_messages_t *msg = &session->msg;
    session_ack_t ack;
    memset(&ack, 0, sizeof(ack));
    ack.association = session->conn.association;
    uint32_t fragments = ack_fragments(msg);
    if (msg->rx_valid && msg->rx.reliable) {
        uint32_t first = 0;
        uint32_t end = 0;
        held_span(msg, &first, &end);
        uint32_t bytes = ack_bitmap(end > first ? end - first : 0);
        uint32_t bits = bytes * 8u;
        uint32_t start = first + msg->ack_sent * bits; /* first <= 1024, so no wrap */
        ack.message_id = msg->rx.message_id;
        memcpy(ack.digest, msg->rx.digest, 2);
        ack.flags = msg->ack_sent == 0 ? SESSION_ACK_CUMULATIVE : 0u;
        /* The peer may still be sending what this list lacks. */
        ack.flags |= session->now < session->conn.partial_from ? SESSION_ACK_EARLY : 0u;
        ack.start = (uint16_t)start;
        ack.bitmap_bytes = (uint8_t)bytes;
        for (uint32_t bit = 0; bit < bits && start + bit < msg->rx_segments; bit++) {
            if (bit_get(msg->rx_held, start + bit)) {
                ack.bitmap[bit / 8u] |= (uint8_t)(1u << (bit % 8u));
            }
        }
    } else if (msg->done_valid) {
        ack.message_id = msg->done_message;
        memcpy(ack.digest, msg->done_digest, 2);
        ack.flags = msg->done_refused ? SESSION_ACK_REFUSED : SESSION_ACK_COMPLETE;
    } else {
        msg->ack_due = false; /* nothing reliable to acknowledge any more */
        return 0;
    }
    msg->ack_sent++;
    msg->ack_due = msg->ack_sent < fragments;
    if (!msg->ack_due) {
        msg->acked_this_turn = true;
        msg->ack_sent = 0;
    }
    msg->turn_traffic = true;
    return (uint32_t)session_ack_encode(&ack, (uint16_t)session->service_id, out);
}

static bool transmit_ack(cyrinx_session_engine_t *session) {
    session_messages_t *msg = &session->msg;
    uint8_t bytes[CYRINX_SESSION_CONTROL_MAX];
    uint32_t length = write_ack(session, bytes);
    if (length == 0) {
        return false;
    }
    msg->tx_transfer = 0;
    msg->tx_message = SESSION_WIRE_ACK;
    session_begin_tx(session);
    session->tx_kind = SESSION_TX_TRANSFER;
    cyrinx_session_effect_t *effect =
        session_emit(session, CYRINX_SESSION_EFFECT_TX_CONTROL, 0, session->tx_token,
                     session_start_by(session, session->control_airtime_ticks));
    effect->length = length;
    memcpy(effect->control, bytes, length);
    effect->control_class = effect->length <= SESSION_WIRE_ANNOUNCE_SIZE ? CYRINX_CONTROL_CLASS_BEACON
                                                                         : CYRINX_CONTROL_CLASS_CAPABILITY;
    return true;
}

/* ---------------- Bundles ---------------- */

/* The acknowledgement owed is one of BUNDLE_ACK bytes: a receipt, a refusal,
 * or one fragment with the short bitmap. One with a long bitmap goes out by
 * itself, and so does the finding that nothing reliable is left to
 * acknowledge (write_ack returns 0). */
static bool ack_fits_bundle(const session_messages_t *msg) {
    if (!msg->rx_valid || !msg->rx.reliable) {
        return msg->done_valid;
    }
    return ack_fragments(msg) == 1u && ack_bitmap(ack_span(msg)) == SESSION_ACK_SHORT_BITMAP;
}

session_bundle_t session_transfer_bundle(cyrinx_session_engine_t *session, uint64_t budget) {
    session_messages_t *msg = &session->msg;
    session_bundle_t bundle = {false, false, false};
    if ((session->association_flags & CYRINX_SESSION_BUNDLE) == 0 || !connection_active(session)) {
        return bundle;
    }
    bool owes = ack_owed(session);
    bundle.ack = owes && ack_fits_bundle(msg);
    const transfer_t *transfer = find_transfer(session, msg->head);
    bool planned = msg->planned && transfer != NULL && !terminal(transfer);
    uint32_t size = BUNDLE_HEAD + (bundle.ack ? BUNDLE_ACK : 0u) + BUNDLE_TURN;
    bundle.text = planned && transfer->text && !plan_empty(msg) &&
                  msg->turn_frames < session->frames_per_turn &&
                  size + 1u + SESSION_WIRE_TEXT_OVERHEAD + transfer->length <= session->text_max_bytes;
    size += bundle.text ? 1u + SESSION_WIRE_TEXT_OVERHEAD + transfer->length : 0u;
    uint64_t airtime =
        size <= CYRINX_SESSION_CONTROL_MAX ? session->control_airtime_ticks : session->text_airtime_ticks;
    if ((!bundle.ack && !bundle.text) || (owes && !bundle.ack) || budget < airtime) {
        bundle.ack = false;
        bundle.text = false;
        return bundle;
    }
    /* Nothing planned is left for this turn, no repair is due, and no best-effort message could
     * follow the text at once, as it could follow no reliable one. */
    bool more = planned && !bundle.text && (msg->announce_due || msg->refill || !plan_empty(msg));
    bool next =
        bundle.text && (transfer->flags & CYRINX_SESSION_SEND_RELIABLE) == 0 && open_outbound(session) > 1u;
    bundle.ends = !more && !next;
    return bundle;
}

uint32_t session_transfer_bundle_write(cyrinx_session_engine_t *session, const session_bundle_t *bundle,
                                       uint8_t *out) {
    session_messages_t *msg = &session->msg;
    uint32_t at = 0;
    if (bundle->ack) {
        out[at] = (uint8_t)write_ack(session, out + at + 1u);
        at += 1u + out[at];
    }
    if (bundle->text) {
        out[at] = (uint8_t)write_text(session, find_transfer(session, msg->head), out + at + 1u);
        at += 1u + out[at];
    } else {
        msg->tx_transfer = 0;
        msg->tx_message = 0;
    }
    msg->tx_receipt = bundle->ack;
    return at;
}

void session_transfer_bundle_send(cyrinx_session_engine_t *session, uint32_t length) {
    transmit_stored(session, SESSION_TX_BUNDLE, length);
}

uint8_t *session_transfer_frame(cyrinx_session_engine_t *session) {
    return frame_bytes(session);
}

static bool transmit_planned_text(cyrinx_session_engine_t *session, uint64_t budget) {
    session_messages_t *msg = &session->msg;
    const transfer_t *transfer = find_transfer(session, msg->head);
    if (!connection_active(session) || !msg->planned || transfer == NULL || terminal(transfer) ||
        !transfer->text || plan_empty(msg) || msg->turn_frames >= session->frames_per_turn ||
        budget < session->text_airtime_ticks) {
        return false;
    }
    msg->turn_traffic = true;
    transmit_text(session, transfer);
    return true;
}

bool session_transfer_transmit(cyrinx_session_engine_t *session, uint64_t budget) {
    /* An acknowledgement owed goes first in the turn. */
    /* One acknowledgement per turn (its fragments together): one that falls
     * due later in the turn, say for a frame decoded after the grant, waits
     * for the next turn, so a turn never owes more than rounds count on. */
    bool owes = ack_owed(session);
    if (connection_active(session) && owes && budget >= session->control_airtime_ticks &&
        transmit_ack(session)) {
        return true;
    }
    return session_transfer_transmit_message(session, budget);
}

bool session_transfer_transmit_message(cyrinx_session_engine_t *session, uint64_t budget) {
    session_messages_t *msg = &session->msg;
    if (!connection_active(session)) {
        return false;
    }
    transfer_t *transfer = find_transfer(session, msg->head);
    if (!msg->planned || transfer == NULL || terminal(transfer)) {
        return false;
    }
    const uint64_t airtime = frame_airtime(session, frame_blocks(session, transfer));
    uint64_t slots = plan_budget(session) / airtime;
    const uint64_t left = session->frames_per_turn - msg->turn_frames;
    slots = slots < left ? slots : left;
    const bool announce =
        msg->announce_due && !msg->refill && budget >= airtime && announces_itself(session, transfer, slots);
    if (announce) {
        msg->announce_due = false;
    } else if (msg->announce_due) {
        if (budget < session->control_airtime_ticks) {
            return false;
        }
        msg->announce_due = false;
        msg->turn_traffic = true;
        msg->turn_bulk = true;
        transmit_announce(session, transfer);
        return true;
    }
    if (transfer->text) {
        return transmit_planned_text(session, budget);
    }
    if (msg->refill && slots > 0) {
        /* The acknowledgement this round asks for came while the announcement
         * was on the air: what it names as missing goes out now, in the
         * frames the turn still holds, in this round, in place of repairs
         * planned without it (they stay owed unless it confirmed them).
         * With no frame slot left the acknowledgement stays for the next. */
        msg->refill = false;
        msg->announce_only = false;
        judge_frames(session, transfer, session->max_rounds - transfer->rounds);
        uint64_t room = slots * frame_blocks(session, transfer);
        memset(msg->plan, 0, sizeof(msg->plan));
        msg->repair_next = msg->repair_from;
        plan_informed(msg, transfer->segments, &room);
        /* Used up: repairs that did not fit stay owed for the next round
         * (#248 review), which does not ask for the others again. */
        msg->ack_seen = false;
    }
    if (plan_empty(msg) || msg->turn_frames >= session->frames_per_turn || budget < airtime) {
        return false;
    }
    msg->turn_traffic = true;
    msg->turn_bulk = true;
    transmit_frame(session, transfer, slots, announce);
    return true;
}

void session_transfer_tx_done(cyrinx_session_engine_t *session, int32_t status) {
    session_messages_t *msg = &session->msg;
    transfer_t *transfer = find_transfer(session, msg->tx_transfer);
    uint8_t message = msg->tx_message;
    bool receipt = message == SESSION_WIRE_ACK || msg->tx_receipt;
    uint64_t flight[SESSION_SEGMENT_WORDS];
    memcpy(flight, msg->flight, sizeof(flight));
    memset(msg->flight, 0, sizeof(msg->flight));
    memset(frame_bytes(session), 0, msg->tx_frame_length);
    msg->tx_frame_length = 0;
    msg->tx_transfer = 0;
    msg->tx_message = 0;
    msg->tx_receipt = false;
    if (receipt && status == CYRINX_STATUS_OK) {
        /* The first tick after the peer must have decoded it (#220). */
        session->conn.close_after =
            session_add_ticks(session->now, session_add_ticks(session->turn_latency_ticks, 1u));
    }
    if (transfer == NULL || terminal(transfer) || transfer->id != msg->head) {
        ensure_plan(session); /* cancelled or ended while on the air: the next may start now */
        return;
    }
    if (carries_data(message)) {
        msg->decoded_by = session_add_ticks(session->now, session->turn_latency_ticks);
    }
    if (status != CYRINX_STATUS_OK) {
        /* The sink did not take it: those segments stay unrendered and are
         * planned again in a later turn, within max_rounds. Without its
         * announcement no frame of this turn could be admitted, so the rest
         * of the turn's plan is dropped. */
        if (!carries_data(message)) {
            memset(msg->plan, 0, sizeof(msg->plan));
        }
        return;
    }
    if (!carries_data(message)) {
        return;
    }
    msg->own_frames += msg->own_flight ? 1u : 0u;
    for (uint32_t i = 0; i < SESSION_SEGMENT_WORDS; i++) {
        msg->own[i] |= msg->own_flight ? flight[i] : 0u;
        msg->sent[i] |= flight[i];
        msg->owed[i] &= ~flight[i]; /* carried: only a newer acknowledgement can ask again */
    }
    if ((transfer->flags & CYRINX_SESSION_SEND_RELIABLE) != 0) {
        /* Reliable progress counts acknowledged segments; rendering every
         * segment once moves it to awaitingReceipt (contract section 6.2). */
        if (transfer->state == CYRINX_SESSION_TRANSFER_RENDERING &&
            bit_count(msg->sent) == transfer->segments) {
            /* awaitingReceipt follows in the next reducer turn, as for best
             * effort's completion. */
            set_state(session, transfer, CYRINX_SESSION_TRANSFER_RENDERED);
        }
        return;
    }
    transfer->done = bit_count(msg->sent);
    if (transfer->done < transfer->segments) {
        publish(session, transfer); /* rendering, with progress */
        return;
    }
    /* The message's last frame: the next one is not announced until it
     * can have been decoded (turn_latency_ticks). */
    msg->boundary_at = session_add_ticks(session->now, session->turn_latency_ticks);
    /* Every planned sample range was handed to the sink: rendered now, and
     * bestEffortComplete in the next reducer turn (the timer is armed for
     * now), so a cancellation or failure ordered in between wins (contract
     * section 6.2). */
    set_state(session, transfer, CYRINX_SESSION_TRANSFER_RENDERED);
    ensure_plan(session); /* the next message may start in the rest of this turn */
}

cyrinx_abi_status_t cyrinx_session_read_tx(const cyrinx_session_engine_t *session, uint64_t epoch,
                                           uint64_t token, void *out, uint64_t capacity,
                                           uint64_t *out_length) {
    if (session == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    const session_messages_t *msg = &session->msg;
    if (token == 0 || token != session->tx_token || epoch != session->epoch ||
        !(session->tx_kind == SESSION_TX_BUNDLE ||
          (session->tx_kind == SESSION_TX_TRANSFER && carries_data(msg->tx_message))) ||
        msg->tx_frame_length == 0) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    if (out == NULL || out_length == NULL || capacity < msg->tx_frame_length) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    memcpy(out, session->arena + session->max_message_bytes, msg->tx_frame_length);
    *out_length = msg->tx_frame_length;
    return CYRINX_STATUS_OK;
}

/* ---------------- Receiving ---------------- */

/* A message from the peer under the current association: its id carries
 * the peer's role. */
static bool from_peer(const cyrinx_session_engine_t *session, uint32_t association, uint16_t message_id) {
    const session_connection_t *conn = &session->conn;
    if (session->conn.id == 0 || conn->state != CYRINX_SESSION_CONNECTION_ACTIVE ||
        conn->role == CYRINX_SESSION_ROLE_NONE || association != conn->association) {
        return false;
    }
    bool peer_initiator = conn->role == CYRINX_SESSION_ROLE_RESPONDER;
    return ((message_id & MESSAGE_FROM_INITIATOR) != 0) == peer_initiator;
}

bool session_transfer_from_peer(const cyrinx_session_engine_t *session, const uint8_t *block) {
    session_block_t header;
    return session_block_decode(block, &header) == SESSION_WIRE_DATA &&
           from_peer(session, header.association, header.message_id);
}

/* A 15-bit message id at or up to 1,023 behind the newest one announced:
 * a repeat or a late copy of an earlier message. Anything else is newer, so
 * however many ids the receiver missed, the next message is never mistaken
 * for an old one unless 31,745 in a row were lost. */
static bool message_stale(uint16_t candidate, uint16_t current) {
    return (uint16_t)((current - candidate) & MESSAGE_ID_MASK) < 1024u;
}

/* Forget the message being reassembled: buffer and bitmap zeroed. */
static void rx_clear(cyrinx_session_engine_t *session) {
    session_messages_t *msg = &session->msg;
    memset(rx_bytes(session), 0, session->max_message_bytes);
    memset(msg->rx_held, 0, sizeof(msg->rx_held));
    memset(&msg->rx, 0, sizeof(msg->rx));
    msg->rx_valid = false;
    msg->early = false;
    msg->rx_segments = 0;
    msg->rx_transfer = 0;
    msg->rx_last_at = 0;
    msg->rx_reminders = 0;
}

/* End the inbound message in progress, if it has a record. */
static void rx_end(cyrinx_session_engine_t *session, uint32_t outcome, uint32_t reason) {
    transfer_t *transfer = find_transfer(session, session->msg.rx_transfer);
    if (transfer != NULL && !terminal(transfer)) {
        finish(session, transfer, outcome, reason);
    }
    rx_clear(session);
}

static bool announce_equal(const session_announce_t *a, const session_announce_t *b) {
    return a->association == b->association && a->message_id == b->message_id && a->reliable == b->reliable &&
           a->length == b->length && a->segment_bytes == b->segment_bytes &&
           memcmp(a->digest, b->digest, 4) == 0;
}

/* The record of the message being reassembled, made when its first block is admitted. NULL: no room. */
static transfer_t *rx_record(cyrinx_session_engine_t *session, uint32_t block_bytes, uint32_t profile) {
    session_messages_t *msg = &session->msg;
    transfer_t *transfer = find_transfer(session, msg->rx_transfer);
    if (transfer != NULL) {
        return transfer;
    }
    transfer = new_record(session);
    if (transfer == NULL) {
        msg->messages_rejected++; /* unreachable: configuration keeps a record free */
        return NULL;
    }
    transfer->direction = CYRINX_SESSION_DIRECTION_INBOUND;
    transfer->message_id = msg->rx.message_id;
    transfer->flags = msg->rx.reliable ? CYRINX_SESSION_SEND_RELIABLE : 0u;
    transfer->length = msg->rx.length;
    transfer->segment_bytes = msg->rx.segment_bytes;
    transfer->segments = msg->rx_segments;
    transfer->block_bytes = block_bytes;
    transfer->profile_id = profile;
    memcpy(transfer->digest, msg->rx.digest, 4);
    transfer->state = CYRINX_SESSION_TRANSFER_RECEIVING;
    msg->rx_transfer = transfer->id;
    publish_info(session, transfer);
    return transfer;
}

/* Whether the blocks kept early waited for their announcement as long as a message may for its next block. */
static bool early_overdue(const cyrinx_session_engine_t *session) {
    return session->msg.early &&
           session->now >= session_add_ticks(session->msg.early_at, session->reassembly_timeout_ticks);
}

/* A block of a newer message whose announcement was lost. While no other message is being received it is
 * kept, so that its sender, asked to announce it again, need not send the block again. The digest in the
 * announcement still decides. Whether the block is held now. */
static bool keep_early(cyrinx_session_engine_t *session, const session_block_t *header, const uint8_t *block,
                       uint32_t block_bytes, uint32_t profile) {
    session_messages_t *msg = &session->msg;
    const uint32_t bytes = block_bytes - SESSION_WIRE_BLOCK_HEADER;
    const uint64_t start = (uint64_t)header->index * bytes;
    if (msg->rx_valid || header->index >= SESSION_MAX_SEGMENTS || start >= session->max_message_bytes) {
        return false;
    }
    if (early_overdue(session)) {
        rx_clear(session);
    }
    if (msg->early && (header->message_id != msg->early_message || block_bytes != msg->early_block_bytes)) {
        if (header->message_id != msg->early_message &&
            message_stale(header->message_id, msg->early_message)) {
            return false;
        }
        rx_clear(session); /* its sender has moved on */
    }
    const uint64_t room = session->max_message_bytes - start;
    const size_t length = room < bytes ? (size_t)room : bytes;
    uint8_t *place = rx_bytes(session) + start;
    const uint8_t *payload = block + SESSION_WIRE_BLOCK_HEADER;
    if (bit_get(msg->rx_held, header->index) && memcmp(place, payload, length) != 0) {
        rx_clear(session); /* two different ones: neither can be trusted */
        return false;
    }
    memcpy(place, payload, length);
    bit_set(msg->rx_held, header->index);
    msg->early = true;
    msg->early_at = session->now;
    msg->early_message = header->message_id;
    msg->early_block_bytes = block_bytes;
    msg->early_profile = profile;
    return true;
}

/* The message just announced is the one those blocks belong to: they count as received. */
static void admit_early(cyrinx_session_engine_t *session) {
    session_messages_t *msg = &session->msg;
    msg->early = false;
    for (uint32_t i = msg->rx_segments; i < SESSION_MAX_SEGMENTS; i++) {
        msg->rx_held[i / 64u] &= ~(1ull << (i % 64u)); /* past the end of the message */
    }
    memset(rx_bytes(session) + msg->rx.length, 0, session->max_message_bytes - msg->rx.length);
    const uint32_t held = bit_count(msg->rx_held);
    transfer_t *transfer = held > 0 ? rx_record(session, msg->early_block_bytes, msg->early_profile) : NULL;
    if (transfer != NULL) {
        transfer->done = held;
    } else {
        memset(msg->rx_held, 0, sizeof(msg->rx_held));
    }
}

/* Whether it was accepted, new or repeated: then its data may follow. */
static bool receive_announce(cyrinx_session_engine_t *session, const session_announce_t *announce) {
    session_messages_t *msg = &session->msg;
    bool first = session_connection_confirmable(session) &&
                 announce->association == session->conn.association &&
                 (announce->message_id & MESSAGE_FROM_INITIATOR) != 0;
    if (!first && !from_peer(session, announce->association, announce->message_id)) {
        msg->messages_rejected++; /* another association, or our own heard back */
        return false;
    }
    /* Liveness is credited only for an announcement accepted or recognized as a repeat
     * (#220): a rejected one says nothing about the peer. */
    if (msg->rx_valid && announce->message_id == msg->rx.message_id) {
        /* Announced again (a later turn): it must say exactly the same. */
        if (!announce_equal(announce, &msg->rx)) {
            msg->messages_rejected++;
            return false;
        }
        session_connection_heard(session);
        bool tries = false;
        if (msg->rx_repeats < session->max_rounds) {
            /* Its sender still tries. Not without end: a sender that never gets a
             * block through runs out of rounds, and this must not outlast it. */
            msg->rx_repeats++;
            msg->rx_reminders = 0;
            msg->rx_last_at = session->now;
            tries = true;
        }
        if (msg->rx.reliable) {
            msg->ack_due = true; /* the sender asks where we are */
        }
        return tries;
    }
    if (announce->reliable && msg->done_valid && announce->message_id == msg->done_message &&
        memcmp(announce->digest, msg->done_digest, 4) == 0) {
        session_connection_heard(session);
        msg->ack_due = true; /* it ended here: repeat the receipt, never deliver again */
        return false;
    }
    if (msg->rx_seen && message_stale(announce->message_id, msg->rx_last_message)) {
        msg->messages_rejected++; /* an earlier message's announcement */
        return false;
    }
    uint32_t segments = (announce->length + announce->segment_bytes - 1u) / announce->segment_bytes;
    if (announce->length > session->max_message_bytes || segments > SESSION_MAX_SEGMENTS) {
        msg->messages_rejected++;
        return false;
    }
    session_connection_confirm(session);
    session_connection_heard(session);
    /* A newer message supersedes the one in progress. */
    const bool early = msg->early && !early_overdue(session) && msg->early_message == announce->message_id &&
                       msg->early_block_bytes == announce->segment_bytes + SESSION_WIRE_BLOCK_HEADER;
    if (!early) {
        transfer_t *previous = find_transfer(session, msg->rx_transfer);
        rx_end(session, previous != NULL ? evidence_outcome(previous) : CYRINX_SESSION_OUTCOME_FAILED,
               CYRINX_SESSION_REASON_SUPERSEDED);
    }
    msg->rx_seen = true;
    msg->rx_last_message = announce->message_id;
    msg->rx_last_segments = segments;
    msg->rx_last_segment_bytes = announce->segment_bytes;
    msg->rx = *announce;
    msg->rx_valid = true;
    msg->rx_segments = segments;
    msg->rx_last_at = session->now;
    msg->rx_repeats = 0;
    msg->rx_reminders = 0;
    msg->done_valid = false; /* its sender moved on: never answer a later reuse of that id */
    msg->ack_due = msg->ack_due || announce->reliable;
    if (early) {
        admit_early(session);
    }
    return true;
}

/* A reliable message ended here: remember it for repeated receipts. */
static void remember_end(cyrinx_session_engine_t *session, bool refused) {
    session_messages_t *msg = &session->msg;
    if (!msg->rx_valid || !msg->rx.reliable) {
        return;
    }
    msg->done_valid = true;
    msg->done_refused = refused;
    msg->done_message = msg->rx.message_id;
    memcpy(msg->done_digest, msg->rx.digest, 4);
    msg->ack_due = true;
}

/* Whether an acknowledgement arriving now was composed after every data
 * frame of the head can have been decoded: it answers a handover of ours
 * (see transmit_turn) requested later than that. Its arrival time alone
 * says nothing, because the peer's link may hold a frame back for as long
 * as it senses a carrier (#220). */
static bool composed_after_data(const cyrinx_session_engine_t *session) {
    const session_messages_t *msg = &session->msg;
    const session_connection_t *conn = &session->conn;
    bool on_air = messages_on_air(session) && carries_data(msg->tx_message);
    return !on_air && session->now > conn->answers_after && conn->handed_at > msg->decoded_by;
}

/* An acknowledgement fragment for one of our reliable messages (C3-22).
 * Every claim is checked against what this endpoint actually sent for that
 * message identity before any of it is applied. */
static void receive_ack(cyrinx_session_engine_t *session, const session_ack_t *ack) {
    session_messages_t *msg = &session->msg;
    const session_connection_t *conn = &session->conn;
    bool ours =
        conn->id != 0 && conn->role != CYRINX_SESSION_ROLE_NONE &&
        conn->state != CYRINX_SESSION_CONNECTION_CLOSED && conn->state != CYRINX_SESSION_CONNECTION_FAILED &&
        ack->association == conn->association &&
        ((ack->message_id & MESSAGE_FROM_INITIATOR) != 0) == (conn->role == CYRINX_SESSION_ROLE_INITIATOR);
    if (!ours) {
        msg->acks_rejected++; /* another association, or the peer's own message */
        return;
    }
    transfer_t *transfer = find_transfer(session, msg->head);
    if (transfer == NULL || terminal(transfer) || (transfer->flags & CYRINX_SESSION_SEND_RELIABLE) == 0 ||
        transfer->message_id != ack->message_id || memcmp(transfer->digest, ack->digest, 2) != 0) {
        msg->acks_rejected++; /* not the message in flight: stale, replayed or forged */
        return;
    }
    bool all_sent = bit_count(msg->sent) == transfer->segments;
    if ((ack->flags & (SESSION_ACK_COMPLETE | SESSION_ACK_REFUSED)) != 0) {
        /* A receipt needs every segment sent; a refusal (a conflict ends
         * reassembly early) does not. */
        if ((ack->flags & SESSION_ACK_COMPLETE) != 0 && !all_sent) {
            msg->acks_rejected++; /* a receipt for a message not yet wholly sent */
            return;
        }
        session_connection_heard(session); /* valid: only now evidence the peer is alive (#220) */
        msg->ack_seen = true;
        if (transfer->state == CYRINX_SESSION_TRANSFER_RENDERED) {
            /* Every frame was handed to the sink in an earlier step and the
             * timer has not yet published awaitingReceipt: publish it first,
             * so no observer sees rendered jump to a receipt (#220). */
            set_state(session, transfer, CYRINX_SESSION_TRANSFER_AWAITING_RECEIPT);
        }
        if ((ack->flags & SESSION_ACK_COMPLETE) != 0) {
            if (msg->own_frames != 0) {
                note_own_frames(session, false);
            }
            transfer->done = transfer->segments;
            finish(session, transfer, CYRINX_SESSION_OUTCOME_RECEIPT_CONFIRMED, CYRINX_SESSION_REASON_NONE);
        } else {
            finish(session, transfer, evidence_outcome(transfer), CYRINX_SESSION_REASON_REMOTE_REFUSED);
        }
        msg->settled_at = session->now;
        ensure_plan(session);
        return;
    }
    uint64_t claims[SESSION_SEGMENT_WORDS];
    memset(claims, 0, sizeof(claims));
    uint32_t start = ack->start;
    if ((ack->flags & SESSION_ACK_CUMULATIVE) != 0) {
        if (start > transfer->segments) {
            msg->acks_rejected++;
            return;
        }
        for (uint32_t index = 0; index < start; index++) {
            bit_set(claims, index);
        }
    }
    bool conflict = false;
    bool gap = false;
    for (uint32_t bit = 0; bit < (uint32_t)ack->bitmap_bytes * 8u; bit++) {
        uint32_t index = start + bit;
        bool held = ((ack->bitmap[bit / 8u] >> (bit % 8u)) & 1u) != 0;
        if (held && index >= transfer->segments) {
            msg->acks_rejected++; /* claims a segment the message does not have */
            return;
        }
        if (held) {
            bit_set(claims, index);
        } else if (index < transfer->segments && bit_get(msg->acked, index)) {
            conflict = true; /* withdraws an earlier claim: the earlier one stands */
        } else if (index < transfer->segments) {
            gap = true;
        }
    }
    for (uint32_t i = 0; i < SESSION_SEGMENT_WORDS; i++) {
        if ((claims[i] & ~msg->sent[i]) != 0) {
            msg->acks_rejected++; /* claims a segment never sent */
            return;
        }
    }
    session_connection_heard(session); /* valid: only now evidence the peer is alive (#220) */
    bool proof = (ack->flags & SESSION_ACK_EARLY) == 0 && composed_after_data(session);
    msg->loss_proven = msg->loss_proven || (gap && proof);
    msg->acks_conflicting += conflict ? 1u : 0u;
    for (uint32_t i = 0; i < SESSION_SEGMENT_WORDS; i++) {
        msg->acked[i] |= claims[i];
        msg->listed[i] |= claims[i];
    }
    for (uint32_t bit = 0; bit < (uint32_t)ack->bitmap_bytes * 8u && start + bit < transfer->segments;
         bit++) {
        bit_set(msg->listed, start + bit);
    }
    msg->ack_seen = true;
    /* Before the first frame of a round that asks first: use it now. */
    msg->refill = msg->planned && msg->announce_only && msg->turn_frames < session->frames_per_turn &&
                  session->conn.turn == CYRINX_SESSION_TURN_LOCAL;
    uint32_t done = bit_count(msg->acked);
    msg->loss_proven = msg->loss_proven && done < transfer->segments;
    if (done != transfer->done) {
        transfer->done = done;
        publish(session, transfer);
    }
}

/* What one block was: rejected, a recognized repeat, a new segment, or of a message older than the
 * newest one announced. Nothing says whether that one was ever announced, so it proves nothing. */
#define BLOCK_REJECTED 0
#define BLOCK_REPEAT 1
#define BLOCK_ADDED 2
#define BLOCK_OLD 3
#define BLOCK_EARLY 4 /* kept until its message is announced (keep_early) */
static int receive_block(cyrinx_session_engine_t *session, const session_block_t *header,
                         const uint8_t *block, uint32_t block_bytes, uint32_t profile, bool again);
static void rx_progressed(cyrinx_session_engine_t *session);

/* A short text is an announcement and the message's one block together. */
static void receive_text(cyrinx_session_engine_t *session, const session_announce_t *announce,
                         const uint8_t *data) {
    session_messages_t *msg = &session->msg;
    (void)receive_announce(session, announce); /* what it announces is right here */
    if (!msg->rx_valid || !announce_equal(announce, &msg->rx)) {
        return; /* refused, or a repeat of one that ended here: its receipt is owed again */
    }
    /* Its header is as long as a block's, so what follows is a block's payload. */
    session_block_t header = {announce->association, announce->message_id, 0};
    if (receive_block(session, &header, data, SESSION_WIRE_BLOCK_HEADER + announce->length, 0, false) ==
        BLOCK_ADDED) {
        rx_progressed(session);
    }
}

bool session_transfer_receive_control(cyrinx_session_engine_t *session, const uint8_t *data, size_t length) {
    session_announce_t announce;
    session_ack_t ack;
    if (session_text_decode(data, length, (uint16_t)session->service_id, &announce)) {
        uint64_t heard = session_peer_heard(session);
        receive_text(session, &announce, data);
        if (session_peer_heard(session) != heard) { /* not refused */
            session_connection_message_read(session);
        }
        return true;
    }
    if (session_announce_decode(data, length, (uint16_t)session->service_id, &announce)) {
        const bool new_one = !session->msg.rx_valid || session->msg.rx.message_id != announce.message_id;
        if (receive_announce(session, &announce)) {
            session_connection_announced(session);
            if (new_one) {
                rx_progressed(session); /* with blocks that came before it */
            }
            if (new_one && !session->msg.rx_valid) {
                /* Complete: a frame may still follow, but if none begins, the receipt does not wait for it.
                 */
                session_connection_frame_read(session, true);
            }
        }
        return true;
    }
    if (session_ack_decode(data, length, (uint16_t)session->service_id, &ack)) {
        receive_ack(session, &ack);
        return true;
    }
    return false;
}

/* Every segment held: verify the whole message's digest, then admit it to
 * the mailbox. Only then is it received (contract section 6.3). */
static void rx_complete(cyrinx_session_engine_t *session, transfer_t *transfer) {
    session_messages_t *msg = &session->msg;
    uint8_t digest[4];
    digest4(rx_bytes(session), transfer->length, digest);
    if (memcmp(digest, msg->rx.digest, 4) != 0) {
        finish(session, transfer, CYRINX_SESSION_OUTCOME_FAILED, CYRINX_SESSION_REASON_INTEGRITY);
        return;
    }
    uint32_t slot = 0;
    while (slot < session->mailbox_capacity && msg->mailbox_used[slot]) {
        slot++;
    }
    if (slot == session->mailbox_capacity) {
        finish(session, transfer, CYRINX_SESSION_OUTCOME_FAILED, CYRINX_SESSION_REASON_MAILBOX_FULL);
        return;
    }
    uint8_t *entry = mailbox_bytes(session, slot);
    memset(entry, 0, session->max_message_bytes);
    memcpy(entry, rx_bytes(session), transfer->length);
    msg->mailbox_used[slot] = true;
    transfer->slot = slot;
    transfer->flags |= CYRINX_SESSION_TRANSFER_IN_MAILBOX;
    finish(session, transfer, CYRINX_SESSION_OUTCOME_RECEIVED, CYRINX_SESSION_REASON_NONE);
    if (transfer->profile_id != 0 && msg->rx.reliable) { /* not a text, and it needs a receipt */
        msg->delivered_at = session->now;
    }
}

/* One CRC-valid data block: admitted only at its exact place. `again` says that the same frame already
 * held this block: a sender fills a frame with copies (transmit_frame), which are not duplicates. */
static int receive_block(cyrinx_session_engine_t *session, const session_block_t *header,
                         const uint8_t *block, uint32_t block_bytes, uint32_t profile, bool again) {
    session_messages_t *msg = &session->msg;
    const uint64_t duplicate = again ? 0u : 1u;
    if (!msg->rx_valid || header->message_id != msg->rx.message_id) {
        if (msg->rx_seen && header->message_id == msg->rx_last_message) {
            if (block_bytes - SESSION_WIRE_BLOCK_HEADER != msg->rx_last_segment_bytes ||
                header->index >= msg->rx_last_segments) {
                msg->messages_rejected++; /* no block of the message that ended here */
                return BLOCK_REJECTED;
            }
            msg->blocks_duplicate += duplicate;
            if (msg->done_valid && header->message_id == msg->done_message) {
                msg->ack_due = true; /* the sender missed the receipt */
            }
            return BLOCK_REPEAT;
        }
        if (msg->rx_seen && message_stale(header->message_id, msg->rx_last_message)) {
            msg->blocks_duplicate += duplicate;
            return BLOCK_OLD;
        }
        session_frame_unread(session); /* its announcement was lost: ask for it */
        if (keep_early(session, header, block, block_bytes, profile)) {
            return BLOCK_EARLY;
        }
        msg->messages_rejected++; /* never announced: nothing to check it against */
        return BLOCK_REJECTED;
    }
    const session_announce_t *expect = &msg->rx;
    uint32_t index = header->index;
    if (block_bytes - SESSION_WIRE_BLOCK_HEADER != expect->segment_bytes || index >= msg->rx_segments) {
        msg->messages_rejected++; /* another geometry, or past the end of the message */
        return BLOCK_REJECTED;
    }
    uint32_t length = segment_length(expect->length, expect->segment_bytes, index);
    uint8_t *place = rx_bytes(session) + (size_t)index * expect->segment_bytes;
    const uint8_t *payload = block + SESSION_WIRE_BLOCK_HEADER;
    msg->ack_due = msg->ack_due || expect->reliable;
    if (bit_get(msg->rx_held, index)) {
        if (memcmp(place, payload, length) == 0) {
            msg->blocks_duplicate += duplicate;
            return BLOCK_REPEAT;
        }
        /* A held block is never overwritten: the message cannot be trusted. */
        msg->messages_rejected++;
        remember_end(session, true);
        if (msg->rx_transfer != 0) {
            rx_end(session, CYRINX_SESSION_OUTCOME_FAILED, CYRINX_SESSION_REASON_BLOCK_CONFLICT);
        } else {
            rx_clear(session);
        }
        return BLOCK_REJECTED;
    }
    transfer_t *transfer = rx_record(session, block_bytes, profile);
    if (transfer == NULL) {
        return BLOCK_REJECTED;
    }
    memcpy(place, payload, length);
    bit_set(msg->rx_held, index);
    transfer->done++;
    return BLOCK_ADDED;
}

void session_transfer_receive_bulk(cyrinx_session_engine_t *session, const uint8_t *data,
                                   const uint8_t *valid, uint32_t blocks, uint32_t block_bytes,
                                   uint32_t profile) {
    session_messages_t *msg = &session->msg;
    bool progressed = false;
    bool heard = false;
    uint32_t taken[CYRINX_SESSION_MAX_BLOCKS]; /* message and index of each block not rejected */
    uint32_t count = 0;
    bool last = false; /* the message's last segment was in here */
    for (uint32_t i = 0; i < blocks; i++) {
        const uint8_t *block = data + (size_t)i * block_bytes;
        session_block_t header;
        if (valid[i] == 0) {
            continue;
        }
        uint8_t type = session_block_decode(block, &header);
        if (type == SESSION_WIRE_FILL) {
            continue;
        }
        if (type != SESSION_WIRE_DATA || !from_peer(session, header.association, header.message_id)) {
            msg->messages_rejected++;
            continue;
        }
        const uint32_t name = ((uint32_t)header.message_id << 16) | header.index;
        bool again = false;
        for (uint32_t j = 0; j < count && !again; j++) {
            again = taken[j] == name;
        }
        int kind = receive_block(session, &header, block, block_bytes, profile, again);
        if (kind != BLOCK_REJECTED && !again && count < CYRINX_SESSION_MAX_BLOCKS) {
            taken[count++] = name;
        }
        heard = heard || kind == BLOCK_REPEAT || kind == BLOCK_ADDED;
        last = last || (msg->rx_valid && header.message_id == msg->rx.message_id &&
                        header.index + 1u == msg->rx_segments);
        progressed = progressed || kind == BLOCK_ADDED;
    }
    if (heard) {
        /* Only accepted blocks or recognized repeats show the peer is alive (#220). */
        session_connection_heard(session);
    }
    if (progressed) {
        rx_progressed(session);
    }
    if (heard) {
        session_connection_frame_read(session, msg->rx_valid && !last);
        if (last) {
            session_connection_message_read(session);
        }
    }
}

/* A segment was added: the message is complete, or still receiving. */
static void rx_progressed(cyrinx_session_engine_t *session) {
    session_messages_t *msg = &session->msg;
    transfer_t *transfer = find_transfer(session, msg->rx_transfer);
    if (transfer == NULL || terminal(transfer)) {
        return;
    }
    msg->rx_last_at = session->now;
    msg->rx_repeats = 0;
    msg->rx_reminders = 0;
    if (transfer->done < transfer->segments) {
        publish(session, transfer); /* receiving, with progress */
        return;
    }
    rx_complete(session, transfer);
    remember_end(session, transfer->outcome != CYRINX_SESSION_OUTCOME_RECEIVED);
    rx_clear(session);
}

/* ---------------- Time, connection end, run end, observation ---------------- */

void session_transfer_timer(cyrinx_session_engine_t *session) {
    session_messages_t *msg = &session->msg;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_TRANSFERS; i++) {
        transfer_t *transfer = &msg->transfers[i];
        if (transfer->id != 0 && completing(transfer)) {
            finish(session, transfer, CYRINX_SESSION_OUTCOME_BEST_EFFORT_COMPLETE,
                   CYRINX_SESSION_REASON_NONE);
        } else if (transfer->id != 0 && transfer->direction == CYRINX_SESSION_DIRECTION_OUTBOUND &&
                   transfer->state == CYRINX_SESSION_TRANSFER_RENDERED) {
            set_state(session, transfer, CYRINX_SESSION_TRANSFER_AWAITING_RECEIPT); /* reliable */
        } else if (transfer->id != 0 && !terminal(transfer) && transfer->exhaust_at != 0 &&
                   session->now >= transfer->exhaust_at) {
            finish(session, transfer, unanswered_outcome(session, transfer),
                   CYRINX_SESSION_REASON_RETRIES_EXHAUSTED);
            ensure_plan(session);
        }
    }
    session_transfer_expire(session);
    ensure_plan(session); /* a message held at a boundary may start now */
}

/* Overdue reassembly only: a received frame applies this before it is
 * decoded, but never the completion sweep, so a CLOSE in that frame still
 * finds a rendered message nonterminal. */
void session_transfer_expire(cyrinx_session_engine_t *session) {
    session_messages_t *msg = &session->msg;
    if (msg->rx_valid &&
        session->now >= session_add_ticks(msg->rx_last_at, session->reassembly_timeout_ticks)) {
        transfer_t *transfer = find_transfer(session, msg->rx_transfer);
        remember_end(session, true); /* a retry of it is answered with a refusal */
        rx_end(session, transfer != NULL ? evidence_outcome(transfer) : CYRINX_SESSION_OUTCOME_FAILED,
               CYRINX_SESSION_REASON_REASSEMBLY_TIMEOUT);
    }
}

uint64_t session_transfer_deadline(const cyrinx_session_engine_t *session) {
    const session_messages_t *msg = &session->msg;
    uint64_t deadline = 0;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_TRANSFERS; i++) {
        const transfer_t *transfer = &msg->transfers[i];
        if (transfer->id != 0 && transfer->direction == CYRINX_SESSION_DIRECTION_OUTBOUND &&
            transfer->state == CYRINX_SESSION_TRANSFER_RENDERED) {
            return session->now != 0 ? session->now : 1u; /* the next reducer turn */
        }
        if (transfer->id != 0 && !terminal(transfer) && transfer->exhaust_at != 0 &&
            (deadline == 0 || transfer->exhaust_at < deadline)) {
            deadline = transfer->exhaust_at;
        }
    }
    uint64_t rx = msg->rx_valid ? session_add_ticks(msg->rx_last_at, session->reassembly_timeout_ticks) : 0;
    if (rx != 0 && (deadline == 0 || rx < deadline)) {
        deadline = rx;
    }
    if (msg->boundary_at > session->now && !msg->planned && open_outbound(session) > 0 &&
        session->conn.turn == CYRINX_SESSION_TURN_LOCAL && (deadline == 0 || msg->boundary_at < deadline)) {
        deadline = msg->boundary_at; /* a message held at a boundary */
    }
    return deadline;
}

void session_transfer_connection_ended(cyrinx_session_engine_t *session) {
    session_messages_t *msg = &session->msg;
    /* A fatal route loss keeps its own reason (contract section 3); any
     * other end of the connection is CONNECTION_ENDED. */
    uint32_t reason = session->conn.reason == CYRINX_SESSION_REASON_TRANSPORT_FATAL
                          ? CYRINX_SESSION_REASON_TRANSPORT_FATAL
                          : CYRINX_SESSION_REASON_CONNECTION_ENDED;
    transfer_t *inbound = find_transfer(session, msg->rx_transfer);
    rx_end(session, inbound != NULL ? evidence_outcome(inbound) : CYRINX_SESSION_OUTCOME_FAILED, reason);
    /* Oldest first, so the commit lists them in queue order. */
    for (transfer_t *transfer = oldest_open(session); transfer != NULL; transfer = oldest_open(session)) {
        finish(session, transfer, unanswered_outcome(session, transfer), reason);
    }
    msg->rx_seen = false;
    msg->rx_last_message = 0;
    msg->next_message_id = 0;
    msg->ack_due = false;
    msg->done_valid = false;
    if (msg->tx_message == SESSION_WIRE_ACK) {
        msg->tx_message = 0; /* its TX_DONE must not hold back a later connection's CLOSE */
    }
    msg->tx_receipt = false;
    reset_head(msg, 0);
    if (!messages_on_air(session)) {
        memset(frame_bytes(session), 0, SESSION_MAX_FRAME_BYTES); /* no frame on the air */
    }
}

void session_transfer_cancel_all(cyrinx_session_engine_t *session, uint32_t inbound_reason) {
    session_messages_t *msg = &session->msg;
    transfer_t *inbound = find_transfer(session, msg->rx_transfer);
    if (inbound != NULL && !terminal(inbound)) {
        finish(session, inbound, CYRINX_SESSION_OUTCOME_CANCELLED, inbound_reason);
    }
    rx_clear(session);
    for (transfer_t *transfer = oldest_open(session); transfer != NULL; transfer = oldest_open(session)) {
        if (transfer->state != CYRINX_SESSION_TRANSFER_RENDERING &&
            unanswered_outcome(session, transfer) == CYRINX_SESSION_OUTCOME_UNCONFIRMED) {
            /* Sent in full and waiting for its receipt: the close or stop
             * ends the wait, not the message, which may have arrived. */
            finish(session, transfer, CYRINX_SESSION_OUTCOME_UNCONFIRMED, inbound_reason);
        } else {
            finish(session, transfer, CYRINX_SESSION_OUTCOME_CANCELLED, cancel_reason(transfer));
        }
    }
}

/* A receipt or refusal is owed for a message that ended here. */
static bool receipt_owed(const session_messages_t *msg) {
    return msg->ack_due && msg->done_valid && !msg->rx_valid;
}

bool session_transfer_receipt_outstanding(const cyrinx_session_engine_t *session) {
    const session_messages_t *msg = &session->msg;
    bool on_air = messages_on_air(session) && (msg->tx_message == SESSION_WIRE_ACK || msg->tx_receipt);
    return on_air || receipt_owed(msg);
}

bool session_transfer_flush_receipt(cyrinx_session_engine_t *session, uint64_t budget) {
    /* It goes out before a local CLOSE, so its sender learns the outcome (#205). */
    return receipt_owed(&session->msg) && budget >= session->control_airtime_ticks && transmit_ack(session);
}

void session_transfer_run_stopping(cyrinx_session_engine_t *session) {
    session_messages_t *msg = &session->msg;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_TRANSFERS; i++) {
        transfer_t *transfer = &msg->transfers[i];
        if ((transfer->flags & CYRINX_SESSION_TRANSFER_IN_MAILBOX) != 0) {
            transfer->flags &= ~CYRINX_SESSION_TRANSFER_IN_MAILBOX;
            memset(mailbox_bytes(session, transfer->slot), 0, session->max_message_bytes);
            msg->mailbox_used[transfer->slot] = false;
            publish(session, transfer); /* the entry is gone; the outcome stands */
        }
    }
}

void session_transfer_reset(cyrinx_session_engine_t *session) {
    session_messages_t *msg = &session->msg;
    session_messages_t kept = *msg;
    memset(msg, 0, sizeof(*msg));
    msg->next_transfer_id = kept.next_transfer_id; /* ids stay unique for the engine's lifetime */
    /* Terminal records of the last run that the live cursor has not seen
     * stay, so a rebase still reports how they ended. */
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_TRANSFERS; i++) {
        if (kept.transfers[i].id != 0 && terminal(&kept.transfers[i]) &&
            unseen(session, &kept.transfers[i])) {
            msg->transfers[i] = kept.transfers[i];
        }
    }
    msg->messages_rejected = kept.messages_rejected;
    msg->blocks_duplicate = kept.blocks_duplicate;
    msg->acks_conflicting = kept.acks_conflicting;
    msg->acks_rejected = kept.acks_rejected;
    memset(session->arena, 0, session->arena_bytes);
}

void session_transfer_view(const cyrinx_session_engine_t *session, cyrinx_session_snapshot_t *out) {
    const session_messages_t *msg = &session->msg;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_TRANSFERS; i++) {
        const transfer_t *transfer = &msg->transfers[i];
        if (transfer->id == 0) {
            continue;
        }
        cyrinx_session_transfer_view_t *view = &out->transfers[out->transfer_count++];
        view->id = transfer->id;
        view->connection = transfer->connection;
        view->direction = transfer->direction;
        view->state = transfer->state;
        view->outcome = transfer->outcome;
        view->reason = transfer->reason;
        view->message_id = transfer->message_id;
        view->flags = transfer->flags;
        view->bytes = transfer->length;
        view->segments_total = transfer->segments;
        view->segments_done = transfer->done;
        view->rounds = transfer->rounds;
        view->profile_id = transfer->profile_id;
        out->mailbox_count += (transfer->flags & CYRINX_SESSION_TRANSFER_IN_MAILBOX) != 0 ? 1u : 0u;
    }
    out->messages_rejected = msg->messages_rejected;
    out->blocks_duplicate = msg->blocks_duplicate;
    out->acks_conflicting = msg->acks_conflicting;
    out->acks_rejected = msg->acks_rejected;
}
