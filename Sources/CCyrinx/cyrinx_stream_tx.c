/* Cyrinx 3.0 queued streaming transmitter (C3-10). See cyrinx/cyrinx_stream_tx.h.
 *
 * Concurrency design: a ring of message slots shared by one control thread
 * (producer: enqueue, prepare, cancel, flush, poll_event, snapshot, reset) and
 * one render thread (consumer: render). There is no lock. Each slot's `state`
 * is a C11 atomic that hands ownership back and forth:
 *
 *   FREE --(control)--> ACCEPTED --(control)--> PREPARED --(render CAS)--> ACTIVE
 *   ACTIVE --(render)--> DONE            ACCEPTED/PREPARED --(control CAS)--> CANCELLED
 *   DONE/CANCELLED --(control, once render has passed it and its events are read)--> FREE
 *
 * The only slot transition both threads can attempt is PREPARED -> ACTIVE
 * (render) versus PREPARED -> CANCELLED (control); compare-and-swap decides
 * it. Control publishes new slots with a release store of `tail`; render
 * publishes its position with a release store of `head` and per-slot progress
 * with release stores of `progress` and `state`. Fields written by one side
 * are read by the other only after the acquire load that pairs with the
 * publishing store.
 *
 * Events are generated on the control thread only, by `harvest`, from what
 * render published. Render never touches the event queue.
 */
#include "cyrinx_stream_tx_internal.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include "cyrinx/cyrinx_batch.h"

/* Both atomic widths used here must be lock-free on every supported ABI, or a
 * render call could take a hidden lock. */
_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "32-bit atomics must be lock-free");
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "64-bit atomics must be lock-free");

_Static_assert(sizeof(cyrinx_stream_tx_config_t) == CYRINX_STREAM_TX_CONFIG_V1_SIZE, "config v1 size");
_Static_assert(offsetof(cyrinx_stream_tx_config_t, max_queue_bytes) == 16, "config v1 layout");
_Static_assert(offsetof(cyrinx_stream_tx_config_t, lead_in_samples) == 24, "config v1 layout");
_Static_assert(offsetof(cyrinx_stream_tx_config_t, reserved1) == 44, "config v1 layout");
_Static_assert(sizeof(cyrinx_stream_tx_event_t) == CYRINX_STREAM_TX_EVENT_V1_SIZE, "event v1 size");
_Static_assert(offsetof(cyrinx_stream_tx_event_t, message) == 16, "event v1 layout");
_Static_assert(offsetof(cyrinx_stream_tx_event_t, frame_samples) == 56, "event v1 layout");
_Static_assert(offsetof(cyrinx_stream_tx_event_t, pre_kind) == 64, "event v1 layout");
_Static_assert(offsetof(cyrinx_stream_tx_event_t, tail_samples) == 76, "event v1 layout");
_Static_assert(sizeof(cyrinx_stream_tx_snapshot_t) == CYRINX_STREAM_TX_SNAPSHOT_V1_SIZE, "snapshot v1 size");
_Static_assert(offsetof(cyrinx_stream_tx_snapshot_t, samples_rendered) == 16, "snapshot v1 layout");
_Static_assert(offsetof(cyrinx_stream_tx_snapshot_t, context_bytes) == 88, "snapshot v1 layout");
_Static_assert(offsetof(cyrinx_stream_tx_snapshot_t, prepared_in_use) == 96, "snapshot v1 layout");
_Static_assert(offsetof(cyrinx_stream_tx_snapshot_t, reserved0) == 116, "snapshot v1 layout");

enum {
    SLOT_FREE = 0,
    SLOT_ACCEPTED = 1,
    SLOT_PREPARED = 2,
    SLOT_ACTIVE = 3,
    SLOT_DONE = 4,
    SLOT_CANCELLED = 5
};

/* progress bits, written by render */
enum { PROGRESS_FIRST = 1u, PROGRESS_FINAL = 2u };

/* emitted bits, control-private */
enum { EMITTED_FIRST = 1u, EMITTED_FINAL = 2u, EMITTED_TERMINAL = 4u };

enum { PHASE_PRE = 0, PHASE_FRAME = 1, PHASE_TAIL = 2 };

#define NO_PCM UINT32_MAX

typedef struct tx_slot {
    /* Written by control before the ACCEPTED/PREPARED release store. */
    uint64_t seq;
    cyrinx_profile_v2_t profile;
    uint8_t *payload;
    uint64_t payload_len;
    uint64_t frame_samples;
    uint64_t start_by; /* on the renderer's caller's clock; 0 for any time */
    const float *pcm;
    uint32_t pcm_index;
    uint32_t profile_id;

    _Atomic uint32_t state;
    _Atomic uint32_t cancel_requested;
    _Atomic uint32_t progress;

    /* Written by render before the progress/DONE release stores. */
    uint64_t first_index;
    uint64_t final_index;
    uint64_t end_index;
    uint64_t rendered_count;
    uint32_t outcome; /* CYRINX_STREAM_TX_EVENT_COMPLETED or _CANCELLED */
    uint32_t pre_kind;
    uint32_t pre_samples;

    /* Control-private. */
    uint32_t emitted;
    uint32_t unread_events;
} tx_slot;

