/* Cyrinx 3.0 serialized session engine (C3-17). See cyrinx/cyrinx_session.h
 * and docs/SESSION_ENGINE.md. */
#include "cyrinx/cyrinx_session.h"

#include <stdlib.h>
#include <string.h>

#include "cyrinx/cyrinx_control.h"
#include "cyrinx_session_internal.h"
#include "cyrinx_session_wire.h"

/* Freeze the v3 layouts on every ABI (scripts/check-abi-layout.py compiles
 * these for the 32-bit Android targets too). Version-2 fields keep their
 * offsets; version 3 only appends. */
_Static_assert(sizeof(cyrinx_session_config_t) == CYRINX_SESSION_CONFIG_V3_SIZE, "session config v3 size");
_Static_assert(offsetof(cyrinx_session_config_t, event_queue_capacity) == 72, "session config v3 layout");
_Static_assert(offsetof(cyrinx_session_config_t, allocator) == 80, "session config v3 layout");
_Static_assert(offsetof(cyrinx_session_config_t, reserved1) == 88, "session config v3 layout");
_Static_assert(offsetof(cyrinx_session_config_t, turn_lease_ticks) == 96, "session config v3 layout");
_Static_assert(offsetof(cyrinx_session_config_t, establish_attempts) == 160, "session config v3 layout");
_Static_assert(offsetof(cyrinx_session_config_t, text_airtime_ticks) == 192, "session config v3 layout");
_Static_assert(sizeof(cyrinx_session_input_t) == CYRINX_SESSION_INPUT_V3_SIZE, "session input v3 size");
_Static_assert(offsetof(cyrinx_session_input_t, now) == 16, "session input v3 layout");
_Static_assert(offsetof(cyrinx_session_input_t, arg0) == 56, "session input v3 layout");
_Static_assert(offsetof(cyrinx_session_input_t, output) == 64, "session input v3 layout");
_Static_assert(offsetof(cyrinx_session_input_t, data) == 72, "session input v3 layout");
_Static_assert(offsetof(cyrinx_session_input_t, data_len) == 80, "session input v3 layout");
_Static_assert(offsetof(cyrinx_session_input_t, reserved0) == 88, "session input v3 layout");
_Static_assert(offsetof(cyrinx_session_input_t, aux) == 96, "session input v3 layout");
_Static_assert(offsetof(cyrinx_session_input_t, aux_len) == 104, "session input v3 layout");
_Static_assert(sizeof(cyrinx_session_effect_t) == 120, "session effect v3 size");
_Static_assert(offsetof(cyrinx_session_effect_t, control) == 40, "session effect v3 layout");
_Static_assert(offsetof(cyrinx_session_effect_t, profile_id) == 104, "session effect v3 layout");
_Static_assert(sizeof(cyrinx_session_step_result_t) == CYRINX_SESSION_STEP_RESULT_V3_SIZE,
               "session step result v3 size");
_Static_assert(offsetof(cyrinx_session_step_result_t, effects) == 64, "session step result v3 layout");
_Static_assert(sizeof(cyrinx_session_change_t) == 32, "session change v3 size");
_Static_assert(sizeof(cyrinx_session_event_t) == CYRINX_SESSION_EVENT_V2_SIZE, "session event v3 size");
_Static_assert(offsetof(cyrinx_session_event_t, changes) == 40, "session event v3 layout");
_Static_assert(sizeof(cyrinx_session_run_record_t) == 32, "session run record v3 size");
_Static_assert(offsetof(cyrinx_session_snapshot_t, run_records) == 120, "session snapshot v3 layout");
_Static_assert(offsetof(cyrinx_session_snapshot_t, active_run_record) == 248, "session snapshot v3 layout");
_Static_assert(sizeof(cyrinx_session_peer_view_t) == 40, "session peer view v3 size");
_Static_assert(offsetof(cyrinx_session_snapshot_t, peers) == 336, "session snapshot v3 layout");
_Static_assert(sizeof(cyrinx_session_connection_view_t) == 64, "session connection view v3 size");
_Static_assert(offsetof(cyrinx_session_snapshot_t, connection) == 656, "session snapshot v3 layout");
_Static_assert(offsetof(cyrinx_session_snapshot_t, associations_ignored) == 728,
               "session snapshot v3 layout");
_Static_assert(sizeof(cyrinx_session_transfer_view_t) == 64, "session transfer view v3 size");
_Static_assert(offsetof(cyrinx_session_snapshot_t, transfers) == 792, "session snapshot v3 layout");
_Static_assert(sizeof(cyrinx_session_snapshot_t) == CYRINX_SESSION_SNAPSHOT_V3_SIZE,
               "session snapshot v3 size");

#define DEFAULT_STARTUP_TIMEOUT_TICKS 5000u
#define DEFAULT_CURSOR_LEASE_TICKS 60000u
#define DEFAULT_EVENT_QUEUE_CAPACITY 32u
#define DEFAULT_BEACON_INTERVAL_TICKS 6000u
#define DEFAULT_BEACON_JITTER_TICKS 6000u
#define DEFAULT_PEER_EXPIRY_TICKS 45000u
#define DEFAULT_LBT_GUARD_TICKS 300u
#define DEFAULT_TURN_LEASE_TICKS 24576u /* 96 units: an announcement, four frames and a return (24400) */
#define DEFAULT_TURN_LATENCY_TICKS 2000u
#define DEFAULT_IDLE_POLL_TICKS 8000u
#define DEFAULT_LINK_TIMEOUT_TICKS 90000u
#define DEFAULT_ESTABLISH_RETRY_TICKS 3000u
#define DEFAULT_CONTROL_AIRTIME_TICKS 3200u /* the 64-byte class at the shortest geometry: 3.17 s */
#define DEFAULT_BULK_AIRTIME_TICKS 4500u    /* a desk-profile frame is about 4 s */
#define DEFAULT_REASSEMBLY_TIMEOUT_TICKS 60000u
#define DEFAULT_ESTABLISH_ATTEMPTS 8u
#define DEFAULT_MAX_MESSAGE_BYTES 16384u
#define DEFAULT_OUTBOUND_CAPACITY 4u
#define DEFAULT_MAILBOX_CAPACITY 4u
#define DEFAULT_FRAMES_PER_TURN 4u
#define DEFAULT_MAX_ROUNDS 16u
#define MAX_TURN_LEASE_TICKS (255u * 256u)

/* Two other endpoints are taken to be connected for this long after a grant
 * or a return of theirs: the longest idle poll, and the time to miss none. */
#define OTHERS_TICKS (CYRINX_SESSION_MAX_IDLE_POLL_TICKS + 5000u)
#define OTHERS_BEACON_FACTOR 4u

/* Admission and churn limits against a flood of unauthenticated beacons
 * (docs/SESSION_ENGINE.md, "What an unauthenticated peer can still do"). */
#define PEER_ADMISSIONS_PER_INTERVAL (CYRINX_SESSION_MAX_PEERS / 2u)
#define COLLISIONS_BEFORE_RENEWAL 2u
#define MAX_LBT_DEFERRALS 3u

/* ---------------- Small helpers ---------------- */

static bool cursor_expired(const cyrinx_session_engine_t *session, uint64_t now);
static bool cursor_lagging(const cyrinx_session_engine_t *session);
static void prune_runs(cyrinx_session_engine_t *session);
static cyrinx_abi_status_t discard_stale(cyrinx_session_engine_t *session);

static void *default_allocate(void *context, size_t size) {
    (void)context;
    return malloc(size);
}

static void default_release(void *context, void *pointer) {
    (void)context;
    free(pointer);
}

uint64_t session_issue_token(cyrinx_session_engine_t *session) {
    return ++session->next_token;
}

void session_begin_tx(cyrinx_session_engine_t *session) {
    session->tx_token = session_issue_token(session);
    session->heard_in_tx = 0;
}

uint64_t session_add_ticks(uint64_t now, uint64_t ticks) {
    uint64_t sum = now + ticks;
    return sum < now ? UINT64_MAX : sum;
}

static bool after(uint64_t epoch_a, uint64_t generation_a, uint64_t epoch_b, uint64_t generation_b) {
    return epoch_a > epoch_b || (epoch_a == epoch_b && generation_a > generation_b);
}

cyrinx_session_effect_t *session_emit(cyrinx_session_engine_t *session, uint32_t kind, uint32_t flags,
                                      uint64_t token, uint64_t deadline) {
    cyrinx_session_step_result_t *result = session->result;
    /* The per-step ceiling is a design bound that the handlers never exceed.
     * Should one be reached, nothing is dropped silently and the library
     * never aborts: the step fails the run with INTERNAL_LIMIT instead
     * (output_fault), and the caller writes into a scratch effect. */
    if (result->effect_count >= session->max_effects) {
        session->output_overflow = true;
        memset(&session->scratch_effect, 0, sizeof(session->scratch_effect));
        return &session->scratch_effect;
    }
    cyrinx_session_effect_t *effect = &result->effects[result->effect_count++];
    effect->kind = kind;
    effect->flags = flags;
    effect->epoch = session->epoch;
    effect->token = token;
    effect->deadline = deadline;
    return effect;
}

void session_add_change(cyrinx_session_engine_t *session, uint32_t kind, uint32_t state, uint32_t reason,
                        uint32_t detail, uint64_t handle, uint64_t value) {
    cyrinx_session_event_t *pending = &session->pending;
    if (pending->change_count >= session->max_changes) {
        session->output_overflow = true; /* bounded by design; see session_emit */
        return;
    }
    cyrinx_session_change_t *change = &pending->changes[pending->change_count++];
    change->kind = kind;
    change->state = state;
    change->reason = reason;
    change->detail = detail;
    change->handle = handle;
    change->value = value;
}

static void retain_for_cursor(cyrinx_session_engine_t *session) {
    if (session->cursor_id == 0) {
        return;
    }
    if (session->queue_count == 0 && !session->cursor_overflow) {
        /* The cursor now lags behind a commit: its lease starts running. */
        session->cursor_lease_deadline = session_add_ticks(session->now, session->cursor_lease_ticks);
    }
    if (session->cursor_overflow || session->queue_count == session->event_queue_capacity) {
        /* Sticky overflow: nothing more is retained until a successful rebase,
         * so the cursor can never apply a commit across a gap. */
        session->cursor_overflow = true;
        session->events_dropped++;
        return;
    }
    uint32_t slot = (session->queue_head + session->queue_count) % session->event_queue_capacity;
    session->queue[slot] = session->pending;
    session->queue_count++;
    session->cursor_queued_epoch = session->pending.epoch;
    session->cursor_queued_generation = session->pending.generation;
}

