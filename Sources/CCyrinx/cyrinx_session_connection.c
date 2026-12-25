/* Cyrinx 3.0 session engine: association, role election and half-duplex
 * turns (C3-18). See docs/SESSION_ENGINE.md, "Connections and turns".
 *
 * Election. The endpoint whose association request is answered is the
 * initiator; the endpoint that answers is the responder. The acceptance names
 * the request's association id, so the two roles are complementary by construction.
 * When both endpoints request at once, only the one with the smaller wire id
 * answers; the larger keeps waiting for its own answer.
 *
 * Turns. The initiator holds the turn first. It grants the turn with a lease;
 * the responder transmits only inside that lease and only what fits in it,
 * then returns the turn. Only the initiator may reclaim a turn that was not
 * returned, and only after the lease plus twice turn_latency_ticks from the
 * end of its grant (the grant's delivery, then the return's); with SPEAK_UP
 * also once nothing was heard for as long as an answer takes to begin.
 *
 * Timing. A request carries the requester's longest lease and an acceptance
 * the responder's return time. A pairing whose initiator cannot lend a lease
 * the responder can return in is refused on both sides before either reports
 * active (TIMING_INCOMPATIBLE): the responder still sends its acceptance, so
 * the initiator learns the reason, then fails. */
#include <string.h>

#include "cyrinx/cyrinx_control.h"
#include "cyrinx_session_internal.h"
#include "cyrinx_session_wire.h"

/* A request's number on the wire: they start again after SESSION_WIRE_MAX_REQUESTS. */
static uint8_t request_number(uint32_t attempt) {
    return (uint8_t)((attempt - 1u) % SESSION_WIRE_MAX_REQUESTS + 1u);
}

static bool request_newer(uint8_t number, uint8_t than) {
    const uint32_t ahead = (number + SESSION_WIRE_MAX_REQUESTS - than) % SESSION_WIRE_MAX_REQUESTS;
    return ahead != 0 && ahead <= SESSION_WIRE_MAX_REQUESTS / 2u;
}

#define MAX_REQUEST_DEFERRALS 3u
/* Turn numbers run from 1 to 255 and a responder tells newer from older over
 * half of them: once it has missed more it takes no grant any more, so an
 * initiator gives up there. A return held back that long, and decoded a
 * latency bound (fewer than 64 turns, below) later, still cannot meet its own
 * number again. */
#define MAX_UNANSWERED_TURNS 127u
/* Of a responder in a row, without hearing the peer (speak_up). */
#define MAX_SPEAK_UPS 2u
/* Unanswered questions in a row after which a peer seems gone, when a new device is heard. */
#define MAX_QUESTIONS 3u
/* The responder tells newer from older over half the numbers. A late copy
 * arrives within one latency bound, so each block of numbers takes longer
 * than that, and 127 turns always span a whole block. Real turns take over a
 * second each, so this holds nothing back. */
#define TURN_NUMBER_BLOCK 32u

static bool terminal(uint32_t state) {
    return state == CYRINX_SESSION_CONNECTION_CLOSED || state == CYRINX_SESSION_CONNECTION_FAILED;
}

bool session_connection_live(const cyrinx_session_engine_t *session) {
    return session->conn.id != 0 && !terminal(session->conn.state);
}

bool session_connection_quiet(const cyrinx_session_engine_t *session) {
    /* A requester stops beaconing too: a beacon could cover the acceptance it
     * is waiting for, and its requests already tell the target it exists. */
    return session_connection_live(session);
}

/* A requester may send another request only if its delivery ends inside
 * the attempt's lifetime. */
static bool lifetime_over(const cyrinx_session_engine_t *session) {
    const session_connection_t *conn = &session->conn;
    uint64_t end = session_add_ticks(conn->asked_at, SESSION_ASSOCIATION_LIFETIME_TICKS);
    return session_add_ticks(session->now, session->control_airtime_ticks + session->turn_latency_ticks) >
           end;
}

static bool requests_spent(const cyrinx_session_engine_t *session) {
    return session->conn.last_request || session->conn.attempts >= session->establish_attempts ||
           lifetime_over(session);
}

/* Entries `peer` holds that are still live, and the oldest of them. */
static uint32_t live_entries(const cyrinx_session_engine_t *session, uint32_t peer, uint32_t *oldest) {
    uint32_t count = 0;
    for (uint32_t i = 0; i < SESSION_RETIRED_ATTEMPTS; i++) {
        if (session->retired_peer[i] == peer && session->now < session->retired_until[i]) {
            *oldest = count == 0 || session->retired_until[i] < session->retired_until[*oldest] ? i : *oldest;
            count++;
        }
    }
    return count;
}

/* Where an attempt from `peer` would be remembered: its own oldest live
 * entry when it holds SESSION_RETIRED_PER_PEER, else a free (expired or
 * empty) one. Never another sender's live entry; SESSION_RETIRED_ATTEMPTS
 * when there is no room, and admission then refuses the attempt. */
static uint32_t retire_slot(const cyrinx_session_engine_t *session, uint32_t peer) {
    uint32_t oldest = 0;
    if (live_entries(session, peer, &oldest) >= SESSION_RETIRED_PER_PEER) {
        return oldest;
    }
    for (uint32_t i = 0; i < SESSION_RETIRED_ATTEMPTS; i++) {
        if (session->now >= session->retired_until[i]) {
            return i;
        }
    }
    return SESSION_RETIRED_ATTEMPTS;
}

/* Remember an attempt that ended here as its responder, whatever ended it,
 * for as long as its requester could still retry it. Admission reserved the
 * room; if a slot was somehow taken since, the sender's own oldest entry
 * gives way, never another sender's. */
static void retire(cyrinx_session_engine_t *session, uint32_t peer, uint32_t association) {
    uint32_t slot = retire_slot(session, peer);
    if (slot == SESSION_RETIRED_ATTEMPTS && live_entries(session, peer, &slot) == 0) {
        return; /* unreachable while admission reserves room */
    }
    session->retired_peer[slot] = peer;
    session->retired_association[slot] = association;
    session->retired_until[slot] =
        session_add_ticks(session->now, SESSION_ASSOCIATION_LIFETIME_TICKS + session->turn_latency_ticks);
}

static bool retired(const cyrinx_session_engine_t *session, const session_assoc_t *request) {
    for (uint32_t i = 0; i < SESSION_RETIRED_ATTEMPTS; i++) {
        if (session->retired_peer[i] == request->sender &&
            session->retired_association[i] == request->association &&
            session->now < session->retired_until[i]) {
            return true;
        }
    }
    return false;
}

static void set_state(cyrinx_session_engine_t *session, uint32_t state, uint32_t reason) {
    session_connection_t *conn = &session->conn;
    conn->state = state;
    conn->reason = reason;
    if (terminal(state)) {
        conn->end_generation = session->generation + 1u; /* the commit being built */
        conn->turn = CYRINX_SESSION_TURN_NONE;
        conn->requesting = false;
        conn->accept_pending = false;
        conn->close_pending = false;
        if (conn->role == CYRINX_SESSION_ROLE_RESPONDER) {
            retire(session, conn->peer_wire_id, conn->association);
        }
        /* The peer went silent: tell the host of the others, and of it, when next heard. Not after a refusal,
         * which a host that connects to whatever is reported would run into again at once. */
        bool silent = reason == CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT ||
                      reason == CYRINX_SESSION_REASON_LINK_TIMEOUT;
        for (uint32_t i = 0; i < CYRINX_SESSION_MAX_PEERS && silent; i++) {
            session->peers[i].report_due = true;
        }
    }
    session_add_change(session, CYRINX_SESSION_CHANGE_CONNECTION, state, reason, conn->role, conn->id,
                       conn->peer_handle);
    if (terminal(state)) {
        session_transfer_connection_ended(session); /* its transfers end after it, in the same commit */
    }
}

/* The ended connection's outcome is still unacknowledged by the live
 * cursor: replacing it now would leave a cursor that rebases with no record
 * of how it ended (contract section 7.4), so a new connection waits. */
static bool end_unseen(const cyrinx_session_engine_t *session) {
    const session_connection_t *conn = &session->conn;
    return conn->id != 0 && terminal(conn->state) && session->cursor_id != 0 &&
           !session_cursor_expired(session) &&
           (session->epoch > session->cursor_ack_epoch ||
            (session->epoch == session->cursor_ack_epoch &&
             conn->end_generation > session->cursor_ack_generation));
}

bool session_connection_outcome_unseen(const cyrinx_session_engine_t *session) {
    return end_unseen(session);
}

/* A new connection replaces the previous, terminal one. */
static session_connection_t *open_connection(cyrinx_session_engine_t *session, const session_peer_t *peer,
                                             uint32_t role, uint32_t association) {
    session_connection_t *conn = &session->conn;
    memset(conn, 0, sizeof(*conn));
    conn->id = ++session->next_connection_id;
    conn->role = role;
    conn->peer_handle = peer->handle;
    conn->peer_wire_id = peer->wire_id;
    conn->association = association;
    conn->last_heard = session->now;
    conn->target_heard = peer->last_heard;
    conn->reclaim_at = UINT64_MAX;
    conn->turn_began = UINT64_MAX;
    conn->answers_after = UINT64_MAX;
    return conn;
}

static bool version_compatible(const session_peer_t *peer) {
    return peer->version_min <= SESSION_WIRE_VERSION && peer->version_max >= SESSION_WIRE_VERSION;
}

/* This endpoint's return time: the shortest whole-unit lease that fits one
 * control message, which is what an idle poll lends (the configuration keeps
 * turn_lease_ticks above the airtime, so it fits in a byte). */
static uint64_t return_ticks(const cyrinx_session_engine_t *session) {
    return (session->control_airtime_ticks + SESSION_WIRE_LEASE_UNIT - 1u) / SESSION_WIRE_LEASE_UNIT *
           SESSION_WIRE_LEASE_UNIT;
}

static void judge_timing(cyrinx_session_engine_t *session, const session_assoc_t *request);

/* Initiator: how long after our request ends a duplicate of it can still
 * draw an acceptance that is on the air: its delivery, then the acceptance's
 * airtime (bounded by the responder's stated return time, else by ours). */
static uint64_t remote_window(const cyrinx_session_engine_t *session) {
    uint64_t airtime = session->conn.peer_return_ticks > session->control_airtime_ticks
                           ? session->conn.peer_return_ticks
                           : session->control_airtime_ticks;
    return session->turn_latency_ticks + airtime + SESSION_ACCEPT_ROOM_TICKS;
}

/* The connection would end at the next timer: no transmission starts past it. */
static bool overdue(const cyrinx_session_engine_t *session) {
    const session_connection_t *conn = &session->conn;
    uint64_t now = session->now;
    switch (conn->state) {
    case CYRINX_SESSION_CONNECTION_CLOSING:
        return now >= conn->deadline ||
               now >= session_add_ticks(conn->last_heard, session->link_timeout_ticks);
    case CYRINX_SESSION_CONNECTION_ESTABLISHING:
        return (conn->requesting && requests_spent(session) && session->tx_token == 0 &&
                now >= conn->next_request_at && now >= conn->reply_by) ||
               (conn->role == CYRINX_SESSION_ROLE_RESPONDER && now >= conn->deadline);
    default:
        return now >= session_add_ticks(conn->last_heard, session->link_timeout_ticks);
    }
}

/* ---------------- Commands ---------------- */

