/* Cyrinx 3.0 bounded streaming receiver (C3-09). See cyrinx/cyrinx_stream_rx.h
 * and docs/STREAM_RX.md.
 *
 * Structure. The producer (push, declare_gap) owns the write side of a
 * single-producer/single-consumer PCM ring and of a small ring of gap records.
 * The worker (process, drain, snapshot) owns the read side of both, a linear
 * per-channel history buffer, the chirp detector, and the event queue. The two
 * sides share only C11 atomics with release/acquire publication; neither ever
 * waits for the other.
 *
 * Detection. The worker scans chirp lags in order with an FFT block
 * correlation against the profile's preamble chirp, normalized by the window
 * energy. The first lag at or above the threshold opens a short peak search,
 * evaluated with the exact direct correlation the batch decoder uses. The
 * frame is then decoded by cyrinx_batch_decode_v2 over a window running from
 * CYRINX_STREAM_RX_WINDOW_LEAD_SAMPLES before the peak to
 * CYRINX_STREAM_RX_WINDOW_TAIL_SAMPLES after the frame's last sample. The
 * decoder repeats its own synchronization inside that window, so the decision
 * it makes depends only on the frame's samples, as in a batch decode of the
 * same frame.
 *
 * Shapes. A receiver can listen for up to CYRINX_INTERNAL_STREAM_RX_MAX_SHAPES
 * profiles that begin with the same chirp. A located frame is decoded as the
 * shortest one as soon as that much audio is in. If no block passes its CRC it
 * goes on a short list, to be decoded as each longer one when that much is in,
 * and the scan goes on meanwhile. A block that passes settles which profile it
 * was. Only the longest one's failure is reported as a frame without a valid
 * block.
 *
 * Order. What is done next depends on positions in the stream, never on how
 * much audio one push brought: the decode that is due first goes first, and
 * before a listed frame is decoded the scan has reached a fixed distance from
 * where that decode is due (SRX_SCAN_BEHIND).
 */
#include "cyrinx/cyrinx_stream_rx.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#if defined(_WIN32)
#include <windows.h>
#else
#include <pthread.h>
#endif

#include "cyrinx/cyrinx_batch.h"
#include "cyrinx/cyrinx_bulk.h"
#include "cyrinx/cyrinx_fft.h"
#include "cyrinx_batch_internal.h"
#include "cyrinx_profiles_internal.h"
#include "cyrinx_stream_rx_internal.h"

_Static_assert(sizeof(cyrinx_stream_rx_config_t) == CYRINX_STREAM_RX_CONFIG_V1_SIZE, "config v1 size");
_Static_assert(offsetof(cyrinx_stream_rx_config_t, ingress_capacity_frames) == 16, "config v1 layout");
_Static_assert(offsetof(cyrinx_stream_rx_config_t, detection_threshold) == 32, "config v1 layout");
_Static_assert(offsetof(cyrinx_stream_rx_config_t, reserved1) == 44, "config v1 layout");
_Static_assert(sizeof(cyrinx_stream_rx_event_t) == CYRINX_STREAM_RX_EVENT_V1_SIZE, "event v1 size");
_Static_assert(offsetof(cyrinx_stream_rx_event_t, sequence) == 48, "event v1 layout");
_Static_assert(offsetof(cyrinx_stream_rx_event_t, payload_bytes) == 104, "event v1 layout");
_Static_assert(offsetof(cyrinx_stream_rx_event_t, clipping_evidence) == 112, "event v1 layout");
_Static_assert(offsetof(cyrinx_stream_rx_event_t, evm_rms) == 120, "event v1 layout");
_Static_assert(offsetof(cyrinx_stream_rx_event_t, profile_identity_sha256) == 144, "event v1 layout");
_Static_assert(sizeof(cyrinx_stream_rx_snapshot_t) == CYRINX_STREAM_RX_SNAPSHOT_V1_SIZE, "snapshot v1 size");
_Static_assert(offsetof(cyrinx_stream_rx_snapshot_t, producer_position) == 40, "snapshot v1 layout");
_Static_assert(offsetof(cyrinx_stream_rx_snapshot_t, detection_threshold) == 176, "snapshot v1 layout");
_Static_assert(offsetof(cyrinx_stream_rx_snapshot_t, process_blocked) == 184, "snapshot v1 layout");
_Static_assert(offsetof(cyrinx_stream_rx_snapshot_t, suppressed_candidates) == 192, "snapshot v1 layout");
_Static_assert(offsetof(cyrinx_stream_rx_snapshot_t, suppressed_duplicates) == 200, "snapshot v1 layout");

#define SRX_PI 3.14159265358979323846264338327950288
#define SRX_CHIRP_LEN ((uint64_t)CYRINX_BULK_CHIRP_LEN)
#define SRX_DETECT_FFT 16384
#define SRX_DETECT_HALF (SRX_DETECT_FFT / 2 + 1)
#define SRX_DETECT_LAGS ((uint64_t)SRX_DETECT_FFT - SRX_CHIRP_LEN + 1)
/* Fewest new lags worth one detection block. Equal to the guard interval, so
 * every frame leaves at least this many lags after its chirp. */
#define SRX_DETECT_MIN_LAGS ((uint64_t)CYRINX_BULK_GUARD)
#define SRX_LEAD ((uint64_t)CYRINX_STREAM_RX_WINDOW_LEAD_SAMPLES)
#define SRX_TAIL ((uint64_t)CYRINX_STREAM_RX_WINDOW_TAIL_SAMPLES)
#define SRX_PEAK_LAGS ((uint64_t)CYRINX_STREAM_RX_PEAK_SEARCH_LAGS)
/* Extra lead before a secondary-channel peak the primary did not confirm. */
#define SRX_PREROLL SRX_PEAK_LAGS
/* After a decode with no CRC-valid block, the scan resumes this far past the
 * peak, beyond the chirp's main correlation lobe, so a transmission that
 * restarted within the peak search span is still found. */
#define SRX_LOBE_SKIP 64u
/* Lags between fresh window-energy sums in detection. */
#define SRX_ENERGY_RESUM 1024u
#define SRX_HISTORY_SLACK 16384u
#define SRX_DEFAULT_EVENTS 16u
#define SRX_GAPS CYRINX_STREAM_RX_GAP_RECORDS
/* Guard intervals that differ by at least this many samples are not mistaken for each other. */
#define SRX_GUARDS_APART 1024u
/* The first training symbol starts this far after the chirp's first sample. */
#define SRX_TRAINING (SRX_CHIRP_LEN + (uint64_t)CYRINX_BULK_GUARD)
/* Frames on the list of those waiting for a longer shape. Echoes take places too, so when it is full the
 * faintest chirp goes: the quietest one received, however clean. */
#define SRX_LITTLE_LONGER 24000u /* srx_looks_longer: half a second */
#define SRX_WAITING 16u
/* The scan stops this far before the sample a listed decode is due at. Enough that a chirp triggered on
 * before that point has been located (the peak search on both channels) by the time the decode is due, and
 * that the last detection block has its fewest lags. */
#define SRX_SCAN_BEHIND (SRX_CHIRP_LEN + 2048u)
_Static_assert(SRX_SCAN_BEHIND >= SRX_CHIRP_LEN + SRX_DETECT_MIN_LAGS, "the last block is long enough");
_Static_assert(SRX_SCAN_BEHIND >= SRX_CHIRP_LEN + 2u * SRX_PEAK_LAGS, "the peak search has its audio");

/* A sound goes on when a later guard interval is received with at least this share of the power of the first
 * one. Being wrong about it costs computing time or a later report, not a frame. */
#define SRX_GUARD_SHARE 0.15

/* A frame may be of this shape when what repeats outside the guard intervals is at most this share of what
 * repeats inside them. Being wrong costs computing time, or a frame that only following echoes would read. */
#define SRX_OUTSIDE_SHARE 0.5

/* There are symbols when at least this share of the power received in what should be guard intervals repeats.
 * In noise 7 dB louder than the sound that much still does. */
#define SRX_SYMBOL_SHARE 0.15

typedef struct {
    uint64_t stored_index; /* ring frames stored before the gap */
    uint64_t start;        /* first missing absolute index */
    uint64_t length;       /* missing frames, possibly 0 */
    uint32_t causes;
} srx_gap;

/* One kind of frame the receiver listens for. */
typedef struct {
    cyrinx_profile_v2_t profile;
    uint64_t frame_samples;
    uint64_t payload_bytes;
    uint32_t n_blocks;
    int follow; /* decode with the echo-following receiver what the profile's own leaves unfinished */
} srx_shape;

/* A located frame. */
typedef struct {
    uint64_t peak;    /* its chirp's first sample */
    uint64_t preroll; /* extra decode lead, SRX_PREROLL when the primary did not confirm the chirp */
    double strength;  /* how loud its chirp was received, relative to the chirp as sent */
    uint32_t shape;   /* the one to try next */
    uint32_t unread;  /* 1 + the `follow` shape to try again if the sound ended with it, or 0 */
    uint32_t skipped; /* the shapes passed over for longer ones, a bit each (srx_looks_longer) */
    int back;         /* the longer ones are done with: those are left, and `shape` is one of them */
    int untried;      /* a longer one could not be tried, for want of audio: no block, no frame */
    int quiet;        /* not reported when no block is valid: it starts inside a frame that was reported,
                       * or a readable frame started inside its longest span (SRX_QUIET) */
    cyrinx_batch_result_t own; /* with `unread`: what the profile's own receiver gave, with no valid block */
} srx_located;

/* The same, but nothing of that frame could be read: it may have been a false chirp, and this one the start
 * of a real sound. That still counts as one that may be arriving (srx_awaits_longer). */
#define SRX_QUIET_UNSURE 2
#define SRX_QUIET 1

struct cyrinx_stream_rx {
    /* ---- immutable after create ---- */
    srx_shape shapes[CYRINX_INTERNAL_STREAM_RX_MAX_SHAPES]; /* shortest frame first */
    uint32_t shape_count;
    cyrinx_stream_rx_allocator_t allocator;
    int has_allocator;
    size_t total_bytes;
    uint32_t channels;
    uint32_t max_events;
    uint64_t ingress_cap;
    uint64_t hist_cap;
    double threshold;
    uint64_t payload_stride; /* largest payload of any shape */
    uint32_t block_stride;   /* most blocks of any shape */
    float *ring;
    float *hist[2];
    cyrinx_stream_rx_event_t *events;
    uint8_t *event_payload;
    cyrinx_combine_store *store; /* the caller's, or NULL */
    uint8_t *event_validity;
    uint8_t *last_payload;  /* payload of the frame delivered last */
    uint8_t *last_validity; /* its ordered validity mask */
    double *chirp;
    double chirp_energy;
    double *det_time;
    double *det_ref_re;
    double *det_ref_im;
    double *det_x_re;
    double *det_x_im;
    cyrinx_rfft_plan *fwd;
    cyrinx_irfft_plan *inv;

    /* ---- shared: producer writes, worker reads (or the reverse for ring_read/gap_read) ---- */
    _Atomic uint64_t ring_write;
    _Atomic uint64_t ring_read;
    srx_gap gaps[SRX_GAPS];
    _Atomic uint64_t gap_write;
    _Atomic uint64_t gap_read;
    _Atomic uint64_t producer_position;
    _Atomic uint64_t overflow_events;
    _Atomic uint64_t overflow_dropped;
    _Atomic uint64_t declared_gaps;
    _Atomic uint64_t declared_samples;
    _Atomic uint64_t ingress_high_water;
    _Atomic uint32_t rt_inside;
    _Atomic uintptr_t rt_thread;
    _Atomic uint32_t rt_violations;
    _Atomic uint32_t rt_site;
    _Atomic uint32_t fault_flags;

    /* ---- producer private ---- */
    uint64_t prod_abs;
    int pending_active;
    srx_gap pending;

    /* ---- worker private ---- */
    uint64_t hist_start; /* absolute index of hist[c][0] */
    uint64_t hist_len;
    uint32_t state;
    uint64_t search_pos;
    uint64_t trigger_lag;
    uint32_t trigger_channel;
    int trigger_late;   /* found in the last few lags before a gap */
    srx_located found;  /* FRAME_PENDING: awaiting its shortest shape. PEAK_PENDING: peak in progress */
    int secondary_peak; /* PEAK_PENDING: peak found on a secondary channel, primary check due */
    srx_located waiting[SRX_WAITING]; /* no valid block as a shorter shape; in no order */
    uint32_t waiting_count;
    int has_last_frame; /* the last_* fields describe a frame */
    int paired;         /* set once by the live link: hold after a frame with no valid block */
    int held;           /* paired: no search or decode until the link releases it */
    uint32_t last_shape;
    int has_vain;     /* echoes were followed in `vain` without a valid block */
    srx_located vain; /* its shape is the one that was tried */
    uint64_t last_frame_start;
    uint64_t last_frame_end;
    int last_readable; /* a block of it was valid */
    cyrinx_internal_stream_rx_cut_fn on_cut;
    void *on_cut_context;
    uint64_t suppressed_candidates;
    uint64_t suppressed_duplicates;
    uint32_t reacquiring;
    uint64_t reacquire_from;
    uint32_t ev_head;
    uint32_t ev_count;
    uint64_t sequence;
    uint32_t generation;
    uint64_t frames_delivered;
    uint64_t frames_abandoned;
    uint64_t hist_high_water;
    uint64_t ev_high_water;
    uint64_t detection_blocks;
    uint64_t process_blocked;
};

