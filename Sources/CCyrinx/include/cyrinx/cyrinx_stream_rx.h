/* Cyrinx 3.0 bounded streaming receiver. Experimental.
 *
 * An opaque receiver context accepts PCM in chunks of any size, finds frames
 * of one configured v2 profile in the retained history, decodes each one with
 * the batch decoder (cyrinx_batch_decode_v2), and queues the results. It is a
 * streaming front end to the batch decoder, not a second demodulator. The
 * decoder runs on a window cropped around the detected frame (a lead before
 * the chirp, a tail after the frame), not on the frame alone, so a frame it
 * delivers carries the payload, ordered block validity, selected receiver and
 * selection reason that cyrinx_batch_decode_v2 returns for that window. That
 * equals the decode of the frame alone when the frame's chirp is the strongest
 * chirp correlation in both and the profile's clock correction is not used;
 * known exceptions, where the streamed decode recovers fewer blocks, are a
 * strong transient in the tail margin that wins the decoder's coarse search,
 * and a clock-corrected profile at very low signal-to-noise ratio, whose
 * resampling grid starts at the window rather than the recording (issue #192).
 * docs/STREAM_RX.md has the full contract and the measured limits.
 *
 * Threads. The context has one producer side and one worker side.
 *   - Producer (real-time safe): cyrinx_stream_rx_push and
 *     cyrinx_stream_rx_declare_gap. They copy PCM into a bounded ring and
 *     record discontinuities. They do not allocate, lock, wait, log, run an
 *     FFT or correlation, or call back into the application; their work is
 *     proportional to the number of samples supplied. At most one thread may
 *     be inside a producer call at a time.
 *   - Worker: cyrinx_stream_rx_process, cyrinx_stream_rx_drain and
 *     cyrinx_stream_rx_snapshot. At most one thread may be inside a worker
 *     call at a time. A worker call may run concurrently with a producer call.
 *     The decode allocates transient memory from the system allocator and
 *     frees it before returning.
 *   - Exclusive: cyrinx_stream_rx_create, cyrinx_stream_rx_reset and
 *     cyrinx_stream_rx_destroy require that no other call on the context is
 *     in progress.
 *
 * Sample indices. Every sample frame (one sample per channel) has an absolute
 * index counted from 0 at create or reset. Samples dropped by an ingress
 * overflow and samples declared missing by cyrinx_stream_rx_declare_gap
 * consume indices, so an index always names the same instant of the input
 * stream. Indices are monotonic and never reused within a generation.
 *
 * Results. cyrinx_stream_rx_process queues events in stream order: a FRAME
 * event for each decoded frame and a GAP event for each gap record, which can
 * merge several discontinuities. No decode window spans a discontinuity: a
 * frame that is whole before one is decoded with whatever tail there is. A
 * frame that falls short of its nominal length is tried when its window still
 * holds that many samples, and is delivered only if a block is CRC-valid;
 * otherwise it is abandoned, wherever its chirp lies. Any other pending frame is
 * abandoned.
 *
 * Chirps inside the last delivered frame. A chirp found at or after that
 * frame's start and more than CYRINX_STREAM_RX_WINDOW_LEAD_SAMPLES before its
 * end is delivered only when its own decode yields at least one CRC-valid
 * block (a transmission restarted before the previous one ended); otherwise it
 * is counted in the snapshot's suppressed_candidates (an echo) and not
 * delivered. A candidate with valid blocks is still not delivered when it is a
 * duplicate of the delivered frame: every one of its valid blocks was also
 * valid in that frame and carries the same bytes. It is counted in
 * suppressed_duplicates. A candidate with any valid block the delivered frame
 * lacked is delivered, so no recovered data is discarded, at the cost that a
 * reflection of a partly decoded frame can be reported as a second frame. Any
 * other whole frame is delivered whatever its decode yields, including zero
 * valid blocks. The queue is bounded; when process needs a place in a full one,
 * it stops and returns CYRINX_STATUS_ERR_BUSY, and the caller drains before
 * calling it again.
 */