cyrinx_abi_status_t session_handle_connect(cyrinx_session_engine_t *session,
                                           const cyrinx_session_input_t *input) {
    if (session->lifecycle != CYRINX_SESSION_LIFECYCLE_RUNNING) {
        return session_reject(session, CYRINX_STATUS_ERR_STATE, CYRINX_SESSION_REASON_LIFECYCLE_STATE);
    }
    session_peer_t *peer = NULL;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_PEERS && peer == NULL; i++) {
        if (session->peers[i].used && input->handle != 0 && session->peers[i].handle == input->handle) {
            peer = &session->peers[i];
        }
    }
    session_connection_t *conn = &session->conn;
    if (session_connection_live(session)) {
        if (peer != NULL && peer->handle == conn->peer_handle &&
            session->now < session_add_ticks(peer->last_heard, session->peer_expiry_ticks) &&
            conn->state != CYRINX_SESSION_CONNECTION_CLOSING) {
            session->result->handle = conn->id; /* already connecting to or connected with it */
            session->result->disposition = CYRINX_SESSION_DISPOSITION_JOINED;
            return CYRINX_STATUS_OK;
        }
        return session_reject(session, CYRINX_STATUS_ERR_BUSY, CYRINX_SESSION_REASON_CONNECTION_BUSY);
    }
    if (end_unseen(session)) {
        return session_reject(session, CYRINX_STATUS_ERR_BUSY, CYRINX_SESSION_REASON_CONNECTION_BUSY);
    }
    /* An observation past its expiry is already lost; the timer publishes it. */
    if (peer == NULL || session->now >= session_add_ticks(peer->last_heard, session->peer_expiry_ticks)) {
        return session_reject(session, CYRINX_STATUS_ERR_NOT_FOUND, CYRINX_SESSION_REASON_PEER_UNKNOWN);
    }
    /* Contract section 10: a nonzero mechanism fails before association. */
    if (peer->security != 0) {
        return session_reject(session, CYRINX_STATUS_ERR_UNSUPPORTED,
                              CYRINX_SESSION_REASON_UNSUPPORTED_SECURITY);
    }
    if (!version_compatible(peer)) {
        return session_reject(session, CYRINX_STATUS_ERR_UNSUPPORTED, CYRINX_SESSION_REASON_VERSION_MISMATCH);
    }
    uint32_t association = (uint32_t)session_next_random(session) & SESSION_ASSOCIATION_MASK;
    conn = open_connection(session, peer, CYRINX_SESSION_ROLE_NONE, association != 0 ? association : 1u);
    conn->requesting = true;
    conn->asked_at = session->now;
    conn->next_request_at =
        session_add_ticks(session->now, session_jitter(session, session->lbt_guard_ticks));
    set_state(session, CYRINX_SESSION_CONNECTION_ESTABLISHING, CYRINX_SESSION_REASON_NONE);
    session_commit(session);
    session->result->handle = conn->id;
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t session_handle_disconnect(cyrinx_session_engine_t *session,
                                              const cyrinx_session_input_t *input) {
    session_connection_t *conn = &session->conn;
    if (conn->id == 0 || input->handle != conn->id) {
        return session_reject(session, CYRINX_STATUS_ERR_NOT_FOUND, CYRINX_SESSION_REASON_CONNECTION_UNKNOWN);
    }
    if (input->arg0 != 0) {
        return session_reject(session, CYRINX_STATUS_ERR_UNSUPPORTED, CYRINX_SESSION_REASON_UNSUPPORTED);
    }
    if (terminal(conn->state)) {
        session->result->disposition = CYRINX_SESSION_DISPOSITION_NO_CHANGE;
        return CYRINX_STATUS_OK;
    }
    if (conn->state == CYRINX_SESSION_CONNECTION_CLOSING) {
        session->result->disposition = CYRINX_SESSION_DISPOSITION_JOINED;
        return CYRINX_STATUS_OK;
    }
    bool active = conn->state == CYRINX_SESSION_CONNECTION_ACTIVE;
    set_state(session, CYRINX_SESSION_CONNECTION_CLOSING, CYRINX_SESSION_REASON_LOCAL_CLOSE);
    session_transfer_cancel_all(session, CYRINX_SESSION_REASON_LOCAL_CLOSE); /* immediate close (C3-19) */
    if (active) {
        /* Tell the peer, in our turn; give up after one lease, one latency
         * and two control airtimes (the responder may have to wait for a
         * grant). */
        conn->close_pending = true;
        uint64_t lease = session->turn_lease_ticks;
        uint64_t give_up = session->turn_latency_ticks + 2u * session->control_airtime_ticks;
        if (session_transfer_receipt_outstanding(session) || session->now < conn->close_after) {
            /* A receipt goes first, and CLOSE waits until it can have been
             * decoded. A responder may need another grant for that, and get
             * it only once the initiator has reclaimed a turn it could not
             * return: the lease lent may be longer than its own. */
            lease = conn->peer_lease_ticks > lease ? conn->peer_lease_ticks : lease;
            give_up = 3u * (session->turn_latency_ticks + session->control_airtime_ticks) + 2u;
        }
        conn->deadline = session_add_ticks(session->now, session_add_ticks(lease, give_up));
    } else {
        /* Still establishing: nothing to tell; the peer's attempt times out. */
        set_state(session, CYRINX_SESSION_CONNECTION_CLOSED, CYRINX_SESSION_REASON_LOCAL_CLOSE);
    }
    session_commit(session);
    return CYRINX_STATUS_OK;
}

/* ---------------- Received messages ---------------- */

bool session_from_peer(const cyrinx_session_engine_t *session, const uint8_t *data, size_t length) {
    return session_connection_live(session) &&
           session_wire_from(data, length, session->conn.peer_wire_id, session->conn.association);
}

uint64_t session_peer_heard(const cyrinx_session_engine_t *session) {
    return session->peer_heard;
}

void session_connection_heard(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    session->peer_heard++;
    conn->last_heard = session->now;
    conn->floor_from = 0;
    conn->unread = false;
    conn->returned_along = false;
    conn->speak_ups = 0;
    conn->questions = 0;
    conn->doubted_at = 0;
    conn->asking = false;
    /* The peer does not beacon while connected: keep its observation alive. */
    session_peer_t *peer = session_find_peer(session, conn->peer_wire_id);
    if (peer != NULL) {
        peer->last_heard = session->now;
    }
}

/* Contract section 10: a request that requires security, or one from a peer
 * that advertises it, is never adopted on any path. */
static bool request_insecure(const session_assoc_t *request, const session_peer_t *peer) {
    return request->security || peer->security != 0;
}

static bool accept_on_air(const cyrinx_session_engine_t *session) {
    return session->tx_token != 0 && session->tx_kind == SESSION_TX_CONNECTION &&
           session->conn.tx_message == SESSION_WIRE_ASSOC_ACCEPT;
}

/* Adopt a request into the live, establishing connection as its responder. */
static void adopt_request(cyrinx_session_engine_t *session, const session_assoc_t *request,
                          const session_peer_t *peer) {
    session_connection_t *conn = &session->conn;
    bool role_changed = conn->role != CYRINX_SESSION_ROLE_RESPONDER;
    bool repeated = !role_changed && conn->association == request->association;
    conn->requesting = false;
    conn->association = request->association;
    conn->role = CYRINX_SESSION_ROLE_RESPONDER;
    session_connection_heard(session);
    if (request_insecure(request, peer)) {
        set_state(session, CYRINX_SESSION_CONNECTION_FAILED, CYRINX_SESSION_REASON_UNSUPPORTED_SECURITY);
        return;
    }
    if (!repeated) {
        judge_timing(session, request); /* an attempt's timing is its first request's */
        conn->accept_sent = false;
        conn->adopted_at = session->now;
    }
    /* Each request is answered at most once, and none older than the newest:
     * another copy of it may arrive when its requester, who heard the answer,
     * is already speaking. A newer one needs no second acceptance while one
     * is on the air. */
    if (!repeated || request_newer(request->number, conn->answered)) {
        conn->answered = request->number;
        conn->asked_for = session->now;
        if (!repeated || !accept_on_air(session)) {
            conn->accept_pending = true;
        }
    }
    conn->deadline = session_add_ticks(session->now, session->link_timeout_ticks);
    if (role_changed) {
        set_state(session, CYRINX_SESSION_CONNECTION_ESTABLISHING, CYRINX_SESSION_REASON_NONE);
    }
}

static void open_inbound(cyrinx_session_engine_t *session, const session_assoc_t *request,
                         const session_peer_t *peer);
static bool target_silent(const cyrinx_session_engine_t *session);

/* Responder: take the initiator's stated lease and decide whether the
 * pairing's timing can work (docs/SESSION_ENGINE.md, "Timing"). The lent
 * lease must hold a return (else the initiator refuses too, reading our
 * return time). Our own lease, which caps every grant, must hold an
 * acknowledgement and a return, or no reliable message could ever be
 * confirmed; and our link timeout must outlast the longest silence the
 * initiator may leave between our turns (the turn it lends, then its longest
 * idle poll), whatever that poll is. Only this endpoint can see those two, so
 * its acceptance states the refusal. Whether the initiator's own lease holds
 * an acknowledgement the initiator can see: it refuses reliable sends then. */
static void judge_timing(cyrinx_session_engine_t *session, const session_assoc_t *request) {
    session_connection_t *conn = &session->conn;
    conn->peer_reads_short = request->reads_short;
    conn->peer_reads_dense = request->dense;
    uint64_t lent = (uint64_t)request->timing * SESSION_WIRE_LEASE_UNIT;
    uint64_t lease = lent < session->turn_lease_ticks ? lent : session->turn_lease_ticks;
    uint64_t silence = lease + CYRINX_SESSION_MAX_IDLE_POLL_TICKS + 2u * session->turn_latency_ticks +
                       session->control_airtime_ticks;
    conn->peer_lease_ticks = lent;
    conn->timing_refused = lent < return_ticks(session);
    conn->refusal_stated =
        !conn->timing_refused && (session->turn_lease_ticks < 2u * session->control_airtime_ticks ||
                                  session->link_timeout_ticks <= silence);
    conn->timing_refused = conn->timing_refused || conn->refusal_stated;
}

/* The last connection's end must be acknowledged before a new one: keep this request until then. */
static void keep_request(cyrinx_session_engine_t *session, const session_assoc_t *request) {
    session->associations_ignored += session->kept_request.type != 0 ? 1u : 0u; /* a newer one replaces it */
    session->kept_request = *request;
    session->kept_at = session->now;
}

/* Admission for every path that opens an inbound connection, fresh or
 * replacing an abandoned attempt: never a retry of an attempt that ended
 * here, only while accepting inbound, and at most one per retry interval.
 * Counts the request as ignored when it is refused. */
static bool inbound_admitted(cyrinx_session_engine_t *session, const session_assoc_t *request) {
    if (retired(session, request)) {
        session->associations_ignored++; /* a retry of an attempt that already ended here */
        return false;
    }
    if ((session->association_flags & CYRINX_SESSION_ACCEPT_INBOUND) == 0 ||
        session->now < session->inbound_window_end) {
        /* not accepting, or rate-limited */
        session->associations_ignored++;
        return false;
    }
    if (end_unseen(session)) {
        keep_request(session, request);
        return false;
    }
    if (retire_slot(session, request->sender) == SESSION_RETIRED_ATTEMPTS) {
        /* Fail closed: no room to remember this attempt once it ends.
         * Defensive: the configuration check keeps the table from filling. */
        session->retired_table_full++;
        return false;
    }
    session->inbound_window_end = session_add_ticks(session->now, session->establish_retry_ticks);
    return true;
}

/* Give up the connection being established, for `reason`, and answer this request in its place. */
static void answer_instead(cyrinx_session_engine_t *session, const session_assoc_t *request,
                           const session_peer_t *peer, uint32_t reason) {
    if (!inbound_admitted(session, request)) {
        return;
    }
    set_state(session, CYRINX_SESSION_CONNECTION_FAILED, reason);
    if (end_unseen(session)) {
        session->inbound_window_end = session->now; /* admitted again when it is answered */
        keep_request(session, request);
    } else if (retire_slot(session, request->sender) == SESSION_RETIRED_ATTEMPTS) {
        session->retired_table_full++; /* defensive: the configuration check keeps room */
    } else {
        open_inbound(session, request, peer);
    }
}