/* Publish the pending changes as one commit with the next generation. */
void session_commit(cyrinx_session_engine_t *session) {
    cyrinx_session_event_t *pending = &session->pending;
    if (pending->change_count == 0) {
        return;
    }
    if (session->output_overflow) {
        /* A change of this commit was not recorded: publishing the rest
         * would show an observer a state that never existed. The step
         * fails the run instead (output_fault), and the live cursor must
         * rebase to learn the state it could not be told (#257 review). */
        pending->change_count = 0;
        if (session->cursor_id != 0) {
            session->cursor_overflow = true;
            session->events_dropped++;
        }
        return;
    }
    if (session->probing && session->lifecycle != CYRINX_SESSION_LIFECYCLE_STOPPED) {
        /* An ordinary commit at the shutdown reserve: the step restores the
         * state and runs the exhaustion sequence instead. */
        session->would_exhaust = true;
        pending->change_count = 0;
        return;
    }
    session->generation++;
    pending->struct_size = CYRINX_SESSION_EVENT_V2_SIZE;
    pending->abi_version = CYRINX_SESSION_ABI_VERSION;
    pending->epoch = session->epoch;
    pending->generation = session->generation;
    pending->tick = session->now;
    pending->reserved0 = 0;
    retain_for_cursor(session);

    cyrinx_session_step_result_t *result = session->result;
    if (result->commit_count == 0) {
        result->first_generation = session->generation;
    }
    result->last_generation = session->generation;
    result->commit_count++;
    pending->change_count = 0;
}

/* `status` is the host-reported status behind the reason (an open or close
 * failure), CYRINX_STATUS_OK otherwise. Leaving starting records the run's
 * startup outcome. */
static void set_lifecycle(cyrinx_session_engine_t *session, uint32_t lifecycle, uint32_t reason,
                          int32_t status) {
    if (lifecycle == CYRINX_SESSION_LIFECYCLE_STARTING) {
        memset(&session->current_run, 0, sizeof(session->current_run));
        session->current_run.epoch = session->epoch;
    } else if (session->lifecycle == CYRINX_SESSION_LIFECYCLE_STARTING) {
        session->current_run.start_reason =
            lifecycle == CYRINX_SESSION_LIFECYCLE_RUNNING ? CYRINX_SESSION_REASON_NONE : reason;
        session->current_run.start_status = status;
    }
    session->lifecycle = lifecycle;
    session->lifecycle_reason = reason;
    session->lifecycle_status = status;
    session_add_change(session, CYRINX_SESSION_CHANGE_LIFECYCLE, lifecycle, reason, 0, session->epoch,
                       (uint64_t)(uint32_t)status);
}

static uint64_t generation_ceiling(const cyrinx_session_engine_t *session) {
    return session->generation_limit == 0 ? UINT64_MAX : session->generation_limit;
}

static void write_snapshot(const cyrinx_session_engine_t *session, cyrinx_session_snapshot_t *out) {
    uint32_t struct_size = out->struct_size;
    memset(out, 0, CYRINX_SESSION_SNAPSHOT_V3_SIZE);
    out->struct_size = struct_size;
    out->abi_version = CYRINX_SESSION_ABI_VERSION;
    out->epoch = session->epoch;
    out->generation = session->generation;
    out->lifecycle = session->lifecycle;
    out->lifecycle_reason = session->lifecycle_reason;
    out->has_active_run = session->active_run ? 1u : 0u;
    out->event_queue_capacity = session->event_queue_capacity;
    out->stale_results = session->stale_results;
    out->events_dropped = session->events_dropped;
    out->observation_lost = session->observation_lost;
    out->cursor_id = session->cursor_id;
    out->cursor_ack_epoch = session->cursor_id ? session->cursor_ack_epoch : 0;
    out->cursor_ack_generation = session->cursor_id ? session->cursor_ack_generation : 0;
    out->cursor_overflow = session->cursor_overflow ? 1u : 0u;
    out->lifecycle_status = session->lifecycle_status;
    out->run_record_count = session->run_count;
    memcpy(out->run_records, session->runs, sizeof(session->runs[0]) * session->run_count);
    if (session->active_run) {
        out->active_run_record = session->current_run; /* how the live run started, so far */
    }
    out->local_wire_id = session->local_wire_id;
    out->local_nonce = session->local_nonce;
    out->control_rejected = session->control_rejected;
    out->identity_collisions = session->identity_collisions;
    out->peers_ignored = session->peers_ignored;
    out->peers_evicted = session->peers_evicted;
    out->identity_suppressed = session->identity_suppressed;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_PEERS; i++) {
        const session_peer_t *peer = &session->peers[i];
        if (!peer->used) {
            continue;
        }
        cyrinx_session_peer_view_t *view = &out->peers[out->peer_count++];
        view->handle = peer->handle;
        view->wire_id = peer->wire_id;
        view->nonce = peer->nonce;
        view->caps_hash = peer->caps_hash;
        view->version_min = peer->version_min;
        view->version_max = peer->version_max;
        view->security = peer->security;
        view->flags = peer->flags;
        view->observed_at = peer->observed_at;
        view->observed_generation = peer->observed_generation;
    }
    out->associations_ignored = session->associations_ignored;
    out->retired_table_full = session->retired_table_full;
    out->turns_reclaimed = session->turns_reclaimed;
    out->turn_rejected = session->turn_rejected;
    session_connection_view(session, out);
    session_transfer_view(session, out);
}

uint32_t session_peer_count(const cyrinx_session_engine_t *session) {
    uint32_t count = 0;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_PEERS; i++) {
        count += session->peers[i].used ? 1u : 0u;
    }
    return count;
}

session_peer_t *session_find_peer(cyrinx_session_engine_t *session, uint32_t wire_id) {
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_PEERS; i++) {
        if (session->peers[i].used && session->peers[i].wire_id == wire_id) {
            return &session->peers[i];
        }
    }
    return NULL;
}

/* ---------------- Discovery (C3-18) ---------------- */

/* SplitMix64: the engine's only source of randomness, seeded by the caller. */
uint64_t session_next_random(cyrinx_session_engine_t *session) {
    uint64_t z = (session->random_state += 0x9E3779B97F4A7C15ull);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    return z ^ (z >> 31);
}

uint64_t session_jitter(cyrinx_session_engine_t *session, uint64_t span) {
    return span == 0 ? 0 : session_next_random(session) % (span + 1);
}

/* A fresh ephemeral wire id (never 0) and role nonce. The identity it
 * replaces is kept so that its delayed echoes are still recognized. */
static void generate_identity(cyrinx_session_engine_t *session) {
    session->previous_wire_id = session->local_wire_id;
    session->previous_nonce = session->local_nonce;
    uint64_t draw = session_next_random(session);
    session->local_wire_id = (uint32_t)draw != 0 ? (uint32_t)draw : 1u;
    session->local_nonce = (uint16_t)(draw >> 32);
    session_add_change(session, CYRINX_SESSION_CHANGE_LOCAL_IDENTITY, 0, CYRINX_SESSION_REASON_NONE,
                       session->local_nonce, 0, session->local_wire_id);
}

/* The tick a device that is not in the table was first heard: earlier than now when it left the table lately.
 */
static uint64_t first_heard(const cyrinx_session_engine_t *session, uint32_t wire_id) {
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_PEERS; i++) {
        if (session->lost_peers[i].wire_id == wire_id) {
            return session->lost_peers[i].first_heard;
        }
    }
    return session->now;
}

static void lose_peer(cyrinx_session_engine_t *session, session_peer_t *peer, uint32_t reason) {
    /* The newest goes first; the last falls off, or the place this device had closes up. */
    uint32_t last = 0;
    while (last + 1u < CYRINX_SESSION_MAX_PEERS && session->lost_peers[last].wire_id != peer->wire_id) {
        last++;
    }
    memmove(&session->lost_peers[1], &session->lost_peers[0], last * sizeof(session->lost_peers[0]));
    session->lost_peers[0].wire_id = peer->wire_id;
    session->lost_peers[0].first_heard = peer->first_heard;
    session_add_change(session, CYRINX_SESSION_CHANGE_PEER_LOST, 0, reason, 0, peer->handle, peer->wire_id);
    peer->used = false;
}

static void lose_all_peers(cyrinx_session_engine_t *session, uint32_t reason) {
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_PEERS; i++) {
        if (session->peers[i].used) {
            lose_peer(session, &session->peers[i], reason);
        }
    }
}

/* The capability hash covers what this version advertises: its wire-version
 * range and security mechanism (always 0 in 3.0). */
static uint16_t local_caps_hash(void) {
    uint8_t fragment[2] = {(uint8_t)((SESSION_WIRE_VERSION << 4) | SESSION_WIRE_VERSION), 0};
    return session_crc16(fragment, sizeof(fragment));
}

static void expire_peers(cyrinx_session_engine_t *session) {
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_PEERS; i++) {
        session_peer_t *peer = &session->peers[i];
        if (peer->used && session->now >= session_add_ticks(peer->last_heard, session->peer_expiry_ticks)) {
            lose_peer(session, peer, CYRINX_SESSION_REASON_PEER_EXPIRED);
        }
    }
}

/* Publish the whole observation in the change, so a cursor can replay it. */
static void publish_peer(cyrinx_session_engine_t *session, session_peer_t *peer, uint32_t kind,
                         uint64_t bits) {
    peer->report_due = false;
    peer->observed_at = session->now;
    peer->observed_generation = session->generation + 1; /* the commit being built */
    uint32_t detail =
        (uint32_t)peer->flags | ((uint32_t)peer->security << 8) | ((uint32_t)peer->caps_hash << 16);
    uint64_t value = (uint64_t)peer->wire_id | ((uint64_t)peer->nonce << 32) | (bits << 48);
    session_add_change(session, kind, (uint32_t)((peer->version_min << 4) | peer->version_max),
                       CYRINX_SESSION_REASON_NONE, detail, peer->handle, value);
}

/* A slot for a newcomer: a free one, else the peer silent longest (one heard
 * only once first), which is evicted. Ties go to the lowest slot. */
static session_peer_t *slot_for_newcomer(cyrinx_session_engine_t *session) {
    session_peer_t *victim = NULL;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_PEERS; i++) {
        session_peer_t *peer = &session->peers[i];
        if (!peer->used) {
            return peer;
        }
        bool once = peer->beacons <= 1;
        bool victim_once = victim != NULL && victim->beacons <= 1;
        if (victim == NULL || (once && !victim_once) ||
            (once == victim_once && peer->last_heard < victim->last_heard)) {
            victim = peer;
        }
    }
    session->peers_evicted++;
    lose_peer(session, victim, CYRINX_SESSION_REASON_PEER_EVICTED);
    return victim;
}

session_peer_t *session_admit_peer(cyrinx_session_engine_t *session, const session_beacon_t *beacon) {
    /* Admission is rate-limited so a flood of invented ids cannot hold every
     * slot or keep evicting real peers. */
    if (session->now >= session->admission_window_end) {
        session->admissions = 0;
        session->admission_window_end = session_add_ticks(session->now, session->beacon_interval_ticks);
    }
    if (session->admissions >= PEER_ADMISSIONS_PER_INTERVAL) {
        session->peers_ignored++;
        return NULL;
    }
    session->admissions++;
    uint64_t heard_first = first_heard(session, beacon->sender); /* asked before the eviction is noted */
    session_peer_t *peer = slot_for_newcomer(session);
    memset(peer, 0, sizeof(*peer));
    peer->used = true;
    peer->handle = ++session->next_peer_handle;
    peer->wire_id = beacon->sender;
    peer->nonce = beacon->nonce;
    peer->caps_hash = beacon->caps_hash;
    peer->version_min = beacon->version_min;
    peer->version_max = beacon->version_max;
    peer->security =
        (uint8_t)((beacon->flags & SESSION_BEACON_SECURITY_MASK) >> SESSION_BEACON_SECURITY_SHIFT);
    peer->flags = beacon->flags;
    peer->beacons = 1;
    peer->first_heard = heard_first;
    peer->last_heard = session->now;
    publish_peer(session, peer, CYRINX_SESSION_CHANGE_PEER_FOUND, 0);
    return peer;
}

