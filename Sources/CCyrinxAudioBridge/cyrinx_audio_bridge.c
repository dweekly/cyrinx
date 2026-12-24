/* Real-time PCM bridge for the Apple audio adapter (C3-14). See
 * include/cyrinx_audio_bridge.h.
 *
 * Every counter is a relaxed C11 atomic written by exactly one side and read
 * by the control thread, so a snapshot is a set of individually exact values,
 * not one instant. The capture thread's continuity state (expected device
 * time, frames dropped while disarmed) is plain data owned by that thread.
 * The receiver and transmitter pointers are written only while disarmed with
 * no call in progress, and published by the release store in arm.
 *
 * Timing anchors are written by one real-time thread each, under a sequence
 * counter that is odd while a write is in progress. Every field is an atomic,
 * so a reader on another thread never races; it retries until it sees the
 * same even counter before and after reading.
 */
#include "cyrinx_audio_bridge.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

_Static_assert(ATOMIC_INT_LOCK_FREE == 2, "32-bit atomics must be lock-free");
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "64-bit atomics must be lock-free");

#define MAX_SCRATCH_FRAMES 1048576u

enum {
    C_CAPTURE_CALLBACKS,
    C_CAPTURE_FRAMES,
    C_CAPTURE_DISARMED_FRAMES,
    C_CAPTURE_OVERFLOW_CALLS,
    C_CAPTURE_TS_GAPS,
    C_CAPTURE_TS_GAP_FRAMES,
    C_CAPTURE_TS_BACKSTEPS,
    C_CAPTURE_BREAKS,
    C_CAPTURE_DROPPED_CALLS,
    C_CAPTURE_DEVICE_ERRORS,
    C_CAPTURE_CLIPPED_0,
    C_CAPTURE_CLIPPED_1,
    C_CAPTURE_NONFINITE,
    C_CAPTURE_DUPLICATED,
    C_CAPTURE_MAX_FRAMES,
    C_RENDER_CALLBACKS,
    C_RENDER_FRAMES,
    C_RENDER_SILENT_FRAMES,
    C_RENDER_ERRORS,
    C_RENDER_CLIPPED,
    C_RENDER_MAX_FRAMES,
    C_NOTICES_POSTED,
    C_COUNT
};

typedef struct anchor_slot {
    _Atomic uint64_t sequence; /* odd while the owning real-time thread writes */
    _Atomic uint64_t calls;
    _Atomic uint64_t position;
    _Atomic uint64_t host_time;
    _Atomic uint64_t sample_time_bits; /* a double's bits */
    _Atomic uint32_t has_sample_time;
    _Atomic uint32_t frames;
} anchor_slot_t;

struct cyrinx_audio_bridge {
    uint32_t scratch_frames;
    float *capture_scratch; /* scratch_frames * 2, interleaved */
    float *render_scratch;  /* scratch_frames */

    /* Exclusive configuration, published by arm. */
    cyrinx_stream_rx_t *rx;
    cyrinx_stream_tx_t *tx;
    cyrinx_link_t *link; /* when set, used instead of rx and tx */
    uint32_t input_map[CYRINX_AUDIO_BRIDGE_MAX_CAPTURE_CHANNELS];

    _Atomic uint32_t armed;
    _Atomic uint32_t routing;
    _Atomic uint32_t break_requested;
    _Atomic uint32_t notices;
    _Atomic uint32_t overloads; /* overload notices not yet taken */
    _Atomic uint32_t active_calls;
    _Atomic uint64_t counters[C_COUNT];
    anchor_slot_t capture_anchor;
    anchor_slot_t render_anchor;

    /* Capture-thread state. */
    int capture_started;       /* an armed capture has pushed since attach */
    int has_expected_time;     /* expected_time is meaningful */
    double expected_time;      /* device time of the next frame */
    uint64_t missing_frames;   /* dropped while disarmed, not yet declared */
    uint64_t capture_position; /* the sink's capture clock: frames pushed or declared since attach */

    /* Render-thread state. */
    uint64_t render_position; /* the sink's render clock: frames it rendered since attach */
};