static void receive_request(cyrinx_session_engine_t *session, const session_assoc_t *request) {
    session_connection_t *conn = &session->conn;
    if (request->target != session->local_wire_id) {
        session->associations_ignored++; /* not for us (its CRC already proved our service) */
        return;
    }
    if (request->security && session_connection_live(session) &&
        session->conn.peer_wire_id == request->sender) {
        /* Our peer now requires security: the connection fails even if its
         * observation has expired (contract section 10). */
        session_connection_heard(session);
        set_state(session, CYRINX_SESSION_CONNECTION_FAILED, CYRINX_SESSION_REASON_UNSUPPORTED_SECURITY);
        return;
    }
    if (request->sender == conn->peer_wire_id) {
        conn->target_heard = session->now;
    }
    session_peer_t *peer = session_find_peer(session, request->sender);
    if (peer == NULL) {
        /* A request is an addressed beacon: a requester has stopped
         * beaconing, so one we have not heard yet is observed from it, under
         * the same admission limit as beacons. One that requires security
         * is not observed at all, rather than recorded as unsecured. */
        session_beacon_t seen = {SESSION_WIRE_VERSION,
                                 SESSION_WIRE_VERSION,
                                 (uint16_t)session->service_id,
                                 request->sender,
                                 0,
                                 0,
                                 0,
                                 0};
        peer = !request->security ? session_admit_peer(session, &seen) : NULL;
        if (peer == NULL) {
            session->associations_ignored++;
            return;
        }
    }
    peer->last_heard = session->now; /* it has stopped beaconing, but it is there */
    if (session_connection_live(session)) {
        bool establishing = conn->state == CYRINX_SESSION_CONNECTION_ESTABLISHING;
        if (conn->peer_wire_id != request->sender && session->tx_token == 0 && target_silent(session) &&
            !request_insecure(request, peer) && version_compatible(peer)) {
            /* The device we ask seems gone, and this one asks us. If it is the same one, restarted under
             * a new wire id, it sends no beacon to say so while it asks. */
            answer_instead(session, request, peer, CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT);
        } else if (conn->peer_wire_id != request->sender || !establishing) {
            /* One connection at a time; an active one is never replaced. */
            session->associations_ignored++;
        } else if (conn->requesting) {
            /* Both requested (even with equal association ids): the smaller
             * wire id answers, the larger waits for its own answer. */
            if (retired(session, request)) {
                session->associations_ignored++; /* the peer's retry of an attempt that ended here */
            } else if (retire_slot(session, request->sender) == SESSION_RETIRED_ATTEMPTS) {
                session->retired_table_full++; /* defensive, as for an inbound attempt */
            } else if (session->local_wire_id < request->sender) {
                /* Answering makes us a responder whose attempt is remembered
                 * when it ends: charged to the same admission window as an
                 * inbound attempt (ACCEPT_INBOUND is not needed: we asked). */
                if (session->now < session->inbound_window_end) {
                    session->associations_ignored++; /* its retry is answered */
                } else {
                    session->inbound_window_end =
                        session_add_ticks(session->now, session->establish_retry_ticks);
                    adopt_request(session, request, peer);
                }
            } else {
                /* The smaller endpoint has just finished transmitting and
                 * is listening: ask again now rather than at the next retry,
                 * if a retry is left (else the last one's reply window stays). */
                session->associations_ignored++;
                uint64_t soon =
                    session_add_ticks(session->now, session_jitter(session, session->lbt_guard_ticks));
                uint64_t lands =
                    session_add_ticks(soon, session->control_airtime_ticks + session->turn_latency_ticks);
                if (!requests_spent(session) && soon < conn->next_request_at &&
                    lands <= session_add_ticks(conn->asked_at, SESSION_ASSOCIATION_LIFETIME_TICKS)) {
                    conn->next_request_at = soon;
                }
            }
        } else if (conn->role == CYRINX_SESSION_ROLE_RESPONDER && request->association == conn->association) {
            adopt_request(session, request, peer); /* a repeat */
        } else if (conn->role == CYRINX_SESSION_ROLE_RESPONDER &&
                   session->now >= session_add_ticks(conn->adopted_at, session->turn_latency_ticks)) {
            /* The peer's newer attempt: a new connection replaces the one it
             * abandoned. A different association within the latency bound of
             * the last adoption may be an older request delivered late, so it
             * never displaces the newer one. */
            answer_instead(session, request, peer, CYRINX_SESSION_REASON_SUPERSEDED);
        } else {
            session->associations_ignored++;
        }
        return;
    }
    if (inbound_admitted(session, request)) {
        open_inbound(session, request, peer);
    }
}

/* A new inbound connection, answered as its responder. */
static void open_inbound(cyrinx_session_engine_t *session, const session_assoc_t *request,
                         const session_peer_t *peer) {
    session_connection_t *conn =
        open_connection(session, peer, CYRINX_SESSION_ROLE_RESPONDER, request->association);
    session_connection_heard(session);
    set_state(session, CYRINX_SESSION_CONNECTION_ESTABLISHING, CYRINX_SESSION_REASON_NONE);
    if (request_insecure(request, peer)) {
        set_state(session, CYRINX_SESSION_CONNECTION_FAILED, CYRINX_SESSION_REASON_UNSUPPORTED_SECURITY);
        return;
    }
    if (!version_compatible(peer)) {
        set_state(session, CYRINX_SESSION_CONNECTION_FAILED, CYRINX_SESSION_REASON_VERSION_MISMATCH);
        return;
    }
    judge_timing(session, request);
    conn->accept_pending = true;
    conn->adopted_at = session->now;
    conn->answered = request->number;
    conn->asked_for = session->now;
    conn->deadline = session_add_ticks(session->now, session->link_timeout_ticks);
}

/* An application learns of the connection, or of a receipt, when we do. Before
 * this endpoint's first transmission after it, a moment's wait lets a message
 * the application sends in answer go along, instead of waiting for the next turn. */
static uint64_t first_moment(const cyrinx_session_engine_t *session) {
    return session->lbt_guard_ticks < session->idle_poll_ticks ? session->lbt_guard_ticks
                                                               : session->idle_poll_ticks;
}

/* A frame was read. If it completed a message, the turn is ours now and the receipt went back at once, what
 * the application says in answer, such as that a picture is good, would need a turn of its own, about 2 s
 * later. So wait for it a little: a phone took up to 0.11 s to check and unpack a picture, and with the live
 * link's guard this is 0.2 s. The same when the frame brought the outcome of a message of ours: the next one
 * may follow, such as a picture after a greeting; and when the connection opened, for the first one. It ends
 * as soon as a message is waiting. One that did not answer, or did not send a next one, twice in a row is
 * not waited for in that case again until it sends something. */
#define REPLIES_MISSED_MAX 2u
static void await_message(cyrinx_session_engine_t *session, uint32_t kind) {
    session_connection_t *conn = &session->conn;
    if (conn->turn == CYRINX_SESSION_TURN_LOCAL && !conn->spoke_up &&
        (session->association_flags & CYRINX_SESSION_BUNDLE) != 0 &&
        conn->replies_missed[kind] < REPLIES_MISSED_MAX && !conn->close_pending) {
        conn->reply_from = session->now;
        conn->reply_until = session_add_ticks(session->now, 1u);
        conn->reply_kind = kind;
    }
}

void session_connection_await_reply(cyrinx_session_engine_t *session) {
    /* Decided once the whole frame is read: a first text opens the connection before the turn behind it. */
    if (session->conn.opened_at != 0 && session->conn.opened_at == session->now) {
        await_message(session, SESSION_REPLY_FIRST);
    } else if (session_transfer_delivered(session)) {
        await_message(session, SESSION_REPLY_ANSWER);
    } else if (session_transfer_judged(session)) {
        await_message(session, SESSION_REPLY_NEXT);
    }
}

/* Whether that wait goes on. */
static bool awaiting_reply(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    if (conn->reply_until == 0) {
        return false;
    }
    const bool answered = session_transfer_queued(session);
    if (conn->reply_from != 0 && session->now > conn->reply_from) {
        /* The host was busy decoding when it delivered the message, so its clock may only now catch up, by a
         * second on a slow phone. The application's time begins here. */
        conn->reply_from = 0;
        conn->reply_until =
            session_add_ticks(session->now, first_moment(session) + first_moment(session) / 3u);
    }
    /* What a responder says then must still fit in its turn: the receipt with a message, and the return. */
    const uint64_t text = session->text_airtime_ticks > session->control_airtime_ticks
                              ? session->text_airtime_ticks
                              : session->control_airtime_ticks;
    const bool room =
        conn->role != CYRINX_SESSION_ROLE_RESPONDER ||
        conn->lease_end >= session_add_ticks(conn->reply_until, session->control_airtime_ticks + text);
    if (!answered && !conn->close_pending && room && session->now < conn->reply_until) {
        return true;
    }
    uint32_t *missed = &conn->replies_missed[conn->reply_kind];
    *missed = answered ? 0u : *missed + (room ? 1u : 0u);
    conn->reply_from = 0;
    conn->reply_until = 0;
    return false;
}

static void receive_accept(cyrinx_session_engine_t *session, const session_assoc_t *accept) {
    session_connection_t *conn = &session->conn;
    if (!session_connection_live(session) || conn->state != CYRINX_SESSION_CONNECTION_ESTABLISHING ||
        !conn->requesting || accept->target != session->local_wire_id ||
        accept->sender != conn->peer_wire_id || accept->association != conn->association ||
        accept->number > conn->attempts) {
        session->associations_ignored++;
        return;
    }
    session_connection_heard(session);
    if (accept->security) {
        set_state(session, CYRINX_SESSION_CONNECTION_FAILED, CYRINX_SESSION_REASON_UNSUPPORTED_SECURITY);
        return;
    }
    conn->peer_reads_short = accept->reads_short;
    conn->peer_reads_dense = session->reads_dense && !accept->dense;
    conn->peer_return_ticks = (uint64_t)accept->timing * SESSION_WIRE_LEASE_UNIT;
    if (conn->peer_return_ticks > session->turn_lease_ticks ||
        accept->timing == SESSION_WIRE_TIMING_REFUSED) {
        /* Our longest lease is too short for the responder to hand a turn
         * back, or the responder refused the timing for a reason only it can
         * see: refused before either side is active (it refuses too). */
        set_state(session, CYRINX_SESSION_CONNECTION_FAILED, CYRINX_SESSION_REASON_TIMING_INCOMPATIBLE);
        return;
    }
    conn->requesting = false;
    conn->role = CYRINX_SESSION_ROLE_INITIATOR;
    conn->turn = CYRINX_SESSION_TURN_LOCAL;
    conn->answered = accept->number;
    /* An acceptance of the last request is the only one it draws, and the
     * last of all (adopt_request). After one of an earlier request, that of
     * the last may still follow: hold off until it would be over. */
    uint64_t hold = conn->last_request_done == 0 || conn->answered == request_number(conn->attempts)
                        ? session->now
                        : session_add_ticks(conn->last_request_done, remote_window(session));
    conn->hold_until = hold > session->now ? hold : session->now;
    /* The first grant confirms the association. */
    uint64_t first = session_add_ticks(session->now, first_moment(session));
    conn->next_poll_at = conn->hold_until > first ? conn->hold_until : first;
    /* A message may go before the responder ever held a turn: its
     * announcement confirms the association as a grant would. */
    set_state(session, CYRINX_SESSION_CONNECTION_ACTIVE, CYRINX_SESSION_REASON_NONE);
    conn->opened_at = session->now;
    session_transfer_turn_started(session);
}

/* The turn number before this one: 0 is never used (lend_turn). */
static uint8_t sequence_before(uint8_t sequence) {
    return sequence == 1u ? UINT8_MAX : (uint8_t)(sequence - 1u);
}

/* Serial-number comparison of 8-bit grant sequences. */
static bool sequence_newer(uint8_t candidate, uint8_t current) {
    return (int8_t)(uint8_t)(candidate - current) > 0;
}

static bool speaks_up(const cyrinx_session_engine_t *session) {
    return (session->association_flags & CYRINX_SESSION_SPEAK_UP) != 0;
}

/* Whether a responder returns the turn before the one it was lent: it could not read the frame that lent it
 * (session_connection_unread). It asks a while after that frame, so nothing sooner counts: that was sent
 * before it, or is an echo of what was. */
static bool asks_again(const cyrinx_session_engine_t *session, const session_turn_t *turn) {
    const session_connection_t *conn = &session->conn;
    return turn->type == SESSION_WIRE_RETURN && (turn->arg & SESSION_RETURN_PENDING) != 0 &&
           turn->sequence == sequence_before(conn->turn_sequence) &&
           conn->turn == CYRINX_SESSION_TURN_REMOTE && speaks_up(session) && session->follows_ticks != 0 &&
           conn->reclaim_at != UINT64_MAX &&
           session->now >= session_add_ticks(conn->lent_at, session->follows_ticks);
}

/* Initiator: the peer asked for a turn. An old copy could say the same, so this does not count as hearing it
 * for the link's time limit. But a device first heard before the question was sent is not the peer,
 * restarted. */
static void vouch(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    const uint64_t latency = session->turn_latency_ticks;
    const uint64_t sent = session->now > latency ? session->now - latency : 0; /* at the earliest */
    conn->vouched_at = sent > conn->vouched_at ? sent : conn->vouched_at;
    conn->questions = 0;
    conn->asking = false;
    if (conn->doubted_at <= sent) {
        conn->doubted_at = 0; /* until another device is heard */
    }
}

/* Initiator: the peer asks under the number of an earlier grant, the last one it read. */
static void receive_question(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    vouch(session);
    if (session->tx_token != 0) {
        return; /* the grant on the air may be the answer */
    }
    if (conn->turn == CYRINX_SESSION_TURN_LOCAL) {
        conn->next_poll_at = session->now;
    } else if (session->now > session_add_ticks(conn->lent_at, session->turn_latency_ticks)) {
        conn->reclaim_at = session->now; /* sent after our last grant ended, and does not know it */
    } else {
        return;
    }
    conn->peer_pending = true;
    conn->peer_short = false;
}

