/* Control bearer streaming receiver (C3-12). See cyrinx/cyrinx_control.h.
 *
 * A port of the C3-11 spike's streaming wrapper around the Python floor
 * (scratch/spikes/bootstrap_bearer_c3_11/mfsk_stream.py, on the C3-11 research
 * branch) with every decision pinned to absolute sample positions:
 *   - SEARCH: the normalized matched-filter correlation with the preamble
 *     chirp is evaluated in blocks of hop lags on a grid anchored at the
 *     start of the current continuous segment; a block is computed only when
 *     all of its samples have arrived (or the segment has ended), so its
 *     values never depend on chunking. The first lag at or above the
 *     threshold, on either channel, is the detection.
 *   - REFINE: once the lags up to detection + REFINE_AFTER exist, each
 *     channel's frame start is the lag of its largest |correlation| in
 *     [detection - REFINE_BEFORE, detection + REFINE_AFTER].
 *   - DECODE: each enabled class, shortest frame first, is decoded once all
 *     of its samples have arrived: per-channel tone energies (Goertzel over
 *     the symbol after the skip), hard decisions with best/second ratios, RS
 *     errors-only then with erasures, CRC. Two channels try channel 0,
 *     channel 1, then the unit-total-energy sum, as mfsk.demodulate does.
 * Concurrency: the ingress ring and the gap-record ring are single-producer,
 * single-consumer queues on C11 atomics. The producer owns ring_write,
 * gap_write and its counters; the worker owns ring_read and gap_read. Each
 * side publishes with a release store and reads the other's index with an
 * acquire load. Everything else is worker-owned.
 */
#include "cyrinx/cyrinx_control.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include "cyrinx/cyrinx_bulk.h"
#include "cyrinx/cyrinx_fft.h"
#include "cyrinx/cyrinx_rs16.h"
#include "cyrinx_control_rx_internal.h"
#include "cyrinx_control_wire.h"

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "64-bit atomics must be lock-free");

_Static_assert(sizeof(cyrinx_control_rx_config_t) == CYRINX_CONTROL_RX_CONFIG_V1_SIZE, "config v1 size");
_Static_assert(offsetof(cyrinx_control_rx_config_t, ingress_capacity_frames) == 24, "config v1 layout");
_Static_assert(offsetof(cyrinx_control_rx_config_t, detection_threshold) == 32, "config v1 layout");
_Static_assert(offsetof(cyrinx_control_rx_config_t, reserved1) == 44, "config v1 layout");
_Static_assert(offsetof(cyrinx_control_rx_event_t, effective_snr_db) == CYRINX_CONTROL_RX_EVENT_V1_SIZE,
               "event v1 size");
_Static_assert(sizeof(cyrinx_control_rx_event_t) == CYRINX_CONTROL_RX_EVENT_SIZE, "event size");
_Static_assert(offsetof(cyrinx_control_rx_event_t, sequence) == 48, "event v1 layout");
_Static_assert(offsetof(cyrinx_control_rx_event_t, channel_start_sample) == 80, "event v1 layout");
_Static_assert(offsetof(cyrinx_control_rx_event_t, detection_peak) == 112, "event v1 layout");
_Static_assert(offsetof(cyrinx_control_rx_event_t, payload) == 120, "event v1 layout");
_Static_assert(sizeof(cyrinx_control_rx_snapshot_t) == CYRINX_CONTROL_RX_SNAPSHOT_V1_SIZE,
               "snapshot v1 size");
_Static_assert(offsetof(cyrinx_control_rx_snapshot_t, producer_position) == 32, "snapshot v1 layout");
_Static_assert(offsetof(cyrinx_control_rx_snapshot_t, detection_threshold) == 176, "snapshot v1 layout");

/* Correlation blocks: rx->hop lags (CORR_FFT less the geometry's chirp, plus one) per block of
 * CORR_FFT samples. */
enum { CORR_FFT = CYRINX_CONTROL_RX_CORRELATION_FFT, CORR_SLOTS = 2 };
/* Every index the worker forms is a position at most the ceiling plus a sum of
 * frame, block and window lengths, each far below 2^62, so none can wrap. */
_Static_assert(CYRINX_CONTROL_RX_MAX_POSITION <= UINT64_MAX / 2u, "index arithmetic headroom");
_Static_assert(CYRINX_CONTROL_RX_REFINE_BEFORE + CYRINX_CONTROL_RX_REFINE_AFTER <
                   CORR_FFT - CHIRP_SAMPLES + 1,
               "the refinement window spans at most two blocks");
_Static_assert((int)COMPACT_CHIRP <= (int)CHIRP_SAMPLES, "CHIRP_SAMPLES is the longest chirp");

typedef struct gap_record {
    uint64_t ring_index; /* ring_write count at which the gap occurs */
    uint64_t missing;
    uint32_t causes;
} gap_record_t;

typedef struct corr_slot {
    uint64_t start; /* absolute lag of entry 0 */
    uint32_t valid; /* lags with a full window; the hop unless the segment ended */
    bool used;
    double *dot[CYRINX_CONTROL_RX_MAX_CHANNELS];
    double *rho[CYRINX_CONTROL_RX_MAX_CHANNELS]; /* |normalized correlation| per channel */
    double *rho_max;                             /* max over channels of rho */
} corr_slot_t;

enum { STEP_PROGRESS = 0, STEP_WAIT = 1, STEP_BLOCKED = 2, STEP_SEGMENT_DONE = 3 };

struct cyrinx_control_rx {
    /* configuration */
    const geometry_row_t *geometry;
    uint32_t channels;
    uint32_t class_count;
    uint32_t class_id[CLASS_COUNT]; /* enabled classes, shortest frame first */
    uint64_t class_frame[CLASS_COUNT];
    layout_t class_layout[CLASS_COUNT];
    uint32_t max_events;
    double threshold;
    uint64_t ring_capacity;
    uint64_t history_capacity;
    uint64_t context_bytes;
    uint32_t wlen;
    uint32_t max_symbols;
    uint32_t chirp; /* the geometry's chirp samples */
    uint32_t hop;   /* lags per correlation block */

    /* ingress ring (shared) */
    float *ring;
    _Atomic uint64_t ring_write;
    _Atomic uint64_t ring_read;
    gap_record_t gaps[CYRINX_CONTROL_RX_GAP_RECORDS];
    _Atomic uint64_t gap_write;
    _Atomic uint64_t gap_read;

    /* producer-owned */
    uint64_t producer_position;
    bool pending_gap;
    uint64_t pending_missing;
    uint32_t pending_causes;
    _Atomic uint64_t producer_position_pub;
    _Atomic uint64_t overflow_events;
    _Atomic uint64_t overflow_dropped;
    _Atomic uint64_t declared_gaps;
    _Atomic uint64_t declared_gap_samples;
    _Atomic uint64_t ingress_high_water;

    /* worker: history */
    float *history[CYRINX_CONTROL_RX_MAX_CHANNELS];
    uint64_t hist_base; /* absolute index of history[c][0] */
    uint64_t hist_len;
    uint64_t consumer_position;

    /* worker: segment */
    uint64_t seg_start;
    bool seg_end_known;
    uint64_t seg_end;
    gap_record_t seg_gap;

    /* worker: acquisition */
    uint32_t state;
    uint64_t search_position;
    uint64_t detect;
    double detect_peak;
    uint64_t start[CYRINX_CONTROL_RX_MAX_CHANNELS];
    uint32_t timed; /* bit c: channel c's own chirp reached the threshold */
    uint32_t class_index;