/* ---------------- Real-time-path guard ----------------
 * While a producer call runs, the context holds rt_inside = 1 and the calling
 * thread's token. Every guarded operation (allocation, FFT, correlation,
 * decode) checks both on entry and records a violation when it is running
 * inside a producer call on that thread, so a forbidden operation that reaches
 * the producer path is observed rather than silently tolerated; the worker,
 * running concurrently on another thread, does not match the token.
 *
 * The marker is deliberately not thread-local storage: on Android below API 29
 * a _Thread_local variable compiles to __emutls_get_address, whose first use on
 * a thread allocates, which is what the producer path must not do. */
static uintptr_t srx_thread_token(void) {
#if defined(_WIN32)
    return (uintptr_t)GetCurrentThreadId();
#else
    return (uintptr_t)pthread_self();
#endif
}

static void srx_rt_check(cyrinx_stream_rx_t *rx, uint32_t site) {
    if (rx == NULL || atomic_load_explicit(&rx->rt_inside, memory_order_relaxed) == 0 ||
        atomic_load_explicit(&rx->rt_thread, memory_order_relaxed) != srx_thread_token()) {
        return;
    }
    uint32_t previous = atomic_fetch_add_explicit(&rx->rt_violations, 1u, memory_order_relaxed);
    if (previous == 0) {
        atomic_store_explicit(&rx->rt_site, site, memory_order_relaxed);
    }
}

static void *srx_allocate(cyrinx_stream_rx_t *rx, const cyrinx_stream_rx_allocator_t *allocator,
                          size_t bytes) {
    srx_rt_check(rx, CYRINX_STREAM_RX_RT_SITE_ALLOCATE);
    if (allocator != NULL && allocator->allocate != NULL) {
        return allocator->allocate(allocator->user, bytes);
    }
    return malloc(bytes);
}

static void srx_deallocate(cyrinx_stream_rx_t *rx, const cyrinx_stream_rx_allocator_t *allocator,
                           void *pointer, size_t bytes) {
    srx_rt_check(rx, CYRINX_STREAM_RX_RT_SITE_DEALLOCATE);
    if (allocator != NULL && allocator->deallocate != NULL) {
        allocator->deallocate(allocator->user, pointer, bytes);
        return;
    }
    free(pointer);
}

/* ---------------- Layout planning ---------------- */

typedef struct {
    uint32_t channels;
    uint32_t max_events;
    uint64_t ingress_cap;
    uint64_t hist_cap;
    double threshold;
    srx_shape shapes[CYRINX_INTERNAL_STREAM_RX_MAX_SHAPES];
    uint64_t payload_stride;
    uint32_t block_stride;
    double chirp_f0;
    double chirp_f1;
    size_t off_ring, off_hist, off_events, off_payload, off_validity, off_last, off_chirp, off_det;
    size_t total;
} srx_plan;

static size_t srx_align8(size_t value) {
    return (value + 7u) & ~(size_t)7u;
}

/* Append `bytes` to a running layout total; 0 on overflow beyond the declared bound. */
static int srx_layout_add(size_t *total, size_t *offset, uint64_t bytes) {
    *offset = srx_align8(*total);
    if (bytes > CYRINX_STREAM_RX_MAX_CONTEXT_BYTES || *offset > CYRINX_STREAM_RX_MAX_CONTEXT_BYTES) {
        return 0;
    }
    uint64_t end = (uint64_t)*offset + bytes;
    if (end > CYRINX_STREAM_RX_MAX_CONTEXT_BYTES) {
        return 0;
    }
    *total = (size_t)end;
    return 1;
}

/* Fill in one shape and the chirp it begins with. */
static cyrinx_abi_status_t srx_plan_shape(const cyrinx_profile_v2_t *profile, srx_shape *shape, double *f0,
                                          double *f1) {
    if (profile == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_abi_status_t status = cyrinx_profile_v2_validate(profile);
    if (status != CYRINX_STATUS_OK) {
        return status;
    }
    cyrinx_profile_t view;
    cyrinx_internal_profile_v1_view(profile, &view);
    cyrinx_bulk_config cfg;
    status = cyrinx_internal_profile_to_bulk_config(&view, &cfg);
    if (status != CYRINX_STATUS_OK) {
        return status;
    }
    cyrinx_bulk_geometry geometry;
    if (cyrinx_bulk_compute_geometry(&cfg, &geometry) != 0 || geometry.frame_samples <= 0 ||
        geometry.payload_bytes < 0 || geometry.n_blocks <= 0) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    shape->profile = *profile;
    shape->profile.struct_size = CYRINX_PROFILE_V2_SIZE;
    shape->frame_samples = (uint64_t)geometry.frame_samples;
    shape->payload_bytes = (uint64_t)geometry.payload_bytes;
    shape->n_blocks = (uint32_t)geometry.n_blocks;
    *f0 = cfg.chirp_f0 > 0 ? cfg.chirp_f0 : CYRINX_BULK_CHIRP_F0;
    *f1 = cfg.chirp_f1 > 0 ? cfg.chirp_f1 : CYRINX_BULK_CHIRP_F1;
    return CYRINX_STATUS_OK;
}

/* Whether a valid block names the right one of two profiles. The decoder tolerates a small error in where
 * symbols lie, so profiles whose guards are only a few samples apart can read each other's blocks. With
 * equal guards the symbols lie in the same places, and the coding has to differ: how many bits a carrier
 * holds, how much is redundant, or how many symbols the frame's blocks are spread over. */
static int srx_told_apart(const cyrinx_profile_v2_t *a, const cyrinx_profile_v2_t *b) {
    if (a->id == b->id || a->fft_size != b->fft_size) {
        return 0; /* different transforms might do, but nothing needs them and they are not tested */
    }
    if (a->cyclic_prefix != b->cyclic_prefix) {
        const uint32_t apart = a->cyclic_prefix > b->cyclic_prefix ? a->cyclic_prefix - b->cyclic_prefix
                                                                   : b->cyclic_prefix - a->cyclic_prefix;
        return apart >= SRX_GUARDS_APART;
    }
    return a->modulation != b->modulation || a->code_rate != b->code_rate ||
           a->symbol_count != b->symbol_count;
}

/* Where the first symbol of `longer` that starts after the end of `ended` starts, counted from the chirp. */
static uint64_t srx_next_symbol(const srx_shape *ended, const srx_shape *longer) {
    const uint64_t symbol = (uint64_t)longer->profile.cyclic_prefix + longer->profile.fft_size;
    const uint64_t span = ended->frame_samples - SRX_TRAINING;
    return SRX_TRAINING + (span + symbol - 1) / symbol * symbol;
}

/* Samples from its chirp to the end of its decode window, for a frame of this shape. An unconfirmed
 * secondary peak can precede the primary's frame by up to the peak search span, so its tail is that much
 * longer. */
static uint64_t srx_shape_window(const srx_shape *shape, uint64_t preroll) {
    return shape->frame_samples + SRX_TAIL + (preroll > 0 ? SRX_PEAK_LAGS : 0);
}

/* Samples after the chirp's start that srx_goes_on needs, to see whether a frame ended as `ended` does. */
static uint64_t srx_shape_ended(const srx_shape *shapes, uint32_t count, const srx_shape *ended,
                                uint64_t preroll) {
    uint64_t needs = srx_shape_window(ended, preroll);
    for (uint32_t i = 0; i < count; ++i) {
        const srx_shape *longer = &shapes[i];
        if (longer->frame_samples > ended->frame_samples) {
            const uint64_t end =
                srx_next_symbol(ended, longer) + longer->profile.cyclic_prefix + longer->profile.fft_size;
            needs = end > needs && end <= longer->frame_samples ? end : needs;
        }
    }
    return needs;
}

static cyrinx_abi_status_t srx_plan_layout(const cyrinx_profile_v2_t *const *profiles, uint32_t count,
                                           uint32_t follow, const cyrinx_stream_rx_config_t *config,
                                           srx_plan *plan) {
    if (profiles == NULL || count < 1 || count > CYRINX_INTERNAL_STREAM_RX_MAX_SHAPES || config == NULL ||
        plan == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    memset(plan, 0, sizeof(*plan));
    for (uint32_t i = 0; i < count; ++i) {
        srx_shape shape;
        memset(&shape, 0, sizeof(shape));
        shape.follow = (int)(follow >> i & 1u);
        double f0 = 0.0, f1 = 0.0;
        cyrinx_abi_status_t status = srx_plan_shape(profiles[i], &shape, &f0, &f1);
        if (status != CYRINX_STATUS_OK) {
            return status;
        }
        if (i > 0 && (f0 != plan->chirp_f0 || f1 != plan->chirp_f1 ||
                      shape.profile.sample_rate != plan->shapes[0].profile.sample_rate)) {
            return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
        }
        for (uint32_t j = 0; j < i; ++j) {
            if (!srx_told_apart(&plan->shapes[j].profile, &shape.profile)) {
                return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
            }
        }
        plan->chirp_f0 = f0;
        plan->chirp_f1 = f1;
        uint32_t at = i;
        while (at > 0 && plan->shapes[at - 1].frame_samples > shape.frame_samples) {
            plan->shapes[at] = plan->shapes[at - 1];
            at -= 1;
        }
        plan->shapes[at] = shape;
        if (shape.payload_bytes > plan->payload_stride) {
            plan->payload_stride = shape.payload_bytes;
        }
        if (shape.n_blocks > plan->block_stride) {
            plan->block_stride = shape.n_blocks;
        }
    }
    /* A listed frame remembers one shape to try again, so whether it ended as that one must be known by the
     * time the next is tried. Only the longest needs no remembering. */
    for (uint32_t i = 0; i + 2 < count; ++i) {
        if (plan->shapes[i].follow && plan->shapes[i + 1].follow &&
            srx_shape_ended(plan->shapes, count, &plan->shapes[i], 0) >
                srx_shape_window(&plan->shapes[i + 1], 0)) {
            return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
        }
    }
    if (!cyrinx_abi_accepts(config, CYRINX_STREAM_RX_CONFIG_V1_SIZE, CYRINX_STREAM_RX_CONFIG_ABI_VERSION) ||
        config->reserved0 != 0 || config->reserved1 != 0 || config->channel_count < 1 ||
        config->channel_count > CYRINX_STREAM_RX_MAX_CHANNELS ||
        config->max_queued_events > CYRINX_STREAM_RX_MAX_QUEUED_EVENTS ||
        config->ingress_capacity_frames > CYRINX_STREAM_RX_MAX_INGRESS_FRAMES ||
        config->history_capacity_frames > CYRINX_STREAM_RX_MAX_HISTORY_FRAMES) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    double threshold = config->detection_threshold;
    if (threshold == 0.0) {
        threshold = CYRINX_STREAM_RX_DEFAULT_DETECTION_THRESHOLD;
    } else if (!isfinite(threshold) || threshold < 0.0 || threshold > 1.0) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }

    plan->channels = config->channel_count;
    plan->max_events = config->max_queued_events == 0 ? SRX_DEFAULT_EVENTS : config->max_queued_events;
    plan->threshold = threshold;

    /* Lead (plus the secondary-trigger pre-roll), the peak search span, the
     * longest frame and its tail (plus a late-primary allowance), and one chirp of
     * correlation context. */
    uint64_t min_history = plan->shapes[count - 1].frame_samples + SRX_LEAD + SRX_PREROLL + SRX_TAIL +
                           SRX_PEAK_LAGS + SRX_PEAK_LAGS + SRX_CHIRP_LEN;
    if (min_history > CYRINX_STREAM_RX_MAX_HISTORY_FRAMES) {
        return CYRINX_STATUS_ERR_UNSUPPORTED;
    }
    if (config->history_capacity_frames == 0) {
        plan->hist_cap = min_history + SRX_HISTORY_SLACK;
        if (plan->hist_cap > CYRINX_STREAM_RX_MAX_HISTORY_FRAMES) {
            plan->hist_cap = CYRINX_STREAM_RX_MAX_HISTORY_FRAMES;
        }
    } else if (config->history_capacity_frames < min_history) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    } else {
        plan->hist_cap = config->history_capacity_frames;
    }
    if (config->ingress_capacity_frames == 0) {
        plan->ingress_cap = 2u * (uint64_t)plan->shapes[0].profile.sample_rate;
        if (plan->ingress_cap > CYRINX_STREAM_RX_MAX_INGRESS_FRAMES) {
            plan->ingress_cap = CYRINX_STREAM_RX_MAX_INGRESS_FRAMES;
        }
    } else {
        plan->ingress_cap = config->ingress_capacity_frames;
    }

    size_t total = sizeof(struct cyrinx_stream_rx);
    size_t unused = 0;
    int ok = srx_layout_add(&total, &unused, 0) &&
             srx_layout_add(&total, &plan->off_ring, plan->ingress_cap * plan->channels * sizeof(float)) &&
             srx_layout_add(&total, &plan->off_hist, plan->hist_cap * plan->channels * sizeof(float)) &&
             srx_layout_add(&total, &plan->off_events,
                            (uint64_t)plan->max_events * sizeof(cyrinx_stream_rx_event_t)) &&
             srx_layout_add(&total, &plan->off_payload, (uint64_t)plan->max_events * plan->payload_stride) &&
             srx_layout_add(&total, &plan->off_validity, (uint64_t)plan->max_events * plan->block_stride) &&
             srx_layout_add(&total, &plan->off_last, plan->payload_stride + plan->block_stride) &&
             srx_layout_add(&total, &plan->off_chirp, SRX_CHIRP_LEN * sizeof(double)) &&
             srx_layout_add(&total, &plan->off_det,
                            ((uint64_t)SRX_DETECT_FFT + 4u * SRX_DETECT_HALF) * sizeof(double));
    if (!ok) {
        return CYRINX_STATUS_ERR_UNSUPPORTED;
    }
    plan->total = srx_align8(total);
    return CYRINX_STATUS_OK;
}