static void receive_turn(cyrinx_session_engine_t *session, const session_turn_t *turn) {
    session_connection_t *conn = &session->conn;
    /* Addressed: from the connection's peer, to us, under this association. */
    if (!session_connection_live(session) || conn->role == CYRINX_SESSION_ROLE_NONE ||
        turn->association != conn->association || turn->sender != conn->peer_wire_id ||
        turn->target != session->local_wire_id) {
        session->turn_rejected++;
        return;
    }
    if (turn->type == SESSION_WIRE_CLOSE) {
        session_connection_heard(session);
        if (conn->state != CYRINX_SESSION_CONNECTION_CLOSING) {
            /* Contract section 5: closing, then closed, in the same commit. */
            set_state(session, CYRINX_SESSION_CONNECTION_CLOSING, CYRINX_SESSION_REASON_REMOTE_CLOSE);
        }
        set_state(session, CYRINX_SESSION_CONNECTION_CLOSED, CYRINX_SESSION_REASON_REMOTE_CLOSE);
        return;
    }
    if (conn->role == CYRINX_SESSION_ROLE_RESPONDER) {
        if (turn->type != SESSION_WIRE_GRANT || !sequence_newer(turn->sequence, conn->turn_sequence) ||
            conn->timing_refused) {
            session->turn_rejected++; /* a return is never ours to receive; a grant is used once */
            return;
        }
        if (conn->speak_ups > 0 || conn->returned_along) {
            session_transfer_broken(session); /* what we said last got no answer but this */
        }
        session_connection_heard(session);
        uint64_t first = session_add_ticks(session->now, first_moment(session));
        /* The initiator missed that this turn was in use, and lends it anew: go on where we are. */
        bool going_on = speaks_up(session) && conn->turn == CYRINX_SESSION_TURN_LOCAL && !conn->spoke_up &&
                        session->now < conn->lease_end;
        conn->turn_sequence = turn->sequence;
        conn->turn = CYRINX_SESSION_TURN_LOCAL;
        conn->spoke_up = false;
        conn->turn_began = session->now;
        /* Never longer than our own configured lease, whatever the grant says. */
        uint64_t lease = (uint64_t)turn->arg * SESSION_WIRE_LEASE_UNIT;
        conn->lease_end = session_add_ticks(
            session->now, lease < session->turn_lease_ticks ? lease : session->turn_lease_ticks);
        session_connection_confirm(session); /* the initiator heard our acceptance */
        if (going_on) {
            session_transfer_turn_renewed(session);
        } else {
            session_transfer_turn_started(session);
            /* It came with a receipt: the application's next message may follow at once. */
            conn->hold_until = session_transfer_settled(session) ? first : conn->hold_until;
        }
        return;
    }
    const bool unread = asks_again(session, turn);
    if (unread) {
        session_transfer_broken(session);
    }
    if (!unread && turn->type == SESSION_WIRE_RETURN && (turn->arg & SESSION_RETURN_PENDING) != 0 &&
        speaks_up(session) && conn->state == CYRINX_SESSION_CONNECTION_ACTIVE &&
        sequence_newer(conn->turn_sequence, turn->sequence)) {
        receive_question(session);
        return;
    }
    /* Initiator: only a return of the grant in force counts. */
    if (turn->type != SESSION_WIRE_RETURN || (turn->sequence != conn->turn_sequence && !unread)) {
        session->turn_rejected++;
        return;
    }
    if (conn->turn != CYRINX_SESSION_TURN_REMOTE && speaks_up(session) &&
        (turn->arg & SESSION_RETURN_PENDING) != 0) {
        /* The responder asks for a turn (speak_up). An old copy of a return
         * can do no more than bring the next poll forward. */
        vouch(session);
        conn->peer_pending = true;
        conn->peer_short = false;
        conn->next_poll_at = session->now;
        conn->partial_from = 0; /* it is done with the turn we took back */
        return;
    }
    if (conn->turn != CYRINX_SESSION_TURN_REMOTE) {
        session->turn_rejected++; /* a duplicate, or already reclaimed: no evidence of liveness */
        return;
    }
    session_connection_heard(session);
    conn->turn = CYRINX_SESSION_TURN_LOCAL;
    conn->turn_began = session->now;
    conn->unanswered = 0;
    conn->reclaim_at = UINT64_MAX;
    conn->partial_from = 0;
    conn->peer_pending = (turn->arg & SESSION_RETURN_PENDING) != 0;
    conn->peer_short = (turn->arg & SESSION_RETURN_SHORT) != 0;
    /* A peer with more to send gets the turn back as soon as ours is done. */
    conn->next_poll_at =
        conn->peer_pending ? session->now : session_add_ticks(session->now, session->idle_poll_ticks);
    session_transfer_turn_started(session);
}

/* Responder: a message admitted under the association we accepted shows, as a
 * grant would, that the initiator heard our acceptance. */
bool session_connection_confirmable(const cyrinx_session_engine_t *session) {
    const session_connection_t *conn = &session->conn;
    return session_connection_live(session) && conn->role == CYRINX_SESSION_ROLE_RESPONDER &&
           conn->state == CYRINX_SESSION_CONNECTION_ESTABLISHING && !conn->timing_refused;
}

void session_connection_confirm(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    if (!session_connection_confirmable(session)) {
        return;
    }
    conn->accept_pending = false;
    /* Only bundled can a message go along with the receipt. */
    if ((session->association_flags & CYRINX_SESSION_BUNDLE) != 0) {
        conn->hold_until = session_add_ticks(session->now, first_moment(session));
    }
    set_state(session, CYRINX_SESSION_CONNECTION_ACTIVE, CYRINX_SESSION_REASON_NONE);
    conn->opened_at = session->now;
}

/* Two others connect to each other, so the device that was heard is not our peer looking for us. */
static void others_connect(cyrinx_session_engine_t *session, const session_assoc_t *message) {
    session_connection_t *conn = &session->conn;
    if (message->sender != conn->peer_wire_id && message->target != conn->peer_wire_id &&
        message->target != session->local_wire_id) {
        conn->doubted_at = 0; /* until a device is heard again */
        conn->questions = 0;
        /* A turn lent already is no question about the next device; a responder's return still is one. */
        conn->asking = conn->asking && conn->role == CYRINX_SESSION_ROLE_RESPONDER;
    }
}

bool session_connection_receive(cyrinx_session_engine_t *session, const uint8_t *data, size_t length) {
    session_assoc_t assoc;
    session_turn_t turn;
    if (session_assoc_decode(data, length, (uint16_t)session->service_id, &assoc)) {
        others_connect(session, &assoc);
        if (assoc.type == SESSION_WIRE_ASSOC_REQUEST) {
            receive_request(session, &assoc);
        } else {
            receive_accept(session, &assoc);
        }
        return true;
    }
    if (session_turn_decode(data, length, (uint16_t)session->service_id, &turn)) {
        receive_turn(session, &turn);
        return true;
    }
    return false;
}

/* Two others are connected. What they say covers questions and answers, so silence proves little then. */
static bool others_talk(const cyrinx_session_engine_t *session) {
    return session->now < session->others_until;
}

/* A target that took our request answers it and sends no more beacons. A beacon that comes well after the
 * request suggests that it was lost: ask again soon, not after the whole backoff. It is no proof: that beacon
 * may have waited for a quiet channel, or the target may have refused. Then one of our requests is spent
 * early. The jitter keeps apart two devices that ask the same target. */
static void request_was_lost(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    if (conn->state != CYRINX_SESSION_CONNECTION_ESTABLISHING || !conn->requesting || conn->attempts == 0 ||
        conn->last_request || session->tx_token != 0 || others_talk(session) ||
        session->now < session_add_ticks(conn->last_request_done,
                                         session->turn_latency_ticks + session->control_airtime_ticks)) {
        return;
    }
    const uint64_t soon =
        session_add_ticks(session->now, session_jitter(session, session->establish_retry_ticks / 2u));
    conn->next_request_at = soon < conn->next_request_at ? soon : conn->next_request_at;
}

void session_connection_offer(cyrinx_session_engine_t *session, uint32_t wire_id, uint8_t security,
                              uint8_t version_min, uint8_t version_max) {
    if (!session_connection_live(session) || wire_id != session->conn.peer_wire_id) {
        return;
    }
    session->conn.target_heard = session->now;
    /* Checked on every beacon from the connection's peer: a security offer
     * (contract section 10) or a version range without ours fails the
     * connection rather than let it continue. */
    if (security != 0) {
        set_state(session, CYRINX_SESSION_CONNECTION_FAILED, CYRINX_SESSION_REASON_UNSUPPORTED_SECURITY);
    } else if (version_min > SESSION_WIRE_VERSION || version_max < SESSION_WIRE_VERSION) {
        set_state(session, CYRINX_SESSION_CONNECTION_FAILED, CYRINX_SESSION_REASON_VERSION_MISMATCH);
    }
    request_was_lost(session);
}

/* After a request: time for one control message the target already had on the air, then its acceptance, each
 * decoded a latency bound later, if its control messages are no longer than ours. A compatible peer's may be
 * longer, by an amount we do not know yet. The full reply window (reply_by) allows for that, but it is as
 * long as several requests take: too long to wait for a device that restarted or that talks to another. */
static uint64_t answer_window(const cyrinx_session_engine_t *session) {
    uint64_t answer = 2u * (session->turn_latency_ticks + session->control_airtime_ticks) + 1u;
    return answer > session->establish_retry_ticks ? answer : session->establish_retry_ticks;
}

/* Whether the device we ask for a connection seems gone: two requests unanswered, the last one's answer
 * overdue, and nothing heard from it for two of the longest beacon intervals. Sooner, a request may just
 * have been lost. */
static bool target_silent(const cyrinx_session_engine_t *session) {
    const session_connection_t *conn = &session->conn;
    uint64_t silence = 2u * (session->beacon_interval_ticks + session->beacon_jitter_ticks);
    return conn->state == CYRINX_SESSION_CONNECTION_ESTABLISHING && conn->requesting && conn->attempts >= 2 &&
           session->now >= session_add_ticks(conn->last_request_done, answer_window(session)) &&
           session->now >= session_add_ticks(conn->target_heard, silence);
}

void session_connection_peer_taken(cyrinx_session_engine_t *session, uint32_t wire_id) {
    session_connection_t *conn = &session->conn;
    if (conn->state != CYRINX_SESSION_CONNECTION_ESTABLISHING || !conn->requesting ||
        conn->peer_wire_id != wire_id) {
        return;
    }
    if (conn->attempts == 0) {
        set_state(session, CYRINX_SESSION_CONNECTION_FAILED, CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT);
        return;
    }
    conn->last_request = true;
    if (session->tx_token == 0) { /* else set at its end */
        uint64_t answered = session_add_ticks(conn->last_request_done, answer_window(session));
        conn->reply_by = answered < conn->reply_by ? answered : conn->reply_by;
        conn->next_request_at = conn->reply_by;
    }
}

/* A device this endpoint could connect to. */
static bool candidate(const session_peer_t *other) {
    return (other->flags & SESSION_BEACON_FLAG_ACCEPTING) != 0 && other->security == 0 &&
           version_compatible(other);
}

/* When `other` was heard as the connected peer's successor would be: first, for a new wire id; last, for the
 * peer's own, because a device in a connection sends no beacons and so has ended this one. */
static uint64_t back_at(const session_connection_t *conn, const session_peer_t *other) {
    return other->wire_id == conn->peer_wire_id ? other->last_heard : other->first_heard;
}

/* Until when the connected peer was there for certain: when it was heard, or sent a question
 * (receive_question). */
static uint64_t there_at(const session_connection_t *conn) {
    return conn->vouched_at > conn->last_heard ? conn->vouched_at : conn->last_heard;
}

/* Notes a device heard since the connected peer was that may be this peer, restarted: a reason to ask whether
 * the peer is still there. A stranger costs one question, which the peer answers. */
static void doubt_peer(cyrinx_session_engine_t *session, const session_peer_t *other) {
    session_connection_t *conn = &session->conn;
    if (!speaks_up(session) || conn->state != CYRINX_SESSION_CONNECTION_ACTIVE || !candidate(other) ||
        back_at(conn, other) <= there_at(conn)) {
        return;
    }
    conn->doubted_at = conn->doubted_at != 0 ? conn->doubted_at : session->now;
}

/* Initiator: when to lend the next turn. A doubted peer is lent one before the idle poll, but not at once:
 * the device that was heard may be answered first, by one that wants to connect to it. */
static uint64_t poll_at(const cyrinx_session_engine_t *session) {
    const session_connection_t *conn = &session->conn;
    if (conn->doubted_at == 0) {
        return conn->next_poll_at;
    }
    uint64_t question = session_add_ticks(conn->doubted_at, session->turn_latency_ticks / 2u);
    question = session->others_until > question ? session->others_until : question;
    return question < conn->next_poll_at ? question : conn->next_poll_at;
}