    /* worker: correlation */
    cyrinx_rfft_plan *rfft;
    cyrinx_irfft_plan *irfft;
    double *ref_re;
    double *ref_im;
    double ref_energy;
    double *fft_time;
    double *spec_re;
    double *spec_im;
    double *window_energy;
    corr_slot_t slots[CORR_SLOTS];
    uint32_t slot_next;
    bool internal_error; /* a broken internal invariant; process reports INTERNAL */

    /* worker: tone energies of the current candidate */
    double goertzel[TONES];
    double *energy[CYRINX_CONTROL_RX_MAX_CHANNELS];
    uint32_t energy_symbols[CYRINX_CONTROL_RX_MAX_CHANNELS];
    double *combined;

    /* worker: the compact geometry instead */
    compact_work_t *compact;
    cyrinx_rfft_plan *compact_rfft;

    /* worker: events */
    cyrinx_control_rx_event_t *events;
    uint32_t event_head;
    uint32_t event_count;
    uint64_t event_sequence;
    uint32_t generation;

    /* worker: counters */
    uint64_t detections;
    uint64_t decode_attempts;
    uint64_t delivered;
    uint64_t rejected;
    uint64_t abandoned;
    uint64_t nonfinite;
    uint64_t process_blocked;
};

static void *counted_calloc(cyrinx_control_rx_t *rx, size_t count, size_t size) {
    void *p = calloc(count, size);
    if (p != NULL) {
        rx->context_bytes += (uint64_t)count * size;
    }
    return p;
}

void cyrinx_control_rx_destroy(cyrinx_control_rx_t *rx) {
    if (rx == NULL) {
        return;
    }
    free(rx->ring);
    for (uint32_t c = 0; c < CYRINX_CONTROL_RX_MAX_CHANNELS; ++c) {
        free(rx->history[c]);
        free(rx->energy[c]);
        for (uint32_t s = 0; s < CORR_SLOTS; ++s) {
            free(rx->slots[s].dot[c]);
        }
    }
    for (uint32_t s = 0; s < CORR_SLOTS; ++s) {
        free(rx->slots[s].rho_max);
        for (uint32_t c = 0; c < CYRINX_CONTROL_RX_MAX_CHANNELS; ++c) {
            free(rx->slots[s].rho[c]);
        }
    }
    free(rx->combined);
    free(rx->compact);
    if (rx->compact_rfft != NULL) {
        cyrinx_rfft_destroy(rx->compact_rfft);
    }
    free(rx->ref_re);
    free(rx->ref_im);
    free(rx->fft_time);
    free(rx->spec_re);
    free(rx->spec_im);
    free(rx->window_energy);
    free(rx->events);
    if (rx->rfft != NULL) {
        cyrinx_rfft_destroy(rx->rfft);
    }
    if (rx->irfft != NULL) {
        cyrinx_irfft_destroy(rx->irfft);
    }
    free(rx);
}

static void reset_worker(cyrinx_control_rx_t *rx) {
    rx->hist_base = 0;
    rx->hist_len = 0;
    rx->consumer_position = 0;
    rx->seg_start = 0;
    rx->seg_end_known = false;
    rx->seg_end = 0;
    memset(&rx->seg_gap, 0, sizeof rx->seg_gap);
    rx->state = CYRINX_CONTROL_RX_STATE_SEARCHING;
    rx->search_position = 0;
    rx->detect = 0;
    rx->detect_peak = 0.0;
    rx->start[0] = rx->start[1] = 0;
    rx->timed = 0;
    rx->class_index = 0;
    for (uint32_t s = 0; s < CORR_SLOTS; ++s) {
        rx->slots[s].used = false;
    }
    rx->slot_next = 0;
    rx->internal_error = false;
    rx->energy_symbols[0] = rx->energy_symbols[1] = 0;
    rx->event_head = 0;
    rx->event_count = 0;
    rx->event_sequence = 0;
    rx->detections = rx->decode_attempts = rx->delivered = 0;
    rx->rejected = rx->abandoned = rx->nonfinite = rx->process_blocked = 0;
}

static void reset_shared(cyrinx_control_rx_t *rx) {
    atomic_store_explicit(&rx->ring_write, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->ring_read, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->gap_write, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->gap_read, 0, memory_order_relaxed);
    rx->producer_position = 0;
    rx->pending_gap = false;
    rx->pending_missing = 0;
    rx->pending_causes = 0;
    atomic_store_explicit(&rx->producer_position_pub, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->overflow_events, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->overflow_dropped, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->declared_gaps, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->declared_gap_samples, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->ingress_high_water, 0, memory_order_relaxed);
}