/* modem.py:make_chirp, as cyrinx_bulk.c builds the preamble: a linear chirp
 * f0..f1 with 128-sample raised-cosine ramps. A copy, because the encoder's
 * is static to cyrinx_bulk.c; the stream suites locate every registered
 * profile's frames at their exact encoded offsets through it. */
static void srx_make_chirp(double *out, int n, double sr, double f0, double f1) {
    double duration = (double)n / sr;
    int ramp = 128;
    for (int i = 0; i < n; ++i) {
        double t = (double)i / sr;
        double phase = 2.0 * SRX_PI * (f0 * t + 0.5 * (f1 - f0) * t * t / duration);
        double envelope = 1.0;
        if (i < ramp) {
            envelope = 0.5 - 0.5 * cos(SRX_PI * (double)i / (double)ramp);
        } else if (i >= n - ramp) {
            int j = n - 1 - i;
            envelope = 0.5 - 0.5 * cos(SRX_PI * (double)j / (double)ramp);
        }
        out[i] = sin(phase) * envelope;
    }
}

static void srx_reset_state(cyrinx_stream_rx_t *rx) {
    atomic_store_explicit(&rx->ring_write, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->ring_read, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->gap_write, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->gap_read, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->producer_position, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->overflow_events, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->overflow_dropped, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->declared_gaps, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->declared_samples, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->ingress_high_water, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->rt_inside, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->rt_thread, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->rt_violations, 0, memory_order_relaxed);
    atomic_store_explicit(&rx->rt_site, CYRINX_STREAM_RX_RT_SITE_NONE, memory_order_relaxed);
    memset(rx->gaps, 0, sizeof(rx->gaps));
    rx->prod_abs = 0;
    rx->pending_active = 0;
    memset(&rx->pending, 0, sizeof(rx->pending));
    rx->hist_start = 0;
    rx->hist_len = 0;
    rx->state = CYRINX_STREAM_RX_STATE_SEARCHING;
    rx->search_pos = 0;
    rx->trigger_lag = 0;
    rx->trigger_channel = 0;
    rx->trigger_late = 0;
    memset(&rx->found, 0, sizeof(rx->found));
    rx->secondary_peak = 0;
    rx->waiting_count = 0;
    rx->has_vain = 0;
    rx->has_last_frame = 0;
    rx->held = 0;
    rx->last_shape = 0;
    rx->last_frame_start = 0;
    rx->last_frame_end = 0;
    rx->last_readable = 0;
    rx->suppressed_candidates = 0;
    rx->suppressed_duplicates = 0;
    rx->reacquiring = 0;
    rx->reacquire_from = 0;
    rx->ev_head = 0;
    rx->ev_count = 0;
    rx->sequence = 0;
    rx->frames_delivered = 0;
    rx->frames_abandoned = 0;
    rx->hist_high_water = 0;
    rx->ev_high_water = 0;
    rx->detection_blocks = 0;
    rx->process_blocked = 0;
}

/* Guarded FFT entry points: everything the detector transforms goes through these. */
static void srx_fft_forward(cyrinx_stream_rx_t *rx, const double *time_in, double *re, double *im) {
    srx_rt_check(rx, CYRINX_STREAM_RX_RT_SITE_FFT);
    cyrinx_rfft(rx->fwd, time_in, re, im);
}

static void srx_fft_inverse(cyrinx_stream_rx_t *rx, const double *re, const double *im, double *time_out) {
    srx_rt_check(rx, CYRINX_STREAM_RX_RT_SITE_FFT);
    cyrinx_irfft(rx->inv, re, im, time_out);
}