/* The peer cannot have been silent for less than this and be gone: two of the longest beacon intervals. */
static uint64_t least_silence(const cyrinx_session_engine_t *session) {
    return 2u * (session->beacon_interval_ticks + session->beacon_jitter_ticks);
}

/* Responder without a turn: when to ask next whether a doubted peer is there or, once that was asked often
 * enough, when to give it up; 0 for never. The returns it asks with repeat the number of a grant. */
static uint64_t question_due(const cyrinx_session_engine_t *session) {
    const session_connection_t *conn = &session->conn;
    if (conn->role != CYRINX_SESSION_ROLE_RESPONDER || conn->state != CYRINX_SESSION_CONNECTION_ACTIVE ||
        conn->turn == CYRINX_SESSION_TURN_LOCAL || conn->close_pending || session->tx_token != 0 ||
        conn->doubted_at == 0 || conn->turn_sequence == 0) {
        return 0;
    }
    /* An initiator that heard the same device asks at once, so leave it the time for that. */
    const uint64_t answer = session_answer_ticks(session);
    uint64_t due = session_add_ticks(conn->doubted_at, answer + session->turn_latency_ticks / 2u);
    due = conn->answer_by > due ? conn->answer_by : due;
    due = session->others_until > due ? session->others_until : due;
    if (conn->questions < MAX_QUESTIONS) {
        return session->sensed_until > due ? session->sensed_until : due; /* it listens until then */
    }
    /* A sound now may be the answer, but noise must not put this off for ever. */
    const uint64_t heard_out = session->sensed_until < session_add_ticks(due, answer)
                                   ? session->sensed_until
                                   : session_add_ticks(due, answer);
    const uint64_t silent = session_add_ticks(conn->last_heard, least_silence(session) + 1u);
    due = heard_out > due ? heard_out : due;
    return silent > due ? silent : due;
}

/* Whether the peer has left enough questions unanswered, each for its time. */
static bool questions_spent(const cyrinx_session_engine_t *session) {
    const session_connection_t *conn = &session->conn;
    if (conn->doubted_at == 0 || conn->questions < MAX_QUESTIONS || others_talk(session)) {
        return false;
    }
    const uint64_t due = question_due(session);
    return conn->role == CYRINX_SESSION_ROLE_INITIATOR || (due != 0 && session->now >= due);
}

/* Whether the connected peer may have restarted as `other`, or, when `other` is that peer, have ended the
 * connection without our hearing it: it went silent before `other` was first heard, and has been silent for
 * two of the longest beacon intervals and, unless it left enough questions unanswered, for longer than a
 * turn, its answer and the poll after it take. The initiator chooses when to poll and does not say, so a
 * responder allows for the longest wait there is. An initiator must also have had two turns go unanswered,
 * so that its own long turn is not taken for the peer's silence, and must hold the turn: while the peer may,
 * its answer can still come. */
static bool peer_restarted(const cyrinx_session_engine_t *session, const session_peer_t *other) {
    const session_connection_t *conn = &session->conn;
    bool initiator = conn->role == CYRINX_SESSION_ROLE_INITIATOR;
    uint64_t idle_poll = initiator ? session->idle_poll_ticks : CYRINX_SESSION_MAX_IDLE_POLL_TICKS;
    uint64_t silence = least_silence(session);
    uint64_t airtime = session->text_airtime_ticks > session->control_airtime_ticks
                           ? session->text_airtime_ticks
                           : session->control_airtime_ticks; /* of the first frame after the poll's wait */
    uint64_t turn = session->turn_lease_ticks + 2u * session->turn_latency_ticks + airtime + idle_poll;
    silence = turn > silence && !questions_spent(session) ? turn : silence;
    return back_at(conn, other) > there_at(conn) &&
           session->now > session_add_ticks(there_at(conn), silence) &&
           (!initiator || (conn->unanswered >= 2 && conn->turn == CYRINX_SESSION_TURN_LOCAL));
}

/* Whether to look for a restarted peer: connected, or its request answered and nothing heard since. Not
 * when closing: then the peer is still to be told. */
static bool watches_restart(const session_connection_t *conn) {
    return conn->state == CYRINX_SESSION_CONNECTION_ACTIVE ||
           (conn->state == CYRINX_SESSION_CONNECTION_ESTABLISHING && !conn->requesting &&
            conn->role == CYRINX_SESSION_ROLE_RESPONDER);
}

/* Ends the connection for a restarted peer, with the reason its own time limit would give. */
static void end_restarted(cyrinx_session_engine_t *session) {
    bool active = session->conn.state == CYRINX_SESSION_CONNECTION_ACTIVE;
    set_state(session, CYRINX_SESSION_CONNECTION_FAILED,
              active ? CYRINX_SESSION_REASON_LINK_TIMEOUT : CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT);
}

/* The peer restarted, as one of the devices heard: end the connection and return that one. */
static session_peer_t *turn_to_restarted(cyrinx_session_engine_t *session) {
    if (!watches_restart(&session->conn)) {
        return NULL;
    }
    session_peer_t *latest = NULL; /* after two restarts the first new wire id is gone too */
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_PEERS; i++) {
        session_peer_t *other = &session->peers[i];
        if (other->used && candidate(other) && peer_restarted(session, other) &&
            (latest == NULL || other->last_heard > latest->last_heard)) {
            latest = other;
        }
    }
    if (latest != NULL) {
        end_restarted(session);
    }
    return latest;
}

bool session_connection_other_heard(cyrinx_session_engine_t *session, const session_peer_t *other) {
    const session_connection_t *conn = &session->conn;
    doubt_peer(session, other);
    if (!session_connection_live(session) || session->tx_token != 0 || !candidate(other)) {
        return false;
    }
    if (watches_restart(conn) && peer_restarted(session, other)) {
        end_restarted(session);
        return true;
    }
    if (other->wire_id == conn->peer_wire_id || !target_silent(session)) {
        return false;
    }
    set_state(session, CYRINX_SESSION_CONNECTION_FAILED, CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT);
    return true;
}

/* ---------------- Transmissions ---------------- */

/* The last tick a transmission of this airtime may start: 0 for any, or for a
 * responder in its turn the one that still ends inside the lease. The host may
 * hold a frame back while the channel is busy; after this the turn is the
 * initiator's again. */
uint64_t session_start_by(const cyrinx_session_engine_t *session, uint64_t airtime) {
    const session_connection_t *conn = &session->conn;
    if (conn->role != CYRINX_SESSION_ROLE_RESPONDER ||
        conn->state == CYRINX_SESSION_CONNECTION_ESTABLISHING || conn->lease_end <= airtime) {
        return 0;
    }
    return conn->lease_end - airtime;
}

static void transmit_assoc(cyrinx_session_engine_t *session, uint8_t type) {
    session_connection_t *conn = &session->conn;
    uint64_t timing = type == SESSION_WIRE_ASSOC_REQUEST ? session->turn_lease_ticks : return_ticks(session);
    uint8_t units = (uint8_t)(timing / SESSION_WIRE_LEASE_UNIT);
    if (type == SESSION_WIRE_ASSOC_ACCEPT && conn->refusal_stated) {
        units = SESSION_WIRE_TIMING_REFUSED;
    }
    uint8_t number = type == SESSION_WIRE_ASSOC_REQUEST ? request_number(conn->attempts) : conn->answered;
    const bool dense = type == SESSION_WIRE_ASSOC_REQUEST ? session->reads_dense
                                                          : conn->peer_reads_dense && !session->reads_dense;
    session_assoc_t assoc = {type,
                             false,
                             number,
                             session->local_wire_id,
                             conn->peer_wire_id,
                             conn->association,
                             units,
                             session->short_profile_id != 0,
                             dense};
    session_begin_tx(session);
    session->tx_kind = SESSION_TX_CONNECTION;
    conn->tx_message = type;
    uint64_t start_by = 0;
    if (type == SESSION_WIRE_ASSOC_ACCEPT) {
        conn->accepting = number;
        if (conn->accept_sent) {
            /* The initiator may have heard the earlier acceptance. Then it
             * keeps silent only until this one could be over (receive_accept),
             * so one held up by a busy channel must not start later than
             * that. An initiator that heard neither asks again. */
            start_by = session_add_ticks(conn->asked_for,
                                         timing - session->control_airtime_ticks + SESSION_ACCEPT_ROOM_TICKS);
        }
    }
    cyrinx_session_effect_t *effect =
        session_emit(session, CYRINX_SESSION_EFFECT_TX_CONTROL, 0, session->tx_token, start_by);
    effect->length = SESSION_WIRE_CONNECTION_SIZE;
    effect->control_class = CYRINX_CONTROL_CLASS_BEACON;
    session_assoc_encode(&assoc, (uint16_t)session->service_id, effect->control);
}

static void write_turn(cyrinx_session_engine_t *session, uint8_t type, uint8_t arg, uint8_t sequence,
                       uint8_t *out) {
    session_connection_t *conn = &session->conn;
    session_turn_t turn = {type,    arg, session->local_wire_id, conn->peer_wire_id, conn->association,
                           sequence};
    conn->tx_message = type;
    bool dated = conn->answers_after != UINT64_MAX && conn->handed_at > session->msg.decoded_by;
    if (type != SESSION_WIRE_CLOSE && !dated) {
        /* The peer sent everything it composed in earlier turns before the
         * handover that began this one, so all of that arrives within a
         * latency bound of it. What arrives later answers this handover,
         * however long the peer's link held it back. A turn that was
         * reclaimed began with no such handover (#220). An earlier handover
         * that already dates the answers to the last data frame stays. */
        conn->handed_at = session->now;
        conn->answers_after = session_add_ticks(conn->turn_began, session->turn_latency_ticks);
    }
    session_turn_encode(&turn, (uint16_t)session->service_id, out);
}

static void transmit_turn(cyrinx_session_engine_t *session, uint8_t type, uint8_t arg, uint8_t sequence) {
    session_begin_tx(session);
    session->tx_kind = SESSION_TX_CONNECTION;
    uint64_t start_by = session_start_by(session, session->control_airtime_ticks);
    cyrinx_session_effect_t *effect =
        session_emit(session, CYRINX_SESSION_EFFECT_TX_CONTROL, 0, session->tx_token, start_by);
    effect->length = SESSION_WIRE_CONNECTION_SIZE;
    effect->control_class = CYRINX_CONTROL_CLASS_BEACON;
    write_turn(session, type, arg, sequence, effect->control);
}

/* Responder: what is left of the lease, 0 when it is over. */
static uint64_t lease_left(const cyrinx_session_engine_t *session) {
    const session_connection_t *conn = &session->conn;
    return conn->turn == CYRINX_SESSION_TURN_LOCAL && session->now < conn->lease_end
               ? conn->lease_end - session->now
               : 0;
}

/* Whether a first request would answer the greeting of the only peer we know,
 * who then knew nobody, with nothing heard since: that peer has stopped to
 * listen, it cannot be asking us, and we know of nobody else who might speak.
 * If its greeting may have crossed ours, it may be about to answer that: then
 * only the smaller wire id goes ahead. */
static bool answers_greeting(const cyrinx_session_engine_t *session) {
    uint32_t peer = session->conn.peer_wire_id;
    return session->conn.attempts == 0 && session->greeted_by == peer && session_peer_count(session) == 1 &&
           (!session->greeting_crossed || session->local_wire_id < peer);
}

static void pump_establishing(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    if (conn->accept_pending) {
        conn->accept_pending = false; /* answered at once: the request just ended */
        transmit_assoc(session, SESSION_WIRE_ASSOC_ACCEPT);
        return;
    }
    if (!conn->requesting || session->now < conn->next_request_at || requests_spent(session)) {
        return;
    }
    if (session->now < session->busy_until && conn->deferrals < MAX_REQUEST_DEFERRALS &&
        !answers_greeting(session)) {
        /* Listen before talk, as for beacons: requests contend for the air. */
        conn->deferrals++;
        conn->next_request_at = session_add_ticks(
            session->busy_until, session_jitter(session, session->establish_retry_ticks / 4u));
        return;
    }
    conn->deferrals = 0;
    conn->attempts++;
    transmit_assoc(session, SESSION_WIRE_ASSOC_REQUEST);
}

/* The lease of a grant to a peer not known to need a full one: room for a
 * return, ours or the responder's (whichever is longer; the acceptance kept it
 * within turn_lease_ticks), and, where short texts are used, for a receipt
 * and one text before it. */