static void anchor_reset(anchor_slot_t *slot) {
    atomic_store_explicit(&slot->calls, 0, memory_order_relaxed);
    atomic_store_explicit(&slot->position, 0, memory_order_relaxed);
    atomic_store_explicit(&slot->host_time, 0, memory_order_relaxed);
    atomic_store_explicit(&slot->sample_time_bits, 0, memory_order_relaxed);
    atomic_store_explicit(&slot->has_sample_time, 0, memory_order_relaxed);
    atomic_store_explicit(&slot->frames, 0, memory_order_relaxed);
    atomic_store_explicit(&slot->sequence, 0, memory_order_release);
}

/* ---- BEGIN REAL-TIME ANCHOR WRITE ---- */

static void anchor_write(anchor_slot_t *slot, uint64_t position, uint64_t host_time, double sample_time,
                         int has_sample_time, size_t frames) {
    uint64_t sequence = atomic_load_explicit(&slot->sequence, memory_order_relaxed);
    atomic_store_explicit(&slot->sequence, sequence + 1u, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    uint64_t bits = 0;
    double value = has_sample_time ? sample_time : 0.0;
    memcpy(&bits, &value, sizeof bits);
    uint64_t calls = atomic_load_explicit(&slot->calls, memory_order_relaxed);
    atomic_store_explicit(&slot->calls, calls + 1u, memory_order_relaxed);
    atomic_store_explicit(&slot->position, position, memory_order_relaxed);
    atomic_store_explicit(&slot->host_time, host_time, memory_order_relaxed);
    atomic_store_explicit(&slot->sample_time_bits, bits, memory_order_relaxed);
    atomic_store_explicit(&slot->has_sample_time, has_sample_time ? 1u : 0u, memory_order_relaxed);
    atomic_store_explicit(&slot->frames, frames > UINT32_MAX ? UINT32_MAX : (uint32_t)frames,
                          memory_order_relaxed);
    atomic_store_explicit(&slot->sequence, sequence + 2u, memory_order_release);
}

/* ---- END REAL-TIME ANCHOR WRITE ---- */

/* Bounded retries: a writer holds a slot for a few stores per audio callback. */
#define ANCHOR_READ_TRIES 4096

static int anchor_read(const anchor_slot_t *const_slot, cyrinx_audio_bridge_anchor_t *out) {
    anchor_slot_t *slot = (anchor_slot_t *)const_slot;
    for (int attempt = 0; attempt < ANCHOR_READ_TRIES; attempt++) {
        uint64_t before = atomic_load_explicit(&slot->sequence, memory_order_acquire);
        if (before & 1u)
            continue;
        cyrinx_audio_bridge_anchor_t copy;
        memset(&copy, 0, sizeof copy);
        copy.calls = atomic_load_explicit(&slot->calls, memory_order_relaxed);
        copy.position = atomic_load_explicit(&slot->position, memory_order_relaxed);
        copy.host_time = atomic_load_explicit(&slot->host_time, memory_order_relaxed);
        uint64_t bits = atomic_load_explicit(&slot->sample_time_bits, memory_order_relaxed);
        memcpy(&copy.sample_time, &bits, sizeof bits);
        copy.has_sample_time = atomic_load_explicit(&slot->has_sample_time, memory_order_relaxed);
        copy.frames = atomic_load_explicit(&slot->frames, memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
        uint64_t after = atomic_load_explicit(&slot->sequence, memory_order_relaxed);
        if (before == after) {
            *out = copy;
            return 0;
        }
    }
    memset(out, 0, sizeof(*out));
    return -1;
}

static void bump(cyrinx_audio_bridge_t *bridge, int index, uint64_t value) {
    atomic_fetch_add_explicit(&bridge->counters[index], value, memory_order_relaxed);
}

static void raise_max(cyrinx_audio_bridge_t *bridge, int index, uint64_t value) {
    uint64_t current = atomic_load_explicit(&bridge->counters[index], memory_order_relaxed);
    while (value > current &&
           !atomic_compare_exchange_weak_explicit(&bridge->counters[index], &current, value,
                                                  memory_order_relaxed, memory_order_relaxed)) {
    }
}

cyrinx_audio_bridge_t *cyrinx_audio_bridge_create(uint32_t scratch_frames) {
    if (scratch_frames == 0 || scratch_frames > MAX_SCRATCH_FRAMES)
        return NULL;
    cyrinx_audio_bridge_t *bridge = calloc(1, sizeof(*bridge));
    if (bridge == NULL)
        return NULL;
    bridge->scratch_frames = scratch_frames;
    bridge->capture_scratch =
        calloc((size_t)scratch_frames * CYRINX_AUDIO_BRIDGE_MAX_CAPTURE_CHANNELS, sizeof(float));
    bridge->render_scratch = calloc(scratch_frames, sizeof(float));
    if (bridge->capture_scratch == NULL || bridge->render_scratch == NULL) {
        cyrinx_audio_bridge_destroy(bridge);
        return NULL;
    }
    bridge->input_map[0] = 0;
    bridge->input_map[1] = CYRINX_AUDIO_BRIDGE_NO_CHANNEL;
    atomic_init(&bridge->armed, 0);
    atomic_init(&bridge->routing, 1u);
    atomic_init(&bridge->break_requested, 0);
    atomic_init(&bridge->notices, 0);
    atomic_init(&bridge->overloads, 0);
    atomic_init(&bridge->active_calls, 0);
    for (int i = 0; i < C_COUNT; i++)
        atomic_init(&bridge->counters[i], 0);
    anchor_reset(&bridge->capture_anchor);
    anchor_reset(&bridge->render_anchor);
    return bridge;
}

void cyrinx_audio_bridge_destroy(cyrinx_audio_bridge_t *bridge) {
    if (bridge == NULL)
        return;
    free(bridge->capture_scratch);
    free(bridge->render_scratch);
    free(bridge);
}

/* Exclusive: a newly attached capture sink continues from its own clock, so
 * anchors share the positions of its events. */
static void reset_capture(cyrinx_audio_bridge_t *bridge, uint64_t position) {
    bridge->capture_started = 0;
    bridge->has_expected_time = 0;
    bridge->missing_frames = 0;
    bridge->capture_position = position;
    anchor_reset(&bridge->capture_anchor);
}

/* Exclusive: likewise for a newly attached render source. */
static void reset_render(cyrinx_audio_bridge_t *bridge, uint64_t position) {
    bridge->render_position = position;
    anchor_reset(&bridge->render_anchor);
}

/* The current capture and render clocks of the attached sink (0 when none).
 * Called only while no capture or render call is in progress. */
static uint64_t sink_capture_clock(const cyrinx_audio_bridge_t *bridge) {
    if (bridge->link != NULL) {
        cyrinx_link_snapshot_t snapshot;
        memset(&snapshot, 0, sizeof snapshot);
        snapshot.struct_size = CYRINX_LINK_SNAPSHOT_V1_SIZE;
        snapshot.abi_version = CYRINX_LINK_ABI_VERSION;
        return cyrinx_link_snapshot(bridge->link, &snapshot) == CYRINX_STATUS_OK ? snapshot.captured_samples
                                                                                 : 0;
    }
    if (bridge->rx != NULL) {
        cyrinx_stream_rx_snapshot_t snapshot;
        memset(&snapshot, 0, sizeof snapshot);
        snapshot.struct_size = CYRINX_STREAM_RX_SNAPSHOT_V1_SIZE;
        snapshot.abi_version = CYRINX_STREAM_RX_SNAPSHOT_ABI_VERSION;
        return cyrinx_stream_rx_snapshot(bridge->rx, &snapshot) == CYRINX_STATUS_OK
                   ? snapshot.producer_position
                   : 0;
    }
    return 0;
}

static uint64_t sink_render_clock(const cyrinx_audio_bridge_t *bridge) {
    if (bridge->link != NULL) {
        cyrinx_link_snapshot_t snapshot;
        memset(&snapshot, 0, sizeof snapshot);
        snapshot.struct_size = CYRINX_LINK_SNAPSHOT_V1_SIZE;
        snapshot.abi_version = CYRINX_LINK_ABI_VERSION;
        return cyrinx_link_snapshot(bridge->link, &snapshot) == CYRINX_STATUS_OK ? snapshot.rendered_samples
                                                                                 : 0;
    }
    if (bridge->tx != NULL) {
        cyrinx_stream_tx_snapshot_t snapshot;
        memset(&snapshot, 0, sizeof snapshot);
        snapshot.struct_size = CYRINX_STREAM_TX_SNAPSHOT_V1_SIZE;
        snapshot.abi_version = CYRINX_STREAM_TX_SNAPSHOT_ABI_VERSION;
        return cyrinx_stream_tx_snapshot(bridge->tx, &snapshot) == CYRINX_STATUS_OK
                   ? snapshot.samples_rendered
                   : 0;
    }
    return 0;
}

void cyrinx_audio_bridge_attach_rx(cyrinx_audio_bridge_t *bridge, cyrinx_stream_rx_t *rx) {
    bridge->rx = rx;
    reset_capture(bridge, sink_capture_clock(bridge));
}

void cyrinx_audio_bridge_attach_link(cyrinx_audio_bridge_t *bridge, cyrinx_link_t *link) {
    bridge->link = link;
    reset_capture(bridge, sink_capture_clock(bridge));
    reset_render(bridge, sink_render_clock(bridge));
}

/* The capture sink: the link when one is attached, else the receiver. */
static int sink_declare_gap(cyrinx_audio_bridge_t *bridge, cyrinx_stream_rx_t *rx, uint64_t frames) {
    return bridge->link != NULL ? cyrinx_link_declare_gap(bridge->link, frames)
                                : cyrinx_stream_rx_declare_gap(rx, frames);
}

static int sink_push(cyrinx_audio_bridge_t *bridge, cyrinx_stream_rx_t *rx, const float *samples,
                     size_t frames) {
    return bridge->link != NULL ? cyrinx_link_push_capture(bridge->link, samples, frames)
                                : cyrinx_stream_rx_push(rx, samples, frames);
}

void cyrinx_audio_bridge_attach_tx(cyrinx_audio_bridge_t *bridge, cyrinx_stream_tx_t *tx) {
    bridge->tx = tx;
    reset_render(bridge, sink_render_clock(bridge));
}

int cyrinx_audio_bridge_set_input_map(cyrinx_audio_bridge_t *bridge, uint32_t primary, uint32_t secondary) {
    if (primary == CYRINX_AUDIO_BRIDGE_NO_CHANNEL)
        return -1;
    bridge->input_map[0] = primary;
    bridge->input_map[1] = secondary;
    return 0;
}

void cyrinx_audio_bridge_set_routing(cyrinx_audio_bridge_t *bridge, uint32_t mask) {
    atomic_store_explicit(&bridge->routing, mask, memory_order_relaxed);
}

uint32_t cyrinx_audio_bridge_routing(const cyrinx_audio_bridge_t *bridge) {
    return atomic_load_explicit(&((cyrinx_audio_bridge_t *)bridge)->routing, memory_order_relaxed);
}

void cyrinx_audio_bridge_arm(cyrinx_audio_bridge_t *bridge) {
    atomic_store_explicit(&bridge->armed, 1u, memory_order_release);
}

void cyrinx_audio_bridge_disarm(cyrinx_audio_bridge_t *bridge) {
    atomic_store_explicit(&bridge->armed, 0u, memory_order_release);
}

void cyrinx_audio_bridge_request_break(cyrinx_audio_bridge_t *bridge) {
    atomic_store_explicit(&bridge->break_requested, 1u, memory_order_release);
}

void cyrinx_audio_bridge_post_notice(cyrinx_audio_bridge_t *bridge, uint32_t bits) {
    if (bits & CYRINX_AUDIO_BRIDGE_NOTICE_OVERLOAD)
        atomic_fetch_add_explicit(&bridge->overloads, 1u, memory_order_relaxed);
    atomic_fetch_or_explicit(&bridge->notices, bits, memory_order_acq_rel);
    bump(bridge, C_NOTICES_POSTED, 1);
}

uint32_t cyrinx_audio_bridge_take_notices(cyrinx_audio_bridge_t *bridge) {
    return atomic_exchange_explicit(&bridge->notices, 0u, memory_order_acq_rel);
}

uint32_t cyrinx_audio_bridge_take_overloads(cyrinx_audio_bridge_t *bridge) {
    return atomic_exchange_explicit(&bridge->overloads, 0u, memory_order_relaxed);
}

int cyrinx_audio_bridge_timing(const cyrinx_audio_bridge_t *bridge, cyrinx_audio_bridge_timing_t *out) {
    int capture = anchor_read(&bridge->capture_anchor, &out->capture);
    int render = anchor_read(&bridge->render_anchor, &out->render);
    if (capture != 0 || render != 0) {
        memset(out, 0, sizeof(*out));
        return -1;
    }
    return 0;
}

void cyrinx_audio_bridge_reset_timing(cyrinx_audio_bridge_t *bridge) {
    anchor_reset(&bridge->capture_anchor);
    anchor_reset(&bridge->render_anchor);
}

void cyrinx_audio_bridge_forget_device_time(cyrinx_audio_bridge_t *bridge) {
    bridge->has_expected_time = 0;
}

uint32_t cyrinx_audio_bridge_active_calls(const cyrinx_audio_bridge_t *bridge) {
    return atomic_load_explicit(&((cyrinx_audio_bridge_t *)bridge)->active_calls, memory_order_acquire);
}

void cyrinx_audio_bridge_counters(const cyrinx_audio_bridge_t *bridge, cyrinx_audio_bridge_counters_t *out) {
    cyrinx_audio_bridge_t *b = (cyrinx_audio_bridge_t *)bridge;
    uint64_t v[C_COUNT];
    for (int i = 0; i < C_COUNT; i++)
        v[i] = atomic_load_explicit(&b->counters[i], memory_order_relaxed);
    memset(out, 0, sizeof(*out));
    out->capture_callbacks = v[C_CAPTURE_CALLBACKS];
    out->capture_frames = v[C_CAPTURE_FRAMES];
    out->capture_disarmed_frames = v[C_CAPTURE_DISARMED_FRAMES];
    out->capture_overflow_calls = v[C_CAPTURE_OVERFLOW_CALLS];
    out->capture_timestamp_gaps = v[C_CAPTURE_TS_GAPS];
    out->capture_timestamp_gap_frames = v[C_CAPTURE_TS_GAP_FRAMES];
    out->capture_timestamp_backsteps = v[C_CAPTURE_TS_BACKSTEPS];
    out->capture_breaks = v[C_CAPTURE_BREAKS];
    out->capture_dropped_calls = v[C_CAPTURE_DROPPED_CALLS];
    out->capture_device_errors = v[C_CAPTURE_DEVICE_ERRORS];
    out->capture_clipped_samples[0] = v[C_CAPTURE_CLIPPED_0];
    out->capture_clipped_samples[1] = v[C_CAPTURE_CLIPPED_1];
    out->capture_nonfinite_samples = v[C_CAPTURE_NONFINITE];
    out->capture_duplicated_calls = v[C_CAPTURE_DUPLICATED];
    out->capture_max_frames = v[C_CAPTURE_MAX_FRAMES];
    out->render_callbacks = v[C_RENDER_CALLBACKS];
    out->render_frames = v[C_RENDER_FRAMES];
    out->render_silent_frames = v[C_RENDER_SILENT_FRAMES];
    out->render_errors = v[C_RENDER_ERRORS];
    out->render_clipped_samples = v[C_RENDER_CLIPPED];
    out->render_max_frames = v[C_RENDER_MAX_FRAMES];
    out->notices_posted = v[C_NOTICES_POSTED];
}

/* ---- BEGIN REAL-TIME CAPTURE PATH ---- */

void cyrinx_audio_bridge_note_device_error(cyrinx_audio_bridge_t *bridge) {
    bump(bridge, C_CAPTURE_DEVICE_ERRORS, 1);
}

/* Track device time; returns frames known missing before this call (forward
 * jump), and sets *backstep when time went backwards or overlapped. */
static uint64_t advance_time(cyrinx_audio_bridge_t *bridge, size_t frames, double sample_time,
                             int has_sample_time, int *backstep) {
    uint64_t missing = 0;
    *backstep = 0;
    if (!has_sample_time) {
        bridge->has_expected_time = 0;
        return 0;
    }
    if (bridge->has_expected_time) {
        double delta = sample_time - bridge->expected_time;
        if (delta >= 0.5)
            missing = (uint64_t)llround(delta);
        else if (delta <= -0.5)
            *backstep = 1;
    }
    bridge->expected_time = sample_time + (double)frames;
    bridge->has_expected_time = 1;
    return missing;
}

int cyrinx_audio_bridge_capture(cyrinx_audio_bridge_t *bridge, const float *const *channels,
                                uint32_t channel_count, size_t frames, double sample_time,
                                int has_sample_time) {
    return cyrinx_audio_bridge_capture_timed(bridge, channels, channel_count, frames, sample_time,
                                             has_sample_time, 0);
}

int cyrinx_audio_bridge_capture_timed(cyrinx_audio_bridge_t *bridge, const float *const *channels,
                                      uint32_t channel_count, size_t frames, double sample_time,
                                      int has_sample_time, uint64_t host_time) {
    atomic_fetch_add_explicit(&bridge->active_calls, 1u, memory_order_acq_rel);
    bump(bridge, C_CAPTURE_CALLBACKS, 1);
    bump(bridge, C_CAPTURE_FRAMES, frames);
    raise_max(bridge, C_CAPTURE_MAX_FRAMES, frames);
    int result = 0;
    int backstep = 0;
    uint64_t jumped = advance_time(bridge, frames, sample_time, has_sample_time, &backstep);
    int armed = atomic_load_explicit(&bridge->armed, memory_order_acquire) != 0;
    cyrinx_stream_rx_t *rx = armed ? bridge->rx : NULL;
    int has_sink = armed && (bridge->link != NULL || rx != NULL);

    if (!has_sink) {
        if (bridge->capture_started) {
            bridge->missing_frames += jumped + frames;
            bump(bridge, C_CAPTURE_DISARMED_FRAMES, frames);
            result = frames > 0;
        }
        goto done;
    }

    /* Discontinuities before this call's samples, in the order they happened. */
    if (bridge->capture_started) {
        uint64_t missing = bridge->missing_frames + jumped;
        if (jumped > 0) {
            bump(bridge, C_CAPTURE_TS_GAPS, 1);
            bump(bridge, C_CAPTURE_TS_GAP_FRAMES, jumped);
        }
        if (backstep)
            bump(bridge, C_CAPTURE_TS_BACKSTEPS, 1);
        int requested = atomic_exchange_explicit(&bridge->break_requested, 0u, memory_order_acq_rel) != 0;
        if (requested)
            bump(bridge, C_CAPTURE_BREAKS, 1);
        if (missing > 0 || backstep || requested)
            (void)sink_declare_gap(bridge, rx, missing);
        bridge->missing_frames = 0;
        bridge->capture_position += missing;
    } else {
        /* Index 0 of a fresh receiver is the first armed sample; a break
         * requested before then has nothing to break. A receiver attached with
         * samples behind it does have something to break. */
        int requested = atomic_exchange_explicit(&bridge->break_requested, 0u, memory_order_acq_rel) != 0;
        if (requested && bridge->capture_position > 0) {
            bump(bridge, C_CAPTURE_BREAKS, 1);
            (void)sink_declare_gap(bridge, rx, 0);
        }
        bridge->capture_started = 1;
    }

    uint32_t primary = bridge->input_map[0];
    uint32_t secondary = bridge->input_map[1];
    int stereo = secondary != CYRINX_AUDIO_BRIDGE_NO_CHANNEL;
    if (frames == 0)
        goto done;
    anchor_write(&bridge->capture_anchor, bridge->capture_position, host_time, sample_time, has_sample_time,
                 frames);
    bridge->capture_position += frames;
    if (channels == NULL || primary >= channel_count || channels[primary] == NULL ||
        (stereo && (secondary >= channel_count || channels[secondary] == NULL))) {
        /* The layout the receiver was built for is not here: say the samples
         * are missing rather than invent a channel. */
        (void)sink_declare_gap(bridge, rx, frames);
        bump(bridge, C_CAPTURE_DROPPED_CALLS, 1);
        result = 1;
        goto done;
    }

    const float *first = channels[primary];
    const float *second = stereo ? channels[secondary] : NULL;
    uint64_t clipped0 = 0, clipped1 = 0, nonfinite = 0;
    int duplicated = stereo;
    size_t offset = 0;
    while (offset < frames) {
        size_t piece = frames - offset;
        if (piece > bridge->scratch_frames)
            piece = bridge->scratch_frames;
        const float *source;
        if (stereo) {
            float *out = bridge->capture_scratch;
            for (size_t i = 0; i < piece; i++) {
                float a = first[offset + i];
                float b = second[offset + i];
                out[2 * i] = a;
                out[2 * i + 1] = b;
                clipped0 += fabsf(a) >= 1.0f;
                clipped1 += fabsf(b) >= 1.0f;
                nonfinite += !isfinite(a) + !isfinite(b);
                duplicated &= memcmp(&a, &b, sizeof a) == 0;
            }
            source = out;
        } else {
            for (size_t i = 0; i < piece; i++) {
                float a = first[offset + i];
                clipped0 += fabsf(a) >= 1.0f;
                nonfinite += !isfinite(a);
            }
            source = first + offset;
        }
        if (sink_push(bridge, rx, source, piece) == CYRINX_STATUS_ERR_BUSY)
            result = 1;
        offset += piece;
    }
    if (result)
        bump(bridge, C_CAPTURE_OVERFLOW_CALLS, 1);
    if (clipped0)
        bump(bridge, C_CAPTURE_CLIPPED_0, clipped0);
    if (clipped1)
        bump(bridge, C_CAPTURE_CLIPPED_1, clipped1);
    if (nonfinite)
        bump(bridge, C_CAPTURE_NONFINITE, nonfinite);
    if (duplicated)
        bump(bridge, C_CAPTURE_DUPLICATED, 1);

done:
    atomic_fetch_sub_explicit(&bridge->active_calls, 1u, memory_order_acq_rel);
    return result;
}

/* ---- END REAL-TIME CAPTURE PATH ---- */

/* ---- BEGIN REAL-TIME RENDER PATH ---- */

static void write_silence(float *const *channels, uint32_t channel_count, size_t offset, size_t frames) {
    for (uint32_t c = 0; c < channel_count; c++)
        if (channels[c] != NULL)
            memset(channels[c] + offset, 0, frames * sizeof(float));
}

int cyrinx_audio_bridge_render(cyrinx_audio_bridge_t *bridge, float *const *channels, uint32_t channel_count,
                               size_t frames) {
    return cyrinx_audio_bridge_render_timed(bridge, channels, channel_count, frames, 0.0, 0, 0);
}

int cyrinx_audio_bridge_render_timed(cyrinx_audio_bridge_t *bridge, float *const *channels,
                                     uint32_t channel_count, size_t frames, double sample_time,
                                     int has_sample_time, uint64_t host_time) {
    atomic_fetch_add_explicit(&bridge->active_calls, 1u, memory_order_acq_rel);
    bump(bridge, C_RENDER_CALLBACKS, 1);
    bump(bridge, C_RENDER_FRAMES, frames);
    raise_max(bridge, C_RENDER_MAX_FRAMES, frames);
    int result = 0;
    if (channels == NULL || frames == 0)
        goto done;
    int armed = atomic_load_explicit(&bridge->armed, memory_order_acquire) != 0;
    cyrinx_stream_tx_t *tx = armed ? bridge->tx : NULL;
    cyrinx_link_t *link = armed ? bridge->link : NULL;
    if (tx == NULL && link == NULL) {
        write_silence(channels, channel_count, 0, frames);
        bump(bridge, C_RENDER_SILENT_FRAMES, frames);
        result = 1;
        goto done;
    }
    anchor_write(&bridge->render_anchor, bridge->render_position, host_time, sample_time, has_sample_time,
                 frames);
    uint32_t mask = atomic_load_explicit(&bridge->routing, memory_order_relaxed);
    uint64_t clipped = 0;
    size_t offset = 0;
    while (offset < frames) {
        size_t piece = frames - offset;
        if (piece > bridge->scratch_frames)
            piece = bridge->scratch_frames;
        float *mono = bridge->render_scratch;
        cyrinx_abi_status_t rendered =
            link != NULL ? cyrinx_link_render(link, mono, piece) : cyrinx_stream_tx_render(tx, mono, piece);
        if (rendered != CYRINX_STATUS_OK) {
            write_silence(channels, channel_count, offset, frames - offset);
            bump(bridge, C_RENDER_ERRORS, 1);
            bump(bridge, C_RENDER_SILENT_FRAMES, frames - offset);
            result = 1;
            break;
        }
        bridge->render_position += piece;
        for (size_t i = 0; i < piece; i++)
            clipped += fabsf(mono[i]) > 1.0f;
        for (uint32_t c = 0; c < channel_count; c++) {
            if (channels[c] == NULL)
                continue;
            if (c < CYRINX_AUDIO_BRIDGE_MAX_OUTPUT_CHANNELS && ((mask >> c) & 1u))
                memcpy(channels[c] + offset, mono, piece * sizeof(float));
            else
                memset(channels[c] + offset, 0, piece * sizeof(float));
        }
        offset += piece;
    }
    if (clipped)
        bump(bridge, C_RENDER_CLIPPED, clipped);

done:
    atomic_fetch_sub_explicit(&bridge->active_calls, 1u, memory_order_acq_rel);
    return result;
}

/* ---- END REAL-TIME RENDER PATH ---- */