cyrinx_abi_status_t cyrinx_stream_rx_required_bytes(const cyrinx_profile_v2_t *profile,
                                                    const cyrinx_stream_rx_config_t *config,
                                                    uint64_t *out_bytes) {
    if (out_bytes == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    srx_plan plan;
    cyrinx_abi_status_t status = srx_plan_layout(&profile, 1, 0, config, &plan);
    if (status == CYRINX_STATUS_OK) {
        *out_bytes = (uint64_t)plan.total;
    }
    return status;
}

cyrinx_abi_status_t cyrinx_stream_rx_create(const cyrinx_profile_v2_t *profile,
                                            const cyrinx_stream_rx_config_t *config,
                                            const cyrinx_stream_rx_allocator_t *allocator,
                                            cyrinx_stream_rx_t **out_rx) {
    return cyrinx_internal_stream_rx_create_shapes(&profile, 1, 0, config, allocator, out_rx);
}

cyrinx_abi_status_t cyrinx_internal_stream_rx_create_shapes(const cyrinx_profile_v2_t *const *profiles,
                                                            uint32_t count, uint32_t follow,
                                                            const cyrinx_stream_rx_config_t *config,
                                                            const cyrinx_stream_rx_allocator_t *allocator,
                                                            cyrinx_stream_rx_t **out_rx) {
    if (out_rx == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    if (allocator != NULL && ((allocator->allocate == NULL) != (allocator->deallocate == NULL))) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    srx_plan plan;
    cyrinx_abi_status_t status = srx_plan_layout(profiles, count, follow, config, &plan);
    if (status != CYRINX_STATUS_OK) {
        return status;
    }
    /* The producer and worker share 64-bit counters; on a target where they
     * are not lock-free an atomic access could take a lock on the audio thread. */
    if (!__atomic_always_lock_free(sizeof(uint64_t), 0)) {
        return CYRINX_STATUS_ERR_UNSUPPORTED;
    }

    uint8_t *base = (uint8_t *)srx_allocate(NULL, allocator, plan.total);
    if (base == NULL) {
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    if (((uintptr_t)base & 7u) != 0) {
        srx_deallocate(NULL, allocator, base, plan.total);
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    memset(base, 0, plan.total);
    cyrinx_stream_rx_t *rx = (cyrinx_stream_rx_t *)base;
    memcpy(rx->shapes, plan.shapes, sizeof(rx->shapes));
    rx->shape_count = count;
    if (allocator != NULL && allocator->allocate != NULL) {
        rx->allocator = *allocator;
        rx->has_allocator = 1;
    }
    rx->total_bytes = plan.total;
    rx->channels = plan.channels;
    rx->max_events = plan.max_events;
    rx->ingress_cap = plan.ingress_cap;
    rx->hist_cap = plan.hist_cap;
    rx->threshold = plan.threshold;
    rx->payload_stride = plan.payload_stride;
    rx->block_stride = plan.block_stride;
    rx->ring = (float *)(base + plan.off_ring);
    rx->hist[0] = (float *)(base + plan.off_hist);
    rx->hist[1] = plan.channels == 2 ? rx->hist[0] + plan.hist_cap : NULL;
    rx->events = (cyrinx_stream_rx_event_t *)(base + plan.off_events);
    rx->event_payload = base + plan.off_payload;
    rx->event_validity = base + plan.off_validity;
    rx->last_payload = base + plan.off_last;
    rx->last_validity = rx->last_payload + plan.payload_stride;
    rx->chirp = (double *)(base + plan.off_chirp);
    double *det = (double *)(base + plan.off_det);
    rx->det_time = det;
    rx->det_ref_re = det + SRX_DETECT_FFT;
    rx->det_ref_im = rx->det_ref_re + SRX_DETECT_HALF;
    rx->det_x_re = rx->det_ref_im + SRX_DETECT_HALF;
    rx->det_x_im = rx->det_x_re + SRX_DETECT_HALF;

    rx->fwd = cyrinx_rfft_create(SRX_DETECT_FFT);
    rx->inv = cyrinx_irfft_create(SRX_DETECT_FFT);
    if (rx->fwd == NULL || rx->inv == NULL) {
        cyrinx_rfft_destroy(rx->fwd);
        cyrinx_irfft_destroy(rx->inv);
        srx_deallocate(NULL, allocator, base, plan.total);
        return CYRINX_STATUS_ERR_INTERNAL;
    }

    srx_make_chirp(rx->chirp, (int)SRX_CHIRP_LEN, (double)plan.shapes[0].profile.sample_rate, plan.chirp_f0,
                   plan.chirp_f1);
    double energy = 0.0;
    memset(rx->det_time, 0, (size_t)SRX_DETECT_FFT * sizeof(double));
    for (uint64_t k = 0; k < SRX_CHIRP_LEN; ++k) {
        rx->det_time[k] = rx->chirp[k];
        energy += rx->chirp[k] * rx->chirp[k];
    }
    rx->chirp_energy = energy;
    srx_fft_forward(rx, rx->det_time, rx->det_ref_re, rx->det_ref_im);

    srx_reset_state(rx);
    rx->generation = 0;
    *out_rx = rx;
    return CYRINX_STATUS_OK;
}

void cyrinx_stream_rx_destroy(cyrinx_stream_rx_t *rx) {
    if (rx == NULL) {
        return;
    }
    cyrinx_rfft_destroy(rx->fwd);
    cyrinx_irfft_destroy(rx->inv);
    cyrinx_stream_rx_allocator_t allocator = rx->allocator;
    int has_allocator = rx->has_allocator;
    size_t total = rx->total_bytes;
    srx_deallocate(NULL, has_allocator ? &allocator : NULL, rx, total);
}

cyrinx_abi_status_t cyrinx_stream_rx_reset(cyrinx_stream_rx_t *rx) {
    if (rx == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    srx_reset_state(rx);
    cyrinx_internal_stream_rx_set_store(rx, rx->store);
    rx->generation += 1;
    return CYRINX_STATUS_OK;
}

void cyrinx_internal_stream_rx_set_store(cyrinx_stream_rx_t *rx, cyrinx_combine_store *store) {
    rx->store = store;
    if (store != NULL) {
        memset(store, 0, sizeof(*store));
    }
}

void cyrinx_internal_stream_rx_set_faults(cyrinx_stream_rx_t *rx, uint32_t flags) {
    if (rx != NULL) {
        atomic_store_explicit(&rx->fault_flags, flags, memory_order_relaxed);
    }
}

static double srx_finite(float sample) {
    double value = (double)sample;
    return isfinite(value) ? value : 0.0; /* detection only; the decoder sees the raw sample */
}

/* Direct correlation of `count` lags against the chirp, the batch decoder's
 * definition (argmax of |sum x[i+k] chirp[k]|, earliest lag on a tie), with
 * non-finite samples read as zero as in the FFT detector. Returns the offset
 * of the best lag and writes its normalized correlation to *out_score. */
static double srx_correlation_at(const cyrinx_stream_rx_t *rx, const float *x, uint64_t i) {
    double acc = 0.0;
    for (uint64_t k = 0; k < SRX_CHIRP_LEN; ++k) {
        acc += srx_finite(x[i + k]) * rx->chirp[k];
    }
    return fabs(acc);
}

/* The earliest arrival at or before lag `peak` (strongest |correlation| `best`)
 * among lags 0 .. peak - SRX_EARLY_MIN_LEAD: the first local maximum of at
 * least SRX_EARLY_FRACTION of the peak whose own normalized correlation passes
 * the detection threshold (so a noise lag of a faint channel is not taken),
 * else `peak`. The batch decoder applies
 * the same rule (cyrinx_bulk.c, cyrinx_earliest_arrival); anchoring the window
 * on the strongest arrival would leave an earlier direct path more than
 * SRX_LEAD samples before it outside the window, where the decoder cannot
 * find it. */
#define SRX_EARLY_FRACTION 0.35
#define SRX_EARLY_MIN_LEAD 24u
static uint64_t srx_earliest_arrival(const cyrinx_stream_rx_t *rx, const float *x, uint64_t peak,
                                     double best) {
    const double level = SRX_EARLY_FRACTION * best;
    if (!(level > 0.0) || peak < SRX_EARLY_MIN_LEAD) {
        return peak;
    }
    for (uint64_t i = 0; i + SRX_EARLY_MIN_LEAD <= peak; ++i) {
        double v = srx_correlation_at(rx, x, i);
        if (v < level || (i > 0 && v < srx_correlation_at(rx, x, i - 1)) ||
            v < srx_correlation_at(rx, x, i + 1)) {
            continue;
        }
        double energy = 0.0;
        for (uint64_t k = 0; k < SRX_CHIRP_LEN; ++k) {
            double s = srx_finite(x[i + k]);
            energy += s * s;
        }
        if (energy > 0.0 && v / sqrt(rx->chirp_energy * energy) >= rx->threshold) {
            return i;
        }
    }
    return peak;
}

static uint64_t srx_direct_peak(cyrinx_stream_rx_t *rx, const float *x, uint64_t count, double *out_score,
                                double *out_strength) {
    srx_rt_check(rx, CYRINX_STREAM_RX_RT_SITE_CORRELATION);
    uint64_t best_i = 0;
    double best = -1.0;
    for (uint64_t i = 0; i < count; ++i) {
        double acc = 0.0;
        for (uint64_t k = 0; k < SRX_CHIRP_LEN; ++k) {
            acc += srx_finite(x[i + k]) * rx->chirp[k];
        }
        double a = fabs(acc);
        if (a > best) {
            best = a;
            best_i = i;
        }
    }
    double energy = 0.0;
    for (uint64_t k = 0; k < SRX_CHIRP_LEN; ++k) {
        double v = srx_finite(x[best_i + k]);
        energy += v * v;
    }
    *out_score = energy > 0.0 ? best / sqrt(rx->chirp_energy * energy) : 0.0;
    *out_strength = best / rx->chirp_energy;
    return srx_earliest_arrival(rx, x, best_i, best);
}

/* Fault injection for the real-time negative controls. Outside the producer
 * region on purpose: the static audit allows exactly this one call. */
static void srx_inject_faults(cyrinx_stream_rx_t *rx, uint32_t flags, const float *samples, size_t frames) {
    if ((flags & CYRINX_STREAM_RX_FAULT_ALLOCATE_IN_PUSH) != 0) {
        const cyrinx_stream_rx_allocator_t *allocator = rx->has_allocator ? &rx->allocator : NULL;
        void *probe = srx_allocate(rx, allocator, 64);
        if (probe != NULL) {
            srx_deallocate(rx, allocator, probe, 64);
        }
    }
    if ((flags & CYRINX_STREAM_RX_FAULT_CORRELATE_IN_PUSH) != 0 && samples != NULL &&
        frames * rx->channels >= SRX_CHIRP_LEN) {
        double score = 0.0, strength = 0.0;
        (void)srx_direct_peak(rx, samples, 1, &score, &strength);
    }
    if ((flags & CYRINX_STREAM_RX_FAULT_FFT_IN_PUSH) != 0) {
        srx_fft_forward(rx, rx->det_time, rx->det_x_re, rx->det_x_im);
    }
}

/* BEGIN REAL-TIME PRODUCER PATH
 * Everything between this marker and the matching END marker runs on the
 * audio thread. A test reads this region and rejects any call outside its
 * allowlist (docs/STREAM_RX.md, Real-time proof). */

static void srx_rt_enter(cyrinx_stream_rx_t *rx) {
    atomic_store_explicit(&rx->rt_thread, srx_thread_token(), memory_order_relaxed);
    atomic_store_explicit(&rx->rt_inside, 1u, memory_order_relaxed);
}

static void srx_rt_leave(cyrinx_stream_rx_t *rx) {
    atomic_store_explicit(&rx->rt_inside, 0u, memory_order_relaxed);
}

static void srx_publish_pending(cyrinx_stream_rx_t *rx) {
    if (!rx->pending_active) {
        return;
    }
    uint64_t write = atomic_load_explicit(&rx->gap_write, memory_order_relaxed);
    uint64_t read = atomic_load_explicit(&rx->gap_read, memory_order_acquire);
    if (write - read >= SRX_GAPS) {
        return;
    }
    rx->gaps[write % SRX_GAPS] = rx->pending;
    atomic_store_explicit(&rx->gap_write, write + 1, memory_order_release);
    rx->pending_active = 0;
}

/* Record `length` missing frames starting at the producer's current position.
 * Returns 1 when the gap went into a published record, 0 when it is pending. */
static int srx_record_gap(cyrinx_stream_rx_t *rx, uint64_t length, uint32_t cause) {
    if (rx->pending_active) {
        rx->pending.length += length;
        rx->pending.causes |= cause;
    } else {
        rx->pending.stored_index = atomic_load_explicit(&rx->ring_write, memory_order_relaxed);
        rx->pending.start = rx->prod_abs;
        rx->pending.length = length;
        rx->pending.causes = cause;
        rx->pending_active = 1;
    }
    srx_publish_pending(rx);
    return !rx->pending_active;
}

cyrinx_abi_status_t cyrinx_stream_rx_push(cyrinx_stream_rx_t *rx, const float *interleaved, size_t frames) {
    if (rx == NULL || (interleaved == NULL && frames != 0) || (uint64_t)frames > UINT64_MAX - rx->prod_abs) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    if (frames == 0) {
        /* Stores nothing, but hands over a gap still pending for want of a free
         * record, so a stream that has stopped can still report its last gap. */
        srx_rt_enter(rx);
        srx_publish_pending(rx);
        cyrinx_abi_status_t pending = rx->pending_active ? CYRINX_STATUS_ERR_BUSY : CYRINX_STATUS_OK;
        srx_rt_leave(rx);
        return pending;
    }
    srx_rt_enter(rx);
    uint32_t faults = atomic_load_explicit(&rx->fault_flags, memory_order_relaxed);
    if (faults != 0) {
        srx_inject_faults(rx, faults, interleaved, frames);
    }
    srx_publish_pending(rx);
    uint64_t write = atomic_load_explicit(&rx->ring_write, memory_order_relaxed);
    uint64_t read = atomic_load_explicit(&rx->ring_read, memory_order_acquire);
    uint64_t space = rx->ingress_cap - (write - read);
    uint64_t store = rx->pending_active ? 0 : (uint64_t)frames;
    if (store > space) {
        store = space;
    }
    uint32_t channels = rx->channels;
    uint64_t slot = write % rx->ingress_cap;
    uint64_t first = rx->ingress_cap - slot;
    if (first > store) {
        first = store;
    }
    float *ring = rx->ring;
    for (uint64_t i = 0; i < first * channels; ++i) {
        ring[slot * channels + i] = interleaved[i];
    }
    for (uint64_t i = first * channels; i < store * channels; ++i) {
        ring[i - first * channels] = interleaved[i];
    }
    /* The producer position covers this whole call (stored and dropped frames)
     * before the release store below makes any of it consumable, so the worker
     * can never have consumed an index the snapshot's producer position lacks. */
    atomic_store_explicit(&rx->producer_position, rx->prod_abs + (uint64_t)frames, memory_order_relaxed);
    atomic_store_explicit(&rx->ring_write, write + store, memory_order_release);
    uint64_t fill = write + store - read;
    if (fill > atomic_load_explicit(&rx->ingress_high_water, memory_order_relaxed)) {
        atomic_store_explicit(&rx->ingress_high_water, fill, memory_order_relaxed);
    }
    rx->prod_abs += store;
    cyrinx_abi_status_t status = CYRINX_STATUS_OK;
    uint64_t dropped = (uint64_t)frames - store;
    if (dropped > 0) {
        atomic_fetch_add_explicit(&rx->overflow_events, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&rx->overflow_dropped, dropped, memory_order_relaxed);
        (void)srx_record_gap(rx, dropped, CYRINX_STREAM_RX_GAP_OVERFLOW);
        rx->prod_abs += dropped;
        status = CYRINX_STATUS_ERR_BUSY;
    }
    srx_rt_leave(rx);
    return status;
}

cyrinx_abi_status_t cyrinx_stream_rx_declare_gap(cyrinx_stream_rx_t *rx, uint64_t missing_frames) {
    if (rx == NULL || missing_frames > UINT64_MAX - rx->prod_abs) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    srx_rt_enter(rx);
    srx_publish_pending(rx);
    atomic_fetch_add_explicit(&rx->declared_gaps, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&rx->declared_samples, missing_frames, memory_order_relaxed);
    /* Before the gap record's release makes the gap consumable (see push). */
    atomic_store_explicit(&rx->producer_position, rx->prod_abs + missing_frames, memory_order_relaxed);
    int published = srx_record_gap(rx, missing_frames, CYRINX_STREAM_RX_GAP_DECLARED);
    rx->prod_abs += missing_frames;
    srx_rt_leave(rx);
    return published ? CYRINX_STATUS_OK : CYRINX_STATUS_ERR_BUSY;
}

/* END REAL-TIME PRODUCER PATH */

/* ---------------- Worker ---------------- */

static uint64_t srx_hist_end(const cyrinx_stream_rx_t *rx) {
    return rx->hist_start + rx->hist_len;
}

/* First sample of a located frame's decode window. */
static uint64_t srx_window_start(const cyrinx_stream_rx_t *rx, const srx_located *frame) {
    uint64_t lead = SRX_LEAD + frame->preroll;
    uint64_t start = frame->peak > lead ? frame->peak - lead : 0;
    return start < rx->hist_start ? rx->hist_start : start;
}

/* srx_shape_window for a located frame. */
static uint64_t srx_window(const cyrinx_stream_rx_t *rx, const srx_located *frame, uint32_t index) {
    return srx_shape_window(&rx->shapes[index], frame->preroll);
}

/* srx_shape_ended for a located frame. */
static uint64_t srx_goes_on_needs(const cyrinx_stream_rx_t *rx, const srx_located *frame,
                                  const srx_shape *ended) {
    return srx_shape_ended(rx->shapes, rx->shape_count, ended, frame->preroll);
}

/* Whether the next thing to do with a frame is to see if the sound ended with the shape it was last tried
 * as, rather than to try the next one. */
static int srx_asks_first(const cyrinx_stream_rx_t *rx, const srx_located *frame) {
    return frame->unread != 0 && !frame->quiet &&
           srx_goes_on_needs(rx, frame, &rx->shapes[frame->unread - 1]) <=
               srx_window(rx, frame, frame->shape);
}

/* Samples from its chirp on that the next thing to do with it needs. */
static uint64_t srx_span(const cyrinx_stream_rx_t *rx, const srx_located *frame) {
    return srx_asks_first(rx, frame) ? srx_goes_on_needs(rx, frame, &rx->shapes[frame->unread - 1])
                                     : srx_window(rx, frame, frame->shape);
}

/* Where that ends, counted from the history's first sample: the absolute index can lie past the
 * last one there is. */
static uint64_t srx_due(const cyrinx_stream_rx_t *rx, const srx_located *frame) {
    return frame->peak - rx->hist_start + srx_span(rx, frame);
}

/* The listed frame whose decode is due first, the earlier one if two are; NULL when none is listed. */
static srx_located *srx_next_waiting(cyrinx_stream_rx_t *rx) {
    srx_located *next = NULL;
    for (uint32_t i = 0; i < rx->waiting_count; ++i) {
        srx_located *frame = &rx->waiting[i];
        const uint64_t due = srx_due(rx, frame);
        if (next == NULL || due < srx_due(rx, next) ||
            (due == srx_due(rx, next) && frame->peak < next->peak)) {
            next = frame;
        }
    }
    return next;
}

static void srx_unlist(cyrinx_stream_rx_t *rx, srx_located *frame) {
    rx->waiting_count -= 1;
    *frame = rx->waiting[rx->waiting_count];
}

/* A listed frame will not be tried again. */
static void srx_give_up(cyrinx_stream_rx_t *rx, srx_located *frame) {
    if (frame->quiet) {
        rx->suppressed_candidates += 1;
    } else {
        rx->frames_abandoned += 1;
    }
    srx_unlist(rx, frame);
}

/* A gap ends the wait of a listed frame. Whether it was one makes no difference here: it is given up either
 * way, and the scan has long gone on behind it. */
static void srx_cut_off(cyrinx_stream_rx_t *rx, srx_located *frame) {
    uint64_t unused = 0;
    if (rx->on_cut != NULL && frame->quiet != SRX_QUIET) {
        (void)rx->on_cut(rx->on_cut_context, frame->peak, true, &unused);
    }
    srx_give_up(rx, frame);
}

/* Turn to the shapes passed over for longer ones, of which none is left to try; 0 when there are none. */
static int srx_go_back(srx_located *listed) {
    if (listed->skipped == 0) {
        return 0;
    }
    listed->back = 1;
    listed->shape = 0;
    while ((listed->skipped >> listed->shape & 1u) == 0) {
        listed->shape += 1;
    }
    listed->skipped &= ~(1u << listed->shape);
    return 1;
}

/* List a frame for its next shape. */
static void srx_list(cyrinx_stream_rx_t *rx, const srx_located *frame) {
    if (rx->waiting_count == SRX_WAITING) {
        srx_located *faintest = &rx->waiting[0];
        for (uint32_t i = 1; i < SRX_WAITING; ++i) {
            const srx_located *other = &rx->waiting[i];
            if (other->strength < faintest->strength ||
                (other->strength == faintest->strength && other->peak > faintest->peak)) {
                faintest = &rx->waiting[i];
            }
        }
        if (frame->strength <= faintest->strength) {
            if (frame->quiet) {
                rx->suppressed_candidates += 1;
            } else {
                rx->frames_abandoned += 1;
            }
            return;
        }
        srx_give_up(rx, faintest);
    }
    rx->waiting[rx->waiting_count] = *frame;
    rx->waiting_count += 1;
}

/* Oldest absolute index the worker still needs. */
static uint64_t srx_keep_from(const cyrinx_stream_rx_t *rx) {
    uint64_t anchor = rx->search_pos;
    /* In stereo, a frame triggered on the secondary may be decoded from
     * SRX_PREROLL further back, so that much is kept while searching too. */
    uint64_t lead = SRX_LEAD + (rx->channels > 1 ? SRX_PREROLL : 0);
    if (rx->state == CYRINX_STREAM_RX_STATE_PEAK_PENDING) {
        anchor = rx->trigger_lag;
    } else if (rx->state == CYRINX_STREAM_RX_STATE_FRAME_PENDING) {
        anchor = rx->found.peak;
        lead = SRX_LEAD + rx->found.preroll;
    }
    uint64_t keep = anchor > lead ? anchor - lead : 0;
    for (uint32_t i = 0; i < rx->waiting_count; ++i) {
        const uint64_t start = srx_window_start(rx, &rx->waiting[i]);
        keep = start < keep ? start : keep;
    }
    if (keep < rx->hist_start) {
        keep = rx->hist_start;
    }
    uint64_t end = srx_hist_end(rx);
    return keep > end ? end : keep;
}

static void srx_compact(cyrinx_stream_rx_t *rx) {
    uint64_t keep = srx_keep_from(rx);
    uint64_t drop = keep - rx->hist_start;
    if (drop == 0) {
        return;
    }
    uint64_t remain = rx->hist_len - drop;
    for (uint32_t c = 0; c < rx->channels; ++c) {
        memmove(rx->hist[c], rx->hist[c] + drop, (size_t)remain * sizeof(float));
    }
    rx->hist_start = keep;
    rx->hist_len = remain;
}

static int srx_queue_full(const cyrinx_stream_rx_t *rx) {
    return rx->ev_count >= rx->max_events;
}

static cyrinx_stream_rx_event_t *srx_queue_tail(cyrinx_stream_rx_t *rx, const srx_shape *shape,
                                                uint32_t *out_slot) {
    uint32_t slot = (rx->ev_head + rx->ev_count) % rx->max_events;
    *out_slot = slot;
    cyrinx_stream_rx_event_t *event = &rx->events[slot];
    memset(event, 0, sizeof(*event));
    event->struct_size = CYRINX_STREAM_RX_EVENT_V1_SIZE;
    event->abi_version = CYRINX_STREAM_RX_EVENT_ABI_VERSION;
    event->generation = rx->generation;
    event->sequence = rx->sequence;
    event->profile_id = shape->profile.id;
    memcpy(event->profile_identity_sha256, shape->profile.identity_sha256, 32);
    return event;
}

static void srx_queue_commit(cyrinx_stream_rx_t *rx) {
    rx->ev_count += 1;
    rx->sequence += 1;
    if (rx->ev_count > rx->ev_high_water) {
        rx->ev_high_water = rx->ev_count;
    }
}

static double srx_square(float sample) {
    double v = (double)sample;
    return isfinite(v) ? v * v : 0.0;
}

/* Energy of the chirp-length window at x[0], summed directly. */
static double srx_window_energy(const float *x) {
    double e = 0.0;
    for (uint64_t k = 0; k < SRX_CHIRP_LEN; ++k) {
        e += srx_square(x[k]);
    }
    return e;
}

/* Normalized chirp correlation of `n_lags` lags from search_pos on one
 * channel. Returns the offset of the first lag at or above the threshold
 * among the first `limit` lags, or `limit` when none is. */
static uint64_t srx_detect_channel(cyrinx_stream_rx_t *rx, uint32_t channel, uint64_t n_lags,
                                   uint64_t limit) {
    const float *x = rx->hist[channel] + (rx->search_pos - rx->hist_start);
    uint64_t take = n_lags + SRX_CHIRP_LEN - 1;
    double *t = rx->det_time;
    for (uint64_t j = 0; j < take; ++j) {
        double v = (double)x[j];
        if (!isfinite(v)) {
            v = 0.0; /* detection only; the decoder still sees the raw sample */
        }
        t[j] = v;
    }
    if (take < SRX_DETECT_FFT) {
        memset(t + take, 0, (size_t)(SRX_DETECT_FFT - take) * sizeof(double));
    }
    srx_fft_forward(rx, t, rx->det_x_re, rx->det_x_im);
    for (int b = 0; b < SRX_DETECT_HALF; ++b) { /* X * conj(R) */
        double re = rx->det_x_re[b] * rx->det_ref_re[b] + rx->det_x_im[b] * rx->det_ref_im[b];
        double im = rx->det_x_im[b] * rx->det_ref_re[b] - rx->det_x_re[b] * rx->det_ref_im[b];
        rx->det_x_re[b] = re;
        rx->det_x_im[b] = im;
    }
    srx_fft_inverse(rx, rx->det_x_re, rx->det_x_im, t);
    double threshold2 = rx->threshold * rx->threshold * rx->chirp_energy;
    /* Window energy by a sliding sum, summed afresh every SRX_ENERGY_RESUM lags
     * and whenever the sliding value falls below a millionth of the last fresh
     * sum: after loud samples leave the window, cancellation would otherwise
     * lose a quiet window's energy entirely (a prefix-sum difference did, so a
     * frame at 1e-6 after a 0.8 prefix was never detected in one push). */
    double energy = 0.0;
    double fresh = 0.0;
    uint64_t since = SRX_ENERGY_RESUM;
    for (uint64_t j = 0; j < limit; ++j) {
        if (j > 0 && since < SRX_ENERGY_RESUM) {
            energy += srx_square(x[j + SRX_CHIRP_LEN - 1]) - srx_square(x[j - 1]);
        }
        if (since >= SRX_ENERGY_RESUM || energy < 1e-6 * fresh) {
            energy = srx_window_energy(x + j);
            fresh = energy;
            since = 0;
        }
        since += 1;
        if (!(energy > 0.0)) {
            continue;
        }
        double c = t[j];
        if (c * c >= threshold2 * energy) {
            return j;
        }
    }
    return limit;
}

/* Scan up to one block of lags from search_pos on every channel. The earliest
 * threshold crossing on any channel sets PEAK_PENDING on that channel, so a
 * frame the primary microphone barely hears is still found when the second
 * one hears it; the decoder then synchronizes as the batch decoder does. */
static void srx_detect_block(cyrinx_stream_rx_t *rx, uint64_t n_lags) {
    srx_rt_check(rx, CYRINX_STREAM_RX_RT_SITE_CORRELATION);
    uint64_t first = n_lags;
    uint32_t channel = 0;
    for (uint32_t c = 0; c < rx->channels; ++c) {
        uint64_t found = srx_detect_channel(rx, c, n_lags, first);
        if (found < first) {
            first = found;
            channel = c;
        }
    }
    rx->detection_blocks += 1;
    if (first < n_lags) {
        rx->trigger_lag = rx->search_pos + first;
        rx->trigger_channel = channel;
        rx->search_pos = rx->trigger_lag;
        rx->state = CYRINX_STREAM_RX_STATE_PEAK_PENDING;
        return;
    }
    rx->search_pos += n_lags;
}

/* Leave a pending candidate and resume the scan at `pos`, but never at or
 * before the lag that triggered the candidate. The scan was already there when
 * it triggered, and a peak re-anchored on the primary can lie up to
 * SRX_LEAD + SRX_PREROLL before that lag, so resuming from the peak alone could
 * re-trigger on the same audio forever. This keeps search_pos strictly
 * increasing across every candidate. */
static void srx_resume_after(cyrinx_stream_rx_t *rx, uint64_t pos) {
    /* A peak re-anchored behind its trigger: skip the trigger's whole lobe too,
     * so the same chirp on the other channel does not trigger lag by lag. */
    uint64_t floor = rx->trigger_lag + (rx->found.peak < rx->trigger_lag ? SRX_LOBE_SKIP : 1);
    rx->state = CYRINX_STREAM_RX_STATE_SEARCHING;
    rx->search_pos = pos > floor ? pos : floor;
    rx->secondary_peak = 0;
}

/* Whether a chirp at `peak` starts inside the frame delivered last. */
static int srx_inside_last(const cyrinx_stream_rx_t *rx, uint64_t peak) {
    return rx->has_last_frame && peak >= rx->last_frame_start && peak + SRX_LEAD < rx->last_frame_end;
}

/* What `quiet` becomes for a chirp inside that frame. */
static int srx_quieter(const cyrinx_stream_rx_t *rx, int quiet) {
    return quiet == SRX_QUIET || rx->last_readable ? SRX_QUIET : SRX_QUIET_UNSURE;
}

/* Whether the frame just reported, with `valid` valid blocks, was read whole, and none of it only by adding
 * up copies: then its echoes have nothing to add. */
static int srx_whole(const cyrinx_stream_rx_t *rx, uint32_t valid) {
    const uint32_t blocks = rx->shapes[rx->last_shape].n_blocks;
    return valid == blocks && memchr(rx->last_validity, CYRINX_COMBINE_ADDED, blocks) == NULL;
}

/* The frame rx->last_* was just reported. What that says about the others that are located. */
static void srx_mark_others(cyrinx_stream_rx_t *rx, int readable, int whole) {
    if (rx->state == CYRINX_STREAM_RX_STATE_FRAME_PENDING && srx_inside_last(rx, rx->found.peak)) {
        rx->found.quiet = srx_quieter(rx, rx->found.quiet);
    }
    const uint64_t start = rx->last_frame_start;
    for (uint32_t i = rx->waiting_count; i-- > 0;) {
        srx_located *frame = &rx->waiting[i];
        if (srx_inside_last(rx, frame->peak)) {
            frame->quiet = srx_quieter(rx, frame->quiet);
            if (whole && frame->peak - start < SRX_TRAINING) {
                /* This is its echo, and has nothing to add. After a frame that was read in part it can: the
                 * other microphone may hold a cleaner copy that starts there. */
                srx_give_up(rx, frame);
            }
        } else if (readable && frame->peak < start &&
                   start - frame->peak < rx->shapes[rx->shape_count - 1].frame_samples) {
            /* Whatever this chirp began, a readable frame followed inside its longest span. It is still
             * tried, but to report it as lost after what followed it would only mislead. */
            frame->quiet = SRX_QUIET;
        }
    }
}

/* Whether a decoded candidate duplicates the frame delivered last: every one of
 * its CRC-valid blocks (at least one) was also valid there and carries the same
 * bytes. A candidate with a valid block the delivered frame lacked brings data
 * the caller has not had, so it is not a duplicate and is delivered, even if
 * that means an echo is occasionally reported twice. The same goes for one it
 * lacked in part: read there only by adding up copies, and now by itself, which
 * also says that this sound is of that block. Payload bytes are compared
 * after descrambling, as the decoder returns them. */
static int srx_duplicates_last(const cyrinx_stream_rx_t *rx, uint32_t index, const uint8_t *payload,
                               const uint8_t *validity) {
    if (index != rx->last_shape) {
        return 0;
    }
    uint32_t shared = 0;
    for (uint32_t b = 0; b < rx->shapes[index].n_blocks; ++b) {
        if (validity[b] == 0) {
            continue;
        }
        if (rx->last_validity[b] == 0 ||
            (validity[b] != CYRINX_COMBINE_ADDED && rx->last_validity[b] == CYRINX_COMBINE_ADDED)) {
            return 0;
        }
        size_t offset = (size_t)b * CYRINX_BULK_CRC_BLOCK;
        if (memcmp(payload + offset, rx->last_payload + offset, CYRINX_BULK_CRC_BLOCK) != 0) {
            return 0;
        }
        shared += 1;
    }
    return shared > 0;
}

/* The input of a decode of [start, end). */
static cyrinx_batch_input_t srx_batch_input(const cyrinx_stream_rx_t *rx, uint64_t start, uint64_t end) {
    cyrinx_batch_input_t input;
    memset(&input, 0, sizeof(input));
    input.struct_size = CYRINX_BATCH_INPUT_V1_SIZE;
    input.abi_version = CYRINX_BATCH_INPUT_ABI_VERSION;
    input.channel_count = rx->channels;
    for (uint32_t c = 0; c < rx->channels; ++c) {
        input.channels[c].samples = rx->hist[c] + (start - rx->hist_start);
        input.channels[c].sample_count = end - start;
        input.channels[c].first_sample = 0;
        input.channels[c].stride = 1;
        input.channels[c].role = c == 0 ? CYRINX_BATCH_ROLE_PRIMARY : CYRINX_BATCH_ROLE_SECONDARY;
    }
    return input;
}

/* Decode [start, end) as shape `index` into the event slot's buffers. A status other than OK or ERR_DECODE
 * means that the decoder could not run, for example for want of memory; that says nothing about the frame. */
static cyrinx_abi_status_t srx_run_decoder(cyrinx_stream_rx_t *rx, uint32_t index, uint64_t peak,
                                           uint64_t start, uint64_t end, uint32_t slot,
                                           cyrinx_batch_result_t *result) {
    srx_rt_check(rx, CYRINX_STREAM_RX_RT_SITE_DECODE);
    const srx_shape *shape = &rx->shapes[index];
    uint8_t *payload = rx->event_payload + (size_t)slot * rx->payload_stride;
    uint8_t *validity = rx->event_validity + (size_t)slot * rx->block_stride;
    const cyrinx_batch_input_t input = srx_batch_input(rx, start, end);
    memset(result, 0, sizeof(*result));
    result->struct_size = CYRINX_BATCH_RESULT_V1_SIZE;
    result->abi_version = CYRINX_BATCH_RESULT_ABI_VERSION;
    memset(validity, 0, shape->n_blocks);
    cyrinx_abi_status_t status = cyrinx_internal_batch_decode_combining(
        &shape->profile, rx->store, peak, &input, payload, (size_t)shape->payload_bytes, validity,
        shape->n_blocks, result);
    if ((atomic_load_explicit(&rx->fault_flags, memory_order_relaxed) &
         CYRINX_STREAM_RX_FAULT_DECODE_RESOURCE_ONCE) != 0) {
        atomic_fetch_and_explicit(&rx->fault_flags, ~CYRINX_STREAM_RX_FAULT_DECODE_RESOURCE_ONCE,
                                  memory_order_relaxed);
        status = CYRINX_STATUS_ERR_DECODE;
        result->selection_reason = CYRINX_BULK_AUTO_REASON_RESOURCE_FAILURE;
    }
    if (status == CYRINX_STATUS_ERR_DECODE &&
        result->selection_reason == CYRINX_BULK_AUTO_REASON_RESOURCE_FAILURE) {
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    if (status != CYRINX_STATUS_OK) {
        result->blocks_ok = 0;
    }
    return status;
}

/* What the `count` samples from `at` have in common with those one transform length later, summed over the
 * channels: the power received in a guard interval, which repeats the end of its symbol, and about zero, of
 * either sign, elsewhere in a symbol. */
static double srx_repeated(const cyrinx_stream_rx_t *rx, uint64_t at, uint32_t count, uint32_t later) {
    double sum = 0.0;
    for (uint32_t c = 0; c < rx->channels; ++c) {
        const float *x = rx->hist[c] + (at - rx->hist_start);
        for (uint32_t i = 0; i < count; ++i) {
            sum += srx_finite(x[i]) * srx_finite(x[i + later]);
        }
    }
    return sum / fmax((double)count, 1.0);
}

/* The power received in the guard interval that starts at `at`. */
static double srx_guard_power(const cyrinx_stream_rx_t *rx, uint64_t at, const cyrinx_profile_v2_t *profile) {
    return srx_repeated(rx, at, profile->cyclic_prefix, profile->fft_size);
}

/* Whether a frame's symbols up to `end` have their guard intervals where this shape has them. A shape with
 * other guard intervals has as much in common with itself outside those places as inside them. */
static int srx_keeps_time(const cyrinx_stream_rx_t *rx, const srx_located *frame, const srx_shape *shape,
                          uint64_t end) {
    const cyrinx_profile_v2_t *p = &shape->profile;
    const uint64_t symbol = (uint64_t)p->cyclic_prefix + p->fft_size;
    const uint32_t count = p->cyclic_prefix < p->fft_size ? p->cyclic_prefix : p->fft_size;
    /* From the second symbol, since the first two are alike, to the last but one: what follows the last
     * cannot be compared. */
    const uint64_t first = frame->peak + SRX_TRAINING + symbol;
    if (end < first + 2 * symbol) {
        return 1;
    }
    /* With clocks 200 parts in a million apart the end of a symbol comes up to 1.6 samples early or late. */
    double inside = 0.0, outside = 0.0;
    for (uint32_t later = p->fft_size - 2; later <= p->fft_size + 2; ++later) {
        double in = 0.0, out = 0.0;
        for (uint64_t at = first; at + 2 * symbol <= end && at + symbol < frame->peak + shape->frame_samples;
             at += symbol) {
            in += srx_repeated(rx, at, count, later);
            out += srx_repeated(rx, at + p->cyclic_prefix, count, later);
        }
        if (in > inside) {
            inside = in;
            outside = out;
        }
    }
    return inside > 0.0 && outside <= SRX_OUTSIDE_SHARE * inside;
}

/* Whether the audio up to `end` shows that a frame about to be tried as shape `index` is one a little longer:
 * guard intervals where that shape has them, and not where this one does. The decoder would search for what
 * is not there, which takes longer than reading a frame. Only a reason to try the longer one first: a loud
 * tone beside the frame can look the same. So what is much longer does not count, as it would keep the frame
 * waiting. */
static int srx_looks_longer(const cyrinx_stream_rx_t *rx, const srx_located *frame, uint32_t index,
                            uint64_t end) {
    const srx_shape *shape = &rx->shapes[index];
    int longer = 0;
    for (uint32_t i = index + 1; i < rx->shape_count && !longer; ++i) {
        longer = rx->shapes[i].frame_samples - shape->frame_samples <= SRX_LITTLE_LONGER &&
                 srx_keeps_time(rx, frame, &rx->shapes[i], end);
    }
    return longer && !srx_keeps_time(rx, frame, shape, end);
}

/* Where a frame ends of which nothing could be read, not even as shape `index`, the last one tried: with the
 * longest shape before it that has its guard intervals where the frame has them, if this one has not. The
 * next frame may start before this one would have ended. */
static uint64_t srx_unread_end(const cyrinx_stream_rx_t *rx, const srx_located *frame, uint32_t index,
                               uint64_t end) {
    uint32_t fits = index;
    if (!srx_keeps_time(rx, frame, &rx->shapes[index], end)) {
        while (fits > 0 && (fits == index || !srx_keeps_time(rx, frame, &rx->shapes[fits], end))) {
            fits -= 1;
        }
        if (!srx_keeps_time(rx, frame, &rx->shapes[fits], end)) {
            fits = index;
        }
    }
    return frame->peak + rx->shapes[fits].frame_samples;
}

/* Decode a located frame as shape `index` over [peak - LEAD, end) and queue the FRAME event. With
 * `follow` only the echo-following receiver is tried, going on from what frame->own holds; otherwise the
 * profile's own, and after it the echo-following one if the shape asks for that and either some blocks were
 * read, so that this is the right shape, or there is no longer one to wait for and the guard intervals are
 * where this shape has them. *out_settled is 0, and nothing is queued, when no block is valid and either
 * another shape is left to try (`more`) or, with `cut_short`, the audio ended before the frame's nominal
 * length (only a CRC-valid block proves a frame then). *out_valid is the number of valid blocks. A status
 * other than OK or ERR_DECODE (the decoder could not run, for example for want of memory) is returned without
 * queuing anything, so the caller can retry the same frame. */
static cyrinx_abi_status_t srx_decode_frame(cyrinx_stream_rx_t *rx, srx_located *frame, uint32_t index,
                                            int follow, uint64_t end, int cut_short, int more,
                                            int *out_settled, uint32_t *out_valid) {
    *out_settled = 0;
    *out_valid = 0;
    uint64_t start = srx_window_start(rx, frame);
    uint32_t slot = 0;
    const srx_shape *shape = &rx->shapes[index];
    cyrinx_stream_rx_event_t *event = srx_queue_tail(rx, shape, &slot);
    uint8_t *payload = rx->event_payload + (size_t)slot * rx->payload_stride;
    uint8_t *validity = rx->event_validity + (size_t)slot * rx->block_stride;
    cyrinx_batch_result_t result = frame->own;
    cyrinx_abi_status_t status = CYRINX_STATUS_OK;
    if (follow) {
        if (result.payload_bytes_produced == 0) {
            return CYRINX_STATUS_OK; /* not even a chirp was found */
        }
        memset(payload, 0, (size_t)shape->payload_bytes);
        memset(validity, 0, shape->n_blocks);
    } else {
        status = srx_run_decoder(rx, index, frame->peak, start, end, slot, &result);
    }
    const uint32_t own = result.blocks_ok;
    if (follow || (status == CYRINX_STATUS_OK && shape->follow && own < shape->n_blocks && !frame->quiet &&
                   !srx_inside_last(rx, frame->peak) && (own > 0 || index + 1 == rx->shape_count) &&
                   (own > 0 || srx_keeps_time(rx, frame, shape, end)))) {
        const cyrinx_batch_input_t input = srx_batch_input(rx, start, end);
        srx_rt_check(rx, CYRINX_STREAM_RX_RT_SITE_DECODE);
        status = cyrinx_internal_batch_follow_echoes(&shape->profile, &input, payload,
                                                     (size_t)shape->payload_bytes, validity, shape->n_blocks,
                                                     &result);
    }
    if (status != CYRINX_STATUS_OK && status != CYRINX_STATUS_ERR_DECODE) {
        return status;
    }
    uint32_t valid = status == CYRINX_STATUS_OK ? result.blocks_ok : 0;
    *out_valid = valid;
    if (valid == 0 && (follow || cut_short || more)) {
        if (shape->follow && !frame->back) {
            frame->own = result;
        }
        return CYRINX_STATUS_OK;
    }
    *out_settled = 1;
    /* A frame recovered from audio that was cut short ends where the audio does. */
    uint64_t frame_end = cut_short && end - frame->peak < shape->frame_samples ? end
                         : valid == 0 ? srx_unread_end(rx, frame, index, end)
                                      : frame->peak + shape->frame_samples;
    const int inside_last = frame->quiet || srx_inside_last(rx, frame->peak);
    if (inside_last) {
        if (valid == 0) {
            /* Inside the span of a delivered frame with no CRC-valid block of
             * its own: an echo of that frame (or a correlation in its data),
             * which no later evidence can turn into a frame. Nothing is queued. */
            rx->suppressed_candidates += 1;
            return CYRINX_STATUS_OK;
        }
        if (srx_duplicates_last(rx, index, payload, validity)) {
            /* A reflection that decodes, or the same payload sent again, that
             * recovers nothing the delivered frame did not already carry. */
            rx->suppressed_duplicates += 1;
            return CYRINX_STATUS_OK;
        }
    }

    event->kind = CYRINX_STREAM_RX_EVENT_FRAME;
    event->status = status;
    event->selected_receiver = result.selected_receiver;
    event->selection_reason = result.selection_reason;
    event->blocks_total = shape->n_blocks;
    event->blocks_ok = status == CYRINX_STATUS_OK ? result.blocks_ok : 0;
    event->frame_start_sample = frame->peak;
    event->frame_end_sample = frame_end;
    event->window_start_sample = start;
    event->window_end_sample = end;
    event->payload_bytes = status == CYRINX_STATUS_OK ? result.payload_bytes_produced : 0;
    event->clipping_evidence = result.clipping_evidence;
    event->nonfinite_evidence = result.nonfinite_evidence;
    event->evm_rms = result.evm_rms;
    event->primary_holdout_pilot_rms = result.primary_holdout_pilot_rms;
    event->mrc_holdout_pilot_rms = result.mrc_holdout_pilot_rms;
    if (status != CYRINX_STATUS_OK) {
        memset(payload, 0, (size_t)shape->payload_bytes);
        memset(validity, 0, shape->n_blocks);
    }
    srx_queue_commit(rx);
    rx->frames_delivered += 1;
    if (rx->reacquiring && frame->peak >= rx->reacquire_from) {
        rx->reacquiring = 0;
    }
    rx->held = rx->paired && valid == 0;
    rx->has_last_frame = 1;
    rx->last_frame_start = frame->peak;
    rx->last_frame_end = frame_end;
    rx->last_readable = valid != 0;
    rx->last_shape = index;
    memcpy(rx->last_payload, payload, (size_t)shape->payload_bytes);
    memcpy(rx->last_validity, validity, shape->n_blocks);
    return CYRINX_STATUS_OK;
}

/* Whether a frame that starts at most a peak search span before `peak` waits for a longer shape. The scan
 * often stops at one chirp twice. The second time it is tried as the shortest shape, since it can be a
 * restart, but the longer decodes look for the chirp all over that span anyway, and that is nearly always
 * enough. */
static int srx_listed_nearby(const cyrinx_stream_rx_t *rx, uint64_t peak) {
    for (uint32_t i = 0; i < rx->waiting_count; ++i) {
        if (peak >= rx->waiting[i].peak && peak - rx->waiting[i].peak < SRX_PEAK_LAGS) {
            return 1;
        }
    }
    return 0;
}

/* Decode rx->found as the shortest shape, and let the scan go on. */
static cyrinx_abi_status_t srx_decode_found(cyrinx_stream_rx_t *rx, uint64_t end, int cut_short,
                                            int *out_moved_on) {
    int settled = 0;
    uint32_t valid = 0;
    *out_moved_on = 0;
    const cyrinx_abi_status_t status =
        srx_decode_frame(rx, &rx->found, 0, 0, end, cut_short, rx->shape_count > 1, &settled, &valid);
    if (status != CYRINX_STATUS_OK) {
        return status;
    }
    if (!settled) {
        if (rx->shape_count == 1) {
            return CYRINX_STATUS_OK;
        }
        if (srx_listed_nearby(rx, rx->found.peak)) {
            rx->suppressed_candidates += 1;
        } else {
            rx->found.shape = 1;
            if (srx_inside_last(rx, rx->found.peak)) {
                rx->found.quiet = srx_quieter(rx, rx->found.quiet);
            }
            rx->found.unread = rx->shapes[0].follow && !rx->found.quiet ? 1 : 0;
            srx_list(rx, &rx->found);
        }
    }
    /* The scan resumes just past this chirp's peak search, not at the frame's
     * nominal end: a transmission can stop early and the next frame start
     * inside the nominal span. */
    srx_resume_after(rx, rx->found.peak + (valid > 0 ? SRX_PEAK_LAGS : SRX_LOBE_SKIP));
    *out_moved_on = 1;
    if (settled) {
        srx_mark_others(rx, valid > 0, srx_whole(rx, valid));
    }
    return CYRINX_STATUS_OK;
}

/* At one of these many samples more or less, any tone from 50 Hz to 20 kHz still agrees with itself to 0.7.
 */
static const uint32_t srx_sooner[] = {103, 157, 206, 260, 363};

/* Whether what looks like a guard interval of this power is a steady tone, which repeats after any time that
 * holds a whole number of its waves. A guard interval repeats after the transform length alone. */
static int srx_is_hum(const cyrinx_stream_rx_t *rx, uint64_t at, const cyrinx_profile_v2_t *profile,
                      double power) {
    for (size_t i = 0; i < sizeof(srx_sooner) / sizeof(srx_sooner[0]); ++i) {
        if (srx_sooner[i] < profile->fft_size &&
            fabs(srx_repeated(rx, at, profile->cyclic_prefix, profile->fft_size - srx_sooner[i])) >
                0.5 * power) {
            return 1;
        }
    }
    return 0;
}

/* Whether a frame has a symbol of a longer shape where one of shape `ended` would have ended. */
static int srx_goes_on(const cyrinx_stream_rx_t *rx, const srx_located *frame, const srx_shape *ended) {
    const double power = srx_guard_power(rx, frame->peak + SRX_TRAINING, &ended->profile);
    for (uint32_t i = 0; i < rx->shape_count; ++i) {
        const srx_shape *longer = &rx->shapes[i];
        if (srx_next_symbol(ended, longer) + longer->profile.cyclic_prefix + longer->profile.fft_size <=
            longer->frame_samples) {
            const double found =
                srx_guard_power(rx, frame->peak + srx_next_symbol(ended, longer), &longer->profile);
            if (found > 0.0 && found >= SRX_GUARD_SHARE * power &&
                !srx_is_hum(rx, frame->peak + srx_next_symbol(ended, longer), &longer->profile, found)) {
                return 1;
            }
        }
    }
    return 0;
}

/* Whether a frame looks like the echo of one whose echoes were followed in vain: it starts inside that one,
 * and its chirp is no louder. Once is enough, since each time takes seconds in the worst case. */
static int srx_followed_already(const cyrinx_stream_rx_t *rx, const srx_located *frame) {
    return rx->has_vain && frame->peak >= rx->vain.peak &&
           frame->peak - rx->vain.peak < rx->shapes[rx->vain.shape].frame_samples &&
           frame->strength <= rx->vain.strength;
}

/* Do the next thing with a listed frame: decode it as its next shape, or, if the sound ended with the one
 * before, as that one again, following echoes. It leaves the list, or stays on it for what comes after.
 * With `cut_short` no more audio comes, and whether the sound went on may not be known: then it is tried. */
static cyrinx_abi_status_t srx_try_waiting(cyrinx_stream_rx_t *rx, srx_located *listed, int cut_short) {
    const uint64_t after = srx_hist_end(rx) - listed->peak;
    const int asks = listed->unread != 0 && (cut_short || srx_asks_first(rx, listed));
    const uint32_t index = asks ? listed->unread - 1 : listed->shape;
    int settled = 0;
    uint32_t valid = 0;
    if (asks && (listed->quiet || srx_followed_already(rx, listed) ||
                 !srx_keeps_time(rx, listed, &rx->shapes[index], srx_hist_end(rx)) ||
                 (after >= srx_goes_on_needs(rx, listed, &rx->shapes[index]) &&
                  srx_goes_on(rx, listed, &rx->shapes[index])))) {
        listed->unread = 0;
        return CYRINX_STATUS_OK;
    }
    const uint64_t window = srx_window(rx, listed, index);
    const uint64_t end = listed->peak + (after < window ? after : window);
    const int short_of = cut_short || after < rx->shapes[index].frame_samples;
    const int longest = listed->back || index + 1 == rx->shape_count;
    if (!asks && !longest && !cut_short && srx_looks_longer(rx, listed, index, end)) {
        listed->skipped |= 1u << index;
        listed->shape += 1;
        return CYRINX_STATUS_OK;
    }
    const int more = !longest || listed->skipped != 0 || listed->untried;
    const cyrinx_abi_status_t status =
        srx_decode_frame(rx, listed, index, asks, end, short_of, more, &settled, &valid);
    if (status != CYRINX_STATUS_OK) {
        return status;
    }
    if (settled) {
        srx_unlist(rx, listed);
        srx_mark_others(rx, valid > 0, srx_whole(rx, valid));
    } else if (asks) {
        listed->unread = 0;
        rx->vain = *listed;
        rx->vain.shape = index;
        rx->has_vain = 1;
    } else if (!longest) {
        if (rx->shapes[index].follow) {
            listed->unread = index + 1;
        }
        listed->shape += 1;
    } else if (!srx_go_back(listed)) {
        srx_cut_off(rx, listed); /* nothing left to try */
    }
    return CYRINX_STATUS_OK;
}

/* PEAK_PENDING: locate the chirp once its lags are in history. Returns 1 when
 * it made progress. A peak found on a secondary channel is checked against the
 * primary, which is the channel the batch decoder synchronizes on: when the
 * primary carries the chirp above the detection threshold within the search
 * span, the frame is anchored on the primary's peak, so a primary arriving
 * later than the secondary still lies inside the decode window. */
static int srx_peak_step(cyrinx_stream_rx_t *rx, uint64_t hist_end) {
    uint64_t available = hist_end - rx->trigger_lag; /* trigger_lag <= hist_end in this state */
    if (!rx->secondary_peak) {
        if (available < SRX_PEAK_LAGS - 1 + SRX_CHIRP_LEN) {
            return 0;
        }
        const float *x = rx->hist[rx->trigger_channel] + (rx->trigger_lag - rx->hist_start);
        double score = 0.0, strength = 0.0;
        rx->found.peak = rx->trigger_lag + srx_direct_peak(rx, x, SRX_PEAK_LAGS, &score, &strength);
        rx->found.preroll = 0;
        rx->found.strength = strength;
        rx->found.shape = 0;
        rx->found.quiet = 0;
        rx->found.unread = 0;
        rx->found.skipped = 0;
        rx->found.back = 0;
        rx->found.untried = 0;
        if (rx->trigger_channel == 0) {
            if (rx->shape_count > 1 && rx->channels > 1) { /* how loud it is counts, wherever it is louder */
                x = rx->hist[1] + (rx->trigger_lag - rx->hist_start);
                (void)srx_direct_peak(rx, x, SRX_PEAK_LAGS, &score, &strength);
                rx->found.strength = fmax(strength, rx->found.strength);
            }
            rx->state = CYRINX_STREAM_RX_STATE_FRAME_PENDING;
        } else {
            rx->secondary_peak = 1;
        }
        return 1;
    }
    uint64_t back = SRX_LEAD + SRX_PREROLL;
    uint64_t lo = rx->trigger_lag > back ? rx->trigger_lag - back : 0;
    if (lo < rx->hist_start) {
        lo = rx->hist_start;
    }
    /* Lags lo .. peak + SRX_PEAK_LAGS inclusive: the primary may trail the secondary by
     * up to SRX_PEAK_LAGS samples. */
    uint64_t count = rx->found.peak - lo + SRX_PEAK_LAGS + 1;
    if (hist_end - lo < count - 1 + SRX_CHIRP_LEN) {
        return 0;
    }
    double score = 0.0, strength = 0.0;
    uint64_t primary =
        lo + srx_direct_peak(rx, rx->hist[0] + (lo - rx->hist_start), count, &score, &strength);
    if (score >= rx->threshold) {
        rx->found.peak = primary;
        rx->found.strength = fmax(strength, rx->found.strength);
    } else {
        /* The primary does not confirm the chirp: decode from further back, so a
         * weak primary chirp earlier than the secondary's is still in the window. */
        rx->found.preroll = SRX_PREROLL;
    }
    rx->secondary_peak = 0;
    rx->state = CYRINX_STREAM_RX_STATE_FRAME_PENDING;
    return 1;
}

/* Where the chirp that the scan stopped at starts; 0 while it goes on. */
static int srx_scan_candidate(const cyrinx_stream_rx_t *rx, uint64_t *out_start) {
    if (rx->state == CYRINX_STREAM_RX_STATE_SEARCHING) {
        return 0;
    }
    *out_start = rx->state == CYRINX_STREAM_RX_STATE_FRAME_PENDING ? rx->found.peak : rx->trigger_lag;
    return 1;
}

/* ---------------- Beside a receiver of another profile (cyrinx_link.c) ---------------- */

void cyrinx_internal_stream_rx_pair(cyrinx_stream_rx_t *rx) {
    rx->paired = 1;
}

bool cyrinx_internal_stream_rx_release(cyrinx_stream_rx_t *rx) {
    bool was_held = rx->held != 0;
    rx->held = 0;
    return was_held;
}

bool cyrinx_internal_stream_rx_may_read(const cyrinx_stream_rx_t *rx, uint64_t start) {
    uint64_t next = rx->search_pos;
    if (srx_scan_candidate(rx, &next) && rx->state == CYRINX_STREAM_RX_STATE_PEAK_PENDING &&
        rx->channels > 1) {
        /* The primary's chirp can lie this far before the secondary's trigger. */
        uint64_t back = SRX_LEAD + SRX_PREROLL;
        next = next > back ? next - back : 0;
    }
    for (uint32_t i = 0; i < rx->waiting_count; ++i) {
        const uint64_t peak = rx->waiting[i].peak;
        if (peak >= start && peak - start <= SRX_PEAK_LAGS) {
            return true;
        }
    }
    return next <= start || next - start <= SRX_PEAK_LAGS;
}

void cyrinx_internal_stream_rx_read_elsewhere(cyrinx_stream_rx_t *rx, uint64_t start, uint64_t end) {
    /* A block of the frame was valid, so it went on past its chirp and guard:
     * a chirp found there is its echo, not the start of another frame. */
    uint64_t resume = start + SRX_CHIRP_LEN + (uint64_t)CYRINX_BULK_GUARD;
    if (rx->has_last_frame && rx->last_frame_start >= resume) {
        return;
    }
    rx->has_last_frame = 1;
    rx->last_frame_start = start;
    rx->last_frame_end = end;
    rx->last_readable = 1;
    rx->last_shape = rx->shape_count - 1; /* read by another receiver: its length is not one of these */
    memset(rx->last_validity, 0, rx->block_stride); /* nothing of it was delivered here: no duplicates */
    srx_mark_others(rx, 1, 0);
    for (uint32_t i = rx->waiting_count; i-- > 0;) {
        if (rx->waiting[i].peak + SRX_PEAK_LAGS >= start && rx->waiting[i].peak < resume) {
            srx_unlist(rx, &rx->waiting[i]);
        }
    }
    uint64_t pending = 0;
    if (srx_scan_candidate(rx, &pending)) {
        if (pending + SRX_PEAK_LAGS >= start && pending < resume) {
            srx_resume_after(rx, resume);
        }
    } else if (rx->search_pos < resume && resume <= srx_hist_end(rx)) {
        rx->search_pos = resume;
    }
}

/* Give up a pending detection, keeping the scan moving past it. */
static void srx_abandon_pending(cyrinx_stream_rx_t *rx) {
    if (rx->state == CYRINX_STREAM_RX_STATE_SEARCHING) {
        return;
    }
    uint64_t anchor = rx->state == CYRINX_STREAM_RX_STATE_FRAME_PENDING ? rx->found.peak : rx->trigger_lag;
    rx->frames_abandoned += 1;
    srx_resume_after(rx, anchor + 1);
}

cyrinx_abi_status_t cyrinx_stream_rx_process(cyrinx_stream_rx_t *rx) {
    if (rx == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    for (;;) {
        uint64_t hist_end = srx_hist_end(rx);
        uint64_t read = atomic_load_explicit(&rx->ring_read, memory_order_relaxed);
        uint64_t write = atomic_load_explicit(&rx->ring_write, memory_order_acquire);
        uint64_t gap_read = atomic_load_explicit(&rx->gap_read, memory_order_relaxed);
        uint64_t gap_write = atomic_load_explicit(&rx->gap_write, memory_order_acquire);
        const srx_gap *gap = gap_read != gap_write ? &rx->gaps[gap_read % SRX_GAPS] : NULL;
        uint64_t limit = write;
        if (gap != NULL && gap->stored_index < limit) {
            limit = gap->stored_index;
        }
        int at_gap = gap != NULL && read == gap->stored_index;

        srx_located *next = srx_next_waiting(rx);

        if (rx->held) {
            /* Paused: nothing is searched or decoded, but audio still leaves the ring. */
        } else if (rx->state == CYRINX_STREAM_RX_STATE_PEAK_PENDING) {
            if (srx_peak_step(rx, hist_end)) {
                continue;
            }
        } else if (rx->state == CYRINX_STREAM_RX_STATE_SEARCHING) {
            const uint64_t at = rx->search_pos - rx->hist_start; /* the scan never falls behind */
            const uint64_t stop = next != NULL ? srx_due(rx, next) - SRX_SCAN_BEHIND : UINT64_MAX;
            /* No more audio comes before a gap, so there every chirp that is whole is looked for: the live
             * link keeps silent for the rest of its frame. */
            const uint64_t fewest = at_gap ? 1 : SRX_DETECT_MIN_LAGS;
            if (at < stop && rx->hist_len >= at + SRX_CHIRP_LEN - 1 + fewest) {
                uint64_t lags = rx->hist_len - at - SRX_CHIRP_LEN + 1;
                lags = lags < SRX_DETECT_LAGS ? lags : SRX_DETECT_LAGS;
                rx->trigger_late = lags < SRX_DETECT_MIN_LAGS;
                srx_detect_block(rx, lags < stop - at ? lags : stop - at);
                continue;
            }
        }
        if (!rx->held) {
            /* Of the decodes that are due, the one that was due first. */
            srx_located *frame = rx->state == CYRINX_STREAM_RX_STATE_FRAME_PENDING ? &rx->found : NULL;
            if (next != NULL && (frame == NULL || srx_due(rx, next) <= srx_due(rx, frame))) {
                frame = next;
            }
            const uint64_t after = frame != NULL ? hist_end - frame->peak : 0; /* peak <= hist_end */
            const int full = frame != NULL && after >= srx_span(rx, frame);
            if (full || (frame != NULL && at_gap && after >= rx->shapes[frame->shape].frame_samples)) {
                if (srx_queue_full(rx)) {
                    rx->process_blocked += 1;
                    return CYRINX_STATUS_ERR_BUSY;
                }
                const uint64_t end = full ? frame->peak + srx_span(rx, frame) : hist_end;
                int moved_on = 0;
                cyrinx_abi_status_t status = frame == &rx->found ? srx_decode_found(rx, end, 0, &moved_on)
                                                                 : srx_try_waiting(rx, frame, 0);
                if (status != CYRINX_STATUS_OK) {
                    return status;
                }
                continue;
            }
        }

        if (limit > read) {
            uint64_t avail = limit - read;
            if (rx->hist_len + avail > rx->hist_cap) {
                srx_compact(rx);
            }
            if (rx->hist_len == rx->hist_cap && rx->held) {
                return CYRINX_STATUS_OK; /* the ring keeps the rest */
            }
            if (rx->hist_len == rx->hist_cap) {
                /* Not reachable with the enforced minimum history; kept so a
                 * logic error degrades to an abandoned frame, not a stall. */
                srx_abandon_pending(rx);
                rx->frames_abandoned += rx->waiting_count;
                rx->waiting_count = 0;
                srx_compact(rx);
                if (rx->hist_len == rx->hist_cap) {
                    return CYRINX_STATUS_ERR_INTERNAL;
                }
            }
            uint64_t room = rx->hist_cap - rx->hist_len;
            uint64_t n = avail < room ? avail : room;
            uint32_t channels = rx->channels;
            for (uint64_t i = 0; i < n; ++i) {
                const float *frame = rx->ring + ((read + i) % rx->ingress_cap) * channels;
                for (uint32_t c = 0; c < channels; ++c) {
                    rx->hist[c][rx->hist_len + i] = frame[c];
                }
            }
            atomic_store_explicit(&rx->ring_read, read + n, memory_order_release);
            rx->hist_len += n;
            if (rx->hist_len > rx->hist_high_water) {
                rx->hist_high_water = rx->hist_len;
            }
            continue;
        }

        if (at_gap && !rx->held) {
            if (srx_queue_full(rx)) {
                rx->process_blocked += 1;
                return CYRINX_STATUS_ERR_BUSY;
            }
            /* The frame can be whole although its nominal length does not fit
             * before the gap: a sender whose clock runs fast plays it in fewer
             * samples, and an unconfirmed secondary peak can lie after the
             * primary's. Try it when the window can hold a frame. */
            if (rx->state == CYRINX_STREAM_RX_STATE_FRAME_PENDING &&
                hist_end - srx_window_start(rx, &rx->found) >= rx->shapes[0].frame_samples) {
                int moved_on = 0;
                cyrinx_abi_status_t status = srx_decode_found(rx, hist_end, 1, &moved_on);
                if (status != CYRINX_STATUS_OK) {
                    return status;
                }
                if (moved_on) {
                    continue;
                }
            }
            if (next != NULL) {
                if (next->unread == 0 &&
                    hist_end - srx_window_start(rx, next) < rx->shapes[next->shape].frame_samples) {
                    next->untried = 1;
                    if (!srx_go_back(next)) {
                        srx_cut_off(rx, next);
                    }
                    continue;
                }
                cyrinx_abi_status_t status = srx_try_waiting(rx, next, 1);
                if (status != CYRINX_STATUS_OK) {
                    return status;
                }
                continue;
            }
            uint64_t start = 0, resume = 0;
            /* What was found last inside a frame that was read is seldom another one, and nothing can tell.
             */
            if (rx->on_cut != NULL && srx_scan_candidate(rx, &start) &&
                !(rx->trigger_late && rx->last_readable && srx_inside_last(rx, start)) &&
                rx->on_cut(rx->on_cut_context, start, rx->state == CYRINX_STREAM_RX_STATE_FRAME_PENDING,
                           &resume)) {
                cyrinx_internal_stream_rx_dismiss(rx, resume);
                continue;
            }
            srx_abandon_pending(rx);
            uint32_t slot = 0;
            cyrinx_stream_rx_event_t *event = srx_queue_tail(rx, &rx->shapes[rx->shape_count - 1], &slot);
            event->kind = CYRINX_STREAM_RX_EVENT_GAP;
            event->status = CYRINX_STATUS_OK;
            event->gap_causes = gap->causes;
            event->gap_start_sample = gap->start;
            event->gap_end_sample = gap->start + gap->length;
            srx_queue_commit(rx);
            rx->hist_start = gap->start + gap->length;
            rx->hist_len = 0;
            rx->state = CYRINX_STREAM_RX_STATE_SEARCHING;
            rx->search_pos = rx->hist_start;
            rx->reacquiring = 1;
            rx->reacquire_from = rx->hist_start;
            rx->has_vain = 0;
            atomic_store_explicit(&rx->gap_read, gap_read + 1, memory_order_release);
            continue;
        }
        return CYRINX_STATUS_OK;
    }
}

cyrinx_abi_status_t cyrinx_stream_rx_drain(cyrinx_stream_rx_t *rx, cyrinx_stream_rx_event_t *out_event,
                                           uint8_t *out_payload, size_t out_payload_cap,
                                           uint8_t *out_block_validity, size_t block_validity_cap) {
    if (rx == NULL || out_event == NULL ||
        !cyrinx_abi_accepts(out_event, CYRINX_STREAM_RX_EVENT_V1_SIZE, CYRINX_STREAM_RX_EVENT_ABI_VERSION) ||
        (out_payload == NULL && out_payload_cap != 0) ||
        (out_block_validity == NULL && block_validity_cap != 0)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    if (rx->ev_count == 0) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    uint32_t slot = rx->ev_head;
    const cyrinx_stream_rx_event_t *event = &rx->events[slot];
    uint32_t caller_size = out_event->struct_size;
    memcpy(out_event, event, CYRINX_STREAM_RX_EVENT_V1_SIZE);
    out_event->struct_size = caller_size;
    if (event->kind == CYRINX_STREAM_RX_EVENT_FRAME) {
        if (out_payload_cap < event->payload_bytes || block_validity_cap < event->blocks_total) {
            return CYRINX_STATUS_ERR_BUFFER_TOO_SMALL;
        }
        if (event->payload_bytes > 0) {
            memcpy(out_payload, rx->event_payload + (size_t)slot * rx->payload_stride,
                   (size_t)event->payload_bytes);
        }
        memcpy(out_block_validity, rx->event_validity + (size_t)slot * rx->block_stride, event->blocks_total);
    }
    rx->ev_head = (rx->ev_head + 1) % rx->max_events;
    rx->ev_count -= 1;
    return CYRINX_STATUS_OK;
}

bool cyrinx_internal_stream_rx_candidate(const cyrinx_stream_rx_t *rx, uint32_t index, uint64_t *out_start) {
    for (uint32_t i = 0; i < rx->waiting_count; ++i) {
        if (rx->waiting[i].quiet != SRX_QUIET && index-- == 0) { /* else known to be part of another */
            *out_start = rx->waiting[i].peak;
            return true;
        }
    }
    return index == 0 && srx_scan_candidate(rx, out_start);
}

/* What `count` samples from `at` have in common with those `later` samples on, and *out_power, what they
 * would have if both were the same. Of the differences between neighbouring samples, so that rumble below the
 * profiles' band counts for little. */
static double srx_likeness(const cyrinx_stream_rx_t *rx, uint64_t at, uint32_t count, uint32_t later,
                           double *out_power) {
    double sum = 0.0;
    for (uint32_t c = 0; c < rx->channels; ++c) {
        const float *x = rx->hist[c] + (at - rx->hist_start);
        for (uint32_t i = 0; i < count; ++i) {
            const double a = srx_finite(x[i + 1]) - srx_finite(x[i]);
            const double b = srx_finite(x[i + later + 1]) - srx_finite(x[i + later]);
            sum += a * b;
            *out_power += 0.5 * (a * a + b * b);
        }
    }
    return sum;
}

/* Whether a guard interval of this profile starts at `at`: it repeats after the transform length, and unlike
 * a steady tone not sooner too (srx_is_hum). */
static int srx_is_guard(const cyrinx_stream_rx_t *rx, uint64_t at, const cyrinx_profile_v2_t *p) {
    double power = 0.0, unused = 0.0;
    const double same = srx_likeness(rx, at, p->cyclic_prefix, p->fft_size, &power);
    if (same <= SRX_SYMBOL_SHARE * power) {
        return 0;
    }
    for (size_t i = 0; i < sizeof(srx_sooner) / sizeof(srx_sooner[0]); ++i) {
        if (srx_sooner[i] < p->fft_size &&
            fabs(srx_likeness(rx, at, p->cyclic_prefix, p->fft_size - srx_sooner[i], &unused)) > 0.5 * same) {
            return 0;
        }
    }
    return 1;
}

int cyrinx_internal_stream_rx_has_symbols(const cyrinx_stream_rx_t *rx, uint64_t start) {
    int answer = start < rx->hist_start ? 1 : 0; /* too long ago to tell */
    for (uint32_t s = 0; s < rx->shape_count && answer <= 0; ++s) {
        const cyrinx_profile_v2_t *p = &rx->shapes[s].profile;
        const uint64_t symbol = (uint64_t)p->cyclic_prefix + p->fft_size;
        /* The first can lie under the end of a loud sound of this device's own. */
        for (uint32_t i = 0; i < 2 && answer <= 0; ++i) {
            const uint64_t at = start + SRX_TRAINING + i * symbol;
            if (srx_hist_end(rx) < at + symbol + 1) {
                answer = -1;
            } else if (srx_is_guard(rx, at, p)) {
                answer = 1;
            }
        }
    }
    return answer;
}

bool cyrinx_internal_stream_rx_located(const cyrinx_stream_rx_t *rx, uint64_t *out_start) {
    return rx->state == CYRINX_STREAM_RX_STATE_FRAME_PENDING && srx_scan_candidate(rx, out_start);
}

void cyrinx_internal_stream_rx_dismiss(cyrinx_stream_rx_t *rx, uint64_t resume) {
    if (rx->state == CYRINX_STREAM_RX_STATE_SEARCHING) {
        return;
    }
    rx->frames_abandoned += 1;
    srx_resume_after(rx, resume);
}

bool cyrinx_internal_stream_rx_dismiss_waiting(cyrinx_stream_rx_t *rx, uint64_t until, uint64_t reaches) {
    const uint64_t longest = rx->shapes[rx->shape_count - 1].frame_samples;
    bool dismissed = false;
    for (uint32_t i = rx->waiting_count; i-- > 0;) {
        srx_located *listed = &rx->waiting[i];
        const uint64_t peak = listed->peak;
        if (peak < until && peak + longest >= reaches && !listed->back) {
            listed->untried = 1;
            if (srx_go_back(listed)) { /* the shape passed over may have ended before */
                dismissed = true;
                continue;
            }
            rx->frames_abandoned += 1;
            srx_unlist(rx, listed);
            dismissed = true;
        }
    }
    return dismissed;
}

void cyrinx_internal_stream_rx_on_cut(cyrinx_stream_rx_t *rx, cyrinx_internal_stream_rx_cut_fn cut,
                                      void *context) {
    rx->on_cut = cut;
    rx->on_cut_context = context;
}

cyrinx_abi_status_t cyrinx_stream_rx_snapshot(const cyrinx_stream_rx_t *rx,
                                              cyrinx_stream_rx_snapshot_t *out_snapshot) {
    if (rx == NULL || !cyrinx_abi_accepts(out_snapshot, CYRINX_STREAM_RX_SNAPSHOT_V1_SIZE,
                                          CYRINX_STREAM_RX_SNAPSHOT_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_stream_rx_t *mutable_rx = (cyrinx_stream_rx_t *)rx; /* atomics need a non-const object */
    cyrinx_stream_rx_snapshot_t s;
    memset(&s, 0, sizeof(s));
    s.struct_size = out_snapshot->struct_size;
    s.abi_version = CYRINX_STREAM_RX_SNAPSHOT_ABI_VERSION;
    uint64_t awaited = 0;
    s.acquisition_state =
        rx->state == CYRINX_STREAM_RX_STATE_SEARCHING && cyrinx_internal_stream_rx_candidate(rx, 0, &awaited)
            ? CYRINX_STREAM_RX_STATE_FRAME_PENDING
            : rx->state;
    s.reacquiring = rx->reacquiring;
    s.channel_count = rx->channels;
    s.generation = rx->generation;
    s.queued_events = rx->ev_count;
    s.max_queued_events = rx->max_events;
    s.realtime_violations = atomic_load_explicit(&mutable_rx->rt_violations, memory_order_relaxed);
    s.realtime_violation_site = atomic_load_explicit(&mutable_rx->rt_site, memory_order_relaxed);
    s.producer_position = atomic_load_explicit(&mutable_rx->producer_position, memory_order_relaxed);
    s.consumer_position = srx_hist_end(rx);
    s.search_position = rx->search_pos;
    s.reacquire_from_sample = rx->reacquire_from;
    s.overflow_events = atomic_load_explicit(&mutable_rx->overflow_events, memory_order_relaxed);
    s.overflow_dropped_samples = atomic_load_explicit(&mutable_rx->overflow_dropped, memory_order_relaxed);
    s.declared_gaps = atomic_load_explicit(&mutable_rx->declared_gaps, memory_order_relaxed);
    s.declared_gap_samples = atomic_load_explicit(&mutable_rx->declared_samples, memory_order_relaxed);
    s.frames_delivered = rx->frames_delivered;
    s.frames_abandoned = rx->frames_abandoned;
    s.ingress_capacity_frames = rx->ingress_cap;
    s.ingress_high_water_frames = atomic_load_explicit(&mutable_rx->ingress_high_water, memory_order_relaxed);
    s.history_capacity_frames = rx->hist_cap;
    s.history_high_water_frames = rx->hist_high_water;
    s.event_queue_high_water = rx->ev_high_water;
    s.context_bytes = (uint64_t)rx->total_bytes;
    s.detection_blocks = rx->detection_blocks;
    s.detection_threshold = rx->threshold;
    s.process_blocked = rx->process_blocked;
    s.suppressed_candidates = rx->suppressed_candidates;
    s.suppressed_duplicates = rx->suppressed_duplicates;
    memcpy(out_snapshot, &s, CYRINX_STREAM_RX_SNAPSHOT_V1_SIZE);
    return CYRINX_STATUS_OK;
}