static uint64_t short_lease(const cyrinx_session_engine_t *session) {
    uint64_t own = return_ticks(session);
    uint64_t lease = session->conn.peer_return_ticks > own ? session->conn.peer_return_ticks : own;
    if (session->text_max_bytes != 0) {
        uint64_t reply = lease + session->control_airtime_ticks + session->text_airtime_ticks;
        reply = (reply + SESSION_WIRE_LEASE_UNIT - 1u) / SESSION_WIRE_LEASE_UNIT * SESSION_WIRE_LEASE_UNIT;
        lease = reply < session->turn_lease_ticks ? reply : session->turn_lease_ticks;
    }
    return lease;
}

/* Initiator: false while the next turn number may not be used yet (see
 * MAX_UNANSWERED_TURNS). */
static bool number_ready(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    if ((conn->turn_sequence + 1u) % TURN_NUMBER_BLOCK == 0) {
        if (session->now < conn->numbers_from) {
            conn->hold_until = conn->numbers_from;
            conn->next_poll_at = conn->numbers_from;
            return false;
        }
        conn->numbers_from = session_add_ticks(session->now, session->turn_latency_ticks + 1u);
    }
    return true;
}

/* Initiator: lend the peer a turn; returns its lease in wire units. */
static uint8_t lend_turn(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    conn->turn_sequence = (uint8_t)(conn->turn_sequence + 1u);
    if (conn->turn_sequence == 0) {
        conn->turn_sequence = 1;
    }
    conn->turn = CYRINX_SESSION_TURN_REMOTE; /* from now on we stay silent */
    conn->reclaim_at = UINT64_MAX;           /* set when the grant has gone out */
    /* An idle poll, or a turn that carried only receipts and short
     * texts, lends a short lease, so a lost grant costs little; a peer
     * that said it has more than that to send gets the full lease. Where we
     * speak up, silence tells of a lost grant long before either lease ends:
     * then always the full one, which saves asking for it. */
    bool full = speaks_up(session) || (conn->peer_pending && !conn->peer_short) ||
                session_transfer_grace(session) ||
                (conn->data_turn && (session->text_max_bytes == 0 || session->msg.turn_bulk));
    uint64_t lease = full ? session->turn_lease_ticks : short_lease(session);
    /* The peer may still be using an unanswered turn: never cut that one short. */
    bool longer = !speaks_up(session) || conn->unanswered == 0 || lease > conn->granted_lease;
    conn->granted_lease = longer ? lease : conn->granted_lease;
    conn->data_turn = false;
    return (uint8_t)(conn->granted_lease / SESSION_WIRE_LEASE_UNIT);
}

/* What a return says about this endpoint's next turn (C3-19). */
static uint8_t return_flags(const cyrinx_session_engine_t *session) {
    if (!session_transfer_pending(session)) {
        return 0;
    }
    return session_transfer_pending_short(session) ? SESSION_RETURN_PENDING | SESSION_RETURN_SHORT
                                                   : SESSION_RETURN_PENDING;
}

/* Responder: end this turn; returns the flags of its return. */
static uint8_t hand_back(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    uint8_t flags = return_flags(session);
    conn->turn = CYRINX_SESSION_TURN_REMOTE;
    conn->returned_idle = flags == 0;
    return flags;
}

/* Send what this turn still holds in one frame: an acknowledgement, a short
 * text and, when nothing is left to send after them, the change of turn.
 * False, with nothing changed, when fewer than two of them would go. */
