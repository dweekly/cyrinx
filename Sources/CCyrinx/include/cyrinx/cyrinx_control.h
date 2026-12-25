/* Cyrinx 3.0 control (bootstrap) bearer (C3-12). Experimental.
 *
 * The signals that two devices use to find each other and exchange short
 * control messages. The geometry chooses one; both ends must use the same:
 *   - CYRINX_CONTROL_GEOMETRY_COMPACT: one short coded frame of 0.64 to
 *     1.15 s, which the live link (cyrinx_link.h) uses by default. It also
 *     has two classes for short texts, which a receiver tries only when its
 *     class_mask names them (the live link does so).
 *   - the three S... geometries: slower sequences of tones, the RS-coded MFSK
 *     floor of the Python research modem (scratch/hw20k/mfsk.py), selected by
 *     the C3-11 spike. In 20 desk attempts over the air with the first two,
 *     the Mac under heavy load, no exchange was completed within 90 s.
 * docs/CONTROL_BEARER.md has the full description, timing tables and what is
 * and is not established.
 *
 * Wire format, version CYRINX_CONTROL_WIRE_VERSION (1):
 *   frame   = chirp preamble, silent gap, then N symbols;
 *   chirp   = linear 2 to 15 kHz sweep of chirp_samples with raised-cosine
 *             ramps of chirp_ramp_samples at both ends, amplitude 0.6;
 *   symbol  = 8 blocks; block b carries one nibble v as the tone v*8+b of 128
 *             tones spaced evenly over 2 to 15 kHz; the symbol is the sum of
 *             its 8 sines normalized to its own peak, scaled to 0.6, with
 *             raised-cosine ramps of symbol_ramp_samples;
 *   body    = [payload length, u16 LE][payload, zero-padded to the class
 *             slot][CRC-32 (IEEE 802.3 / zlib) of the preceding bytes, LE];
 *   coding  = body nibbles, low nibble of each byte first, in RS(15,11)
 *             codewords over GF(16) (cyrinx_rs16.h; the last codeword's
 *             message zero-padded), emitted position-major (stream index
 *             p * codewords + c is position p of codeword c), zero-padded to
 *             a multiple of 8 nibbles; 8 nibbles per symbol.
 * The message class is not transmitted: each class has its own slot size and
 * so its own frame length, and a receiver tries each enabled class, shortest
 * frame first, accepting the first whose CRC verifies, whose length field fits
 * the slot and whose padding is zero. A later wire version may add a class
 * field; the version number exists so that change is visible.
 *
 * Geometries. Symbol duration and the receiver's detector skip (the start of
 * each symbol it ignores so the previous symbol's echo can decay) are a named,
 * versioned set selected at create, not constants. Transmitter and receiver
 * must use the same geometry.
 *
 * Wire format, version CYRINX_CONTROL_WIRE_VERSION_COMPACT (2), used by
 * CYRINX_CONTROL_GEOMETRY_COMPACT only:
 *   frame   = linear chirp of 4096 samples, falling from 10 to 2 kHz (the bulk
 *             profiles' chirps rise, so neither receiver often takes one for
 *             the other), 2048 samples of silence, two known training
 *             symbols, then one data symbol (8- and 16-byte slots), two
 *             (64-byte slot) or four (140- and 248-byte slots);
 *   symbol  = a 4096-point OFDM symbol after a 4096-sample cyclic prefix, on
 *             the 683 carriers from 2 to 10 kHz; every eighth is a known pilot;
 *   body    = [0xC2][payload length, 1 byte][payload, zero-padded to the class
 *             slot][CRC-32 of the preceding bytes, LE];
 *   coding  = body bits scrambled, K=7 rate-1/2 convolutional code (133, 171)
 *             with six tail bits, repeated to fill every data carrier,
 *             interleaved over all of them, QPSK.
 * The fixed sequences are in cyrinx_control_compact_tables.h. The first three
 * classes and their slots are those of version 1; TEXT and LONG_TEXT exist only
 * here. Some classes share a frame length, so the receiver tries the enabled
 * ones in order of slot size.
 */