static void refresh_peer(cyrinx_session_engine_t *session, session_peer_t *peer,
                         const session_beacon_t *beacon, uint8_t security) {
    peer->last_heard = session->now;
    peer->beacons += peer->beacons < UINT32_MAX ? 1u : 0u;
    uint64_t bits = security != peer->security ? CYRINX_SESSION_PEER_SECURITY_CHANGED : 0u;
    bool changed = bits != 0 || peer->nonce != beacon->nonce || peer->caps_hash != beacon->caps_hash ||
                   peer->version_min != beacon->version_min || peer->version_max != beacon->version_max ||
                   peer->flags != beacon->flags;
    if (!changed) {
        /* Liveness only: refreshed silently, published at most once per half
         * expiry so a beacon flood cannot crowd slower observers' queues, and
         * once after a failed connection, so the host learns who is there. */
        if (!peer->report_due &&
            session->now < session_add_ticks(peer->observed_at, (session->peer_expiry_ticks + 1) / 2)) {
            return;
        }
        bits = CYRINX_SESSION_PEER_LIVENESS;
    }
    peer->nonce = beacon->nonce;
    peer->caps_hash = beacon->caps_hash;
    peer->version_min = beacon->version_min;
    peer->version_max = beacon->version_max;
    peer->security = security;
    peer->flags = beacon->flags;
    publish_peer(session, peer, CYRINX_SESSION_CHANGE_PEER_UPDATED, bits);
}

static void observe_beacon(cyrinx_session_engine_t *session, const session_beacon_t *beacon) {
    session_peer_t *peer = NULL;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_PEERS && peer == NULL; i++) {
        if (session->peers[i].used && session->peers[i].wire_id == beacon->sender) {
            peer = &session->peers[i];
        }
    }
    uint8_t security =
        (uint8_t)((beacon->flags & SESSION_BEACON_SECURITY_MASK) >> SESSION_BEACON_SECURITY_SHIFT);
    if (peer == NULL) {
        peer = session_admit_peer(session, beacon);
    } else {
        refresh_peer(session, peer, beacon, security);
    }
    /* After the observation's own change. A connection can outlive its
     * peer's observation and discovery may refuse to admit it again, so the
     * offer is checked against the connection whatever discovery did. */
    session_connection_offer(session, beacon->sender, security, beacon->version_min, beacon->version_max);
    if (peer != NULL && session_connection_other_heard(session, peer)) {
        publish_peer(session, peer, CYRINX_SESSION_CHANGE_PEER_UPDATED, CYRINX_SESSION_PEER_LIVENESS);
    }
}

/* Our wire id with another nonce: two endpoints drew the same id, or someone
 * is replaying it. Renew only after repeated reports within a window, and at
 * most once per beacon interval, so a sender cannot keep churning it. */
static void handle_collision(cyrinx_session_engine_t *session) {
    session->identity_collisions++;
    if (session->now >= session->collision_window_end) {
        session->collision_count = 0;
        /* Evidence lasts as long as a peer observation: a genuine same-id
         * peer's beacons can be a full transmit cycle apart. */
        session->collision_window_end = session_add_ticks(session->now, session->peer_expiry_ticks);
    }
    session->collision_count++;
    bool recent =
        session->identity_renewed_at != 0 &&
        session->now < session_add_ticks(session->identity_renewed_at, session->beacon_interval_ticks);
    /* A connection is addressed by our wire id: it is not renewed while one
     * is in progress. */
    if (session->collision_count < COLLISIONS_BEFORE_RENEWAL || recent || session_connection_live(session)) {
        session->identity_suppressed++;
        return;
    }
    session->collision_count = 0;
    session->collision_window_end = 0; /* the new identity starts its own window */
    session->identity_renewed_at = session->now != 0 ? session->now : 1;
    generate_identity(session);
}

static bool is_own_identity(const cyrinx_session_engine_t *session, uint32_t wire_id, uint16_t nonce) {
    if ((wire_id == session->local_wire_id && nonce == session->local_nonce) ||
        (wire_id == session->previous_wire_id && nonce == session->previous_nonce)) {
        return true;
    }
    for (uint32_t i = 0; i < 2; i++) {
        if (session->sent_wire_id[i] != 0 && wire_id == session->sent_wire_id[i] &&
            nonce == session->sent_nonce[i]) {
            return true;
        }
    }
    return false;
}

/* The connection's timeouts. A peer that ended it is reported again, so the host can turn to it. */
static void run_connection_timer(cyrinx_session_engine_t *session) {
    session_peer_t *peer = session_connection_timer(session);
    if (peer != NULL) {
        publish_peer(session, peer, CYRINX_SESSION_CHANGE_PEER_UPDATED, CYRINX_SESSION_PEER_LIVENESS);
    }
}

/* A frame the bearer decoded shows the channel was in use, ours or not.
 * Overdue timeouts apply before the frame is looked at. */
static void channel_heard(cyrinx_session_engine_t *session, uint32_t airtime) {
    session->result->disposition = CYRINX_SESSION_DISPOSITION_NO_CHANGE;
    uint64_t busy = airtime > session->lbt_guard_ticks ? airtime : session->lbt_guard_ticks;
    uint64_t until = session_add_ticks(
        session->now, busy < CYRINX_SESSION_MAX_DURATION_TICKS ? busy : CYRINX_SESSION_MAX_DURATION_TICKS);
    session->busy_until = until > session->busy_until ? until : session->busy_until;
    if (session->tx_token != 0 && until > session->heard_in_tx) {
        session->heard_in_tx = until;
    }
    session->greeted_by = 0;
    session_connection_sound(session);
    expire_peers(session);            /* an overdue peer is lost before it can be refreshed */
    run_connection_timer(session);    /* so is an overdue connection */
    session_transfer_expire(session); /* and an overdue reassembly; completion waits for the timer */
}

/* What session_frame_unread said of the frame reported by this input. */
static void take_unread(cyrinx_session_engine_t *session) {
    if (!session->unread) {
        return;
    }
    session->unread = false;
    if (session->conn.expect_until != 0) {
        session_connection_frame_read(session, true);
    } else {
        session_connection_unread(session);
    }
}

/* The next beacon is due a full randomized interval after the last. While two
 * others talk, OTHERS_BEACON_FACTOR of them, or a third of the peer expiry if
 * that is sooner: neither can answer, and every beacon may cover a message. */
static uint64_t beacon_after(cyrinx_session_engine_t *session, uint64_t last) {
    uint64_t wait = session_add_ticks(session->beacon_interval_ticks,
                                      session_jitter(session, session->beacon_jitter_ticks));
    if (session->now < session->others_until) {
        uint64_t most = session->peer_expiry_ticks / 3u;
        uint64_t longer = wait * OTHERS_BEACON_FACTOR < most ? wait * OTHERS_BEACON_FACTOR : most;
        wait = longer > wait ? longer : wait;
    }
    return session_add_ticks(last, wait);
}

/* A turn message between two others. They are connected once each was heard to
 * send the other one: a device that restarted under a new wire id also hears its
 * old peer offer turns to the old one, and must go on trying to reach it. */
static void overhear(cyrinx_session_engine_t *session, const uint8_t *data, size_t length, uint32_t airtime) {
    session_turn_t turn;
    if (!session_turn_decode(data, length, (uint16_t)session->service_id, &turn) ||
        turn.sender == session->local_wire_id || turn.target == session->local_wire_id) {
        return;
    }
    session_connection_stranger(session, turn.sender, airtime);
    if (turn.type == SESSION_WIRE_CLOSE) {
        if ((turn.sender == session->others_sender && turn.target == session->others_target) ||
            (turn.sender == session->others_target && turn.target == session->others_sender)) {
            session->others_until = 0;
            session->others_target = 0;
        }
        return;
    }
    bool answer = turn.sender == session->others_target && turn.target == session->others_sender &&
                  session->now < session_add_ticks(session->others_heard, OTHERS_TICKS);
    session->others_sender = turn.sender;
    session->others_target = turn.target;
    session->others_heard = session->now;
    if (!answer) {
        return;
    }
    session_connection_peer_taken(session, turn.sender);
    bool news = session->now >= session->others_until;
    session->others_until = session_add_ticks(session->now, OTHERS_TICKS);
    if (news && session->beaconed_at != 0) {
        uint64_t next = beacon_after(session, session->beaconed_at);
        session->next_beacon_at = next > session->next_beacon_at ? next : session->next_beacon_at;
    }
}

/* A message for the connection or its transfers, alone or in a bundle. */
static bool receive_message(cyrinx_session_engine_t *session, const uint8_t *data, size_t length,
                            uint32_t airtime) {
    overhear(session, data, length, airtime);
    return session_connection_receive(session, data, length) ||
           session_transfer_receive_control(session, data, length);
}

static bool receive_messages(cyrinx_session_engine_t *session, const uint8_t *data, size_t length,
                             uint32_t airtime) {
    session_part_t parts[SESSION_BUNDLE_PARTS];
    uint32_t count = session_bundle_decode(data, length, parts);
    if (count == 0) {
        return receive_message(session, data, length, airtime);
    }
    /* In order, as if each had come alone: the turn changes last. */
    for (uint32_t i = 0; i < count; i++) {
        if (!receive_message(session, parts[i].data, parts[i].length, airtime)) {
            return false;
        }
    }
    return true;
}

static cyrinx_abi_status_t handle_control_received(cyrinx_session_engine_t *session,
                                                   const cyrinx_session_input_t *input) {
    if ((input->data == NULL && input->data_len != 0) || input->data_len > CYRINX_SESSION_TEXT_MAX) {
        return session_reject(session, CYRINX_STATUS_ERR_INVALID_ARGUMENT, CYRINX_SESSION_REASON_NONE);
    }
    if (input->epoch != session->epoch || session->lifecycle != CYRINX_SESSION_LIFECYCLE_RUNNING) {
        return discard_stale(session); /* heard by another run's bearer, or discovery is off */
    }
    /* Sound it cannot read yet: noted first, since a turn taken back in channel_heard
     * plans at once. Or the frame that sound turned out to be. */
    bool listened = session->sensed_until != 0;
    bool unread = input->data_len == 0 && input->arg0 != 0;
    if (unread) {
        session_connection_sensed(session, input->arg0);
    }
    channel_heard(session, input->arg0);
    if (!unread) {
        session_connection_sensed(session, 0);
    }
    session_beacon_t beacon;
    if (input->data_len == 0) {
        /* an empty frame: channel activity only */
    } else if (!session_beacon_decode((const uint8_t *)input->data, (size_t)input->data_len, &beacon)) {
        if (!receive_messages(session, (const uint8_t *)input->data, (size_t)input->data_len, input->arg0)) {
            session->control_rejected++;
        }
    } else if (beacon.service != (uint16_t)session->service_id) {
        /* another service's beacon */
    } else if (is_own_identity(session, beacon.sender, beacon.nonce)) {
        /* our own beacon heard back: the current identity, the one before the
         * last renewal, or one we recently asked the host to send */
    } else if (beacon.sender == session->local_wire_id) {
        handle_collision(session);
    } else {
        session_connection_stranger(session, beacon.sender, input->arg0);
        observe_beacon(session, &beacon);
        session->greeted_by = (beacon.flags & SESSION_BEACON_FLAG_SEEKING) != 0 ? beacon.sender : 0;
        session->greeting_crossed = session->now < session->sought_until;
    }
    take_unread(session);
    if (listened) {
        session_transfer_replan(session);
    }
    if (session->pending.change_count > 0) {
        session->result->disposition = CYRINX_SESSION_DISPOSITION_APPLIED;
        session_commit(session);
    }
    return CYRINX_STATUS_OK;
}