cyrinx_abi_status_t cyrinx_control_rx_create(const cyrinx_control_rx_config_t *config,
                                             cyrinx_control_rx_t **out_rx) {
    if (out_rx == NULL ||
        !cyrinx_abi_accepts(config, CYRINX_CONTROL_RX_CONFIG_V1_SIZE, CYRINX_CONTROL_RX_CONFIG_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    if (config->reserved0 != 0 || config->reserved1 != 0 || config->channel_count < 1 ||
        config->channel_count > CYRINX_CONTROL_RX_MAX_CHANNELS ||
        (config->class_mask & ~(CYRINX_CONTROL_CLASS_MASK_ALL | CYRINX_CONTROL_CLASS_MASK_TEXT)) != 0 ||
        config->max_queued_events > CYRINX_CONTROL_RX_MAX_QUEUED_EVENTS ||
        config->ingress_capacity_frames > CYRINX_CONTROL_RX_MAX_INGRESS_FRAMES ||
        !(config->detection_threshold >= 0.0 && config->detection_threshold <= 1.0)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    const geometry_row_t *g = find_geometry(config->geometry_id);
    if (g == NULL) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    if (!g->compact && (config->class_mask & CYRINX_CONTROL_CLASS_MASK_TEXT) != 0) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT; /* the tone geometries have no text classes */
    }
    cyrinx_control_rx_t *rx = (cyrinx_control_rx_t *)calloc(1, sizeof *rx);
    if (rx == NULL) {
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    rx->context_bytes = sizeof *rx;
    rx->geometry = g;
    rx->chirp = g->chirp_samples;
    rx->hop = CORR_FFT - g->chirp_samples + 1u;
    rx->channels = config->channel_count;
    const uint32_t mask = config->class_mask == 0 ? CYRINX_CONTROL_CLASS_MASK_ALL : config->class_mask;
    /* frame length never falls as the slot grows, so slot order is frame order */
    const uint32_t by_length[CLASS_COUNT] = {CYRINX_CONTROL_CLASS_ACK, CYRINX_CONTROL_CLASS_BEACON,
                                             CYRINX_CONTROL_CLASS_CAPABILITY, CYRINX_CONTROL_CLASS_TEXT,
                                             CYRINX_CONTROL_CLASS_LONG_TEXT};
    uint32_t max_symbols = 0;
    uint64_t max_frame = 0;
    for (uint32_t i = 0; i < CLASS_COUNT; ++i) {
        const uint32_t cls = by_length[i];
        if ((mask & (1u << cls)) == 0) {
            continue;
        }
        const uint32_t slot = class_slot(g, cls);
        rx->class_id[rx->class_count] = cls;
        rx->class_layout[rx->class_count] = class_layout(slot);
        rx->class_frame[rx->class_count] = frame_samples_for(g, slot);
        if (rx->class_layout[rx->class_count].symbols > max_symbols) {
            max_symbols = rx->class_layout[rx->class_count].symbols;
        }
        if (rx->class_frame[rx->class_count] > max_frame) {
            max_frame = rx->class_frame[rx->class_count];
        }
        rx->class_count++;
    }
    rx->max_symbols = max_symbols;
    rx->max_events =
        config->max_queued_events == 0 ? CYRINX_CONTROL_RX_DEFAULT_QUEUED_EVENTS : config->max_queued_events;
    rx->threshold = config->detection_threshold == 0.0 ? DEFAULT_THRESHOLD : config->detection_threshold;
    rx->ring_capacity = config->ingress_capacity_frames == 0 ? CYRINX_CONTROL_RX_DEFAULT_INGRESS_FRAMES
                                                             : config->ingress_capacity_frames;
    rx->wlen = g->symbol_samples - g->skip_samples;
    /* History must hold, from the earliest sample a state still needs to the
     * latest sample it waits for: at most the longest frame, the refinement
     * window, one correlation hop and one FFT block (see pinned_low). */
    rx->history_capacity = max_frame + CYRINX_CONTROL_RX_REFINE_BEFORE + CYRINX_CONTROL_RX_REFINE_AFTER +
                           (uint64_t)rx->hop + (uint64_t)CORR_FFT;

    bool ok = true;
    rx->ring = (float *)counted_calloc(rx, (size_t)(rx->ring_capacity * rx->channels), sizeof(float));
    ok = ok && rx->ring != NULL;
    for (uint32_t c = 0; c < rx->channels; ++c) {
        rx->history[c] = (float *)counted_calloc(rx, (size_t)rx->history_capacity, sizeof(float));
        ok = ok && rx->history[c] != NULL;
        if (!g->compact) {
            rx->energy[c] = (double *)counted_calloc(rx, (size_t)max_symbols * TONES, sizeof(double));
            ok = ok && rx->energy[c] != NULL;
        }
        for (uint32_t s = 0; s < CORR_SLOTS; ++s) {
            rx->slots[s].dot[c] = (double *)counted_calloc(rx, rx->hop, sizeof(double));
            rx->slots[s].rho[c] = (double *)counted_calloc(rx, rx->hop, sizeof(double));
            ok = ok && rx->slots[s].dot[c] != NULL && rx->slots[s].rho[c] != NULL;
        }
    }
    for (uint32_t s = 0; s < CORR_SLOTS; ++s) {
        rx->slots[s].rho_max = (double *)counted_calloc(rx, rx->hop, sizeof(double));
        ok = ok && rx->slots[s].rho_max != NULL;
    }
    if (g->compact) {
        rx->compact = (compact_work_t *)counted_calloc(rx, 1, sizeof *rx->compact);
        rx->compact_rfft = cyrinx_rfft_create(COMPACT_FFT);
        ok = ok && rx->compact != NULL && rx->compact_rfft != NULL;
    } else {
        rx->combined = (double *)counted_calloc(rx, (size_t)max_symbols * TONES, sizeof(double));
        ok = ok && rx->combined != NULL;
    }
    rx->ref_re = (double *)counted_calloc(rx, CORR_FFT / 2 + 1, sizeof(double));
    rx->ref_im = (double *)counted_calloc(rx, CORR_FFT / 2 + 1, sizeof(double));
    rx->spec_re = (double *)counted_calloc(rx, CORR_FFT / 2 + 1, sizeof(double));
    rx->spec_im = (double *)counted_calloc(rx, CORR_FFT / 2 + 1, sizeof(double));
    rx->fft_time = (double *)counted_calloc(rx, CORR_FFT, sizeof(double));
    rx->window_energy = (double *)counted_calloc(rx, rx->hop, sizeof(double));
    rx->events =
        (cyrinx_control_rx_event_t *)counted_calloc(rx, rx->max_events, sizeof(cyrinx_control_rx_event_t));
    rx->rfft = cyrinx_rfft_create(CORR_FFT);
    rx->irfft = cyrinx_irfft_create(CORR_FFT);
    ok = ok && rx->ref_re != NULL && rx->ref_im != NULL && rx->spec_re != NULL && rx->spec_im != NULL &&
         rx->fft_time != NULL && rx->window_energy != NULL && rx->events != NULL && rx->rfft != NULL &&
         rx->irfft != NULL;
    if (!ok) {
        cyrinx_control_rx_destroy(rx);
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    /* matched-filter reference: the unit-amplitude chirp, as the spike */
    double energy = 0.0;
    for (uint32_t i = 0; i < CORR_FFT; ++i) {
        const double v = i < rx->chirp ? chirp_sample(g, i, 1.0) : 0.0;
        rx->fft_time[i] = v;
        energy += v * v;
    }
    rx->ref_energy = energy;
    cyrinx_rfft(rx->rfft, rx->fft_time, rx->ref_re, rx->ref_im);
    for (uint32_t k = 0; k < TONES; ++k) {
        rx->goertzel[k] = 2.0 * cos(CONTROL_TWO_PI * tone_hz(k) / (double)SAMPLE_RATE);
    }
    reset_shared(rx);
    reset_worker(rx);
    rx->generation = 0;
    *out_rx = rx;
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_control_rx_reset(cyrinx_control_rx_t *rx) {
    if (rx == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    reset_shared(rx);
    reset_worker(rx);
    rx->generation++;
    return CYRINX_STATUS_OK;
}

/* ---------------- Producer ---------------- */

static bool try_publish_gap(cyrinx_control_rx_t *rx) {
    const uint64_t written = atomic_load_explicit(&rx->gap_write, memory_order_relaxed);
    const uint64_t read = atomic_load_explicit(&rx->gap_read, memory_order_acquire);
    if (written - read >= CYRINX_CONTROL_RX_GAP_RECORDS) {
        return false;
    }
    gap_record_t *g = &rx->gaps[written % CYRINX_CONTROL_RX_GAP_RECORDS];
    g->ring_index = atomic_load_explicit(&rx->ring_write, memory_order_relaxed);
    g->missing = rx->pending_missing;
    g->causes = rx->pending_causes;
    atomic_store_explicit(&rx->gap_write, written + 1u, memory_order_release);
    rx->pending_gap = false;
    rx->pending_missing = 0;
    rx->pending_causes = 0;
    return true;
}

static void add_gap(cyrinx_control_rx_t *rx, uint64_t missing, uint32_t causes) {
    rx->pending_gap = true;
    rx->pending_missing += missing;
    rx->pending_causes |= causes;
    (void)try_publish_gap(rx);
}

static void publish_position(cyrinx_control_rx_t *rx) {
    atomic_store_explicit(&rx->producer_position_pub, rx->producer_position, memory_order_relaxed);
}

static void add_counter(_Atomic uint64_t *counter, uint64_t amount) {
    /* single writer: a load and a store, no read-modify-write needed */
    const uint64_t v = atomic_load_explicit(counter, memory_order_relaxed);
    atomic_store_explicit(counter, v + amount, memory_order_relaxed);
}

cyrinx_abi_status_t cyrinx_control_rx_push(cyrinx_control_rx_t *rx, const float *interleaved, size_t frames) {
    if (rx == NULL || (interleaved == NULL && frames != 0) ||
        (uint64_t)frames > CYRINX_CONTROL_RX_MAX_POSITION - rx->producer_position) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    /* Every frame of this call takes an index, stored or dropped. The new
     * position is published before any release store makes its samples or gap
     * visible, so a worker never consumes past the producer position a
     * snapshot reports. */
    rx->producer_position += frames;
    publish_position(rx);
    if (rx->pending_gap && !try_publish_gap(rx)) {
        /* no gap record free: this input joins the waiting gap */
        if (frames != 0) {
            rx->pending_missing += frames;
            rx->pending_causes |= CYRINX_CONTROL_RX_GAP_OVERFLOW;
            add_counter(&rx->overflow_events, 1);
            add_counter(&rx->overflow_dropped, frames);
        }
        return CYRINX_STATUS_ERR_BUSY;
    }
    if (frames == 0) {
        return CYRINX_STATUS_OK;
    }
    const uint64_t write = atomic_load_explicit(&rx->ring_write, memory_order_relaxed);
    const uint64_t read = atomic_load_explicit(&rx->ring_read, memory_order_acquire);
    const uint64_t free_frames = rx->ring_capacity - (write - read);
    const uint64_t store = (uint64_t)frames < free_frames ? (uint64_t)frames : free_frames;
    const uint32_t ch = rx->channels;
    uint64_t done = 0;
    while (done < store) {
        const uint64_t at = (write + done) % rx->ring_capacity;
        uint64_t run = rx->ring_capacity - at;
        if (run > store - done) {
            run = store - done;
        }
        memcpy(rx->ring + at * ch, interleaved + done * ch, (size_t)(run * ch) * sizeof(float));
        done += run;
    }
    atomic_store_explicit(&rx->ring_write, write + store, memory_order_release);
    const uint64_t occupancy = write + store - read;
    if (occupancy > atomic_load_explicit(&rx->ingress_high_water, memory_order_relaxed)) {
        atomic_store_explicit(&rx->ingress_high_water, occupancy, memory_order_relaxed);
    }
    cyrinx_abi_status_t status = CYRINX_STATUS_OK;
    if (store < (uint64_t)frames) {
        const uint64_t dropped = (uint64_t)frames - store;
        add_counter(&rx->overflow_events, 1);
        add_counter(&rx->overflow_dropped, dropped);
        add_gap(rx, dropped, CYRINX_CONTROL_RX_GAP_OVERFLOW);
        status = CYRINX_STATUS_ERR_BUSY;
    }
    return status;
}

cyrinx_abi_status_t cyrinx_control_rx_declare_gap(cyrinx_control_rx_t *rx, uint64_t missing_frames) {
    if (rx == NULL || missing_frames > CYRINX_CONTROL_RX_MAX_POSITION - rx->producer_position) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    rx->producer_position += missing_frames;
    publish_position(rx); /* before the gap record's release store */
    add_counter(&rx->declared_gaps, 1);
    add_counter(&rx->declared_gap_samples, missing_frames);
    add_gap(rx, missing_frames, CYRINX_CONTROL_RX_GAP_DECLARED);
    return rx->pending_gap ? CYRINX_STATUS_ERR_BUSY : CYRINX_STATUS_OK;
}

/* ---------------- Worker: history ---------------- */

static uint64_t hist_end(const cyrinx_control_rx_t *rx) {
    return rx->hist_base + rx->hist_len;
}

static uint64_t block_start(const cyrinx_control_rx_t *rx, uint64_t lag) {
    return rx->seg_start + ((lag - rx->seg_start) / rx->hop) * rx->hop;
}

static uint64_t min_u64(uint64_t a, uint64_t b) {
    return a < b ? a : b;
}

static uint64_t max_u64(uint64_t a, uint64_t b) {
    return a > b ? a : b;
}

static uint64_t candidate_min_start(const cyrinx_control_rx_t *rx) {
    return rx->channels == 2 ? min_u64(rx->start[0], rx->start[1]) : rx->start[0];
}

static uint64_t candidate_max_start(const cyrinx_control_rx_t *rx) {
    return rx->channels == 2 ? max_u64(rx->start[0], rx->start[1]) : rx->start[0];
}

static uint64_t refine_low(const cyrinx_control_rx_t *rx) {
    return rx->detect >= rx->seg_start + CYRINX_CONTROL_RX_REFINE_BEFORE
               ? rx->detect - CYRINX_CONTROL_RX_REFINE_BEFORE
               : rx->seg_start;
}

/* The earliest block a search resumed at `from` may read: a detection at or
 * after `from` refines from REFINE_BEFORE lags earlier. */
static uint64_t search_low(const cyrinx_control_rx_t *rx, uint64_t from) {
    const uint64_t lo = from >= rx->seg_start + CYRINX_CONTROL_RX_REFINE_BEFORE
                            ? from - CYRINX_CONTROL_RX_REFINE_BEFORE
                            : rx->seg_start;
    return block_start(rx, lo);
}

/* The earliest absolute sample any pending or following decision may still
 * read. It never decreases within a segment: each state's bound is at most
 * the bound of every state it can move to. */
static uint64_t pinned_low(const cyrinx_control_rx_t *rx) {
    switch (rx->state) {
    case CYRINX_CONTROL_RX_STATE_REFINING:
        return block_start(rx, refine_low(rx));
    case CYRINX_CONTROL_RX_STATE_DECODING:
        /* after a delivery the search resumes past the frame; after a
         * rejection at detect + RESUME_AFTER_FAIL */
        return min_u64(candidate_min_start(rx),
                       search_low(rx, rx->detect + CYRINX_CONTROL_RX_RESUME_AFTER_FAIL));
    default:
        return search_low(rx, rx->search_position);
    }
}

/* Move pushed samples into history until the ring is empty, a gap is
 * reached, or history is full. Returns true when anything changed. */
static bool ingest(cyrinx_control_rx_t *rx) {
    if (rx->seg_end_known) {
        return false;
    }
    const uint64_t write = atomic_load_explicit(&rx->ring_write, memory_order_acquire);
    const uint64_t gap_written = atomic_load_explicit(&rx->gap_write, memory_order_acquire);
    uint64_t read = atomic_load_explicit(&rx->ring_read, memory_order_relaxed);
    const uint64_t gap_read = atomic_load_explicit(&rx->gap_read, memory_order_relaxed);
    uint64_t limit = write;
    if (gap_read < gap_written) {
        const gap_record_t *g = &rx->gaps[gap_read % CYRINX_CONTROL_RX_GAP_RECORDS];
        if (g->ring_index == read) {
            rx->seg_gap = *g;
            rx->seg_end_known = true;
            rx->seg_end = rx->consumer_position;
            atomic_store_explicit(&rx->gap_read, gap_read + 1u, memory_order_release);
            return true;
        }
        limit = g->ring_index;
    }
    if (limit == read) {
        return false;
    }
    uint64_t want = limit - read;
    if (rx->history_capacity - rx->hist_len < want) {
        const uint64_t low = pinned_low(rx);
        if (low > rx->hist_base) {
            const uint64_t drop = min_u64(low - rx->hist_base, rx->hist_len);
            for (uint32_t c = 0; c < rx->channels; ++c) {
                memmove(rx->history[c], rx->history[c] + drop, (size_t)(rx->hist_len - drop) * sizeof(float));
            }
            rx->hist_base += drop;
            rx->hist_len -= drop;
        }
    }
    want = min_u64(want, rx->history_capacity - rx->hist_len);
    if (want == 0) {
        return false;
    }
    const uint32_t ch = rx->channels;
    for (uint64_t i = 0; i < want; ++i) {
        const float *frame = rx->ring + ((read + i) % rx->ring_capacity) * ch;
        for (uint32_t c = 0; c < ch; ++c) {
            float v = frame[c];
            if (!isfinite(v)) {
                v = 0.0f;
                rx->nonfinite++;
            }
            rx->history[c][rx->hist_len + i] = v;
        }
    }
    rx->hist_len += want;
    read += want;
    rx->consumer_position += want;
    atomic_store_explicit(&rx->ring_read, read, memory_order_release);
    return true;
}

/* ---------------- Worker: correlation ---------------- */

/* Compute (or find cached) the correlation block starting at lag `start`,
 * never evicting `keep`. Returns the slot, or NULL when its samples have not
 * all arrived. A cached block holds exactly the values a recomputation would
 * give, so the cache changes cost, never a decision. */
static corr_slot_t *get_block(cyrinx_control_rx_t *rx, uint64_t start, const corr_slot_t *keep) {
    for (uint32_t s = 0; s < CORR_SLOTS; ++s) {
        if (rx->slots[s].used && rx->slots[s].start == start) {
            return &rx->slots[s];
        }
    }
    if (start < rx->hist_base) {
        rx->internal_error = true; /* history no longer holds the block: a bug */
        return NULL;
    }
    uint64_t end = start + CORR_FFT; /* one past the last sample the block reads */
    if (rx->seg_end_known) {
        end = min_u64(end, rx->seg_end);
    } else if (hist_end(rx) < end) {
        return NULL;
    }
    if (end < start) {
        end = start;
    }
    if (end > hist_end(rx)) {
        rx->internal_error = true; /* the block's samples are not in history: a bug, never read */
        return NULL;
    }
    corr_slot_t *slot = &rx->slots[rx->slot_next];
    if (slot == keep) {
        rx->slot_next = (rx->slot_next + 1u) % CORR_SLOTS;
        slot = &rx->slots[rx->slot_next];
    }
    rx->slot_next = (rx->slot_next + 1u) % CORR_SLOTS;
    const uint64_t have = end - start;
    slot->start = start;
    slot->valid = have >= rx->chirp ? (uint32_t)min_u64(have - rx->chirp + 1u, rx->hop) : 0u;
    slot->used = true;
    for (uint32_t j = 0; j < rx->hop; ++j) {
        slot->rho_max[j] = 0.0;
    }
    if (slot->valid == 0) {
        return slot;
    }
    const uint64_t offset = start - rx->hist_base;
    for (uint32_t c = 0; c < rx->channels; ++c) {
        const float *x = rx->history[c] + offset;
        for (uint32_t i = 0; i < CORR_FFT; ++i) {
            rx->fft_time[i] = i < have ? (double)x[i] : 0.0;
        }
        cyrinx_rfft(rx->rfft, rx->fft_time, rx->spec_re, rx->spec_im);
        for (uint32_t k = 0; k <= CORR_FFT / 2; ++k) {
            /* X * conj(R) */
            const double a = rx->spec_re[k], b = rx->spec_im[k];
            const double cr = rx->ref_re[k], ci = rx->ref_im[k];
            rx->spec_re[k] = a * cr + b * ci;
            rx->spec_im[k] = b * cr - a * ci;
        }
        cyrinx_irfft(rx->irfft, rx->spec_re, rx->spec_im, rx->fft_time);
        /* window energies, sliding from a direct sum at lag 0 of the block */
        double e = 0.0;
        for (uint32_t i = 0; i < rx->chirp; ++i) {
            e += (double)x[i] * (double)x[i];
        }
        double e_max = 0.0;
        for (uint32_t j = 0; j < slot->valid; ++j) {
            if (j > 0) {
                const double out = x[j - 1], in = x[j + rx->chirp - 1];
                e += in * in - out * out;
            }
            const double ej = e > 0.0 ? e : 0.0;
            rx->window_energy[j] = ej;
            if (ej > e_max) {
                e_max = ej;
            }
        }
        /* A window far quieter than the loudest in its block has an energy
         * near the FFT's rounding noise, which would inflate its normalized
         * correlation; such windows are floored at 1e-9 of the block maximum
         * (90 dB). */
        const double floor_energy = e_max * 1e-9 > 1e-30 ? e_max * 1e-9 : 1e-30;
        for (uint32_t j = 0; j < slot->valid; ++j) {
            const double dot = rx->fft_time[j];
            const double ew = rx->window_energy[j] > floor_energy ? rx->window_energy[j] : floor_energy;
            /* |dot|: a microphone or path that inverts polarity still detects */
            const double rho = fabs(dot) / sqrt(ew * rx->ref_energy);
            slot->dot[c][j] = dot;
            slot->rho[c][j] = rho;
            if (c == 0 || rho > slot->rho_max[j]) {
                slot->rho_max[j] = rho;
            }
        }
    }
    return slot;
}

/* ---------------- Worker: demodulation ---------------- */

static void symbol_energies(cyrinx_control_rx_t *rx, uint32_t c, uint32_t symbols) {
    const uint64_t data_start = rx->start[c] + CHIRP_SAMPLES + GAP_SAMPLES;
    for (uint32_t s = rx->energy_symbols[c]; s < symbols; ++s) {
        const uint64_t a =
            data_start + (uint64_t)s * rx->geometry->symbol_samples + rx->geometry->skip_samples;
        if (a < rx->hist_base || a - rx->hist_base > rx->hist_len ||
            rx->hist_len - (a - rx->hist_base) < rx->wlen) {
            rx->internal_error = true; /* the window is not in history: a bug, never read */
            return;
        }
        const float *x = rx->history[c] + (a - rx->hist_base);
        double *row = rx->energy[c] + (size_t)s * TONES;
        for (uint32_t k = 0; k < TONES; ++k) {
            const double coeff = rx->goertzel[k];
            double s1 = 0.0, s2 = 0.0;
            for (uint32_t n = 0; n < rx->wlen; ++n) {
                const double s0 = (double)x[n] + coeff * s1 - s2;
                s2 = s1;
                s1 = s0;
            }
            const double p = s1 * s1 + s2 * s2 - coeff * s1 * s2;
            row[k] = p > 0.0 ? p : 0.0;
        }
    }
    if (symbols > rx->energy_symbols[c]) {
        rx->energy_symbols[c] = symbols;
    }
}

typedef struct decode_result {
    uint8_t payload[CYRINX_CONTROL_MAX_PAYLOAD_BYTES];
    uint32_t payload_len;
    uint32_t corrected;
    uint32_t erasure_decodes;
    uint32_t failed_codewords;
    double effective_snr_db;
} decode_result_t;

/* Hard decisions, RS and CRC on one energy matrix (mfsk._decide,
 * _decode_stream). Returns true for an accepted message. */
static bool decode_energies(const double *energy, const layout_t *l, uint32_t slot, decode_result_t *out) {
    uint8_t nibbles[MAX_STREAM];
    double conf[MAX_STREAM];
    for (uint32_t s = 0; s < l->symbols; ++s) {
        const double *row = energy + (size_t)s * TONES;
        for (uint32_t b = 0; b < BLOCKS; ++b) {
            uint32_t best = 0;
            for (uint32_t v = 1; v < TONES_PER_BLOCK; ++v) {
                if (row[v * BLOCKS + b] > row[best * BLOCKS + b]) {
                    best = v;
                }
            }
            double second = -1.0;
            for (uint32_t v = 0; v < TONES_PER_BLOCK; ++v) {
                if (v != best && row[v * BLOCKS + b] > second) {
                    second = row[v * BLOCKS + b];
                }
            }
            nibbles[s * BLOCKS + b] = (uint8_t)best;
            conf[s * BLOCKS + b] = row[best * BLOCKS + b] / (second + 1e-30);
        }
    }
    uint8_t voted[MAX_CODEWORDS * RS_K];
    memset(out, 0, sizeof *out);
    for (uint32_t c = 0; c < l->codewords; ++c) {
        uint8_t cw[RS_N];
        double cf[RS_N];
        for (uint32_t p = 0; p < RS_N; ++p) {
            cw[p] = nibbles[p * l->codewords + c];
            cf[p] = conf[p * l->codewords + c];
        }
        /* erasures: confidence below the ratio, least confident first (a
         * stable order, as Python's sorted), at most RS_PARITY */
        uint8_t order[RS_N];
        uint32_t n_low = 0;
        for (uint32_t p = 0; p < RS_N; ++p) {
            if (cf[p] < ERASURE_RATIO) {
                uint32_t i = n_low++;
                while (i > 0 && cf[order[i - 1]] > cf[p]) {
                    order[i] = order[i - 1];
                    --i;
                }
                order[i] = (uint8_t)p;
            }
        }
        const uint32_t n_erase = n_low < RS_PARITY ? n_low : RS_PARITY;
        uint8_t work[RS_N];
        uint32_t corrected = 0;
        memcpy(work, cw, RS_N);
        if (cyrinx_rs16_decode(work, RS_N, NULL, 0, &corrected) != CYRINX_STATUS_OK) {
            memcpy(work, cw, RS_N);
            if (n_erase > 0 &&
                cyrinx_rs16_decode(work, RS_N, order, n_erase, &corrected) == CYRINX_STATUS_OK) {
                out->erasure_decodes++;
            } else {
                memcpy(work, cw, RS_N); /* overload: keep the hard decisions; the CRC judges */
                corrected = 0;
                out->failed_codewords++;
            }
        }
        out->corrected += corrected;
        memcpy(voted + c * RS_K, work, RS_K);
    }
    uint8_t body[MAX_BODY];
    for (uint32_t i = 0; i < l->body_len; ++i) {
        body[i] = (uint8_t)((voted[2u * i] & 0xFu) | ((voted[2u * i + 1u] & 0xFu) << 4));
    }
    const uint32_t crc_at = l->body_len - 4u;
    const uint32_t crc = (uint32_t)body[crc_at] | ((uint32_t)body[crc_at + 1] << 8) |
                         ((uint32_t)body[crc_at + 2] << 16) | ((uint32_t)body[crc_at + 3] << 24);
    if (cyrinx_bulk_crc32(body, crc_at) != crc) {
        return false;
    }
    const uint32_t len = (uint32_t)body[0] | ((uint32_t)body[1] << 8);
    if (len > slot) {
        return false;
    }
    for (uint32_t i = 2u + len; i < 2u + slot; ++i) {
        if (body[i] != 0) {
            return false;
        }
    }
    out->payload_len = len;
    memcpy(out->payload, body + 2, len);
    return true;
}

/* The compact geometry's counterpart of the energy path below: channel 0, channel 1, then the sum of
 * their soft bits. Returns the path that decoded, or 0. The path's measure counts every usable channel,
 * because the bulk receiver combines them, but a second channel that only repeats the first, at whatever
 * level, counts once. */
static uint32_t decode_compact(cyrinx_control_rx_t *rx, uint32_t slot, uint32_t usable,
                               decode_result_t *out) {
    memset(out, 0, sizeof *out);
    compact_work_t *w = rx->compact;
    const float *frame[CYRINX_CONTROL_RX_MAX_CHANNELS] = {NULL};
    for (uint32_t c = 0; c < rx->channels; ++c) {
        frame[c] = rx->history[c] + (rx->start[c] - rx->hist_base);
    }
    const bool both = rx->channels == 2 && usable == 3u;
    for (uint32_t c = 0; c < rx->channels; ++c) {
        if ((usable & (1u << c)) == 0) {
            continue;
        }
        compact_soft_bits(w, rx->compact_rfft, frame[c], slot, w->llr[c]);
        compact_measure(w, c);
        if (compact_decide(w->llr[c], slot, out->payload, &out->payload_len)) {
            if (c == 0 && both) {
                compact_soft_bits(w, rx->compact_rfft, frame[1], slot, NULL);
                compact_measure(w, 1);
            }
            out->effective_snr_db = compact_effective_snr_db(w, usable);
            return c == 0 ? CYRINX_CONTROL_RX_PATH_CHANNEL0 : CYRINX_CONTROL_RX_PATH_CHANNEL1;
        }
    }
    if (both) {
        for (uint32_t i = 0; i < COMPACT_MAX_LLR; ++i) {
            w->combined[i] = w->llr[0][i] + w->llr[1][i];
        }
        out->effective_snr_db = compact_effective_snr_db(w, usable);
        if (compact_decide(w->combined, slot, out->payload, &out->payload_len)) {
            return CYRINX_CONTROL_RX_PATH_COMBINED;
        }
    }
    return 0;
}

/* The channels in `usable` once more, after every class has failed: soft bits that allow for a device moving
 * fast, one set for all classes, and one decision for each. With two channels that is done on their sum and
 * then on each alone, since a knock on one can spoil the sum. Returns the path, or 0, and sets *index to
 * the class that decoded. */
static uint32_t rescue_compact(cyrinx_control_rx_t *rx, uint32_t usable, uint32_t *index,
                               decode_result_t *out) {
    memset(out, 0, sizeof *out);
    compact_work_t *w = rx->compact;
    uint32_t symbols = 0, read = 0;
    for (uint32_t k = 0; k < rx->class_count; ++k) {
        const uint32_t n = compact_data_symbols(class_slot(rx->geometry, rx->class_id[k]));
        symbols = n > symbols ? n : symbols;
    }
    memset(w->llr, 0, sizeof w->llr);
    for (uint32_t c = 0; c < rx->channels; ++c) {
        const float *frame = rx->history[c] + (rx->start[c] - rx->hist_base);
        if ((usable & (1u << c)) != 0 &&
            compact_rescue_bits(w, rx->compact_rfft, frame, symbols, w->llr[c])) {
            read |= 1u << c;
        }
    }
    for (uint32_t i = 0; read == 3u && i < COMPACT_MAX_LLR; ++i) {
        w->combined[i] = w->llr[0][i] + w->llr[1][i];
    }
    const struct {
        const double *llr;
        uint32_t needs, path;
    } ways[] = {{w->combined, 3u, CYRINX_CONTROL_RX_PATH_COMBINED},
                {w->llr[0], 1u, CYRINX_CONTROL_RX_PATH_CHANNEL0},
                {w->llr[1], 2u, CYRINX_CONTROL_RX_PATH_CHANNEL1}};
    for (uint32_t i = 0; i < 3; ++i) {
        for (uint32_t k = 0; (read & ways[i].needs) == ways[i].needs && k < rx->class_count; ++k) {
            rx->decode_attempts++;
            if (compact_decide(ways[i].llr, class_slot(rx->geometry, rx->class_id[k]), out->payload,
                               &out->payload_len)) {
                out->effective_snr_db = compact_effective_snr_db(w, usable); /* measured by decode_compact */
                *index = k;
                return ways[i].path;
            }
        }
    }
    return 0;
}

static cyrinx_control_rx_event_t *push_event(cyrinx_control_rx_t *rx, uint32_t kind) {
    cyrinx_control_rx_event_t *e = &rx->events[(rx->event_head + rx->event_count) % rx->max_events];
    rx->event_count++;
    memset(e, 0, sizeof *e);
    e->struct_size = CYRINX_CONTROL_RX_EVENT_SIZE;
    e->abi_version = CYRINX_CONTROL_RX_EVENT_ABI_VERSION;
    e->kind = kind;
    e->generation = rx->generation;
    e->sequence = rx->event_sequence++;
    return e;
}

/* Queue the message of class k that decoded over `path`. */
static void push_message(cyrinx_control_rx_t *rx, uint32_t k, uint32_t path, const decode_result_t *r) {
    cyrinx_control_rx_event_t *e = push_event(rx, CYRINX_CONTROL_RX_EVENT_MESSAGE);
    e->message_class = rx->class_id[k];
    e->payload_len = r->payload_len;
    e->decode_path = path;
    e->rs_corrected = r->corrected;
    e->rs_erasure_decodes = r->erasure_decodes;
    e->rs_failed_codewords = r->failed_codewords;
    e->detect_sample = rx->detect;
    e->frame_start_sample = path == CYRINX_CONTROL_RX_PATH_CHANNEL1 ? rx->start[1] : rx->start[0];
    e->frame_end_sample = e->frame_start_sample + rx->class_frame[k];
    e->channel_start_sample[0] = rx->start[0];
    e->channel_start_sample[1] = rx->channels == 2 ? rx->start[1] : 0;
    e->detection_peak = rx->detect_peak;
    memcpy(e->payload, r->payload, r->payload_len);
    e->effective_snr_db = r->effective_snr_db;
}

/* Try class k on the channels in `usable` (bit c: channel c's frame is
 * wholly present), then on the combined energies when both channels are. */
static bool decode_candidate(cyrinx_control_rx_t *rx, uint32_t k, uint32_t usable) {
    const layout_t *l = &rx->class_layout[k];
    const uint32_t slot = class_slot(rx->geometry, rx->class_id[k]);
    const bool compact = rx->geometry->compact;
    decode_result_t r;
    uint32_t path = compact ? decode_compact(rx, slot, usable, &r) : 0;
    for (uint32_t c = 0; !compact && c < rx->channels && path == 0; ++c) {
        if ((usable & (1u << c)) == 0) {
            continue;
        }
        symbol_energies(rx, c, l->symbols);
        if (decode_energies(rx->energy[c], l, slot, &r)) {
            path = c == 0 ? CYRINX_CONTROL_RX_PATH_CHANNEL0 : CYRINX_CONTROL_RX_PATH_CHANNEL1;
        }
    }
    if (!compact && path == 0 && rx->channels == 2 && usable == 3u) {
        const size_t n = (size_t)l->symbols * TONES;
        double sum[2] = {0.0, 0.0};
        for (uint32_t c = 0; c < 2; ++c) {
            for (size_t i = 0; i < n; ++i) {
                sum[c] += rx->energy[c][i];
            }
        }
        for (size_t i = 0; i < n; ++i) {
            rx->combined[i] = rx->energy[0][i] / (sum[0] + 1e-30) + rx->energy[1][i] / (sum[1] + 1e-30);
        }
        if (decode_energies(rx->combined, l, slot, &r)) {
            path = CYRINX_CONTROL_RX_PATH_COMBINED;
        }
    }
    if (path == 0) {
        return false;
    }
    push_message(rx, k, path, &r);
    return true;
}

static void to_search(cyrinx_control_rx_t *rx, uint64_t from) {
    rx->state = CYRINX_CONTROL_RX_STATE_SEARCHING;
    rx->search_position = from;
}

/* The channels to decode for a frame this long. Only a channel timed by its own chirp is, so a reported start
 * is always a located chirp; the detection guarantees one exists. When the segment has ended (a gap), a
 * channel whose own frame lies wholly before the gap is still decoded alone. */
static uint32_t usable_channels(const cyrinx_control_rx_t *rx, uint64_t frame) {
    uint32_t usable = rx->timed;
    for (uint32_t c = 0; rx->seg_end_known && c < rx->channels; ++c) {
        if (rx->start[c] + frame > rx->seg_end) {
            usable &= ~(1u << c);
        }
    }
    return usable;
}

/* Class k decoded: count it and search on from just before its end. */
static void after_message(cyrinx_control_rx_t *rx, uint32_t k) {
    rx->delivered++;
    to_search(rx, candidate_min_start(rx) + rx->class_frame[k] - CYRINX_CONTROL_RX_RESUME_BEFORE_END);
}

/* One step of the acquisition state machine. */
static int dsp_step(cyrinx_control_rx_t *rx) {
    if (rx->state == CYRINX_CONTROL_RX_STATE_SEARCHING) {
        const uint64_t s = rx->search_position;
        if (rx->seg_end_known && (rx->seg_end < rx->chirp || s > rx->seg_end - rx->chirp)) {
            return STEP_SEGMENT_DONE;
        }
        const uint64_t bs = block_start(rx, s);
        const corr_slot_t *block = get_block(rx, bs, NULL);
        if (block == NULL) {
            return STEP_WAIT;
        }
        for (uint64_t j = s - bs; j < block->valid; ++j) {
            if (block->rho_max[j] >= rx->threshold) {
                rx->detect = bs + j;
                rx->detections++;
                rx->state = CYRINX_CONTROL_RX_STATE_REFINING;
                return STEP_PROGRESS;
            }
        }
        rx->search_position = max_u64(s, bs + block->valid);
        if (block->valid < rx->hop) {
            return STEP_SEGMENT_DONE; /* the segment ended inside this block */
        }
        return STEP_PROGRESS;
    }
    if (rx->state == CYRINX_CONTROL_RX_STATE_REFINING) {
        const uint64_t lo = refine_low(rx);
        const uint64_t hi = rx->detect + CYRINX_CONTROL_RX_REFINE_AFTER;
        if (rx->seg_end_known && (rx->seg_end < rx->chirp || hi > rx->seg_end - rx->chirp)) {
            rx->abandoned++;
            to_search(rx, hi + 1u);
            return STEP_PROGRESS;
        }
        const corr_slot_t *first = get_block(rx, block_start(rx, lo), NULL);
        if (first == NULL) {
            return STEP_WAIT;
        }
        /* the window spans at most two blocks (REFINE_BEFORE + REFINE_AFTER
         * < hop); the first is kept while the second is found */
        const corr_slot_t *last = get_block(rx, block_start(rx, hi), first);
        if (last == NULL) {
            return STEP_WAIT;
        }
        /* A channel's start is its largest |correlation| among lags whose own
         * normalized correlation passes the threshold; with none it is untimed. */
        rx->timed = 0;
        for (uint32_t c = 0; c < rx->channels; ++c) {
            double best = -1.0;
            uint64_t at = lo;
            for (uint64_t lag = lo; lag <= hi; ++lag) {
                const corr_slot_t *b = lag < last->start ? first : last;
                const double v = fabs(b->dot[c][lag - b->start]);
                if (b->rho[c][lag - b->start] >= rx->threshold && v > best) {
                    best = v;
                    at = lag;
                }
            }
            if (best >= 0.0) {
                rx->start[c] = at;
                rx->timed |= 1u << c;
            }
        }
        /* An untimed channel takes the timed one's start, so neither readiness
         * nor a reported position rests on an unvalidated lag. */
        if (rx->timed == 0u) {
            rx->rejected++; /* unreachable: the detection lag is in the window */
            to_search(rx, rx->detect + CYRINX_CONTROL_RX_RESUME_AFTER_FAIL);
            return STEP_PROGRESS;
        }
        if (rx->channels == 2 && rx->timed != 3u) {
            const uint32_t t = rx->timed == 1u ? 0u : 1u;
            rx->start[1u - t] = rx->start[t];
        }
        double peak = 0.0;
        for (uint64_t lag = lo; lag <= hi; ++lag) {
            const corr_slot_t *b = lag < last->start ? first : last;
            if (b->rho_max[lag - b->start] > peak) {
                peak = b->rho_max[lag - b->start];
            }
        }
        rx->detect_peak = peak;
        rx->state = CYRINX_CONTROL_RX_STATE_DECODING;
        rx->class_index = 0;
        rx->energy_symbols[0] = rx->energy_symbols[1] = 0;
        return STEP_PROGRESS;
    }
    /* DECODING */
    if (rx->class_index >= rx->class_count) {
        /* Every class was tried, on samples that are still here, so the rescue waits for nothing more. */
        uint32_t k = 0;
        decode_result_t r;
        if (rx->geometry->compact) {
            if (rx->event_count >= rx->max_events) {
                return STEP_BLOCKED;
            }
            /* the classes go from short to long */
            const uint32_t usable = usable_channels(rx, rx->class_frame[rx->class_count - 1u]);
            const uint32_t path = rescue_compact(rx, usable, &k, &r);
            if (path != 0) {
                push_message(rx, k, path, &r);
                after_message(rx, k);
                return STEP_PROGRESS;
            }
        }
        rx->rejected++;
        to_search(rx, rx->detect + CYRINX_CONTROL_RX_RESUME_AFTER_FAIL);
        return STEP_PROGRESS;
    }
    /* Normally every channel's frame is awaited. */
    const uint64_t frame = rx->class_frame[rx->class_index];
    const uint32_t usable = usable_channels(rx, frame);
    if (usable == 0) {
        rx->abandoned++;
        to_search(rx, rx->detect + CYRINX_CONTROL_RX_RESUME_AFTER_FAIL);
        return STEP_PROGRESS;
    }
    if (!rx->seg_end_known && hist_end(rx) < candidate_max_start(rx) + frame) {
        return STEP_WAIT;
    }
    if (candidate_min_start(rx) < rx->hist_base) {
        rx->internal_error = true; /* history no longer holds the frame: a bug */
        return STEP_WAIT;
    }
    if (rx->event_count >= rx->max_events) {
        return STEP_BLOCKED;
    }
    rx->decode_attempts++;
    const uint32_t k = rx->class_index;
    if (decode_candidate(rx, k, usable)) {
        after_message(rx, k);
    } else {
        rx->class_index++;
    }
    return STEP_PROGRESS;
}

/* Close the current segment at its gap and open the next one. */
static bool next_segment(cyrinx_control_rx_t *rx) {
    if (rx->event_count >= rx->max_events) {
        return false;
    }
    cyrinx_control_rx_event_t *e = push_event(rx, CYRINX_CONTROL_RX_EVENT_GAP);
    e->gap_causes = rx->seg_gap.causes;
    e->gap_start_sample = rx->seg_end;
    e->gap_end_sample = rx->seg_end + rx->seg_gap.missing;
    rx->consumer_position = rx->seg_end + rx->seg_gap.missing;
    rx->seg_start = rx->consumer_position;
    rx->seg_end_known = false;
    rx->hist_base = rx->seg_start;
    rx->hist_len = 0;
    for (uint32_t s = 0; s < CORR_SLOTS; ++s) {
        rx->slots[s].used = false;
    }
    to_search(rx, rx->seg_start);
    return true;
}

cyrinx_abi_status_t cyrinx_control_rx_process(cyrinx_control_rx_t *rx) {
    if (rx == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    for (;;) {
        const int step = dsp_step(rx);
        if (rx->internal_error) {
            return CYRINX_STATUS_ERR_INTERNAL;
        }
        if (step == STEP_PROGRESS) {
            continue;
        }
        if (step == STEP_BLOCKED) {
            rx->process_blocked++;
            return CYRINX_STATUS_ERR_BUSY;
        }
        if (rx->seg_end_known) {
            /* With the segment's end known, no state waits for more samples:
             * every wait above turns into progress or SEGMENT_DONE. */
            if (step != STEP_SEGMENT_DONE) {
                return CYRINX_STATUS_ERR_INTERNAL;
            }
            if (!next_segment(rx)) {
                rx->process_blocked++;
                return CYRINX_STATUS_ERR_BUSY;
            }
            continue;
        }
        if (!ingest(rx)) {
            return CYRINX_STATUS_OK;
        }
    }
}

cyrinx_abi_status_t cyrinx_control_rx_drain(cyrinx_control_rx_t *rx, cyrinx_control_rx_event_t *out_event) {
    if (rx == NULL || !cyrinx_abi_accepts(out_event, CYRINX_CONTROL_RX_EVENT_V1_SIZE,
                                          CYRINX_CONTROL_RX_EVENT_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    if (rx->event_count == 0) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    const uint32_t size = out_event->struct_size < CYRINX_CONTROL_RX_EVENT_SIZE
                              ? CYRINX_CONTROL_RX_EVENT_V1_SIZE
                              : CYRINX_CONTROL_RX_EVENT_SIZE;
    memcpy(out_event, &rx->events[rx->event_head], size);
    out_event->struct_size = size;
    rx->event_head = (rx->event_head + 1u) % rx->max_events;
    rx->event_count--;
    return CYRINX_STATUS_OK;
}

bool cyrinx_internal_control_rx_candidate(const cyrinx_control_rx_t *rx, uint64_t *out_start,
                                          uint64_t *out_awaited) {
    if (rx->state == CYRINX_CONTROL_RX_STATE_SEARCHING) {
        return false;
    }
    uint64_t start = rx->detect;
    *out_awaited = 0;
    if (rx->state !=
        CYRINX_CONTROL_RX_STATE_REFINING) { /* located: an untimed channel copies the timed one */
        *out_awaited = rx->class_index < rx->class_count ? rx->class_frame[rx->class_index] : UINT64_MAX;
        start = rx->start[0];
        if (rx->channels == 2 && rx->start[1] < start) {
            start = rx->start[1];
        }
    }
    *out_start = start;
    return true;
}

bool cyrinx_internal_control_rx_clear(const cyrinx_control_rx_t *rx) {
    return rx->state != CYRINX_CONTROL_RX_STATE_SEARCHING && rx->state != CYRINX_CONTROL_RX_STATE_REFINING &&
           rx->detect_peak >= 2.0 * rx->threshold;
}

cyrinx_abi_status_t cyrinx_control_rx_snapshot(const cyrinx_control_rx_t *rx,
                                               cyrinx_control_rx_snapshot_t *out_snapshot) {
    if (rx == NULL || !cyrinx_abi_accepts(out_snapshot, CYRINX_CONTROL_RX_SNAPSHOT_V1_SIZE,
                                          CYRINX_CONTROL_RX_SNAPSHOT_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_control_rx_snapshot_t s;
    memset(&s, 0, sizeof s);
    s.struct_size = CYRINX_CONTROL_RX_SNAPSHOT_V1_SIZE;
    s.abi_version = CYRINX_CONTROL_RX_SNAPSHOT_ABI_VERSION;
    s.state = rx->state;
    s.geometry_id = rx->geometry->id;
    s.channel_count = rx->channels;
    s.generation = rx->generation;
    s.queued_events = rx->event_count;
    s.max_queued_events = rx->max_events;
    s.producer_position = atomic_load_explicit(&rx->producer_position_pub, memory_order_relaxed);
    s.consumer_position = rx->consumer_position;
    s.search_position = rx->search_position;
    s.detections = rx->detections;
    s.decode_attempts = rx->decode_attempts;
    s.messages_delivered = rx->delivered;
    s.candidates_rejected = rx->rejected;
    s.candidates_abandoned = rx->abandoned;
    s.overflow_events = atomic_load_explicit(&rx->overflow_events, memory_order_relaxed);
    s.overflow_dropped_samples = atomic_load_explicit(&rx->overflow_dropped, memory_order_relaxed);
    s.declared_gaps = atomic_load_explicit(&rx->declared_gaps, memory_order_relaxed);
    s.declared_gap_samples = atomic_load_explicit(&rx->declared_gap_samples, memory_order_relaxed);
    s.nonfinite_samples = rx->nonfinite;
    s.ingress_capacity_frames = rx->ring_capacity;
    s.ingress_high_water_frames = atomic_load_explicit(&rx->ingress_high_water, memory_order_relaxed);
    s.history_capacity_frames = rx->history_capacity;
    s.context_bytes = rx->context_bytes;
    s.process_blocked = rx->process_blocked;
    s.detection_threshold = rx->threshold;
    memcpy(out_snapshot, &s, sizeof s);
    return CYRINX_STATUS_OK;
}