struct cyrinx_stream_tx {
    cyrinx_stream_tx_config_t config;
    uint64_t context_bytes;
    uint32_t capacity;
    uint32_t max_frame_samples;
    uint32_t max_payload_bytes;
    uint32_t event_capacity;
    tx_slot *slots;
    float *pcm_base;
    uint32_t *pcm_owner_free; /* 1 = free, control-private */
    cyrinx_stream_tx_event_t *events;

    /* Shared positions and counters. */
    _Atomic uint64_t tail;             /* control writes */
    _Atomic uint64_t head;             /* render writes */
    _Atomic uint64_t samples_rendered; /* render writes */
    _Atomic uint64_t active_message;   /* render writes */
    _Atomic uint64_t underrun_samples;
    _Atomic uint64_t underrun_episodes;
    _Atomic uint64_t idle_samples;
    _Atomic uint32_t render_state;
    _Atomic uint32_t in_render;

    /* Control-private. */
    uint64_t harvest;      /* oldest slot not yet reclaimed */
    uint64_t prep_cursor;  /* next slot to consider for prepare */
    uint64_t queued_bytes; /* payload bytes of non-terminal messages */
    uint64_t messages_accepted;
    uint64_t messages_completed;
    uint64_t messages_cancelled;
    uint64_t event_sequence;
    uint32_t event_read;
    uint32_t event_count;

    /* Render-private. */
    uint64_t clock;
    uint64_t r_head;
    tx_slot *active;
    uint32_t phase;
    uint64_t pos;
    uint64_t pre_len;
    uint32_t prev_profile_id;
    bool has_prev;
    bool was_idle;
    bool in_underrun;
};

/* The documented context_bytes bound: every region is rounded up to 64
 * bytes once, and the prepared-slot free list (at most 16 words) shares the
 * fixed term. */
_Static_assert(sizeof(tx_slot) + CYRINX_STREAM_TX_EVENTS_PER_MESSAGE * sizeof(cyrinx_stream_tx_event_t) <=
                   CYRINX_STREAM_TX_PER_MESSAGE_BYTES,
               "per-message bytes");
_Static_assert(sizeof(struct cyrinx_stream_tx) + 6 * 64 +
                       CYRINX_STREAM_TX_MAX_PREPARED_SLOTS * sizeof(uint32_t) <=
                   CYRINX_STREAM_TX_FIXED_BYTES,
               "fixed bytes");

/* ---------------- helpers ---------------- */

static tx_slot *slot_at(cyrinx_stream_tx_t *tx, uint64_t seq) {
    return &tx->slots[seq % tx->capacity];
}

/* Frame and payload sizes of a validated v2 profile, from the encoder's own
 * capacity query so the sizes cannot drift from what prepare produces. */
static bool profile_sizes(const cyrinx_profile_v2_t *profile, uint64_t *frame_samples,
                          uint64_t *payload_bytes) {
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
    *payload_bytes = result.payload_bytes_required;
    return true;
}

static bool config_valid(const cyrinx_stream_tx_config_t *c) {
    if (!cyrinx_abi_accepts(c, CYRINX_STREAM_TX_CONFIG_V1_SIZE, CYRINX_STREAM_TX_CONFIG_ABI_VERSION)) {
        return false;
    }
    if (c->max_queue_messages < 1 || c->max_queue_messages > CYRINX_STREAM_TX_MAX_QUEUE_MESSAGES) {
        return false;
    }
    uint32_t prepared_max = c->max_queue_messages < CYRINX_STREAM_TX_MAX_PREPARED_SLOTS
                                ? c->max_queue_messages
                                : CYRINX_STREAM_TX_MAX_PREPARED_SLOTS;
    if (c->prepared_slots < 1 || c->prepared_slots > prepared_max) {
        return false;
    }
    if (c->max_queue_bytes < 1 || c->max_queue_bytes > CYRINX_STREAM_TX_MAX_QUEUE_BYTES) {
        return false;
    }
    if (c->lead_in_samples > CYRINX_STREAM_TX_MAX_PAD_SAMPLES ||
        c->gap_samples > CYRINX_STREAM_TX_MAX_PAD_SAMPLES ||
        c->transition_gap_samples > CYRINX_STREAM_TX_MAX_PAD_SAMPLES ||
        c->tail_samples > CYRINX_STREAM_TX_MAX_PAD_SAMPLES) {
        return false;
    }
    if (c->transition_gap_samples < c->gap_samples) {
        return false;
    }
    return c->reserved0 == 0 && c->reserved1 == 0;
}

static size_t align_up(size_t n) {
    return (n + 63u) & ~(size_t)63u;
}

/* ---------------- events (control thread only) ---------------- */