/* BULK_RECEIVED (C3-19): every host-supplied length is bounded before any
 * byte is read. */
static cyrinx_abi_status_t handle_bulk_received(cyrinx_session_engine_t *session,
                                                const cyrinx_session_input_t *input) {
    uint64_t blocks = input->aux_len;
    uint64_t block_bytes = input->arg1;
    if (blocks == 0 || blocks > CYRINX_SESSION_MAX_BLOCKS || input->aux == NULL || input->data == NULL ||
        block_bytes < SESSION_MIN_BLOCK_BYTES || block_bytes > SESSION_MAX_BLOCK_BYTES ||
        input->data_len != blocks * block_bytes) {
        return session_reject(session, CYRINX_STATUS_ERR_INVALID_ARGUMENT, CYRINX_SESSION_REASON_NONE);
    }
    if (input->epoch != session->epoch || session->lifecycle != CYRINX_SESSION_LIFECYCLE_RUNNING) {
        return discard_stale(session); /* heard by another run's bearer */
    }
    channel_heard(session, input->arg0);
    bool listened = session->sensed_until != 0;
    session_connection_sensed(session, 0);
    const uint8_t *data = (const uint8_t *)input->data;
    const uint8_t *valid = (const uint8_t *)input->aux;
    session_part_t tail[SESSION_TAIL_PARTS];
    uint32_t parts = 0;
    for (uint32_t i = 0; i < blocks && parts == 0; i++) {
        parts = valid[i] != 0 ? session_tail_decode(data + i * block_bytes, (uint32_t)block_bytes, tail) : 0;
    }
    /* As if each had come alone: the announcement before the message, the change of turn after it. */
    const bool announced = parts != 0 && (tail[0].data[0] & 0x0Fu) == SESSION_WIRE_ANNOUNCE;
    if (announced && !receive_message(session, tail[0].data, tail[0].length, input->arg0)) {
        session->control_rejected++;
    }
    session_transfer_receive_bulk(session, data, valid, (uint32_t)blocks, (uint32_t)block_bytes,
                                  (uint32_t)input->value);
    if (parts > (announced ? 1u : 0u) &&
        !receive_message(session, tail[parts - 1u].data, tail[parts - 1u].length, input->arg0)) {
        session->control_rejected++;
    }
    take_unread(session);
    if (listened) {
        session_transfer_replan(session);
    }
    if (session->pending.change_count > 0) {
        session->result->disposition = CYRINX_SESSION_DISPOSITION_APPLIED;
        session_commit(session);
    }
    return CYRINX_STATUS_OK;
}

static cyrinx_abi_status_t handle_tx_done(cyrinx_session_engine_t *session,
                                          const cyrinx_session_input_t *input) {
    if (input->token == 0 || input->token != session->tx_token || input->epoch != session->epoch) {
        return discard_stale(session);
    }
    session->tx_token = 0;
    if (session->tx_kind == SESSION_TX_TRANSFER || session->tx_kind == SESSION_TX_BUNDLE) {
        bool both = session->tx_kind == SESSION_TX_BUNDLE;
        session->tx_kind = SESSION_TX_NONE;
        session->result->disposition = CYRINX_SESSION_DISPOSITION_NO_CHANGE;
        session_transfer_tx_done(session, input->status);
        if (both) {
            session_connection_tx_done(session, input->status); /* a grant or a return: no change to commit */
        }
        if (session->pending.change_count > 0) {
            session->result->disposition = CYRINX_SESSION_DISPOSITION_APPLIED;
            session_commit(session);
        }
        return CYRINX_STATUS_OK;
    }
    if (session->tx_kind == SESSION_TX_CONNECTION) {
        session->tx_kind = SESSION_TX_NONE;
        session->result->disposition = CYRINX_SESSION_DISPOSITION_NO_CHANGE;
        session_connection_tx_done(session, input->status); /* may commit */
        return CYRINX_STATUS_OK;
    }
    session->tx_kind = SESSION_TX_NONE;
    /* A peer that did not hear our greeting began its own at the latest one
     * latency bound from now; it takes that airtime and another bound. */
    if (session->sought_until != 0) {
        session->sought_until = session_add_ticks(session->now, 2u * session->turn_latency_ticks +
                                                                    session->control_airtime_ticks);
    }
    /* Sent or not, the next beacon waits a full randomized interval. */
    session->beaconed_at = session->now;
    session->next_beacon_at = beacon_after(session, session->now);
    session->result->disposition = CYRINX_SESSION_DISPOSITION_NO_CHANGE;
    return CYRINX_STATUS_OK;
}

/* Request a beacon when one is due and the channel is free. Runs at the end of
 * every accepted step that was not a discarded stale result. */
static void discovery_pump(cyrinx_session_engine_t *session) {
    if (session->lifecycle != CYRINX_SESSION_LIFECYCLE_RUNNING || session->tx_token != 0 ||
        session->now < session->next_beacon_at || session_connection_quiet(session)) {
        return; /* a connection in progress owns the channel: no beacons */
    }
    if (session->now < session->busy_until && session->deferrals < MAX_LBT_DEFERRALS) {
        /* Listen before talk: move to a random slot after the busy period.
         * After MAX_LBT_DEFERRALS in a row the beacon goes anyway, so traffic
         * that is not ours cannot starve discovery. */
        session->deferrals++;
        session->next_beacon_at =
            session_add_ticks(session->busy_until, session_jitter(session, session->beacon_jitter_ticks));
        return;
    }
    session->deferrals = 0;
    session_beacon_t beacon;
    memset(&beacon, 0, sizeof(beacon));
    beacon.version_min = SESSION_WIRE_VERSION;
    beacon.version_max = SESSION_WIRE_VERSION;
    beacon.service = (uint16_t)session->service_id;
    beacon.sender = session->local_wire_id;
    beacon.nonce = session->local_nonce;
    beacon.caps_hash = local_caps_hash();
    beacon.flags = (session->association_flags & CYRINX_SESSION_ACCEPT_INBOUND) != 0
                       ? SESSION_BEACON_FLAG_ACCEPTING
                       : 0u;
    session->sought_until = 0;
    if (session_peer_count(session) == 0) {
        session->sought_until = UINT64_MAX;          /* until it is out */
        beacon.flags |= SESSION_BEACON_FLAG_SEEKING; /* whoever answers is not talking over our own request */
    }
    session->sent_wire_id[1] = session->sent_wire_id[0];
    session->sent_nonce[1] = session->sent_nonce[0];
    session->sent_wire_id[0] = beacon.sender;
    session->sent_nonce[0] = beacon.nonce;
    session_begin_tx(session);
    session->tx_kind = SESSION_TX_BEACON;
    cyrinx_session_effect_t *effect =
        session_emit(session, CYRINX_SESSION_EFFECT_TX_CONTROL, 0, session->tx_token, 0);
    effect->length = SESSION_WIRE_BEACON_SIZE;
    effect->control_class = CYRINX_CONTROL_CLASS_BEACON;
    session_beacon_encode(&beacon, effect->control);
}

/* Earliest discovery deadline (a beacon or a peer expiry), 0 when none. */
static uint64_t discovery_deadline(const cyrinx_session_engine_t *session) {
    if (session->lifecycle != CYRINX_SESSION_LIFECYCLE_RUNNING) {
        return 0;
    }
    uint64_t deadline =
        session->tx_token == 0 && !session_connection_quiet(session) ? session->next_beacon_at : 0;
    for (uint32_t i = 0; i < CYRINX_SESSION_MAX_PEERS; i++) {
        if (session->peers[i].used) {
            uint64_t expiry = session_add_ticks(session->peers[i].last_heard, session->peer_expiry_ticks);
            deadline = (deadline == 0 || expiry < deadline) ? expiry : deadline;
        }
    }
    return deadline;
}

/* ---------------- Timer ---------------- */

/* Arm the single session timer at the earliest internal deadline, or disarm
 * it when nothing is due. Called once at the end of every applied step. */
static void reschedule_timer(cyrinx_session_engine_t *session) {
    uint64_t deadline = 0;
    if (session->lifecycle == CYRINX_SESSION_LIFECYCLE_STARTING && session->startup_deadline != 0) {
        deadline = session->startup_deadline;
    }
    uint64_t discovery = discovery_deadline(session);
    if (discovery != 0 && (deadline == 0 || discovery < deadline)) {
        deadline = discovery;
    }
    uint64_t connection = session_connection_deadline(session);
    if (connection != 0 && (deadline == 0 || connection < deadline)) {
        deadline = connection;
    }
    uint64_t transfer =
        session->lifecycle == CYRINX_SESSION_LIFECYCLE_RUNNING ? session_transfer_deadline(session) : 0;
    if (transfer != 0 && (deadline == 0 || transfer < deadline)) {
        deadline = transfer;
    }
    if (session->cursor_id != 0 && cursor_lagging(session) &&
        (deadline == 0 || session->cursor_lease_deadline < deadline)) {
        /* Wake at a lagging cursor's lease deadline so its expiry gets a turn
         * even when nothing else is due. */
        deadline = session->cursor_lease_deadline;
    }
    if (deadline == 0) {
        if (session->timer_token != 0) {
            session->timer_token = 0;
            session->timer_deadline = 0;
            session_emit(session, CYRINX_SESSION_EFFECT_DISARM_TIMER, 0, 0, 0);
        }
        return;
    }
    if (session->timer_token != 0 && session->timer_deadline == deadline) {
        return;
    }
    session->timer_token = session_issue_token(session);
    session->timer_deadline = deadline;
    session_emit(session, CYRINX_SESSION_EFFECT_ARM_TIMER, 0, session->timer_token, deadline);
}

/* ---------------- Lifecycle ---------------- */

/* Enter stopping: invalidate every ordinary token, keep the epoch, and request
 * the bearer close under a teardown token. */
static void enter_stopping(cyrinx_session_engine_t *session, uint32_t reason) {
    session->open_token = 0;
    session->startup_deadline = 0;
    session->tx_token = 0;
    session->tx_kind = SESSION_TX_NONE;
    session_transfer_run_stopping(session); /* unclaimed messages are discarded */
    /* Immediate close (contract section 3): the connection ends before the
     * transport leaves running, in the same commit. */
    session_connection_end(session, CYRINX_SESSION_CONNECTION_CLOSED,
                           CYRINX_SESSION_REASON_TRANSPORT_STOPPED);
    lose_all_peers(session, CYRINX_SESSION_REASON_RUN_ENDED);
    session->teardown_token = session_issue_token(session);
    set_lifecycle(session, CYRINX_SESSION_LIFECYCLE_STOPPING, reason, session->lifecycle_status);
    session_emit(session, CYRINX_SESSION_EFFECT_CLOSE_BEARER, 0, session->teardown_token, 0);
}