static bool transmit_bundle(cyrinx_session_engine_t *session, uint64_t budget) {
    session_connection_t *conn = &session->conn;
    bool initiator = conn->role == CYRINX_SESSION_ROLE_INITIATOR;
    session_bundle_t bundle = session_transfer_bundle(session, budget);
    if (!bundle.ack && !bundle.text) {
        return false;
    }
    bool turn = bundle.ends && (!initiator || number_ready(session));
    if (!turn && !(bundle.ack && bundle.text)) {
        return false;
    }
    uint8_t *out = session_transfer_frame(session);
    out[0] = (uint8_t)((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_BUNDLE);
    uint32_t length = 1u + session_transfer_bundle_write(session, &bundle, out + 1u);
    conn->tx_message = 0;
    conn->data_turn = initiator; /* messages went out in it */
    if (turn) {
        uint8_t arg = initiator ? lend_turn(session) : hand_back(session);
        out[length] = SESSION_WIRE_CONNECTION_SIZE;
        write_turn(session, initiator ? SESSION_WIRE_GRANT : SESSION_WIRE_RETURN, arg, conn->turn_sequence,
                   out + length + 1u);
        length += 1u + SESSION_WIRE_CONNECTION_SIZE;
    }
    session_transfer_bundle_send(session, length);
    return true;
}

bool session_connection_pass_turn(cyrinx_session_engine_t *session, uint8_t *out) {
    session_connection_t *conn = &session->conn;
    const bool initiator = conn->role == CYRINX_SESSION_ROLE_INITIATOR;
    if (conn->close_pending || conn->spoke_up || (initiator && !number_ready(session))) {
        return false; /* spoke_up: nothing was lent, so nothing goes back */
    }
    conn->data_turn = initiator; /* a message goes out in it */
    conn->returned_along = !initiator;
    const uint8_t arg = initiator ? lend_turn(session) : hand_back(session);
    write_turn(session, initiator ? SESSION_WIRE_GRANT : SESSION_WIRE_RETURN, arg, conn->turn_sequence, out);
    return true;
}

/* Initiator, in its turn: until when it sends nothing. */
uint64_t session_connection_held_until(const session_connection_t *conn) {
    return conn->expect_until > conn->hold_until ? conn->expect_until : conn->hold_until;
}

/* A responder that speaks up with a longer message sends its announcement and all
 * its frames in one go. A receipt sent between them would meet the next frame on
 * the air: the initiator waits for that frame, or until it must have been decoded. */
static uint64_t frame_due(const cyrinx_session_engine_t *session, uint64_t frames) {
    return session_add_ticks(session->now,
                             frames * session->bulk_airtime_ticks + session->turn_latency_ticks);
}

void session_connection_announced(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    if (speaks_up(session) && conn->role == CYRINX_SESSION_ROLE_INITIATOR &&
        conn->turn == CYRINX_SESSION_TURN_LOCAL) {
        conn->expect_until = frame_due(session, 1);
        conn->expect_by = frame_due(session, session->frames_per_turn);
    }
}

void session_connection_frame_read(cyrinx_session_engine_t *session, bool more) {
    session_connection_t *conn = &session->conn;
    if (!more) {
        conn->expect_until = 0;
        conn->expect_by = 0;
    } else if (session->now < conn->expect_by) {
        /* A host that senses the next frame when it begins (session_connection_sensed) need not leave it time
         * to end. */
        const uint64_t due = session->follows_ticks != 0
                                 ? session_add_ticks(session->now, session->follows_ticks)
                                 : frame_due(session, 1);
        conn->expect_until = due < conn->expect_by ? due : conn->expect_by;
    }
}

void session_connection_unread(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    if (conn->state != CYRINX_SESSION_CONNECTION_ACTIVE || !conn->peer_reads_dense || !speaks_up(session)) {
        return;
    }
    const uint64_t due = session_add_ticks(session->now, session->follows_ticks);
    if (conn->role == CYRINX_SESSION_ROLE_INITIATOR) {
        (void)session_transfer_unread(session);
        if (conn->turn == CYRINX_SESSION_TURN_LOCAL) {
            conn->next_poll_at = due < conn->next_poll_at ? due : conn->next_poll_at;
        } else if (conn->reclaim_at != UINT64_MAX) { /* else the grant has not gone out yet */
            conn->reclaim_at = due < conn->reclaim_at ? due : conn->reclaim_at;
        }
    } else if (conn->turn != CYRINX_SESSION_TURN_LOCAL && conn->speak_ups < MAX_SPEAK_UPS) {
        conn->unread = true;
        conn->floor_from = due;
        conn->puts = 0;
    }
}

static void pump_initiator(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    if (conn->turn != CYRINX_SESSION_TURN_LOCAL || session->now < session_connection_held_until(conn) ||
        awaiting_reply(session)) {
        return;
    }
    if (conn->close_pending) {
        if (session_transfer_flush_receipt(session, UINT64_MAX)) {
            return; /* the receipt owed first, then CLOSE (#205) */
        }
        if (session->now < conn->close_after) {
            return; /* CLOSE must not be decoded before that receipt (#220) */
        }
        conn->close_pending = false;
        transmit_turn(session, SESSION_WIRE_CLOSE, 0, 0);
        return;
    }
    if (conn->state == CYRINX_SESSION_CONNECTION_ACTIVE && transmit_bundle(session, UINT64_MAX)) {
        return;
    }
    if (conn->state == CYRINX_SESSION_CONNECTION_ACTIVE && session_transfer_transmit(session, UINT64_MAX)) {
        /* Messages go first in our turn; then the peer gets a full turn at
         * once, to answer or to send its own. */
        conn->data_turn = conn->turn == CYRINX_SESSION_TURN_LOCAL; /* or it went along with them */
        return;
    }
    if (conn->state == CYRINX_SESSION_CONNECTION_ACTIVE &&
        (conn->data_turn || session->now >= poll_at(session) || session_transfer_grace(session))) {
        if (number_ready(session)) {
            uint8_t lease = lend_turn(session);
            transmit_turn(session, SESSION_WIRE_GRANT, lease, conn->turn_sequence);
        }
    }
}

/* When this endpoint speaks next if the peer stays silent: a responder without a
 * grant, or an initiator that takes back the turn it lent. NULL when it waits for neither. */
static uint64_t *silence_ends(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    if (conn->floor_from != 0) {
        return &conn->floor_from;
    }
    bool lent = conn->role == CYRINX_SESSION_ROLE_INITIATOR && conn->turn == CYRINX_SESSION_TURN_REMOTE &&
                conn->reclaim_at != UINT64_MAX;
    return speaks_up(session) && lent ? &conn->reclaim_at : NULL;
}

/* Sound was heard, read or not. It may be the peer's: leave room for the rest of
 * its turn. For a responder, the peer's own frame, once read, then closes the
 * channel until the next return. */
void session_connection_sound(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    if (conn->unread) {
        /* The question waits for what is still coming in, and no longer: if that is read, there is none. */
        conn->floor_from =
            session->sensed_until > conn->floor_from ? session->sensed_until : conn->floor_from;
        return;
    }
    uint64_t *moment = silence_ends(session);
    uint64_t quiet = session_add_ticks(session->busy_until, session_answer_ticks(session));
    if (moment == &conn->reclaim_at && quiet > conn->reclaim_by) {
        quiet = conn->reclaim_by;
    }
    if (moment == NULL || quiet <= *moment) {
        return;
    }
    const uint32_t kept = sizeof(conn->put_off) / sizeof(conn->put_off[0]);
    if (conn->puts == kept) {
        memmove(&conn->put_off[0], &conn->put_off[1], (kept - 1u) * sizeof(conn->put_off[0]));
        conn->puts--;
    }
    conn->put_off[conn->puts].at = session->now;
    conn->put_off[conn->puts++].before = *moment;
    *moment = quiet;
}

/* Nobody follows a stranger's message with an answer to us, so what was reported
 * while it lasted does not put off speaking up or taking a turn back. What was
 * reported before it began does, as it was another sound. An initiator still leaves
 * the peer time to begin an answer that waited for the stranger to finish. A host that
 * reports a sound the moment it begins and reads it late gains nothing here; the live
 * link reports a frame well after its first sample and reads it at its last. */
void session_connection_stranger(cyrinx_session_engine_t *session, uint32_t sender, uint32_t airtime) {
    session_connection_t *conn = &session->conn;
    uint64_t *moment = silence_ends(session);
    if (moment == NULL || sender == conn->peer_wire_id) {
        return;
    }
    if (moment == &conn->reclaim_at && conn->unanswered > 0) {
        return; /* taking back a second one can end the connection (peer_restarted) */
    }
    uint32_t i = 0;
    while (i < conn->puts && session->now - conn->put_off[i].at > airtime) {
        i++;
    }
    if (i == conn->puts) {
        return;
    }
    uint64_t back = conn->put_off[i].before;
    if (moment == &conn->reclaim_at) {
        uint64_t held_up = session_add_ticks(session->now, session->turn_latency_ticks / 2u);
        back = back > held_up ? back : held_up;
    }
    *moment = back < *moment ? back : *moment;
    conn->puts = i;
}

/* The peer's text, or the end of its longer message, was read. One that has the turn sends its next frame, or
 * the return, right behind it. So silence now probably means that it never got the turn. That frame may also
 * have ended and still be on its way to us, and then a turn is wasted. A second one is waited for in full: it
 * must reach a peer that is there, whose return counts. */
void session_connection_message_read(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    uint64_t *moment = silence_ends(session);
    if (moment != &conn->reclaim_at || conn->unanswered > 0) {
        return;
    }
    /* From the end of any sound still on: that frame may have been noticed before this one was read. */
    uint64_t begun =
        session_add_ticks(session->busy_until > session->now ? session->busy_until : session->now,
                          session->turn_latency_ticks / 2u);
    *moment = begun < *moment ? begun : *moment;
    conn->puts = 0;
}

uint64_t session_answer_ticks(const cyrinx_session_engine_t *session) {
    return session->turn_latency_ticks + session->control_airtime_ticks;
}

/* Responder: after a return that said nothing is waiting, and with nothing
 * heard since, both sides are quiet. Rather than wait for the next idle poll,
 * send one short message at once (take_floor), or for anything else ask for the
 * turn by repeating the return, now with the pending flag (ask_for_turn). The
 * initiator may start at the same moment: then both are lost. If that was a
 * grant, it now waits for the return, so trying again when no answer comes is
 * safe; after two tries the message waits for a grant. */
static bool floor_open(const cyrinx_session_engine_t *session) {
    const session_connection_t *conn = &session->conn;
    return conn->role == CYRINX_SESSION_ROLE_RESPONDER && conn->state == CYRINX_SESSION_CONNECTION_ACTIVE &&
           conn->turn != CYRINX_SESSION_TURN_LOCAL && conn->floor_from != 0 &&
           session->now >= conn->floor_from && !conn->close_pending && session->tx_token == 0 &&
           (session_transfer_pending(session) || conn->unread);
}

/* The same for ending the connection: CLOSE needs no answer, and waiting for the
 * next idle poll can take longer than the time for telling the peer. */
static bool floor_open_to_close(const cyrinx_session_engine_t *session) {
    const session_connection_t *conn = &session->conn;
    return conn->role == CYRINX_SESSION_ROLE_RESPONDER && conn->close_pending &&
           conn->turn != CYRINX_SESSION_TURN_LOCAL && conn->floor_from != 0 && session->tx_token == 0 &&
           !session_transfer_receipt_outstanding(session);
}

/* `wait` from now, when our own frame has just gone out, or later when sound was
 * heard while it did: as channel_heard puts it off, by one answer after that
 * sound. What was heard before our frame is over. */
static uint64_t floor_after(cyrinx_session_engine_t *session, uint64_t wait) {
    uint64_t from = session_add_ticks(session->now, wait);
    session->conn.puts = 0;
    uint64_t quiet = session->heard_in_tx > session->now
                         ? session_add_ticks(session->heard_in_tx, session_answer_ticks(session))
                         : 0u;
    return quiet > from ? quiet : from;
}

/* A turn nobody lent, for one message and nothing else: a short text, or a longer
 * one whose frames all fit in one turn. Begins in the timer, whose
 * commit carries the message's change of state. */
static void take_floor(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    uint64_t airtime = 0;
    if (!floor_open(session) || conn->unread || !session_transfer_floor_first(session, &airtime)) {
        return;
    }
    conn->floor_from = 0; /* set again when this has gone out */
    conn->speak_ups++;
    conn->turn = CYRINX_SESSION_TURN_LOCAL;
    conn->spoke_up = true;
    conn->turn_began = session->now;
    conn->lease_end = session_add_ticks(session->now, airtime + session->control_airtime_ticks);
    session_transfer_turn_started(session);
}

/* The same return with what arrived of a message whose next sound could not be read, so that only the rest is
 * sent again. False when there is no such message or the list is too long for one frame. */
static bool return_with_ack(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    if ((session->association_flags & CYRINX_SESSION_BUNDLE) == 0 || !session_transfer_unread(session)) {
        return false;
    }
    const session_bundle_t bundle = {.ack = true, .text = false, .ends = true};
    uint8_t *out = session_transfer_frame(session);
    out[0] = (uint8_t)((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_BUNDLE);
    uint32_t length = 1u + session_transfer_bundle_write(session, &bundle, out + 1u);
    conn->tx_message = 0;
    out[length] = SESSION_WIRE_CONNECTION_SIZE;
    write_turn(session, SESSION_WIRE_RETURN, SESSION_RETURN_PENDING, conn->turn_sequence, out + length + 1u);
    session_transfer_bundle_send(session, length + 1u + SESSION_WIRE_CONNECTION_SIZE);
    return true;
}

static void ask_for_turn(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    const bool unread = conn->unread;
    conn->floor_from = 0;
    conn->unread = false;
    conn->asking = true;
    /* The last lease is long over: this has a latest start of its own. */
    conn->lease_end = session_add_ticks(session->now, 2u * session->control_airtime_ticks);
    /* No turn is handed over here, so what arrives from now on may be older than this. */
    uint64_t handed_at = conn->handed_at;
    uint64_t answers_after = conn->answers_after;
    if (!unread || !return_with_ack(session)) {
        transmit_turn(session, SESSION_WIRE_RETURN, SESSION_RETURN_PENDING, conn->turn_sequence);
    }
    conn->handed_at = handed_at;
    conn->answers_after = answers_after;
}

/* Our transmission has gone out: when to ask again if no answer comes (question_due). */
static void expect_answer(cyrinx_session_engine_t *session) {
    session->conn.answer_by =
        session_add_ticks(session->now, session_answer_ticks(session) + session->turn_latency_ticks / 2u);
}

/* The turn take_floor began: its message, then silence. An acknowledgement never
 * goes out here: the peer takes one to answer the turn it handed over last
 * (composed_after_data), and nobody handed this one over. */
static void pump_floor(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    if (!conn->close_pending && session_transfer_transmit_message(session, lease_left(session))) {
        return;
    }
    conn->turn = CYRINX_SESSION_TURN_REMOTE; /* nothing was lent, so nothing goes back */
    conn->spoke_up = false;
    /* Once more if no answer comes. A peer heard meanwhile (speak_ups is 0)
     * has the turn, and closed this until the next idle return. If the two spoke
     * at once, the peer tries again after one answer time: leave it room to begin. */
    bool again = conn->speak_ups > 0 && conn->speak_ups < MAX_SPEAK_UPS;
    conn->floor_from =
        again ? floor_after(session, session_answer_ticks(session) + session->turn_latency_ticks / 2u) : 0;
    expect_answer(session);
}

static void pump_responder(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    if (conn->turn != CYRINX_SESSION_TURN_LOCAL) {
        if (floor_open_to_close(session) && session->now >= conn->floor_from &&
            session->now >= conn->close_after) {
            conn->floor_from = 0;
            conn->close_pending = false;
            conn->lease_end = session_add_ticks(session->now, 2u * session->control_airtime_ticks);
            transmit_turn(session, SESSION_WIRE_CLOSE, 0, 0);
            return;
        }
        uint64_t airtime = 0;
        const uint64_t question = question_due(session);
        if (floor_open(session) && (conn->unread || !session_transfer_floor_first(session, &airtime))) {
            conn->speak_ups++;
            conn->returned_idle = false;
            ask_for_turn(session);
        } else if (question != 0 && session->now >= question && conn->questions < MAX_QUESTIONS) {
            ask_for_turn(session);
        }
        return;
    }
    if (conn->spoke_up) {
        pump_floor(session);
        return;
    }
    if (awaiting_reply(session)) {
        return;
    }
    uint64_t left = lease_left(session);
    if (left < session->control_airtime_ticks) {
        conn->turn = CYRINX_SESSION_TURN_REMOTE; /* nothing more fits: stay silent until the next grant */
        return;
    }
    if (conn->close_pending) {
        if (session_transfer_flush_receipt(session, left)) {
            return; /* the receipt owed first, even when nothing fits after it (#205, #220) */
        }
        if (session->now < conn->close_after) {
            /* CLOSE must not be decoded before that receipt (#220): wait for
             * it inside the lease, or ask for another turn. */
            if (conn->close_after - session->now + session->control_airtime_ticks > left) {
                conn->turn = CYRINX_SESSION_TURN_REMOTE;
                transmit_turn(session, SESSION_WIRE_RETURN, SESSION_RETURN_PENDING, conn->turn_sequence);
            }
            return;
        }
        conn->close_pending = false;
        conn->turn = CYRINX_SESSION_TURN_REMOTE;
        transmit_turn(session, SESSION_WIRE_CLOSE, 0, 0);
        return;
    }
    uint64_t bundle_airtime = session->text_airtime_ticks > session->control_airtime_ticks
                                  ? session->text_airtime_ticks
                                  : session->control_airtime_ticks;
    if (session->now < conn->hold_until && !session_transfer_queued(session) && !session->msg.rx_valid &&
        conn->lease_end >=
            session_add_ticks(conn->hold_until, session->control_airtime_ticks + bundle_airtime)) {
        return; /* first_moment, if a bundle still fits after it and no message is half received */
    }
    conn->hold_until = 0;
    /* Messages fit in what is left of the lease after the return. */
    if (conn->state == CYRINX_SESSION_CONNECTION_ACTIVE &&
        (transmit_bundle(session, left - session->control_airtime_ticks) ||
         session_transfer_transmit(session, left - session->control_airtime_ticks))) {
        return;
    }
    uint8_t flags = hand_back(session);
    transmit_turn(session, SESSION_WIRE_RETURN, flags, conn->turn_sequence);
}

/* The peer is being heard but not read yet. What we send now would wait for the
 * channel anyway, and could not answer what is just coming in: decide after it.
 * Nothing is planned meanwhile either, since a plan spends a round and a wire id.
 * Whether or not it is ever read, the timer looks again when it ends. */
void session_connection_sensed(cyrinx_session_engine_t *session, uint32_t airtime) {
    uint64_t until = speaks_up(session) && airtime > 0 ? session_add_ticks(session->now, airtime) : 0;
    session->sensed_until = until == 0 || until > session->sensed_until ? until : session->sensed_until;
}

void session_connection_pump(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    if (session->lifecycle != CYRINX_SESSION_LIFECYCLE_RUNNING || session->tx_token != 0 ||
        !session_connection_live(session) || overdue(session)) {
        return; /* past a deadline: the timer ends the connection, nothing more is sent */
    }
    if (conn->state == CYRINX_SESSION_CONNECTION_ESTABLISHING) {
        pump_establishing(session);
    } else if (session->sensed_until != 0) {
        return; /* listening: also at that very tick, until the timer has planned */
    } else if (conn->role == CYRINX_SESSION_ROLE_INITIATOR) {
        pump_initiator(session);
    } else if (conn->role == CYRINX_SESSION_ROLE_RESPONDER) {
        pump_responder(session);
    }
}

/* Jitter span before the next request: doubled after each unanswered one, up
 * to eight times, so two requesters whose requests collided (neither hears
 * anything) drift apart instead of colliding again. */
static uint64_t backoff(const cyrinx_session_engine_t *session) {
    uint32_t doublings = session->conn.attempts > 1 ? session->conn.attempts - 1 : 0;
    return session->establish_retry_ticks << (doublings < 3 ? doublings : 3);
}

void session_connection_tx_done(cyrinx_session_engine_t *session, int32_t status) {
    session_connection_t *conn = &session->conn;
    uint8_t message = conn->tx_message;
    conn->tx_message = 0;
    if (!session_connection_live(session)) {
        return;
    }
    if (message == SESSION_WIRE_ASSOC_REQUEST) {
        conn->last_request_done = session->now;
        if (conn->role == CYRINX_SESSION_ROLE_INITIATOR) {
            if (conn->answered == request_number(conn->attempts)) {
                return; /* this very request was accepted: nothing else is due */
            }
            /* Accepted while this request was on the air: its own acceptance
             * may still follow, so hold off until that would be over. */
            uint64_t hold = session_add_ticks(session->now, remote_window(session));
            conn->hold_until = hold > conn->hold_until ? hold : conn->hold_until;
            conn->next_poll_at =
                conn->next_poll_at > conn->hold_until ? conn->next_poll_at : conn->hold_until;
            return;
        }
        /* Each request can be answered until the first tick after its
         * decode, one transmission the responder may already have on the
         * air, the acceptance (each shorter than our longest lease for a
         * compatible responder) and its decode. A deferred retry never moves
         * this. */
        uint64_t window = 2u * (session->turn_latency_ticks + session->turn_lease_ticks) + 1u;
        if (conn->last_request && answer_window(session) < window) {
            window = answer_window(session); /* the target is taken (session_connection_peer_taken) */
        }
        conn->reply_by = session_add_ticks(session->now, window);
        conn->next_request_at =
            session_add_ticks(session_add_ticks(session->now, session->establish_retry_ticks),
                              session_jitter(session, backoff(session)));
        if (conn->last_request || conn->attempts >= session->establish_attempts ||
            session_add_ticks(conn->next_request_at,
                              session->control_airtime_ticks + session->turn_latency_ticks) >
                session_add_ticks(conn->asked_at, SESSION_ASSOCIATION_LIFETIME_TICKS)) {
            /* The last request (by count or by lifetime): no retry follows,
             * so only its reply window is armed, not an unused backoff, and
             * the attempt ends there unless the reply comes (#220). */
            conn->next_request_at = conn->reply_by;
            conn->last_request = true;
        }
    } else if (message == SESSION_WIRE_ASSOC_ACCEPT && conn->timing_refused) {
        set_state(session, CYRINX_SESSION_CONNECTION_FAILED, CYRINX_SESSION_REASON_TIMING_INCOMPATIBLE);
        session->result->disposition = CYRINX_SESSION_DISPOSITION_APPLIED;
        session_commit(session);
    } else if (message == SESSION_WIRE_ASSOC_ACCEPT) {
        if (status == CYRINX_STATUS_OK) {
            conn->accept_sent = true;
        } else if (conn->accepting != conn->answered &&
                   conn->state == CYRINX_SESSION_CONNECTION_ESTABLISHING) {
            /* This one stood for a newer request too, which still needs its
             * answer (dropped in turn if its own latest start has passed). */
            conn->accept_pending = true;
        }
    } else if (message == SESSION_WIRE_RETURN) {
        /* The initiator answers at once if it has anything to say; after
         * that the channel is anyone's until somebody speaks. */
        bool open = speaks_up(session) && status == CYRINX_STATUS_OK &&
                    (conn->returned_idle || conn->speak_ups > 0) && conn->speak_ups < MAX_SPEAK_UPS;
        uint64_t wait = conn->speak_ups > 0 || conn->asking ? session_answer_ticks(session)
                                                            : session->turn_latency_ticks / 2u;
        conn->floor_from = open ? floor_after(session, wait) : 0;
        if (conn->asking) {
            /* One that was not played, as on a busy channel, nobody can answer. */
            conn->questions += status == CYRINX_STATUS_OK ? 1u : 0u;
            conn->asking = false;
        }
        expect_answer(session);
    } else if (message == SESSION_WIRE_GRANT && conn->turn == CYRINX_SESSION_TURN_REMOTE) {
        /* The responder's lease began when it decoded the grant (by now +
         * latency) and its return ends inside the lease; the return is
         * decoded here by one more latency bound. Reclaiming earlier would
         * supersede a return still on its way. */
        conn->lent_at = session->now;
        conn->reclaim_by = session_add_ticks(
            session->now, session_add_ticks(conn->granted_lease, 2u * session->turn_latency_ticks + 1u));
        conn->reclaim_at = conn->reclaim_by;
        /* Until the peer is heard. One lent before the new device was heard says nothing about it. */
        conn->asking = status == CYRINX_STATUS_OK && conn->doubted_at != 0;
        if (speaks_up(session)) {
            /* A responder begins to answer as soon as it has read the grant, so
             * silence until then means that the grant or the answer was lost
             * (session_connection_sound). Twice in a row, or after bulk frames,
             * which take long to decode, wait until the answer would have been
             * read: a slow peer must not be talked over each time. */
            bool brief = conn->unanswered == 0 && !session->msg.turn_bulk;
            uint64_t silent =
                floor_after(session, brief ? session->turn_latency_ticks : session_answer_ticks(session));
            conn->reclaim_at = silent < conn->reclaim_by ? silent : conn->reclaim_by;
        }
    } else if (message == SESSION_WIRE_CLOSE) {
        if (status != CYRINX_STATUS_OK && conn->role == CYRINX_SESSION_ROLE_RESPONDER) {
            /* Not sent, for one because the lease ran out while the channel
             * was busy: the next grant carries it, if that comes in time. */
            conn->close_pending = true;
            return;
        }
        set_state(session, CYRINX_SESSION_CONNECTION_CLOSED, conn->reason);
        session->result->disposition = CYRINX_SESSION_DISPOSITION_APPLIED;
        session_commit(session);
    }
}

/* ---------------- Time ---------------- */

/* Whether a kept request can be looked at again. */
static bool request_due(const cyrinx_session_engine_t *session) {
    return session->kept_request.type != 0 && !end_unseen(session);
}

/* Answer a kept request, unless it is so old that its sender may be about to repeat it. */
static void answer_kept(cyrinx_session_engine_t *session) {
    session_assoc_t request = session->kept_request;
    session->kept_request.type = 0;
    if (session->now <= session_add_ticks(session->kept_at, session->turn_latency_ticks)) {
        receive_request(session, &request);
    } else {
        session->associations_ignored++;
    }
}

session_peer_t *session_connection_timer(cyrinx_session_engine_t *session) {
    session_connection_t *conn = &session->conn;
    if (!session_connection_live(session)) {
        if (request_due(session)) {
            answer_kept(session);
        }
        return NULL;
    }
    uint64_t now = session->now;
    if (conn->state == CYRINX_SESSION_CONNECTION_CLOSING && now >= conn->deadline) {
        set_state(session, CYRINX_SESSION_CONNECTION_CLOSED, conn->reason); /* the peer was not told */
        return NULL;
    }
    if (conn->state == CYRINX_SESSION_CONNECTION_ESTABLISHING) {
        if (overdue(session)) {
            set_state(session, CYRINX_SESSION_CONNECTION_FAILED, CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT);
        }
        return NULL;
    }
    if (now >= session_add_ticks(conn->last_heard, session->link_timeout_ticks)) {
        set_state(session, CYRINX_SESSION_CONNECTION_FAILED, CYRINX_SESSION_REASON_LINK_TIMEOUT);
        return NULL;
    }
    if (conn->role == CYRINX_SESSION_ROLE_INITIATOR && conn->turn == CYRINX_SESSION_TURN_REMOTE &&
        now >= conn->reclaim_at && now < conn->reclaim_by && session_transfer_grace(session)) {
        /* Not early when the peer has this turn for its receipt, after which the message is given up. */
        conn->reclaim_at = conn->reclaim_by;
    }
    if (conn->role == CYRINX_SESSION_ROLE_INITIATOR && conn->turn == CYRINX_SESSION_TURN_REMOTE &&
        now >= conn->reclaim_at) {
        /* Lease plus latency are over, so the responder is silent by its own
         * rule; or it never began to answer (session_connection_sound). */
        conn->turn = CYRINX_SESSION_TURN_LOCAL;
        conn->turn_began = UINT64_MAX;
        conn->reclaim_at = UINT64_MAX;
        conn->partial_from = conn->reclaim_by; /* no turn before it runs longer (lend_turn) */
        conn->next_poll_at = now;
        session->turns_reclaimed++;
        conn->questions += conn->asking ? 1u : 0u;
        conn->asking = false;
        if (++conn->unanswered >= MAX_UNANSWERED_TURNS) {
            set_state(session, CYRINX_SESSION_CONNECTION_FAILED, CYRINX_SESSION_REASON_LINK_TIMEOUT);
            return NULL;
        }
        /* The turn is ours for the moment, so no answer is under way: the time to act on a device heard
         * while the peer held it. */
        session_peer_t *restarted = turn_to_restarted(session);
        if (restarted != NULL) {
            return restarted;
        }
        /* Unanswered: the next grant lends the full lease. Where short leases
         * are used, only if the return was lost rather than the grant (the
         * peer was heard, and may have asked for more), or on the second
         * loss in a row. */
        if (session->text_max_bytes == 0 || conn->last_heard > conn->handed_at || conn->unanswered > 1u) {
            conn->peer_pending = true;
            conn->peer_short = false;
        }
        session_transfer_turn_unanswered(session);
        session_transfer_turn_started(session);
    }
    if (conn->role == CYRINX_SESSION_ROLE_RESPONDER && questions_spent(session)) {
        session_peer_t *restarted = turn_to_restarted(session);
        if (restarted != NULL) {
            return restarted;
        }
        conn->doubted_at = 0; /* the device is gone too, so nothing speaks for a restart any more */
        conn->questions = 0;
    }
    take_floor(session);
    return NULL;
}

static uint64_t earliest(uint64_t a, uint64_t b) {
    return a == 0 || (b != 0 && b < a) ? b : a;
}

uint64_t session_connection_deadline(const cyrinx_session_engine_t *session) {
    const session_connection_t *conn = &session->conn;
    if (session->lifecycle != CYRINX_SESSION_LIFECYCLE_RUNNING) {
        return 0;
    }
    if (!session_connection_live(session)) {
        return request_due(session) ? session->kept_at : 0;
    }
    bool idle = session->tx_token == 0;
    uint64_t deadline = 0;
    uint64_t act = 0; /* when this side may do something in its own turn */
    switch (conn->state) {
    case CYRINX_SESSION_CONNECTION_ESTABLISHING:
        if (conn->requesting && idle) {
            deadline = requests_spent(session) && conn->reply_by > conn->next_request_at
                           ? conn->reply_by
                           : conn->next_request_at;
        }
        if (conn->role == CYRINX_SESSION_ROLE_RESPONDER) {
            deadline = earliest(deadline, conn->deadline);
        }
        return deadline;
    case CYRINX_SESSION_CONNECTION_CLOSING:
        deadline = conn->deadline;
        break;
    default:
        break;
    }
    deadline = earliest(deadline, session_add_ticks(conn->last_heard, session->link_timeout_ticks));
    if (conn->role == CYRINX_SESSION_ROLE_INITIATOR) {
        if (conn->turn == CYRINX_SESSION_TURN_REMOTE && conn->reclaim_at != UINT64_MAX) {
            deadline = earliest(deadline, conn->reclaim_at);
        } else if (conn->turn == CYRINX_SESSION_TURN_LOCAL && idle) {
            uint64_t next = conn->close_pending ? conn->close_after : poll_at(session);
            uint64_t held = session_connection_held_until(conn);
            if (session->now < held && session_transfer_pending(session)) {
                next = held; /* a waiting message goes as soon as the hold-off ends */
            }
            act = next > held ? next : held;
            if (conn->reply_until != 0) {
                act = conn->reply_until > held ? conn->reply_until : held;
            }
        }
    } else if (conn->close_pending && conn->turn == CYRINX_SESSION_TURN_LOCAL && idle) {
        /* Responder: CLOSE waits inside the lease. A tick already due stays
         * armed: a stale callback at that tick transmits nothing. */
        act = conn->close_after;
    } else if (conn->turn == CYRINX_SESSION_TURN_LOCAL && idle && conn->hold_until != 0) {
        /* first_moment: a tick already due stays armed here too. */
        act = conn->hold_until;
    }
    if (conn->role == CYRINX_SESSION_ROLE_RESPONDER && conn->turn == CYRINX_SESSION_TURN_LOCAL && idle &&
        !conn->close_pending && conn->reply_until != 0) {
        act = conn->reply_until;
    }
    if (conn->turn == CYRINX_SESSION_TURN_LOCAL && idle && session->sensed_until != 0) {
        act = session->sensed_until; /* until then the pump does nothing, whatever is due or waiting */
    }
    deadline = earliest(deadline, act);
    if (conn->role == CYRINX_SESSION_ROLE_RESPONDER && conn->floor_from != 0 && idle &&
        !conn->close_pending && (session_transfer_pending(session) || conn->unread)) {
        deadline = earliest(deadline, conn->floor_from);
    }
    deadline = earliest(deadline, question_due(session));
    if (floor_open_to_close(session) && idle) {
        deadline =
            earliest(deadline, conn->floor_from > conn->close_after ? conn->floor_from : conn->close_after);
    }
    return deadline;
}

/* ---------------- Run end and observation ---------------- */

void session_connection_end(cyrinx_session_engine_t *session, uint32_t state, uint32_t reason) {
    if (session_connection_live(session)) {
        session->conn.tx_message = 0;
        if (state == CYRINX_SESSION_CONNECTION_CLOSED &&
            session->conn.state != CYRINX_SESSION_CONNECTION_CLOSING) {
            set_state(session, CYRINX_SESSION_CONNECTION_CLOSING, reason); /* contract section 5 */
        }
        set_state(session, state, reason);
    }
}

void session_connection_view(const cyrinx_session_engine_t *session, cyrinx_session_snapshot_t *out) {
    const session_connection_t *conn = &session->conn;
    if (conn->id == 0) {
        return;
    }
    cyrinx_session_connection_view_t *view = &out->connection;
    view->id = conn->id;
    view->peer_handle = conn->peer_handle;
    view->state = conn->state;
    view->reason = conn->reason;
    view->role = conn->role;
    view->turn = conn->turn;
    view->peer_wire_id = conn->peer_wire_id;
    view->tag = conn->association;
    view->turn_sequence = conn->turn_sequence;
    /* SecurityStatus stays the unsecured baseline: all zero (contract section 10). */
}