#ifndef CYRINX_CONTROL_H
#define CYRINX_CONTROL_H

#include "cyrinx_base.h"

#ifdef __cplusplus
extern "C" {
#endif

#define CYRINX_CONTROL_WIRE_VERSION 1u
#define CYRINX_CONTROL_WIRE_VERSION_COMPACT 2u /* the frame of CYRINX_CONTROL_GEOMETRY_COMPACT */
#define CYRINX_CONTROL_SAMPLE_RATE 48000u

/* ---------------- Message classes ---------------- */
#define CYRINX_CONTROL_CLASS_ACK 1u        /* ACK and other control, slot 8 bytes */
#define CYRINX_CONTROL_CLASS_BEACON 2u     /* discovery beacon, slot 16 bytes */
#define CYRINX_CONTROL_CLASS_CAPABILITY 3u /* capability fragment, slot 64 bytes */
/* Only for CYRINX_CONTROL_GEOMETRY_COMPACT, and tried by a receiver only when its class_mask names
 * them. Both take 1.15 s; the longer message has less protection against noise and motion. */
#define CYRINX_CONTROL_CLASS_TEXT 4u      /* a short message whole, slot 140 bytes */
#define CYRINX_CONTROL_CLASS_LONG_TEXT 5u /* slot 248 bytes */
#define CYRINX_CONTROL_ACK_SLOT_BYTES 8u
#define CYRINX_CONTROL_BEACON_SLOT_BYTES 16u
#define CYRINX_CONTROL_CAPABILITY_SLOT_BYTES 64u
#define CYRINX_CONTROL_TEXT_SLOT_BYTES 140u
#define CYRINX_CONTROL_LONG_TEXT_SLOT_BYTES 248u
#define CYRINX_CONTROL_MAX_PAYLOAD_BYTES 248u
/* class_mask bits: 1u << class */
#define CYRINX_CONTROL_CLASS_MASK_ALL 0xEu   /* ACK, BEACON and CAPABILITY */
#define CYRINX_CONTROL_CLASS_MASK_TEXT 0x30u /* TEXT and LONG_TEXT */

/* ---------------- Geometries ----------------
 * Named by symbol duration / detector skip in milliseconds at 48 kHz. */
#define CYRINX_CONTROL_GEOMETRY_S120_K45 1u
#define CYRINX_CONTROL_GEOMETRY_S240_K165 2u
#define CYRINX_CONTROL_GEOMETRY_S360_K285 3u
/* Not MFSK but one coded OFDM frame: 0.64 s for a slot of 8 or 16 bytes, 0.81 s for 64, 1.15 s for
 * the two text classes. */
#define CYRINX_CONTROL_GEOMETRY_COMPACT 4u
#define CYRINX_CONTROL_GEOMETRY_COUNT 4u

#define CYRINX_CONTROL_GEOMETRY_ABI_VERSION 1u
#define CYRINX_CONTROL_GEOMETRY_V1_SIZE 104u

typedef struct cyrinx_control_geometry {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t id;                  /* CYRINX_CONTROL_GEOMETRY_* */
    uint32_t wire_version;        /* CYRINX_CONTROL_WIRE_VERSION; COMPACT: _COMPACT */
    uint32_t sample_rate;         /* CYRINX_CONTROL_SAMPLE_RATE */
    uint32_t symbol_samples;      /* symbol duration */
    uint32_t skip_samples;        /* receiver ignores this much of each symbol */
    uint32_t chirp_samples;       /* preamble chirp length */
    uint32_t chirp_ramp_samples;  /* raised-cosine ramp at each chirp end */
    uint32_t gap_samples;         /* silence between chirp and first symbol */
    uint32_t symbol_ramp_samples; /* raised-cosine ramp at each symbol end */
    uint32_t tone_count;          /* 128 tones; COMPACT: 683 carriers */
    uint32_t blocks_per_symbol;   /* 8; COMPACT: 0 */
    uint32_t reserved0;
    double low_hz;              /* lowest tone; COMPACT: lowest carrier, where the chirp ends */
    double high_hz;             /* highest tone; COMPACT: highest carrier, where the chirp starts */
    double amplitude;           /* chirp amplitude and symbol peak */
    double erasure_ratio;       /* best/second tone energy below this marks an erasure */
    double detection_threshold; /* default normalized chirp-correlation threshold */
    uint32_t max_erasures;      /* per codeword */
    uint32_t reserved1;
} cyrinx_control_geometry_t;

/* Write the parameters of a named geometry (struct_size and abi_version
 * preset by the caller). CYRINX_STATUS_ERR_NOT_FOUND for an unknown id. */
CYRINX_API cyrinx_abi_status_t cyrinx_control_geometry_get(uint32_t geometry_id,
                                                           cyrinx_control_geometry_t *out_geometry);

/* Samples in one frame of this class at this geometry: chirp, gap and
 * symbols. No lead-in or tail silence is included. */
CYRINX_API cyrinx_abi_status_t cyrinx_control_frame_samples(uint32_t geometry_id, uint32_t message_class,
                                                            uint64_t *out_samples);

/* ---------------- Transmit ----------------
 * Write one frame of mono PCM at 48 kHz: exactly the frame_samples of the
 * class, sample-identical within float rounding to the Python reference
 * (mfsk.modulate with this geometry's symbol duration, trailing pad removed;
 * for COMPACT compact_ofdm.encode with a falling chirp, the same slot and half
 * the amplitude, within 1e-6; the reference has no 8-byte slot).
 * payload_len is 0..the class slot (shorter payloads are zero-padded, with
 * the true length in the length field); payload may be NULL only when
 * payload_len is 0. Returns INVALID_ARGUMENT for an unknown class, a text
 * class at another geometry than COMPACT, a payload
 * longer than its slot, a NULL payload with a nonzero length, or a NULL
 * out_pcm with a nonzero out_capacity; NOT_FOUND for an unknown geometry;
 * BUFFER_TOO_SMALL when out_capacity is below the frame length, including the
 * size query out_pcm = NULL, out_capacity = 0 (then *out_written, when
 * non-NULL, receives the length needed and nothing else is written). On
 * success *out_written, when non-NULL, receives the frame length. Allocates
 * nothing; thread-safe. */
CYRINX_API cyrinx_abi_status_t cyrinx_control_encode(uint32_t geometry_id, uint32_t message_class,
                                                     const uint8_t *payload, size_t payload_len,
                                                     float *out_pcm, size_t out_capacity,
                                                     size_t *out_written);

/* ---------------- Receiver ----------------
 * Threads. One producer and one worker:
 *   - producer (real-time safe): cyrinx_control_rx_push and
 *     cyrinx_control_rx_declare_gap only copy PCM into a bounded ring and
 *     record discontinuities. They do not allocate, lock, wait, log, run an
 *     FFT or correlation, or call application code; their work is
 *     proportional to the samples supplied. At most one producer call at a
 *     time.
 *   - worker: process, drain and snapshot. At most one worker call at a time;
 *     a worker call may run concurrently with a producer call.
 *   - exclusive: create, reset and destroy require that no other call on the
 *     context is in progress.
 *
 * Decisions. Every decision the receiver makes (where a preamble is detected,
 * where its frame starts, whether and as what class it decodes) is a function
 * of the sample values, their absolute indices and the positions of
 * discontinuities only, never of how the input was divided into push calls or
 * when process ran. Correlation blocks sit on a fixed grid of absolute
 * indices, and nothing is decided until every sample it depends on has
 * arrived.
 *
 * Sample indices. Every sample frame (one sample per channel) has an absolute
 * index counted from 0 at create or reset. Samples dropped by an ingress
 * overflow and samples declared missing consume indices.
 */

/* ---------------- Receiver limits ---------------- */
#define CYRINX_CONTROL_RX_MAX_CHANNELS 2u
/* Ingress ring capacity in sample frames: up to 30 s at 48 kHz. */
#define CYRINX_CONTROL_RX_MAX_INGRESS_FRAMES 1440000u
#define CYRINX_CONTROL_RX_DEFAULT_INGRESS_FRAMES 96000u
#define CYRINX_CONTROL_RX_MAX_QUEUED_EVENTS 64u
#define CYRINX_CONTROL_RX_DEFAULT_QUEUED_EVENTS 16u
/* Discontinuity records the producer can publish before the worker reads
 * them; when all are in use, the producer drops further input into one
 * pending gap until a record frees, so gap ranges stay exact. */
#define CYRINX_CONTROL_RX_GAP_RECORDS 16u
/* Ceiling on absolute sample indices (2^62, about 3 million years at 48 kHz).
 * A push or declared gap that would carry the producer position past it is
 * refused with CYRINX_STATUS_ERR_INVALID_ARGUMENT and changes nothing, so
 * every index the worker forms (a position plus at most a frame, a block and
 * the refinement window, all under 2^21) is far below UINT64_MAX and cannot
 * wrap. */
#define CYRINX_CONTROL_RX_MAX_POSITION 4611686018427387904ull
/* Matched-filter block: FFT size, and the lags each block evaluates
 * (FFT size - chirp samples + 1). */
#define CYRINX_CONTROL_RX_CORRELATION_FFT 16384u
/* Frame-start refinement: each channel's start is its largest |correlation|
 * within [detection - BEFORE, detection + AFTER], among the lags that pass the
 * detection threshold. */
#define CYRINX_CONTROL_RX_REFINE_BEFORE 480u
#define CYRINX_CONTROL_RX_REFINE_AFTER 2400u
/* After a detection that decodes as no class, the search resumes this many
 * samples after the detection. */
#define CYRINX_CONTROL_RX_RESUME_AFTER_FAIL 2400u
/* After a delivered frame, the search resumes this many samples before the
 * frame's end, so a frame sent back to back is not stepped over. */
#define CYRINX_CONTROL_RX_RESUME_BEFORE_END 480u

/* ---------------- Receiver configuration ---------------- */
#define CYRINX_CONTROL_RX_CONFIG_ABI_VERSION 1u
#define CYRINX_CONTROL_RX_CONFIG_V1_SIZE 48u

typedef struct cyrinx_control_rx_config {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t geometry_id;             /* CYRINX_CONTROL_GEOMETRY_* */
    uint32_t channel_count;           /* 1, or 2 interleaved (primary first) */
    uint32_t class_mask;              /* classes to try; 0 selects CYRINX_CONTROL_CLASS_MASK_ALL */
    uint32_t max_queued_events;       /* 0 selects the default; at most the maximum */
    uint64_t ingress_capacity_frames; /* 0 selects the default; at most the maximum */
    double detection_threshold;       /* 0 selects the geometry's; otherwise in (0, 1] */
    uint32_t reserved0;               /* must be zero */
    uint32_t reserved1;               /* must be zero */
} cyrinx_control_rx_config_t;

/* ---------------- Events ---------------- */
#define CYRINX_CONTROL_RX_EVENT_MESSAGE 1u
#define CYRINX_CONTROL_RX_EVENT_GAP 2u

#define CYRINX_CONTROL_RX_GAP_OVERFLOW 1u
#define CYRINX_CONTROL_RX_GAP_DECLARED 2u

/* Which energies decoded a message. */
#define CYRINX_CONTROL_RX_PATH_CHANNEL0 1u
#define CYRINX_CONTROL_RX_PATH_CHANNEL1 2u
#define CYRINX_CONTROL_RX_PATH_COMBINED 3u

#define CYRINX_CONTROL_RX_EVENT_ABI_VERSION 1u
/* The event ends with effective_snr_db, added later: a caller built before then passes the smaller size
 * as struct_size and gets everything up to it. */
#define CYRINX_CONTROL_RX_EVENT_V1_SIZE 368u
#define CYRINX_CONTROL_RX_EVENT_SIZE 376u

typedef struct cyrinx_control_rx_event {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t kind;                /* CYRINX_CONTROL_RX_EVENT_* */
    uint32_t message_class;       /* MESSAGE: CYRINX_CONTROL_CLASS_* */
    uint32_t payload_len;         /* MESSAGE: bytes in payload, from the length field */
    uint32_t decode_path;         /* MESSAGE: CYRINX_CONTROL_RX_PATH_* */
    uint32_t gap_causes;          /* GAP: CYRINX_CONTROL_RX_GAP_* bits */
    uint32_t generation;          /* reset count when the event was queued */
    uint32_t rs_corrected;        /* MESSAGE: nibbles the RS decoder changed */
    uint32_t rs_erasure_decodes;  /* MESSAGE: codewords that needed the erasure pass */
    uint32_t rs_failed_codewords; /* MESSAGE: codewords left as received (CRC still passed) */
    uint32_t reserved0;
    uint64_t sequence;                /* 0, 1, 2, ... per generation, in queue order */
    uint64_t detect_sample;           /* MESSAGE: first lag at or above the threshold */
    uint64_t frame_start_sample;      /* MESSAGE: chirp start used (channel 0 for COMBINED) */
    uint64_t frame_end_sample;        /* MESSAGE: frame_start_sample + frame samples */
    uint64_t channel_start_sample[2]; /* MESSAGE: per-channel refined start (channel 1: 0 when mono) */
    uint64_t gap_start_sample;        /* GAP: first missing index */
    uint64_t gap_end_sample;          /* GAP: first index after the gap (may equal start) */
    double detection_peak; /* MESSAGE: largest normalized correlation, either channel, in the refinement
                              window */
    uint8_t payload[CYRINX_CONTROL_MAX_PAYLOAD_BYTES]; /* MESSAGE: payload_len bytes, rest zero */
    /* MESSAGE at the COMPACT geometry (0 at the others): how good the path is between 2 and 10 kHz, as
     * the signal-to-noise ratio in dB of a flat channel that could carry as much. Whatever changed
     * between the frame's two training symbols counts as noise: noise itself, echoes longer than the
     * guard, and movement. A steady stretch from the clocks does not. With two microphones, of both
     * together, since the bulk receiver combines them; a second channel that repeats the first adds
     * nothing. */
    double effective_snr_db;
} cyrinx_control_rx_event_t;

/* ---------------- Snapshot ---------------- */
#define CYRINX_CONTROL_RX_STATE_SEARCHING 0u /* looking for a preamble */
#define CYRINX_CONTROL_RX_STATE_REFINING 1u  /* detected; awaiting the refinement lags */
#define CYRINX_CONTROL_RX_STATE_DECODING 2u  /* start located; awaiting or decoding frames */

#define CYRINX_CONTROL_RX_SNAPSHOT_ABI_VERSION 1u
#define CYRINX_CONTROL_RX_SNAPSHOT_V1_SIZE 184u

typedef struct cyrinx_control_rx_snapshot {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t state; /* CYRINX_CONTROL_RX_STATE_* */
    uint32_t geometry_id;
    uint32_t channel_count;
    uint32_t generation;
    uint32_t queued_events;
    uint32_t max_queued_events;
    uint64_t producer_position; /* next absolute index a push will assign */
    uint64_t consumer_position; /* next absolute index the worker will read */
    uint64_t search_position;   /* next lag the detector will examine */
    uint64_t detections;        /* threshold crossings (each starts a candidate) */
    uint64_t decode_attempts;   /* class decodes tried */
    uint64_t messages_delivered;
    uint64_t candidates_rejected;  /* candidates that decoded as no class */
    uint64_t candidates_abandoned; /* candidates cut by a discontinuity */
    uint64_t overflow_events;      /* pushes that dropped samples */
    uint64_t overflow_dropped_samples;
    uint64_t declared_gaps;
    uint64_t declared_gap_samples;
    uint64_t nonfinite_samples; /* NaN or infinite inputs, replaced by zero */
    uint64_t ingress_capacity_frames;
    uint64_t ingress_high_water_frames;
    uint64_t history_capacity_frames;
    uint64_t context_bytes;   /* bytes allocated at create, excluding FFT plans: two, or three for COMPACT */
    uint64_t process_blocked; /* process calls that stopped on a full event queue */
    double detection_threshold;
} cyrinx_control_rx_snapshot_t;

typedef struct cyrinx_control_rx cyrinx_control_rx_t;

/* Create a receiver. Errors: INVALID_ARGUMENT (NULL pointer, bad prefix,
 * nonzero reserved field, value out of range), NOT_FOUND (unknown geometry),
 * INTERNAL (allocation failure). *out_rx is written only on success. */
CYRINX_API cyrinx_abi_status_t cyrinx_control_rx_create(const cyrinx_control_rx_config_t *config,
                                                        cyrinx_control_rx_t **out_rx);

/* Release the context. NULL is a no-op. */
CYRINX_API void cyrinx_control_rx_destroy(cyrinx_control_rx_t *rx);

/* Producer, real-time safe. Copy `frames` sample frames of interleaved float
 * PCM (channel_count floats each). Returns OK when every frame was stored;
 * CYRINX_STATUS_ERR_BUSY when the ring could not hold them all (the stored
 * prefix is kept and the rest recorded as one overflow gap with its exact
 * range) or a gap is still waiting for a record; INVALID_ARGUMENT, changing
 * nothing, for a NULL context, NULL samples with nonzero frames, or a count
 * that would carry the absolute index past CYRINX_CONTROL_RX_MAX_POSITION.
 * Zero frames stores
 * nothing but retries publishing a waiting gap. */
CYRINX_API cyrinx_abi_status_t cyrinx_control_rx_push(cyrinx_control_rx_t *rx, const float *interleaved,
                                                      size_t frames);

/* Producer, real-time safe. Declare that missing_frames sample frames were
 * lost before the next pushed sample; they consume absolute indices. Zero
 * declares a break in continuity with nothing missing. Returns OK, ERR_BUSY
 * when the gap is waiting for a record (it is published by a later producer
 * call), or INVALID_ARGUMENT, changing nothing, for a NULL context or a count
 * that would carry the absolute index past CYRINX_CONTROL_RX_MAX_POSITION. */
CYRINX_API cyrinx_abi_status_t cyrinx_control_rx_declare_gap(cyrinx_control_rx_t *rx,
                                                             uint64_t missing_frames);

/* Worker. Move pushed samples into history, detect preambles, decode every
 * candidate frame whose samples have all arrived, and queue events in stream
 * order. A candidate whose samples span a discontinuity is abandoned. Returns
 * OK when all available input was consumed, ERR_BUSY when it stopped because
 * the event queue was full (drain, then call again; nothing is lost),
 * INVALID_ARGUMENT for a NULL context, and INTERNAL for a fault in the receiver
 * itself, after which only a reset helps. */
CYRINX_API cyrinx_abi_status_t cyrinx_control_rx_process(cyrinx_control_rx_t *rx);

/* Worker. Remove the oldest queued event into *out_event (struct_size and
 * abi_version preset). NOT_FOUND when the queue is empty; INVALID_ARGUMENT for
 * a NULL pointer or bad prefix (nothing written). */
CYRINX_API cyrinx_abi_status_t cyrinx_control_rx_drain(cyrinx_control_rx_t *rx,
                                                       cyrinx_control_rx_event_t *out_event);

/* Worker. Write the receiver's state and counters. */
CYRINX_API cyrinx_abi_status_t cyrinx_control_rx_snapshot(const cyrinx_control_rx_t *rx,
                                                          cyrinx_control_rx_snapshot_t *out_snapshot);

/* Exclusive. Return to the state after create: discard input, history and
 * events, restart absolute indices at 0, zero the counters and increment the
 * generation. Configuration and allocations are kept. */
CYRINX_API cyrinx_abi_status_t cyrinx_control_rx_reset(cyrinx_control_rx_t *rx);

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_CONTROL_H */