static void enter_failed(cyrinx_session_engine_t *session, uint32_t reason, int32_t status) {
    session->open_token = 0;
    session->startup_deadline = 0;
    session->tx_token = 0; /* discovery stops; observations stay until stopping */
    session->tx_kind = SESSION_TX_NONE;
    session_connection_end(session, CYRINX_SESSION_CONNECTION_FAILED,
                           reason); /* transportFatal, or the reserve */
    set_lifecycle(session, CYRINX_SESSION_LIFECYCLE_FAILED, reason, status);
}

static void invalidate_cursor(cyrinx_session_engine_t *session) {
    session->observation_lost++;
    session->cursor_id = 0;
    session->queue_head = 0;
    session->queue_count = 0;
    session->cursor_overflow = false;
    prune_runs(session); /* records kept only for this cursor go with it */
}

/* A completed run whose stopped commit the live cursor has not acknowledged. */
static bool run_unseen(const cyrinx_session_engine_t *session, const cyrinx_session_run_record_t *run) {
    return session->cursor_id != 0 && after(run->epoch, run->stopped_generation, session->cursor_ack_epoch,
                                            session->cursor_ack_generation);
}

/* Drop acknowledged run records, always keeping the most recent one. */
static void prune_runs(cyrinx_session_engine_t *session) {
    uint32_t keep_from = 0;
    while (session->run_count - keep_from > 1 && !run_unseen(session, &session->runs[keep_from])) {
        keep_from++;
    }
    if (keep_from > 0) {
        session->run_count -= keep_from;
        memmove(session->runs, session->runs + keep_from, sizeof(session->runs[0]) * session->run_count);
    }
}

/* START admits a run only when its record will fit, so stopping never has to
 * discard an unseen outcome (contract section 7.4). */
static bool run_record_available(cyrinx_session_engine_t *session) {
    prune_runs(session);
    if (session->run_count < CYRINX_SESSION_MAX_RUN_RECORDS) {
        return true;
    }
    if (!cursor_expired(session, session->now)) {
        return false;
    }
    invalidate_cursor(session); /* the lagging cursor's lease expired */
    prune_runs(session);
    return true;
}

/* `status` stays with `reason` in the lifecycle; `close_status` is what the
 * host reported for the bearer close and goes into the run record. */
static void enter_stopped(cyrinx_session_engine_t *session, uint32_t reason, int32_t status,
                          int32_t close_status) {
    session->teardown_token = 0;
    session->active_run = false;
    set_lifecycle(session, CYRINX_SESSION_LIFECYCLE_STOPPED, reason, status);
    prune_runs(session);
    if (session->run_count == CYRINX_SESSION_MAX_RUN_RECORDS) {
        /* Unreachable through START's admission check; never overwrite an
         * unseen record silently. */
        invalidate_cursor(session);
        prune_runs(session);
    }
    cyrinx_session_run_record_t *run = &session->runs[session->run_count++];
    *run = session->current_run;
    run->stopped_generation = session->generation + 1; /* the commit being built */
    run->end_reason = reason;
    run->end_status = close_status;
    prune_runs(session); /* without a lagging cursor only this record remains */
}

/* The shutdown reserve (contract section 7.1), used in place of an ordinary
 * commit that would pass it. From starting or running it commits failed and
 * then stopping; from failed it commits stopping. The bearer close runs under
 * an ordinary teardown token and its result commits stopped in the last
 * reserved generation, so no new epoch opens before the bearer is closed. */
static void exhaust_generation(cyrinx_session_engine_t *session) {
    uint32_t reason = CYRINX_SESSION_REASON_GENERATION_EXHAUSTED;
    if (session->lifecycle == CYRINX_SESSION_LIFECYCLE_STARTING ||
        session->lifecycle == CYRINX_SESSION_LIFECYCLE_RUNNING) {
        enter_failed(session, reason, CYRINX_STATUS_OK);
        session_commit(session);
    }
    if (session->lifecycle == CYRINX_SESSION_LIFECYCLE_FAILED) {
        enter_stopping(session, session->lifecycle_reason); /* keep an earlier failure's cause */
        session_commit(session);
    }
}

cyrinx_abi_status_t session_reject(cyrinx_session_engine_t *session, cyrinx_abi_status_t status,
                                   uint32_t reason) {
    session->result->status = status;
    session->result->reason = reason;
    session->result->disposition = CYRINX_SESSION_DISPOSITION_REJECTED;
    return status;
}

static cyrinx_abi_status_t handle_start(cyrinx_session_engine_t *session,
                                        const cyrinx_session_input_t *input) {
    cyrinx_session_step_result_t *result = session->result;
    switch (session->lifecycle) {
    case CYRINX_SESSION_LIFECYCLE_STARTING:
        result->disposition = CYRINX_SESSION_DISPOSITION_JOINED;
        return CYRINX_STATUS_OK;
    case CYRINX_SESSION_LIFECYCLE_RUNNING:
        result->disposition = CYRINX_SESSION_DISPOSITION_NO_CHANGE;
        return CYRINX_STATUS_OK;
    case CYRINX_SESSION_LIFECYCLE_STOPPING:
        return session_reject(session, CYRINX_STATUS_ERR_BUSY, CYRINX_SESSION_REASON_LIFECYCLE_STATE);
    case CYRINX_SESSION_LIFECYCLE_FAILED:
        result->value = (uint64_t)(uint32_t)session->lifecycle_status;
        return session_reject(session, CYRINX_STATUS_ERR_STATE, session->lifecycle_reason);
    default:
        break;
    }
    /* A new run clears the connection: not while the live cursor has yet to
     * learn how the last one ended (contract section 7.4). */
    if (!run_record_available(session) || session_connection_outcome_unseen(session)) {
        return session_reject(session, CYRINX_STATUS_ERR_BUSY, CYRINX_SESSION_REASON_HISTORY_FULL);
    }
    if (session->epoch_counter == UINT64_MAX) {
        return session_reject(session, CYRINX_STATUS_ERR_STATE, CYRINX_SESSION_REASON_GENERATION_EXHAUSTED);
    }
    session->epoch = ++session->epoch_counter;
    session->timer_token = 0; /* never carry an arming into a new epoch */
    /* Peer and connection handles keep counting across epochs, so a handle
     * from an earlier run never names something in this one. */
    memset(&session->conn, 0, sizeof(session->conn));
    session->kept_request.type = 0;
    session_transfer_reset(session); /* unclaimed messages of the last run go now */
    session->local_wire_id = 0;
    session->local_nonce = 0;
    session->generation = 0;
    session->active_run = true;
    session->open_token = session_issue_token(session);
    session->startup_deadline = session->now + session->startup_timeout_ticks;
    if (session->startup_deadline <= session->now) {
        session->startup_deadline = UINT64_MAX; /* saturate rather than wrap */
    }
    set_lifecycle(session, CYRINX_SESSION_LIFECYCLE_STARTING, CYRINX_SESSION_REASON_NONE, CYRINX_STATUS_OK);
    session_emit(session, CYRINX_SESSION_EFFECT_OPEN_BEARER, 0, session->open_token, 0);
    session_commit(session);
    return CYRINX_STATUS_OK;
}

static cyrinx_abi_status_t handle_stop(cyrinx_session_engine_t *session,
                                       const cyrinx_session_input_t *input) {
    cyrinx_session_step_result_t *result = session->result;
    if (input->arg0 == 1 && (input->epoch != session->epoch || !session->active_run)) {
        return discard_stale(session); /* an owner's cancellation for an earlier run */
    }
    switch (session->lifecycle) {
    case CYRINX_SESSION_LIFECYCLE_STOPPED:
        result->disposition = CYRINX_SESSION_DISPOSITION_NO_CHANGE;
        return CYRINX_STATUS_OK;
    case CYRINX_SESSION_LIFECYCLE_STOPPING:
        result->disposition = CYRINX_SESSION_DISPOSITION_JOINED;
        return CYRINX_STATUS_OK;
    case CYRINX_SESSION_LIFECYCLE_STARTING:
        enter_stopping(session, input->arg0 == 1 ? CYRINX_SESSION_REASON_STARTUP_CANCELLED
                                                 : CYRINX_SESSION_REASON_STARTUP_INTERRUPTED);
        break;
    case CYRINX_SESSION_LIFECYCLE_FAILED:
        enter_stopping(session, session->lifecycle_reason);
        break;
    default:
        session_transfer_cancel_all(session, CYRINX_SESSION_REASON_STOP_REQUESTED);
        enter_stopping(session, CYRINX_SESSION_REASON_STOP_REQUESTED);
        break;
    }
    session_commit(session);
    return CYRINX_STATUS_OK;
}

static cyrinx_abi_status_t discard_stale(cyrinx_session_engine_t *session) {
    session->stale_results++;
    session->result->disposition = CYRINX_SESSION_DISPOSITION_DISCARDED_STALE;
    return CYRINX_STATUS_OK;
}

static cyrinx_abi_status_t handle_effect_result(cyrinx_session_engine_t *session,
                                                const cyrinx_session_input_t *input) {
    bool current_epoch = input->epoch == session->epoch && session->active_run;
    if (current_epoch && input->token != 0 && input->token == session->open_token) {
        if (input->status == CYRINX_STATUS_OK) {
            session->open_token = 0;
            session->startup_deadline = 0;
            set_lifecycle(session, CYRINX_SESSION_LIFECYCLE_RUNNING, CYRINX_SESSION_REASON_NONE,
                          CYRINX_STATUS_OK);
            memset(session->peers, 0, sizeof(session->peers));
            memset(session->lost_peers, 0, sizeof(session->lost_peers));
            memset(&session->conn, 0, sizeof(session->conn));
            session->kept_request.type = 0;
            memset(session->retired_peer, 0, sizeof(session->retired_peer));
            memset(session->retired_association, 0, sizeof(session->retired_association));
            memset(session->retired_until, 0, sizeof(session->retired_until));
            session->inbound_window_end = 0;
            session->busy_until = 0;
            session->unread = false;
            session->sensed_until = 0;
            session->greeted_by = 0;
            session->sought_until = 0;
            session->deferrals = 0;
            session->beaconed_at = 0;
            session->others_until = 0;
            session->others_sender = 0;
            session->others_target = 0;
            session->collision_count = 0;
            session->collision_window_end = 0;
            session->identity_renewed_at = 0;
            session->admissions = 0;
            session->admission_window_end = 0;
            generate_identity(session);
            session->previous_wire_id = 0;
            session->previous_nonce = 0;
            memset(session->sent_wire_id, 0, sizeof(session->sent_wire_id));
            memset(session->sent_nonce, 0, sizeof(session->sent_nonce));
            /* Desynchronize peers started together: the first beacon goes out
             * after a random wait as wide as the one between beacons. */
            session->next_beacon_at =
                session_add_ticks(session->now, session_jitter(session, session->beacon_jitter_ticks));
        } else {
            enter_failed(session, CYRINX_SESSION_REASON_STARTUP_FAILED, input->status);
        }
        session_commit(session);
        return CYRINX_STATUS_OK;
    }
    if (current_epoch && input->token != 0 && input->token == session->teardown_token) {
        uint32_t reason = input->status == CYRINX_STATUS_OK ? session->lifecycle_reason
                                                            : CYRINX_SESSION_REASON_TEARDOWN_FAILED;
        int32_t status = input->status == CYRINX_STATUS_OK ? session->lifecycle_status : input->status;
        enter_stopped(session, reason, status, input->status);
        session_commit(session);
        return CYRINX_STATUS_OK;
    }
    return discard_stale(session);
}