static void push_event(cyrinx_stream_tx_t *tx, tx_slot *slot, uint32_t kind, uint64_t sample_index,
                       uint64_t rendered_first, uint64_t rendered_count) {
    /* Cannot fail: a slot holds at most EVENTS_PER_MESSAGE events and is not
     * reclaimed while any of them is unread. */
    uint32_t index = (tx->event_read + tx->event_count) % tx->event_capacity;
    cyrinx_stream_tx_event_t *event = &tx->events[index];
    memset(event, 0, sizeof(*event));
    event->struct_size = CYRINX_STREAM_TX_EVENT_V1_SIZE;
    event->abi_version = CYRINX_STREAM_TX_EVENT_ABI_VERSION;
    event->kind = kind;
    event->profile_id = slot->profile_id;
    event->message = slot->seq + 1;
    event->sequence = ++tx->event_sequence;
    event->sample_index = sample_index;
    event->rendered_first = rendered_first;
    event->rendered_count = rendered_count;
    event->frame_samples = slot->frame_samples;
    event->preamble_samples = CYRINX_STREAM_TX_FRAME_PREAMBLE_SAMPLES;
    event->tail_samples = tx->config.tail_samples;
    if (kind != CYRINX_STREAM_TX_EVENT_ACCEPTED) {
        event->pre_kind = slot->pre_kind;
        event->pre_samples = slot->pre_samples;
    }
    tx->event_count++;
    slot->unread_events++;
}

static void release_pcm(cyrinx_stream_tx_t *tx, tx_slot *slot) {
    if (slot->pcm_index != NO_PCM) {
        tx->pcm_owner_free[slot->pcm_index] = 1;
        slot->pcm_index = NO_PCM;
        slot->pcm = NULL;
    }
}

static void mark_terminal(cyrinx_stream_tx_t *tx, tx_slot *slot, bool completed) {
    slot->emitted |= EMITTED_TERMINAL;
    tx->queued_bytes -= slot->payload_len;
    if (completed) {
        tx->messages_completed++;
    } else {
        tx->messages_cancelled++;
    }
    release_pcm(tx, slot);
}

/* Turn what render has published into events, release prepared-frame slots
 * render has finished with, and reclaim queue slots that are fully done. */
static void harvest(cyrinx_stream_tx_t *tx) {
    uint64_t tail = atomic_load_explicit(&tx->tail, memory_order_relaxed); /* control wrote it */
    for (uint64_t seq = tx->harvest; seq < tail; ++seq) {
        tx_slot *slot = slot_at(tx, seq);
        if (slot->emitted & EMITTED_TERMINAL) {
            continue;
        }
        uint32_t state = atomic_load_explicit(&slot->state, memory_order_acquire);
        if (state != SLOT_ACTIVE && state != SLOT_DONE) {
            /* Render reaches slots in order, so no later slot has started. */
            break;
        }
        uint32_t progress = atomic_load_explicit(&slot->progress, memory_order_acquire);
        if ((progress & PROGRESS_FIRST) && !(slot->emitted & EMITTED_FIRST)) {
            slot->emitted |= EMITTED_FIRST;
            push_event(tx, slot, CYRINX_STREAM_TX_EVENT_FIRST_SAMPLE, slot->first_index, 0, 0);
        }
        if ((progress & PROGRESS_FINAL) && !(slot->emitted & EMITTED_FINAL)) {
            slot->emitted |= EMITTED_FINAL;
            push_event(tx, slot, CYRINX_STREAM_TX_EVENT_FINAL_SAMPLE, slot->final_index, 0, 0);
            release_pcm(tx, slot);
        }
        if (state == SLOT_DONE) {
            bool completed = slot->outcome == CYRINX_STREAM_TX_EVENT_COMPLETED;
            push_event(tx, slot, slot->outcome, slot->end_index,
                       slot->rendered_count > 0 ? slot->first_index : 0, slot->rendered_count);
            mark_terminal(tx, slot, completed);
        } else {
            break; /* ACTIVE: nothing after it has started */
        }
    }

    uint64_t head = atomic_load_explicit(&tx->head, memory_order_acquire);
    while (tx->harvest < tail && tx->harvest < head) {
        tx_slot *slot = slot_at(tx, tx->harvest);
        if (!(slot->emitted & EMITTED_TERMINAL) || slot->unread_events != 0) {
            break;
        }
        atomic_store_explicit(&slot->state, SLOT_FREE, memory_order_relaxed);
        tx->harvest++;
    }
    if (tx->prep_cursor < tx->harvest) {
        tx->prep_cursor = tx->harvest;
    }
}

/* Cancel a slot render has not started; the caller won the CAS. */
static void cancel_unstarted(cyrinx_stream_tx_t *tx, tx_slot *slot) {
    slot->pre_kind = CYRINX_STREAM_TX_PRE_NONE;
    slot->pre_samples = 0;
    uint64_t now = atomic_load_explicit(&tx->samples_rendered, memory_order_acquire);
    push_event(tx, slot, CYRINX_STREAM_TX_EVENT_CANCELLED, now, 0, 0);
    mark_terminal(tx, slot, false);
}

/* ---------------- public API ---------------- */