#ifndef CYRINX_STREAM_RX_H
#define CYRINX_STREAM_RX_H

#include "cyrinx_base.h"
#include "cyrinx_profiles.h"

#ifdef __cplusplus
extern "C" {
#endif

/* ---------------- Declared limits ----------------
 * Channels: mono, or two channels interleaved (primary first). */
#define CYRINX_STREAM_RX_MAX_CHANNELS 2u
/* Ingress ring capacity, in sample frames (about 87 s at 48 kHz). The ring
 * holds pushed samples until the worker moves them into history. */
#define CYRINX_STREAM_RX_MAX_INGRESS_FRAMES 4194304u
/* The largest chunk one push can store without loss, which happens when the
 * ring is empty. A push may supply any number of frames; frames beyond the
 * ring's free space are dropped as an overflow gap with an exact range. */
#define CYRINX_STREAM_RX_MAX_CHUNK_FRAMES CYRINX_STREAM_RX_MAX_INGRESS_FRAMES
/* Synchronizer history capacity, in sample frames per channel. The minimum
 * depends on the profile: its frame plus margins. A profile whose minimum
 * exceeds this is unsupported. The snapshot's history_capacity_frames gives the
 * capacity in use, which is 16384 above the minimum when the config left it 0
 * and the declared limit allows that. */
#define CYRINX_STREAM_RX_MAX_HISTORY_FRAMES 4194304u
/* Queued events (frames and gaps) awaiting cyrinx_stream_rx_drain. */
#define CYRINX_STREAM_RX_MAX_QUEUED_EVENTS 256u
/* Discontinuity records the producer can publish before the worker reads
 * them. When they are all in use, the producer drops further input into one
 * pending gap until a record frees, so ranges stay exact. */
#define CYRINX_STREAM_RX_GAP_RECORDS 32u
/* Upper bound on everything the context allocates through its allocator. A
 * configuration needing more is rejected. The FFT backend's plans and the
 * decoder's transient buffers are outside this figure (docs/STREAM_RX.md). */
#define CYRINX_STREAM_RX_MAX_CONTEXT_BYTES 134217728u /* 128 MiB */

/* Samples of context handed to the decoder before the detected chirp start
 * and after the frame's last sample. A frame is decoded once its last sample
 * plus the tail margin has arrived, or sooner when a gap follows. The tail
 * covers the batch decoder's fine synchronization, which finds the training symbol up to 400 samples from
 * where the chirp places it. When a frame is detected on a secondary channel
 * and the primary does not confirm it, the lead and the tail are each extended by
 * CYRINX_STREAM_RX_PEAK_SEARCH_LAGS, so a primary chirp up to that much earlier
 * or later is inside the window the decoder synchronizes on. */
#define CYRINX_STREAM_RX_WINDOW_LEAD_SAMPLES 256u
#define CYRINX_STREAM_RX_WINDOW_TAIL_SAMPLES 512u
/* Lags after the first detection-threshold crossing searched for the chirp's
 * correlation peak. */
#define CYRINX_STREAM_RX_PEAK_SEARCH_LAGS 512u
/* Default normalized chirp-correlation threshold for detection, set below the
 * lowest chirp correlation measured on the retained November captures (0.143,
 * a capture the batch decoder demodulates with no valid block). */
#define CYRINX_STREAM_RX_DEFAULT_DETECTION_THRESHOLD 0.12

/* ---------------- Configuration ---------------- */
#define CYRINX_STREAM_RX_CONFIG_ABI_VERSION 1u
#define CYRINX_STREAM_RX_CONFIG_V1_SIZE 48u

typedef struct cyrinx_stream_rx_config {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t channel_count;           /* 1 or 2 (interleaved, primary first) */
    uint32_t max_queued_events;       /* 0 selects 16; at most CYRINX_STREAM_RX_MAX_QUEUED_EVENTS */
    uint64_t ingress_capacity_frames; /* 0 selects two seconds at the profile's rate */
    uint64_t history_capacity_frames; /* 0 selects the profile minimum plus 16384, up to the
                                       * declared limit; less than the minimum is INVALID_ARGUMENT */
    double detection_threshold;       /* 0 selects the default; otherwise in (0, 1] */
    uint32_t reserved0;               /* must be zero */
    uint32_t reserved1;               /* must be zero */
} cyrinx_stream_rx_config_t;

/* Optional allocator for the context's memory. `allocate` must return memory
 * aligned to at least 8 bytes or NULL; `deallocate` receives the same size.
 * The context calls them only from create and destroy. Pass NULL to
 * cyrinx_stream_rx_create, or leave both functions NULL, to use the C library's
 * malloc and free. Setting only one of them is INVALID_ARGUMENT, as is returning
 * misaligned memory. */
typedef struct cyrinx_stream_rx_allocator {
    void *(*allocate)(void *user, size_t bytes);
    void (*deallocate)(void *user, void *pointer, size_t bytes);
    void *user;
} cyrinx_stream_rx_allocator_t;

/* ---------------- Events ---------------- */
#define CYRINX_STREAM_RX_EVENT_FRAME 1u
#define CYRINX_STREAM_RX_EVENT_GAP 2u

/* Gap causes, a bit set: a gap can merge an overflow and a declared gap. */
#define CYRINX_STREAM_RX_GAP_OVERFLOW 1u
#define CYRINX_STREAM_RX_GAP_DECLARED 2u

#define CYRINX_STREAM_RX_EVENT_ABI_VERSION 1u
#define CYRINX_STREAM_RX_EVENT_V1_SIZE 176u

typedef struct cyrinx_stream_rx_event {
    uint32_t struct_size;
    uint32_t abi_version;

    uint32_t kind;  /* CYRINX_STREAM_RX_EVENT_* */
    int32_t status; /* FRAME: the decode status, CYRINX_STATUS_OK or _ERR_DECODE */
    uint32_t profile_id;
    uint32_t selected_receiver; /* CYRINX_BULK_DIVERSITY_* */
    uint32_t selection_reason;  /* CYRINX_BULK_AUTO_REASON_* */
    uint32_t blocks_total;      /* FRAME: entries written to the validity buffer */
    uint32_t blocks_ok;
    uint32_t gap_causes; /* GAP: CYRINX_STREAM_RX_GAP_* bits */
    uint32_t generation; /* reset count of the context when the event was queued */
    uint32_t reserved0;

    uint64_t sequence;            /* 0, 1, 2, ... per generation, in queue order */
    uint64_t frame_start_sample;  /* FRAME: detected chirp start (absolute) */
    uint64_t frame_end_sample;    /* FRAME: start + the profile's frame samples, or an earlier gap */
    uint64_t window_start_sample; /* FRAME: first sample handed to the decoder */
    uint64_t window_end_sample;   /* FRAME: one past the last sample handed to it */
    uint64_t gap_start_sample;    /* GAP: first missing or invalid index */
    uint64_t gap_end_sample;      /* GAP: first index after the gap (may equal start) */
    uint64_t payload_bytes;       /* FRAME: bytes written to the payload buffer */

    uint32_t clipping_evidence;  /* over the decode window, as the batch result */
    uint32_t nonfinite_evidence; /* over the decode window, as the batch result */

    double evm_rms;
    double primary_holdout_pilot_rms;
    double mrc_holdout_pilot_rms;

    uint8_t profile_identity_sha256[32];
} cyrinx_stream_rx_event_t;

/* ---------------- Snapshot ---------------- */
#define CYRINX_STREAM_RX_STATE_SEARCHING 0u     /* scanning history for a chirp */
#define CYRINX_STREAM_RX_STATE_PEAK_PENDING 1u  /* threshold crossed; awaiting the peak lags */
#define CYRINX_STREAM_RX_STATE_FRAME_PENDING 2u /* chirp located; awaiting the frame's samples */

/* Real-time-path violation sites (snapshot realtime_violation_site). */
#define CYRINX_STREAM_RX_RT_SITE_NONE 0u
#define CYRINX_STREAM_RX_RT_SITE_ALLOCATE 1u
#define CYRINX_STREAM_RX_RT_SITE_DEALLOCATE 2u
#define CYRINX_STREAM_RX_RT_SITE_CORRELATION 3u
#define CYRINX_STREAM_RX_RT_SITE_FFT 4u
#define CYRINX_STREAM_RX_RT_SITE_DECODE 5u

#define CYRINX_STREAM_RX_SNAPSHOT_ABI_VERSION 1u
#define CYRINX_STREAM_RX_SNAPSHOT_V1_SIZE 208u

typedef struct cyrinx_stream_rx_snapshot {
    uint32_t struct_size;
    uint32_t abi_version;

    uint32_t acquisition_state; /* CYRINX_STREAM_RX_STATE_* */
    uint32_t reacquiring;       /* 1 from a discontinuity until a frame starting after it is delivered */
    uint32_t channel_count;
    uint32_t generation;
    uint32_t queued_events;
    uint32_t max_queued_events;
    uint32_t realtime_violations;     /* forbidden operations observed inside a producer call */
    uint32_t realtime_violation_site; /* CYRINX_STREAM_RX_RT_SITE_* of the first one */

    uint64_t producer_position; /* next absolute index a push will assign */
    uint64_t consumer_position; /* next absolute index the worker will read */
    uint64_t search_position;   /* next chirp lag the detector will examine */
    uint64_t reacquire_from_sample;
    uint64_t overflow_events; /* pushes that dropped samples */
    uint64_t overflow_dropped_samples;
    uint64_t declared_gaps;
    uint64_t declared_gap_samples;
    uint64_t frames_delivered;
    uint64_t frames_abandoned; /* chirp detections given up: cut by a gap, or dismissed by the live link */
    uint64_t ingress_capacity_frames;
    uint64_t ingress_high_water_frames;
    uint64_t history_capacity_frames;
    uint64_t history_high_water_frames;
    uint64_t event_queue_high_water;
    uint64_t context_bytes; /* bytes obtained from the allocator at create */
    uint64_t detection_blocks;
    double detection_threshold;
    uint64_t process_blocked; /* process calls that stopped on a full event queue */
    /* Chirps found inside the span of a delivered frame whose trial decode gave
     * no CRC-valid block: taken as echoes and not delivered. */
    uint64_t suppressed_candidates;
    /* Chirps found inside the span of a delivered frame whose trial decode gave
     * CRC-valid blocks, every one of which was also valid in the delivered frame
     * and carries the same bytes: a decodable reflection of that frame (or a
     * retransmission of the same payload) that recovers nothing new, not
     * delivered. Not included in suppressed_candidates. */
    uint64_t suppressed_duplicates;
} cyrinx_stream_rx_snapshot_t;

typedef struct cyrinx_stream_rx cyrinx_stream_rx_t;

/* Bytes the context would obtain from its allocator for this profile and
 * config, after defaults are applied. Checks the profile and config as create
 * does and allocates nothing. create can still fail on its allocator or on the
 * target's atomics. */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_rx_required_bytes(const cyrinx_profile_v2_t *profile,
                                                               const cyrinx_stream_rx_config_t *config,
                                                               uint64_t *out_bytes);

/* Create a receiver for one v2 profile. The profile must pass
 * cyrinx_profile_v2_validate and is copied. `allocator` may be NULL. Errors:
 * INVALID_ARGUMENT (NULL pointer, bad prefix, nonzero reserved field, a value
 * out of range), UNSUPPORTED (a profile whose minimum history exceeds the
 * declared limit, a configuration beyond CYRINX_STREAM_RX_MAX_CONTEXT_BYTES,
 * or a target without lock-free 64-bit atomics), INTERNAL (allocation
 * failure). *out_rx is written only on success. */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_rx_create(const cyrinx_profile_v2_t *profile,
                                                       const cyrinx_stream_rx_config_t *config,
                                                       const cyrinx_stream_rx_allocator_t *allocator,
                                                       cyrinx_stream_rx_t **out_rx);

/* Release the context and everything it allocated. NULL is a no-op. */
CYRINX_API void cyrinx_stream_rx_destroy(cyrinx_stream_rx_t *rx);

/* Producer, real-time safe. Copy `frames` sample frames of interleaved PCM
 * (channel_count floats each). Returns OK when every frame was stored,
 * CYRINX_STATUS_ERR_BUSY when the ring could not hold them all (the stored
 * prefix is kept and the rest recorded as one overflow gap with its exact
 * range), INVALID_ARGUMENT for a NULL context, NULL samples with nonzero
 * frames, or a count that would carry the absolute index past UINT64_MAX (no
 * state change). Zero frames stores nothing but hands the worker a gap that
 * was waiting for a free gap record; it returns ERR_BUSY while one still
 * waits, so a producer that has stopped can flush its last gap this way. */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_rx_push(cyrinx_stream_rx_t *rx, const float *interleaved,
                                                     size_t frames);

/* Producer, real-time safe. Declare that `missing_frames` sample frames were
 * lost before the next pushed sample (for example an input-route glitch the
 * platform reported). They consume absolute indices. Zero declares a break in
 * continuity with no samples missing. Returns OK, ERR_BUSY when the gap had to
 * be merged into a pending gap, or INVALID_ARGUMENT for a NULL context or a
 * count that would carry the absolute index past UINT64_MAX. */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_rx_declare_gap(cyrinx_stream_rx_t *rx, uint64_t missing_frames);

/* Worker. Move pushed samples into history, search for chirps, decode every
 * frame whose samples have all arrived, and queue events. Returns OK when all
 * available input was consumed, CYRINX_STATUS_ERR_BUSY when it stopped
 * because the event queue was full, INVALID_ARGUMENT for a NULL context, and
 * CYRINX_STATUS_ERR_INTERNAL when the decoder could not get the memory it
 * needs. The frame then stays pending and the next call tries it again, though
 * input goes on filling the ring meanwhile. */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_rx_process(cyrinx_stream_rx_t *rx);

/* Worker. Remove the oldest queued event into *out_event. For a FRAME event,
 * the payload (event payload_bytes) and the ordered validity mask (event
 * blocks_total entries, each 0 or 1) are copied to the caller's buffers; for a
 * GAP event they are untouched and may be NULL with zero capacity. Returns
 * CYRINX_STATUS_ERR_NOT_FOUND when the queue is empty (nothing written),
 * CYRINX_STATUS_ERR_BUFFER_TOO_SMALL when a buffer is too small (the event is
 * written so the caller can size its buffers, but stays queued), and
 * INVALID_ARGUMENT for a NULL context or event, a bad event prefix, or a NULL
 * buffer with nonzero capacity (nothing written). */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_rx_drain(cyrinx_stream_rx_t *rx,
                                                      cyrinx_stream_rx_event_t *out_event,
                                                      uint8_t *out_payload, size_t out_payload_cap,
                                                      uint8_t *out_block_validity, size_t block_validity_cap);

/* Worker. Write the receiver's counters and state. */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_rx_snapshot(const cyrinx_stream_rx_t *rx,
                                                         cyrinx_stream_rx_snapshot_t *out_snapshot);

/* Exclusive. Return to the state after create: discard queued input, history
 * and events, restart absolute indices at 0, zero the counters, and increment
 * the generation. Configuration and allocation are kept. */
CYRINX_API cyrinx_abi_status_t cyrinx_stream_rx_reset(cyrinx_stream_rx_t *rx);

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_STREAM_RX_H */