static cyrinx_abi_status_t handle_timer(cyrinx_session_engine_t *session,
                                        const cyrinx_session_input_t *input) {
    if (session->timer_token == 0 || input->token != session->timer_token) {
        return discard_stale(session);
    }
    if (session->now < session->timer_deadline) {
        /* Early firing: nothing is due. Re-arm at the same deadline. */
        session->timer_token = 0;
        session->result->disposition = CYRINX_SESSION_DISPOSITION_NO_CHANGE;
        return CYRINX_STATUS_OK;
    }
    session->timer_token = 0;
    session->timer_deadline = 0;
    if (session->lifecycle == CYRINX_SESSION_LIFECYCLE_STARTING && session->startup_deadline != 0 &&
        session->now >= session->startup_deadline) {
        enter_failed(session, CYRINX_SESSION_REASON_STARTUP_TIMEOUT, CYRINX_STATUS_ERR_TIMEOUT);
        session_commit(session);
        return CYRINX_STATUS_OK;
    }
    if (session->lifecycle == CYRINX_SESSION_LIFECYCLE_RUNNING) {
        if (session->sensed_until != 0 && session->now >= session->sensed_until &&
            session->conn.role == CYRINX_SESSION_ROLE_INITIATOR) {
            session->conn.asking = false; /* somebody spoke, perhaps the peer */
        }
        if (session->now >= session->sensed_until) {
            session->sensed_until = 0; /* heard out: session_transfer_timer plans */
        }
        expire_peers(session);
        run_connection_timer(session);
        session_transfer_timer(session);
    }
    if (session->pending.change_count == 0) {
        session->result->disposition = CYRINX_SESSION_DISPOSITION_NO_CHANGE;
    }
    session_commit(session);
    return CYRINX_STATUS_OK;
}

static cyrinx_abi_status_t handle_route_lost(cyrinx_session_engine_t *session,
                                             const cyrinx_session_input_t *input) {
    if (input->epoch != session->epoch || !session->active_run) {
        return discard_stale(session); /* about an earlier run's bearer */
    }
    bool fatal = input->arg0 != 0;
    if (fatal && (session->lifecycle == CYRINX_SESSION_LIFECYCLE_STARTING ||
                  session->lifecycle == CYRINX_SESSION_LIFECYCLE_RUNNING)) {
        enter_failed(session, CYRINX_SESSION_REASON_TRANSPORT_FATAL, CYRINX_STATUS_OK);
        session_commit(session);
        return CYRINX_STATUS_OK;
    }
    session->result->disposition = CYRINX_SESSION_DISPOSITION_NO_CHANGE;
    return CYRINX_STATUS_OK;
}

static cyrinx_abi_status_t handle_reset(cyrinx_session_engine_t *session,
                                        const cyrinx_session_input_t *input) {
    if (session->lifecycle != CYRINX_SESSION_LIFECYCLE_STOPPED) {
        return session_reject(session, CYRINX_STATUS_ERR_STATE, CYRINX_SESSION_REASON_LIFECYCLE_STATE);
    }
    if (session->cursor_id != 0 && !cursor_expired(session, session->now)) {
        return session_reject(session, CYRINX_STATUS_ERR_BUSY, CYRINX_SESSION_REASON_CURSOR_BUSY);
    }
    if (session->cursor_id != 0) {
        invalidate_cursor(session); /* reclaim before clearing, so the baseline is clean */
    }
    prune_runs(session);
    session->stale_results = 0;
    session->events_dropped = 0;
    session->observation_lost = 0;
    session->control_rejected = 0;
    session->identity_collisions = 0;
    session->peers_ignored = 0;
    session->peers_evicted = 0;
    session->identity_suppressed = 0;
    session->associations_ignored = 0;
    session->retired_table_full = 0;
    session->turns_reclaimed = 0;
    session->turn_rejected = 0;
    session->msg.messages_rejected = 0;
    session->msg.blocks_duplicate = 0;
    session->msg.acks_conflicting = 0;
    session->msg.acks_rejected = 0;
    session->result->disposition = CYRINX_SESSION_DISPOSITION_NO_CHANGE;
    return CYRINX_STATUS_OK;
}

/* ---------------- Observation ---------------- */

static bool snapshot_output_ok(const void *output) {
    return output != NULL &&
           cyrinx_abi_accepts(output, CYRINX_SESSION_SNAPSHOT_V3_SIZE, CYRINX_SESSION_ABI_VERSION);
}

static bool cursor_lagging(const cyrinx_session_engine_t *session) {
    return session->queue_count > 0 || session->cursor_overflow;
}

/* A cursor's lease runs only while it has unacknowledged commits or a gap; an
 * idle cursor never expires. */
static bool cursor_expired(const cyrinx_session_engine_t *session, uint64_t now) {
    return session->cursor_id != 0 && cursor_lagging(session) && now >= session->cursor_lease_deadline;
}

bool session_cursor_expired(const cyrinx_session_engine_t *session) {
    return cursor_expired(session, session->now);
}

static bool cursor_usable(const cyrinx_session_engine_t *session, uint64_t cursor) {
    return session->cursor_id != 0 && cursor == session->cursor_id && !cursor_expired(session, session->now);
}

static void position_cursor_at_current(cyrinx_session_engine_t *session) {
    session->queue_head = 0;
    session->queue_count = 0;
    session->cursor_overflow = false;
    session->cursor_ack_epoch = session->epoch;
    session->cursor_ack_generation = session->generation;
    session->cursor_queued_epoch = session->epoch;
    session->cursor_queued_generation = session->generation;
    session->cursor_lease_deadline = 0;
}

static cyrinx_abi_status_t handle_subscribe(cyrinx_session_engine_t *session,
                                            const cyrinx_session_input_t *input) {
    if (!snapshot_output_ok(input->output)) {
        return session_reject(session, CYRINX_STATUS_ERR_INVALID_ARGUMENT, CYRINX_SESSION_REASON_NONE);
    }
    if (session->cursor_id != 0) {
        if (!cursor_expired(session, session->now)) {
            return session_reject(session, CYRINX_STATUS_ERR_BUSY, CYRINX_SESSION_REASON_CURSOR_BUSY);
        }
        invalidate_cursor(session); /* the lagging cursor's lease expired */
    }
    session->cursor_id = ++session->next_cursor_id;
    position_cursor_at_current(session);
    write_snapshot(session, (cyrinx_session_snapshot_t *)input->output);
    session->result->handle = session->cursor_id;
    session->result->disposition = CYRINX_SESSION_DISPOSITION_NO_CHANGE;
    return CYRINX_STATUS_OK;
}

static cyrinx_abi_status_t handle_acknowledge(cyrinx_session_engine_t *session,
                                              const cyrinx_session_input_t *input) {
    if (!cursor_usable(session, input->handle)) {
        return session_reject(session, CYRINX_STATUS_ERR_STATE, CYRINX_SESSION_REASON_CURSOR_INVALID);
    }
    uint64_t epoch = input->epoch;
    uint64_t generation = input->value;
    session->result->disposition = CYRINX_SESSION_DISPOSITION_NO_CHANGE;
    if (!after(epoch, generation, session->cursor_ack_epoch, session->cursor_ack_generation)) {
        return CYRINX_STATUS_OK; /* already acknowledged */
    }
    /* A forward acknowledgement must name a retained commit exactly. */
    uint32_t matched = 0;
    for (uint32_t i = 0; i < session->queue_count && matched == 0; i++) {
        const cyrinx_session_event_t *event =
            &session->queue[(session->queue_head + i) % session->event_queue_capacity];
        if (event->epoch == epoch && event->generation == generation) {
            matched = i + 1;
        }
    }
    if (matched == 0) {
        return session_reject(session, CYRINX_STATUS_ERR_INVALID_ARGUMENT, CYRINX_SESSION_REASON_ACK_UNKNOWN);
    }
    session->queue_head = (session->queue_head + matched) % session->event_queue_capacity;
    session->queue_count -= matched;
    session->cursor_ack_epoch = epoch;
    session->cursor_ack_generation = generation;
    session->cursor_lease_deadline = session_add_ticks(session->now, session->cursor_lease_ticks);
    prune_runs(session);
    return CYRINX_STATUS_OK;
}

static cyrinx_abi_status_t handle_rebase(cyrinx_session_engine_t *session,
                                         const cyrinx_session_input_t *input) {
    if (!cursor_usable(session, input->handle)) {
        return session_reject(session, CYRINX_STATUS_ERR_STATE, CYRINX_SESSION_REASON_CURSOR_INVALID);
    }
    if (!snapshot_output_ok(input->output)) {
        return session_reject(session, CYRINX_STATUS_ERR_INVALID_ARGUMENT, CYRINX_SESSION_REASON_NONE);
    }
    position_cursor_at_current(session);
    write_snapshot(session, (cyrinx_session_snapshot_t *)input->output);
    prune_runs(session); /* the snapshot just delivered every unseen record */
    session->result->handle = session->cursor_id;
    session->result->disposition = CYRINX_SESSION_DISPOSITION_NO_CHANGE;
    return CYRINX_STATUS_OK;
}

static cyrinx_abi_status_t handle_release(cyrinx_session_engine_t *session,
                                          const cyrinx_session_input_t *input) {
    if (!cursor_usable(session, input->handle)) {
        return session_reject(session, CYRINX_STATUS_ERR_STATE, CYRINX_SESSION_REASON_CURSOR_INVALID);
    }
    session->cursor_id = 0;
    session->queue_head = 0;
    session->queue_count = 0;
    session->cursor_overflow = false;
    prune_runs(session);
    session->result->disposition = CYRINX_SESSION_DISPOSITION_NO_CHANGE;
    return CYRINX_STATUS_OK;
}

/* ---------------- Public entry points ---------------- */

void cyrinx_session_config_init(cyrinx_session_config_t *config) {
    if (config != NULL) {
        memset(config, 0, CYRINX_SESSION_CONFIG_V1_SIZE);
        config->struct_size = CYRINX_SESSION_CONFIG_V1_SIZE;
        config->abi_version = 1;
    }
}