cyrinx_abi_status_t cyrinx_stream_tx_create(const cyrinx_stream_tx_config_t *config,
                                            cyrinx_stream_tx_t **out_tx) {
    if (out_tx == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    *out_tx = NULL;
    if (config == NULL || !config_valid(config)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }

    /* Size storage for the largest registered v2 profile. */
    uint64_t max_frame = 0;
    uint64_t max_payload = 0;
    size_t count = cyrinx_profile_v2_get_count_all();
    for (size_t i = 0; i < count; ++i) {
        cyrinx_profile_v2_t profile;
        memset(&profile, 0, sizeof(profile));
        profile.struct_size = CYRINX_PROFILE_V2_SIZE;
        profile.abi_version = CYRINX_PROFILE_V2_ABI_VERSION;
        uint64_t frame = 0;
        uint64_t payload = 0;
        if (cyrinx_profile_v2_get_by_index_all(i, &profile) != CYRINX_STATUS_OK ||
            !profile_sizes(&profile, &frame, &payload)) {
            return CYRINX_STATUS_ERR_INTERNAL;
        }
        max_frame = frame > max_frame ? frame : max_frame;
        max_payload = payload > max_payload ? payload : max_payload;
    }
    if (max_frame == 0 || max_frame > UINT32_MAX || max_payload > UINT32_MAX) {
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    uint64_t slot_payload = max_payload < config->max_queue_bytes ? max_payload : config->max_queue_bytes;

    uint32_t capacity = config->max_queue_messages;
    uint32_t event_capacity = capacity * CYRINX_STREAM_TX_EVENTS_PER_MESSAGE;
    size_t off_slots = align_up(sizeof(cyrinx_stream_tx_t));
    size_t off_events = off_slots + align_up((size_t)capacity * sizeof(tx_slot));
    size_t off_free = off_events + align_up((size_t)event_capacity * sizeof(cyrinx_stream_tx_event_t));
    size_t off_payload = off_free + align_up((size_t)config->prepared_slots * sizeof(uint32_t));
    size_t off_pcm = off_payload + align_up((size_t)capacity * (size_t)slot_payload);
    size_t total = off_pcm + (size_t)config->prepared_slots * (size_t)max_frame * sizeof(float);

    /* Offsets are 64-byte multiples; malloc's alignment covers every member type. */
    size_t alloc_size = align_up(total);
    uint8_t *base = (uint8_t *)malloc(alloc_size);
    if (base == NULL) {
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    memset(base, 0, alloc_size);

    cyrinx_stream_tx_t *tx = (cyrinx_stream_tx_t *)base;
    tx->config = *config;
    tx->config.struct_size = CYRINX_STREAM_TX_CONFIG_V1_SIZE;
    tx->context_bytes = (uint64_t)alloc_size;
    tx->capacity = capacity;
    tx->max_frame_samples = (uint32_t)max_frame;
    tx->max_payload_bytes = (uint32_t)slot_payload;
    tx->event_capacity = event_capacity;
    tx->slots = (tx_slot *)(base + off_slots);
    tx->events = (cyrinx_stream_tx_event_t *)(base + off_events);
    tx->pcm_owner_free = (uint32_t *)(base + off_free);
    tx->pcm_base = (float *)(base + off_pcm);
    for (uint32_t i = 0; i < capacity; ++i) {
        tx->slots[i].payload = base + off_payload + (size_t)i * (size_t)slot_payload;
        tx->slots[i].pcm_index = NO_PCM;
        atomic_init(&tx->slots[i].state, SLOT_FREE);
        atomic_init(&tx->slots[i].cancel_requested, 0);
        atomic_init(&tx->slots[i].progress, 0);
    }
    for (uint32_t i = 0; i < config->prepared_slots; ++i) {
        tx->pcm_owner_free[i] = 1;
    }
    atomic_init(&tx->tail, 0);
    atomic_init(&tx->head, 0);
    atomic_init(&tx->samples_rendered, 0);
    atomic_init(&tx->active_message, 0);
    atomic_init(&tx->underrun_samples, 0);
    atomic_init(&tx->underrun_episodes, 0);
    atomic_init(&tx->idle_samples, 0);
    atomic_init(&tx->render_state, CYRINX_STREAM_TX_RENDER_IDLE);
    atomic_init(&tx->in_render, 0);
    tx->was_idle = true;
    *out_tx = tx;
    return CYRINX_STATUS_OK;
}

void cyrinx_stream_tx_destroy(cyrinx_stream_tx_t *tx) {
    free(tx);
}

cyrinx_abi_status_t cyrinx_stream_tx_enqueue(cyrinx_stream_tx_t *tx, const cyrinx_profile_v2_t *profile,
                                             const uint8_t *payload, size_t payload_len,
                                             uint64_t *out_message) {
    return cyrinx_internal_stream_tx_enqueue(tx, profile, payload, payload_len, 0, out_message);
}

cyrinx_abi_status_t cyrinx_internal_stream_tx_enqueue(cyrinx_stream_tx_t *tx,
                                                      const cyrinx_profile_v2_t *profile,
                                                      const uint8_t *payload, size_t payload_len,
                                                      uint64_t start_by, uint64_t *out_message) {
    if (tx == NULL || profile == NULL || out_message == NULL || (payload == NULL && payload_len != 0)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_abi_status_t status = cyrinx_profile_v2_validate(profile);
    if (status != CYRINX_STATUS_OK) {
        return status;
    }
    cyrinx_profile_v2_t registered;
    memset(&registered, 0, sizeof(registered));
    registered.struct_size = CYRINX_PROFILE_V2_SIZE;
    registered.abi_version = CYRINX_PROFILE_V2_ABI_VERSION;
    if (cyrinx_profile_v2_get_by_id_all(profile->id, &registered) != CYRINX_STATUS_OK ||
        registered.payload_scrambler != profile->payload_scrambler ||
        memcmp(registered.identity_sha256, profile->identity_sha256, 32) != 0) {
        return CYRINX_STATUS_ERR_UNSUPPORTED;
    }
    uint64_t frame_samples = 0;
    uint64_t payload_bytes = 0;
    if (!profile_sizes(&registered, &frame_samples, &payload_bytes) ||
        frame_samples > tx->max_frame_samples) {
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    if ((uint64_t)payload_len > payload_bytes || (uint64_t)payload_len > tx->config.max_queue_bytes) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }

    harvest(tx);
    uint64_t tail = atomic_load_explicit(&tx->tail, memory_order_relaxed);
    if (tail - tx->harvest >= tx->capacity ||
        tx->queued_bytes + (uint64_t)payload_len > tx->config.max_queue_bytes) {
        return CYRINX_STREAM_TX_STATUS_QUEUE_FULL;
    }

    tx_slot *slot = slot_at(tx, tail);
    slot->seq = tail;
    slot->profile = registered;
    if (payload_len > 0) {
        memcpy(slot->payload, payload, payload_len);
    }
    slot->payload_len = (uint64_t)payload_len;
    slot->frame_samples = frame_samples;
    slot->start_by = start_by;
    slot->pcm = NULL;
    slot->pcm_index = NO_PCM;
    slot->profile_id = registered.id;
    slot->first_index = 0;
    slot->final_index = 0;
    slot->end_index = 0;
    slot->rendered_count = 0;
    slot->outcome = 0;
    slot->pre_kind = CYRINX_STREAM_TX_PRE_NONE;
    slot->pre_samples = 0;
    slot->emitted = 0;
    slot->unread_events = 0;
    atomic_store_explicit(&slot->cancel_requested, 0, memory_order_relaxed);
    atomic_store_explicit(&slot->progress, 0, memory_order_relaxed);

    /* Read the clock before publishing, so render cannot place the message's
     * first sample before the reported acceptance index. */
    uint64_t accepted_at = atomic_load_explicit(&tx->samples_rendered, memory_order_acquire);
    atomic_store_explicit(&slot->state, SLOT_ACCEPTED, memory_order_release);
    atomic_store_explicit(&tx->tail, tail + 1, memory_order_release);

    tx->queued_bytes += (uint64_t)payload_len;
    tx->messages_accepted++;
    push_event(tx, slot, CYRINX_STREAM_TX_EVENT_ACCEPTED, accepted_at, 0, 0);
    *out_message = tail + 1;
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_stream_tx_prepare(cyrinx_stream_tx_t *tx, uint64_t *out_message) {
    if (tx == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    harvest(tx);
    uint64_t tail = atomic_load_explicit(&tx->tail, memory_order_relaxed);
    while (tx->prep_cursor < tail && atomic_load_explicit(&slot_at(tx, tx->prep_cursor)->state,
                                                          memory_order_acquire) != SLOT_ACCEPTED) {
        tx->prep_cursor++;
    }
    if (tx->prep_cursor >= tail) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    uint32_t pcm_index = NO_PCM;
    for (uint32_t i = 0; i < tx->config.prepared_slots; ++i) {
        if (tx->pcm_owner_free[i]) {
            pcm_index = i;
            break;
        }
    }
    if (pcm_index == NO_PCM) {
        return CYRINX_STATUS_ERR_BUSY;
    }
    tx_slot *slot = slot_at(tx, tx->prep_cursor);
    float *pcm = tx->pcm_base + (size_t)pcm_index * (size_t)tx->max_frame_samples;
    static const uint8_t empty = 0;
    cyrinx_batch_result_t result;
    memset(&result, 0, sizeof(result));
    result.struct_size = CYRINX_BATCH_RESULT_V1_SIZE;
    result.abi_version = CYRINX_BATCH_RESULT_ABI_VERSION;
    cyrinx_abi_status_t status =
        cyrinx_batch_encode_v2(&slot->profile, slot->payload_len > 0 ? slot->payload : &empty,
                               (size_t)slot->payload_len, pcm, tx->max_frame_samples, &result);
    if (status != CYRINX_STATUS_OK || result.samples_produced != slot->frame_samples) {
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    tx->pcm_owner_free[pcm_index] = 0;
    slot->pcm = pcm;
    slot->pcm_index = pcm_index;
    /* Only this thread moves a slot out of ACCEPTED, so a plain release store suffices. */
    atomic_store_explicit(&slot->state, SLOT_PREPARED, memory_order_release);
    tx->prep_cursor++;
    if (out_message != NULL) {
        *out_message = slot->seq + 1;
    }
    return CYRINX_STATUS_OK;
}

/* ---------------- render-side helpers (render thread, or reset with render quiescent) ----------------
 * REALTIME PATH BEGIN: from here to REALTIME PATH END, finish_active and
 * cyrinx_stream_tx_render are audited by Tests/CyrinxTests/CyrinxStreamTXTests.swift
 * for forbidden calls. Only memcpy, memset and C11 atomics may appear here. */

static void finish_active(cyrinx_stream_tx_t *tx, uint64_t at, bool completed) {
    tx_slot *slot = tx->active;
    uint32_t progress = atomic_load_explicit(&slot->progress, memory_order_relaxed);
    if (completed) {
        slot->rendered_count = slot->frame_samples;
    } else if (!(progress & PROGRESS_FIRST)) {
        slot->rendered_count = 0;
    } else if (tx->phase == PHASE_FRAME) {
        slot->rendered_count = tx->pos;
    } else {
        slot->rendered_count = slot->frame_samples;
    }
    slot->end_index = at;
    slot->outcome = completed ? CYRINX_STREAM_TX_EVENT_COMPLETED : CYRINX_STREAM_TX_EVENT_CANCELLED;
    /* Read everything needed from the slot first: once head passes it, control may reclaim and
     * reuse it. */
    uint32_t profile_id = slot->profile_id;
    atomic_store_explicit(&slot->state, SLOT_DONE, memory_order_release);
    tx->r_head++;
    atomic_store_explicit(&tx->head, tx->r_head, memory_order_release);
    tx->active = NULL;
    atomic_store_explicit(&tx->active_message, 0, memory_order_relaxed);
    if (completed) {
        tx->prev_profile_id = profile_id;
        tx->has_prev = true;
    } else {
        /* A cut frame restarts the stream: the next message gets its lead-in. */
        tx->was_idle = true;
    }
}

/* Whether a message whose lead-in began `silence` samples before now began too late. */
static bool starts_late(const tx_slot *slot, uint64_t now, const _Atomic uint64_t *other, uint64_t silence) {
    if (slot->start_by == 0) {
        return false;
    }
    uint64_t heard = other != NULL ? atomic_load_explicit(other, memory_order_acquire) : 0;
    return (heard > now ? heard : now) > slot->start_by + silence;
}

cyrinx_abi_status_t cyrinx_stream_tx_render(cyrinx_stream_tx_t *tx, float *out, size_t sample_count) {
    return cyrinx_internal_stream_tx_render(tx, out, sample_count, 0, NULL);
}

cyrinx_abi_status_t cyrinx_internal_stream_tx_render(cyrinx_stream_tx_t *tx, float *out, size_t sample_count,
                                                     uint64_t offset, const _Atomic uint64_t *other) {
    if (tx == NULL || (out == NULL && sample_count != 0)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    atomic_store_explicit(&tx->in_render, 1, memory_order_seq_cst);
    const uint64_t clock = tx->clock;
    /* One snapshot of the queue per call: a message accepted during the call waits for the next
     * call, so the number of cancelled slots skipped here is bounded by the queue capacity. */
    const uint64_t tail = atomic_load_explicit(&tx->tail, memory_order_acquire);
    size_t i = 0;
    /* Only render writes render_state; a call that renders nothing leaves it as it was. */
    uint32_t state = atomic_load_explicit(&tx->render_state, memory_order_relaxed);
    for (;;) {
        if (tx->active == NULL) {
            if (i >= sample_count) {
                break;
            }
            if (tx->r_head == tail) {
                size_t k = sample_count - i;
                memset(out + i, 0, k * sizeof(float));
                i += k;
                atomic_fetch_add_explicit(&tx->idle_samples, k, memory_order_relaxed);
                tx->was_idle = true;
                tx->in_underrun = false;
                state = CYRINX_STREAM_TX_RENDER_IDLE;
                break;
            }
            tx_slot *slot = &tx->slots[tx->r_head % tx->capacity];
            uint32_t slot_state = atomic_load_explicit(&slot->state, memory_order_acquire);
            if (slot_state == SLOT_CANCELLED) {
                tx->r_head++;
                atomic_store_explicit(&tx->head, tx->r_head, memory_order_release);
                continue;
            }
            if (slot_state == SLOT_ACCEPTED) {
                size_t k = sample_count - i;
                memset(out + i, 0, k * sizeof(float));
                i += k;
                atomic_fetch_add_explicit(&tx->underrun_samples, k, memory_order_relaxed);
                if (!tx->in_underrun) {
                    atomic_fetch_add_explicit(&tx->underrun_episodes, 1, memory_order_relaxed);
                    tx->in_underrun = true;
                }
                state = CYRINX_STREAM_TX_RENDER_UNDERRUN;
                break;
            }
            uint32_t expected = SLOT_PREPARED;
            if (!atomic_compare_exchange_strong_explicit(&slot->state, &expected, SLOT_ACTIVE,
                                                         memory_order_acq_rel, memory_order_acquire)) {
                continue; /* control cancelled it first */
            }
            tx->in_underrun = false;
            tx->active = slot;
            tx->phase = PHASE_PRE;
            tx->pos = 0;
            if (tx->was_idle || !tx->has_prev) {
                slot->pre_kind = CYRINX_STREAM_TX_PRE_LEAD_IN;
                tx->pre_len = tx->config.lead_in_samples;
            } else if (tx->prev_profile_id == slot->profile_id) {
                slot->pre_kind = CYRINX_STREAM_TX_PRE_GAP;
                tx->pre_len = tx->config.gap_samples;
            } else {
                slot->pre_kind = CYRINX_STREAM_TX_PRE_TRANSITION;
                tx->pre_len = tx->config.transition_gap_samples;
            }
            slot->pre_samples = (uint32_t)tx->pre_len;
            tx->was_idle = false;
            atomic_store_explicit(&tx->active_message, slot->seq + 1, memory_order_relaxed);
            if (starts_late(slot, clock + i + offset, other, 0)) {
                finish_active(tx, clock + i, false); /* too late to begin */
                continue;
            }
        }

        tx_slot *slot = tx->active;
        if (atomic_load_explicit(&slot->cancel_requested, memory_order_acquire)) {
            finish_active(tx, clock + i, false);
            continue;
        }
        size_t room = sample_count - i;
        if (tx->phase == PHASE_PRE) {
            state = CYRINX_STREAM_TX_RENDER_PRE;
            uint64_t left = tx->pre_len - tx->pos;
            size_t k = left < room ? (size_t)left : room;
            if (k != 0) { /* out may be NULL when sample_count is 0 */
                memset(out + i, 0, k * sizeof(float));
            }
            i += k;
            tx->pos += k;
            if (tx->pos == tx->pre_len) {
                tx->phase = PHASE_FRAME;
                tx->pos = 0;
            } else {
                break;
            }
        } else if (tx->phase == PHASE_FRAME) {
            state = CYRINX_STREAM_TX_RENDER_FRAME;
            if (room == 0) {
                break;
            }
            if (tx->pos == 0 && starts_late(slot, clock + i + offset, other, tx->pre_len)) {
                finish_active(tx, clock + i, false); /* stalled during the silence */
                continue;
            }
            if (tx->pos == 0) {
                slot->first_index = clock + i;
                atomic_store_explicit(&slot->progress, PROGRESS_FIRST, memory_order_release);
            }
            uint64_t left = slot->frame_samples - tx->pos;
            size_t k = left < room ? (size_t)left : room;
            memcpy(out + i, slot->pcm + tx->pos, k * sizeof(float));
            i += k;
            tx->pos += k;
            if (tx->pos == slot->frame_samples) {
                slot->final_index = clock + i - 1;
                /* After this store render no longer reads slot->pcm. */
                atomic_store_explicit(&slot->progress, PROGRESS_FIRST | PROGRESS_FINAL, memory_order_release);
                tx->phase = PHASE_TAIL;
                tx->pos = 0;
            }
        } else {
            state = CYRINX_STREAM_TX_RENDER_TAIL;
            uint64_t left = tx->config.tail_samples - tx->pos;
            size_t k = left < room ? (size_t)left : room;
            if (k != 0) {
                memset(out + i, 0, k * sizeof(float));
            }
            i += k;
            tx->pos += k;
            if (tx->pos == tx->config.tail_samples) {
                finish_active(tx, clock + i, true);
            } else {
                break;
            }
        }
    }
    tx->clock = clock + sample_count;
    atomic_store_explicit(&tx->samples_rendered, tx->clock, memory_order_release);
    atomic_store_explicit(&tx->render_state, state, memory_order_relaxed);
    atomic_store_explicit(&tx->in_render, 0, memory_order_release);
    return CYRINX_STATUS_OK;
}
/* REALTIME PATH END */

static cyrinx_abi_status_t cancel_seq(cyrinx_stream_tx_t *tx, uint64_t seq) {
    tx_slot *slot = slot_at(tx, seq);
    if (slot->emitted & EMITTED_TERMINAL) {
        return CYRINX_STATUS_ERR_STATE;
    }
    uint32_t expected = SLOT_ACCEPTED;
    if (atomic_compare_exchange_strong_explicit(&slot->state, &expected, SLOT_CANCELLED, memory_order_acq_rel,
                                                memory_order_acquire)) {
        cancel_unstarted(tx, slot);
        return CYRINX_STATUS_OK;
    }
    expected = SLOT_PREPARED;
    if (atomic_compare_exchange_strong_explicit(&slot->state, &expected, SLOT_CANCELLED, memory_order_acq_rel,
                                                memory_order_acquire)) {
        cancel_unstarted(tx, slot);
        return CYRINX_STATUS_OK;
    }
    /* ACTIVE or DONE: render owns the outcome. */
    atomic_store_explicit(&slot->cancel_requested, 1, memory_order_release);
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_stream_tx_cancel(cyrinx_stream_tx_t *tx, uint64_t message) {
    if (tx == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    harvest(tx);
    uint64_t tail = atomic_load_explicit(&tx->tail, memory_order_relaxed);
    if (message == 0 || message - 1 < tx->harvest || message - 1 >= tail) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    cyrinx_abi_status_t status = cancel_seq(tx, message - 1);
    harvest(tx);
    return status;
}

cyrinx_abi_status_t cyrinx_stream_tx_flush(cyrinx_stream_tx_t *tx, uint32_t *out_cancelled) {
    if (tx == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    harvest(tx);
    uint64_t tail = atomic_load_explicit(&tx->tail, memory_order_relaxed);
    uint32_t cancelled = 0;
    for (uint64_t seq = tx->harvest; seq < tail; ++seq) {
        if (cancel_seq(tx, seq) == CYRINX_STATUS_OK) {
            cancelled++;
        }
    }
    harvest(tx);
    if (out_cancelled != NULL) {
        *out_cancelled = cancelled;
    }
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_stream_tx_poll_event(cyrinx_stream_tx_t *tx, cyrinx_stream_tx_event_t *out_event) {
    if (tx == NULL ||
        !cyrinx_abi_accepts(out_event, CYRINX_STREAM_TX_EVENT_V1_SIZE, CYRINX_STREAM_TX_EVENT_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    harvest(tx);
    if (tx->event_count == 0) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    const cyrinx_stream_tx_event_t *event = &tx->events[tx->event_read];
    uint32_t caller_size = out_event->struct_size;
    memcpy(out_event, event, CYRINX_STREAM_TX_EVENT_V1_SIZE);
    out_event->struct_size = caller_size;
    tx->event_read = (tx->event_read + 1) % tx->event_capacity;
    tx->event_count--;
    slot_at(tx, event->message - 1)->unread_events--;
    harvest(tx);
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_stream_tx_snapshot(cyrinx_stream_tx_t *tx,
                                              cyrinx_stream_tx_snapshot_t *out_snapshot) {
    if (tx == NULL || !cyrinx_abi_accepts(out_snapshot, CYRINX_STREAM_TX_SNAPSHOT_V1_SIZE,
                                          CYRINX_STREAM_TX_SNAPSHOT_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    harvest(tx);
    cyrinx_stream_tx_snapshot_t s;
    memset(&s, 0, sizeof(s));
    s.struct_size = out_snapshot->struct_size;
    s.abi_version = CYRINX_STREAM_TX_SNAPSHOT_ABI_VERSION;
    s.render_state = atomic_load_explicit(&tx->render_state, memory_order_relaxed);
    s.queued_messages = (uint32_t)(atomic_load_explicit(&tx->tail, memory_order_relaxed) - tx->harvest);
    s.samples_rendered = atomic_load_explicit(&tx->samples_rendered, memory_order_acquire);
    s.active_message = atomic_load_explicit(&tx->active_message, memory_order_relaxed);
    s.queued_bytes = tx->queued_bytes;
    s.messages_accepted = tx->messages_accepted;
    s.messages_completed = tx->messages_completed;
    s.messages_cancelled = tx->messages_cancelled;
    s.underrun_samples = atomic_load_explicit(&tx->underrun_samples, memory_order_relaxed);
    s.underrun_episodes = atomic_load_explicit(&tx->underrun_episodes, memory_order_relaxed);
    s.idle_samples = atomic_load_explicit(&tx->idle_samples, memory_order_relaxed);
    s.context_bytes = tx->context_bytes;
    for (uint32_t i = 0; i < tx->config.prepared_slots; ++i) {
        s.prepared_in_use += tx->pcm_owner_free[i] ? 0u : 1u;
    }
    s.events_pending = tx->event_count;
    s.event_capacity = tx->event_capacity;
    s.max_frame_samples = tx->max_frame_samples;
    s.max_payload_bytes = tx->max_payload_bytes;
    memcpy(out_snapshot, &s, CYRINX_STREAM_TX_SNAPSHOT_V1_SIZE);
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_stream_tx_reset(cyrinx_stream_tx_t *tx) {
    if (tx == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    if (atomic_load_explicit(&tx->in_render, memory_order_seq_cst)) {
        return CYRINX_STATUS_ERR_BUSY;
    }
    harvest(tx);
    if (tx->active != NULL) {
        finish_active(tx, tx->clock, false);
    }
    uint64_t tail = atomic_load_explicit(&tx->tail, memory_order_relaxed);
    for (uint64_t seq = tx->r_head; seq < tail; ++seq) {
        (void)cancel_seq(tx, seq);
    }
    tx->r_head = tail;
    atomic_store_explicit(&tx->head, tail, memory_order_release);
    tx->was_idle = true;
    tx->has_prev = false;
    tx->in_underrun = false;
    tx->phase = PHASE_PRE;
    tx->pos = 0;
    atomic_store_explicit(&tx->render_state, CYRINX_STREAM_TX_RENDER_IDLE, memory_order_relaxed);
    atomic_store_explicit(&tx->active_message, 0, memory_order_relaxed);
    harvest(tx);
    return CYRINX_STATUS_OK;
}