static void config_defaults_v2(cyrinx_session_config_t *config, uint32_t size, uint32_t version) {
    memset(config, 0, size);
    config->struct_size = size;
    config->abi_version = version;
    config->startup_timeout_ticks = DEFAULT_STARTUP_TIMEOUT_TICKS;
    config->cursor_lease_ticks = DEFAULT_CURSOR_LEASE_TICKS;
    config->event_queue_capacity = DEFAULT_EVENT_QUEUE_CAPACITY;
    config->beacon_interval_ticks = DEFAULT_BEACON_INTERVAL_TICKS;
    config->beacon_jitter_ticks = DEFAULT_BEACON_JITTER_TICKS;
    config->peer_expiry_ticks = DEFAULT_PEER_EXPIRY_TICKS;
    config->lbt_guard_ticks = DEFAULT_LBT_GUARD_TICKS;
}

void cyrinx_session_config_init_v2(cyrinx_session_config_t *config) {
    if (config != NULL) {
        config_defaults_v2(config, CYRINX_SESSION_CONFIG_V2_SIZE, 2u);
    }
}

void cyrinx_session_config_init_v3(cyrinx_session_config_t *config) {
    if (config == NULL) {
        return;
    }
    config_defaults_v2(config, CYRINX_SESSION_CONFIG_V3_SIZE, CYRINX_SESSION_ABI_VERSION);
    config->turn_lease_ticks = DEFAULT_TURN_LEASE_TICKS;
    config->turn_latency_ticks = DEFAULT_TURN_LATENCY_TICKS;
    config->idle_poll_ticks = DEFAULT_IDLE_POLL_TICKS;
    config->link_timeout_ticks = DEFAULT_LINK_TIMEOUT_TICKS;
    config->establish_retry_ticks = DEFAULT_ESTABLISH_RETRY_TICKS;
    config->control_airtime_ticks = DEFAULT_CONTROL_AIRTIME_TICKS;
    config->bulk_airtime_ticks = DEFAULT_BULK_AIRTIME_TICKS;
    config->reassembly_timeout_ticks = DEFAULT_REASSEMBLY_TIMEOUT_TICKS;
    config->establish_attempts = DEFAULT_ESTABLISH_ATTEMPTS;
    config->association_flags = CYRINX_SESSION_ACCEPT_INBOUND;
    config->max_message_bytes = DEFAULT_MAX_MESSAGE_BYTES;
    config->outbound_capacity = DEFAULT_OUTBOUND_CAPACITY;
    config->mailbox_capacity = DEFAULT_MAILBOX_CAPACITY;
    config->frames_per_turn = DEFAULT_FRAMES_PER_TURN;
    config->max_rounds = DEFAULT_MAX_ROUNDS;
}

static bool duration_valid(uint64_t ticks) {
    return ticks != 0 && ticks <= CYRINX_SESSION_MAX_DURATION_TICKS;
}

static bool config_text_valid(const cyrinx_session_config_t *config) {
    if ((config->association_flags & (CYRINX_SESSION_SPEAK_UP | CYRINX_SESSION_BUNDLE)) != 0 &&
        config->text_max_bytes == 0) {
        return false;
    }
    if (config->text_max_bytes == 0) {
        return config->text_airtime_ticks == 0;
    }
    return config->text_max_bytes > SESSION_WIRE_TEXT_OVERHEAD &&
           config->text_max_bytes <= CYRINX_SESSION_TEXT_MAX && config->text_airtime_ticks != 0 &&
           config->text_airtime_ticks <= config->bulk_airtime_ticks;
}

/* The version-3 fields: connections, turns and messages. */
static bool config_v3_valid(const cyrinx_session_config_t *config) {
    if (!duration_valid(config->turn_lease_ticks) || !duration_valid(config->turn_latency_ticks) ||
        !duration_valid(config->idle_poll_ticks) || !duration_valid(config->link_timeout_ticks) ||
        !duration_valid(config->establish_retry_ticks) || !duration_valid(config->control_airtime_ticks) ||
        !duration_valid(config->bulk_airtime_ticks) || !duration_valid(config->reassembly_timeout_ticks)) {
        return false;
    }
    /* Ended inbound attempts are remembered for the association lifetime and
     * added at most once per admission window: the table must outlast that
     * rate. An idle poll and its return, and the first grant after the
     * hold-off (which may start after a retry's airtime) and its return, must
     * fit before the link times out. The room the hold-off leaves for a late
     * acceptance is covered: a pair is refused unless each lease holds two
     * control messages (judge_timing), and three leases are counted here. */
    uint64_t span = SESSION_ASSOCIATION_LIFETIME_TICKS + config->turn_latency_ticks;
    uint64_t needed = (span + config->establish_retry_ticks - 1u) / config->establish_retry_ticks;
    if (needed + SESSION_RETIRED_PER_PEER + 1u > SESSION_RETIRED_ATTEMPTS ||
        config->idle_poll_ticks > CYRINX_SESSION_MAX_IDLE_POLL_TICKS ||
        config->idle_poll_ticks + 2u * (config->turn_lease_ticks + config->turn_latency_ticks) >=
            config->link_timeout_ticks ||
        3u * (config->turn_lease_ticks + config->turn_latency_ticks) + config->control_airtime_ticks >=
            config->link_timeout_ticks) {
        return false;
    }
    /* A lease travels in whole units and must leave room for a return. */
    if (config->turn_lease_ticks % 256u != 0 || config->turn_lease_ticks > MAX_TURN_LEASE_TICKS ||
        config->turn_lease_ticks <= config->control_airtime_ticks) {
        return false;
    }
    return config->establish_attempts >= 1 && config->establish_attempts <= 64 &&
           (config->association_flags &
            ~(CYRINX_SESSION_ACCEPT_INBOUND | CYRINX_SESSION_SPEAK_UP | CYRINX_SESSION_BUNDLE)) == 0 &&
           config->max_message_bytes >= 1 && config->max_message_bytes <= CYRINX_SESSION_MAX_MESSAGE &&
           config->outbound_capacity >= 1 && config->outbound_capacity <= CYRINX_SESSION_MAX_OUTBOUND &&
           config->mailbox_capacity >= 1 && config->mailbox_capacity <= CYRINX_SESSION_MAX_OUTBOUND &&
           /* one inbound message and one terminal record always fit beside them */
           config->outbound_capacity + config->mailbox_capacity <= CYRINX_SESSION_MAX_TRANSFERS - 2u &&
           config->frames_per_turn >= 1 && config->frames_per_turn <= 16 && config->max_rounds >= 1 &&
           config->max_rounds <= 64 && config_text_valid(config);
}

static bool config_valid(const cyrinx_session_config_t *config) {
    if (!cyrinx_abi_accepts(config, CYRINX_SESSION_CONFIG_V3_SIZE, CYRINX_SESSION_ABI_VERSION) ||
        !config_v3_valid(config)) {
        return false;
    }
    if (config->event_queue_capacity == 0 || config->event_queue_capacity > CYRINX_SESSION_MAX_EVENT_QUEUE) {
        return false;
    }
    if (config->startup_timeout_ticks == 0 || config->cursor_lease_ticks == 0) {
        return false;
    }
    if (config->generation_limit != 0 && config->generation_limit < 4) {
        return false;
    }
    if (config->random_seed == 0 || config->beacon_interval_ticks == 0 || config->peer_expiry_ticks == 0 ||
        config->beacon_interval_ticks > CYRINX_SESSION_MAX_DURATION_TICKS ||
        config->beacon_jitter_ticks > CYRINX_SESSION_MAX_DURATION_TICKS || config->beacon_jitter_ticks == 0 ||
        config->beacon_jitter_ticks < (config->beacon_interval_ticks + 3u) / 4u ||
        config->peer_expiry_ticks > CYRINX_SESSION_MAX_DURATION_TICKS ||
        config->lbt_guard_ticks > CYRINX_SESSION_MAX_DURATION_TICKS || config->service_id > 0xFFFFu ||
        config->reserved1 != 0) {
        return false;
    }
    const cyrinx_session_allocator_t *allocator = config->allocator;
    if (allocator != NULL && (allocator->allocate == NULL || allocator->release == NULL)) {
        return false;
    }
    return true;
}

static void release_storage(const cyrinx_session_allocator_t *allocator, cyrinx_session_engine_t *session) {
    if (session->shadow_arena != NULL) {
        allocator->release(allocator->context, session->shadow_arena);
    }
    if (session->arena != NULL) {
        allocator->release(allocator->context, session->arena);
    }
    if (session->shadow != NULL) {
        allocator->release(allocator->context, session->shadow);
    }
    allocator->release(allocator->context, session->queue);
    allocator->release(allocator->context, session);
}

cyrinx_abi_status_t cyrinx_session_create(const cyrinx_session_config_t *config,
                                          cyrinx_session_engine_t **out_session) {
    if (out_session == NULL || !config_valid(config)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_session_allocator_t allocator = {default_allocate, default_release, NULL};
    if (config->allocator != NULL) {
        allocator = *config->allocator;
    }
    cyrinx_session_engine_t *session =
        (cyrinx_session_engine_t *)allocator.allocate(allocator.context, sizeof(*session));
    if (session == NULL) {
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    memset(session, 0, sizeof(*session));
    size_t queue_bytes = (size_t)config->event_queue_capacity * sizeof(cyrinx_session_event_t);
    session->queue = (cyrinx_session_event_t *)allocator.allocate(allocator.context, queue_bytes);
    if (session->queue == NULL) {
        allocator.release(allocator.context, session);
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    memset(session->queue, 0, queue_bytes);
    session->shadow = (cyrinx_session_engine_t *)allocator.allocate(allocator.context, sizeof(*session));
    size_t arena_bytes =
        session_arena_bytes(config->max_message_bytes, config->outbound_capacity, config->mailbox_capacity);
    session->arena = (uint8_t *)allocator.allocate(allocator.context, arena_bytes);
    session->shadow_arena = (uint8_t *)allocator.allocate(allocator.context, arena_bytes);
    if (session->shadow == NULL || session->arena == NULL || session->shadow_arena == NULL) {
        release_storage(&allocator, session);
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    memset(session->arena, 0, arena_bytes);
    memset(session->shadow_arena, 0, arena_bytes);
    session->arena_bytes = arena_bytes;
    session->allocator = allocator;
    session->startup_timeout_ticks = config->startup_timeout_ticks;
    session->cursor_lease_ticks = config->cursor_lease_ticks;
    session->generation_limit = config->generation_limit;
    session->event_queue_capacity = config->event_queue_capacity;
    session->beacon_interval_ticks = config->beacon_interval_ticks;
    session->beacon_jitter_ticks = config->beacon_jitter_ticks;
    session->peer_expiry_ticks = config->peer_expiry_ticks;
    session->lbt_guard_ticks = config->lbt_guard_ticks;
    session->service_id = config->service_id;
    session->turn_lease_ticks = config->turn_lease_ticks;
    session->turn_latency_ticks = config->turn_latency_ticks;
    session->idle_poll_ticks = config->idle_poll_ticks;
    session->link_timeout_ticks = config->link_timeout_ticks;
    session->establish_retry_ticks = config->establish_retry_ticks;
    session->control_airtime_ticks = config->control_airtime_ticks;
    session->bulk_airtime_ticks = config->bulk_airtime_ticks;
    session->reassembly_timeout_ticks = config->reassembly_timeout_ticks;
    session->establish_attempts = config->establish_attempts;
    session->association_flags = config->association_flags;
    session->max_message_bytes = config->max_message_bytes;
    session->outbound_capacity = config->outbound_capacity;
    session->mailbox_capacity = config->mailbox_capacity;
    session->frames_per_turn = config->frames_per_turn;
    session->max_rounds = config->max_rounds;
    session->text_max_bytes = config->text_max_bytes;
    session->text_airtime_ticks = config->text_airtime_ticks;
    session->random_state = config->random_seed;
    session->max_effects = CYRINX_SESSION_MAX_EFFECTS;
    session->max_changes = CYRINX_SESSION_MAX_CHANGES;
    session->lifecycle = CYRINX_SESSION_LIFECYCLE_STOPPED;
    *out_session = session;
    return CYRINX_STATUS_OK;
}

void cyrinx_session_destroy(cyrinx_session_engine_t *session) {
    if (session == NULL) {
        return;
    }
    cyrinx_session_allocator_t allocator = session->allocator;
    memset(session->arena, 0, session->arena_bytes); /* no message bytes outlive the context */
    release_storage(&allocator, session);
}

/* A per-step ceiling was reached (session_emit, session_add_change): an
 * effect or change was not recorded, so the step's output is incomplete.
 * Its effects are withdrawn, and a running or starting run fails with
 * INTERNAL_LIMIT under the full ceilings (the host sees the failed commit,
 * lifecycle_status ERR_INTERNAL and the step's reason); a stopping run is
 * asked again to close its bearer, so teardown still completes. */
static void output_fault(cyrinx_session_engine_t *session) {
    cyrinx_session_step_result_t *result = session->result;
    session->output_overflow = false;
    session->max_effects = CYRINX_SESSION_MAX_EFFECTS;
    session->max_changes = CYRINX_SESSION_MAX_CHANGES;
    result->effect_count = 0;
    session->pending.change_count = 0;
    session->timer_token = 0; /* its arming may have been withdrawn: arm again */
    session->timer_deadline = 0;
    if (session->lifecycle == CYRINX_SESSION_LIFECYCLE_STARTING ||
        session->lifecycle == CYRINX_SESSION_LIFECYCLE_RUNNING) {
        enter_failed(session, CYRINX_SESSION_REASON_INTERNAL_LIMIT, CYRINX_STATUS_ERR_INTERNAL);
        session_commit(session);
    } else if (session->lifecycle == CYRINX_SESSION_LIFECYCLE_FAILED) {
        /* The step had already failed the run, but its commit was lost:
         * the retained reason is the limit (#257 review). */
        session->lifecycle_reason = CYRINX_SESSION_REASON_INTERNAL_LIMIT;
        session->lifecycle_status = CYRINX_STATUS_ERR_INTERNAL;
    } else if (session->lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPING && session->teardown_token != 0) {
        session_emit(session, CYRINX_SESSION_EFFECT_CLOSE_BEARER, 0, session->teardown_token, 0);
    }
    result->reason = CYRINX_SESSION_REASON_INTERNAL_LIMIT;
    result->disposition = CYRINX_SESSION_DISPOSITION_APPLIED;
}

cyrinx_abi_status_t cyrinx_session_set_output_limits(cyrinx_session_engine_t *session, uint32_t max_effects,
                                                     uint32_t max_changes) {
    if (session == NULL || max_effects > CYRINX_SESSION_MAX_EFFECTS ||
        max_changes > CYRINX_SESSION_MAX_CHANGES) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    session->max_effects = max_effects == 0 ? CYRINX_SESSION_MAX_EFFECTS : max_effects;
    session->max_changes = max_changes == 0 ? CYRINX_SESSION_MAX_CHANGES : max_changes;
    return CYRINX_STATUS_OK;
}

static void begin_result(cyrinx_session_step_result_t *result) {
    uint32_t struct_size = result->struct_size;
    memset(result, 0, CYRINX_SESSION_STEP_RESULT_V3_SIZE);
    result->struct_size = struct_size;
    result->abi_version = CYRINX_SESSION_ABI_VERSION;
    result->disposition = CYRINX_SESSION_DISPOSITION_APPLIED;
}

typedef cyrinx_abi_status_t (*input_handler_t)(cyrinx_session_engine_t *, const cyrinx_session_input_t *);

/* Indexed by cyrinx_session_input_kind_t. */
static const input_handler_t handlers[] = {
    NULL,
    handle_start,
    handle_stop,
    handle_reset,
    handle_effect_result,
    handle_timer,
    handle_route_lost,
    handle_subscribe,
    handle_acknowledge,
    handle_rebase,
    handle_release,
    handle_control_received,
    handle_tx_done,
    session_handle_connect,
    session_handle_disconnect,
    session_handle_send,
    session_handle_cancel,
    session_handle_claim,
    handle_bulk_received,
};

static cyrinx_abi_status_t dispatch(cyrinx_session_engine_t *session, const cyrinx_session_input_t *input) {
    if (input->kind >= sizeof(handlers) / sizeof(handlers[0]) || handlers[input->kind] == NULL) {
        return session_reject(session, CYRINX_STATUS_ERR_UNSUPPORTED, CYRINX_SESSION_REASON_NONE);
    }
    return handlers[input->kind](session, input);
}

cyrinx_abi_status_t cyrinx_session_step(cyrinx_session_engine_t *session, const cyrinx_session_input_t *input,
                                        cyrinx_session_step_result_t *result) {
    /* Prefix rejections write no output at all (cyrinx_base.h). */
    if (session == NULL ||
        !cyrinx_abi_accepts(result, CYRINX_SESSION_STEP_RESULT_V3_SIZE, CYRINX_SESSION_ABI_VERSION) ||
        !cyrinx_abi_accepts(input, CYRINX_SESSION_INPUT_V3_SIZE, CYRINX_SESSION_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    if ((input->kind == CYRINX_SESSION_INPUT_SUBSCRIBE || input->kind == CYRINX_SESSION_INPUT_REBASE) &&
        !snapshot_output_ok(input->output)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    begin_result(result);
    session->result = result;
    session->pending.change_count = 0;
    if (input->reserved0 != 0 || input->reserved1 != 0) {
        cyrinx_abi_status_t status =
            session_reject(session, CYRINX_STATUS_ERR_INVALID_ARGUMENT, CYRINX_SESSION_REASON_NONE);
        session->result = NULL;
        return status;
    }
    if (input->now < session->last_now) {
        cyrinx_abi_status_t status =
            session_reject(session, CYRINX_STATUS_ERR_INVALID_ARGUMENT, CYRINX_SESSION_REASON_TIME_REVERSED);
        session->result = NULL;
        return status;
    }
    session->now = input->now;

    /* Shutdown reserve: at the reserve, run the input against a saved copy of
     * the state. If it tries an ordinary commit, restore the copy and run the
     * exhaustion sequence instead; any other outcome stands. */
    bool at_reserve = session->lifecycle != CYRINX_SESSION_LIFECYCLE_STOPPED &&
                      session->generation >= generation_ceiling(session) - GENERATION_RESERVE;
    if (at_reserve) {
        memcpy(session->shadow, session, sizeof(*session));
        memcpy(session->shadow_arena, session->arena, session->arena_bytes);
        session->probing = true;
        session->would_exhaust = false;
    }
    cyrinx_abi_status_t status = dispatch(session, input);
    session->probing = false;
    if (at_reserve && session->would_exhaust) {
        cyrinx_session_engine_t *shadow = session->shadow;
        memcpy(session, shadow, sizeof(*session));
        memcpy(session->arena, session->shadow_arena, session->arena_bytes);
        session->shadow = shadow;
        session->probing = false;
        session->result = result;
        session->now = input->now;
        session->pending.change_count = 0;
        begin_result(result);
        exhaust_generation(session);
        result->disposition = CYRINX_SESSION_DISPOSITION_EXHAUSTED;
        status = CYRINX_STATUS_OK;
    }
    if (status != CYRINX_STATUS_OK) {
        result->effect_count = 0;
        session->result = NULL;
        return status;
    }
    session->last_now = input->now;
    if (cursor_expired(session, session->now)) {
        invalidate_cursor(session); /* a lagging cursor's lease ran out */
        prune_runs(session);
    }
    if (result->disposition != CYRINX_SESSION_DISPOSITION_DISCARDED_STALE) {
        /* A stale callback never starts a transmission. The connection goes
         * first: it pauses beacons while it lasts. */
        session_connection_pump(session);
        discovery_pump(session);
    }
    reschedule_timer(session);
    if (session->output_overflow) {
        output_fault(session);
        reschedule_timer(session);
    }
    result->status = CYRINX_STATUS_OK;
    session->result = NULL;
    return CYRINX_STATUS_OK;
}

void session_set_short_frame(cyrinx_session_engine_t *session, uint32_t profile_id, uint32_t block_bytes,
                             uint32_t blocks) {
    session->short_profile_id = profile_id;
    session->short_block_bytes = block_bytes;
    session->short_blocks = blocks;
}

bool session_peer_reads_short(const cyrinx_session_engine_t *session) {
    return session->conn.peer_reads_short;
}

void session_set_reads_dense(cyrinx_session_engine_t *session, bool reads) {
    session->reads_dense = reads;
}

bool session_peer_reads_dense(const cyrinx_session_engine_t *session) {
    return session->conn.peer_reads_dense;
}

void session_set_sturdy_frame(cyrinx_session_engine_t *session, uint32_t profile_id, uint32_t blocks,
                              uint64_t airtime_ticks) {
    session->sturdy_profile_id = profile_id;
    session->sturdy_blocks = blocks;
    session->sturdy_airtime_ticks = airtime_ticks;
}

void session_prefer_sturdy(cyrinx_session_engine_t *session, bool prefer) {
    session->prefer_sturdy = prefer;
}

void session_set_follows(cyrinx_session_engine_t *session, uint64_t ticks) {
    session->follows_ticks = ticks;
}

void session_frame_unread(cyrinx_session_engine_t *session) {
    session->unread = session->follows_ticks != 0;
}

cyrinx_abi_status_t cyrinx_session_snapshot(const cyrinx_session_engine_t *session,
                                            cyrinx_session_snapshot_t *out_snapshot) {
    if (session == NULL || !snapshot_output_ok(out_snapshot)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    write_snapshot(session, out_snapshot);
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_session_peek_event(const cyrinx_session_engine_t *session, uint64_t cursor,
                                              cyrinx_session_event_t *out_event) {
    if (session == NULL ||
        !cyrinx_abi_accepts(out_event, CYRINX_SESSION_EVENT_V2_SIZE, CYRINX_SESSION_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    if (session->cursor_id == 0 || cursor != session->cursor_id ||
        cursor_expired(session, session->last_now)) {
        return CYRINX_STATUS_ERR_STATE;
    }
    if (session->queue_count == 0) {
        return session->cursor_overflow ? CYRINX_STATUS_ERR_STATE : CYRINX_STATUS_ERR_NOT_FOUND;
    }
    uint32_t struct_size = out_event->struct_size;
    memcpy(out_event, &session->queue[session->queue_head], CYRINX_SESSION_EVENT_V2_SIZE);
    out_event->struct_size = struct_size;
    return CYRINX_STATUS_OK;
}
