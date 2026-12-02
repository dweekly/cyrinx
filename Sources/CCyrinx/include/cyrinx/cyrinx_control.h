/* Cyrinx 3.0 control (bootstrap) bearer (C3-12). Experimental.
 *
 * The slow, sturdy signal two devices use to find each other and exchange
 * short control messages before a bulk profile is active: the RS-coded MFSK
 * floor of the Python research modem (scratch/hw20k/mfsk.py), selected by the
 * C3-11 spike. docs/CONTROL_BEARER.md has the full description, timing tables
 * and what is and is not established.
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
 */
#ifndef CYRINX_CONTROL_H
#define CYRINX_CONTROL_H

#include "cyrinx_base.h"

#ifdef __cplusplus
extern "C" {
#endif

#define CYRINX_CONTROL_WIRE_VERSION 1u
#define CYRINX_CONTROL_SAMPLE_RATE 48000u

/* ---------------- Message classes ---------------- */
#define CYRINX_CONTROL_CLASS_ACK 1u        /* ACK and other control, slot 8 bytes */
#define CYRINX_CONTROL_CLASS_BEACON 2u     /* discovery beacon, slot 16 bytes */
#define CYRINX_CONTROL_CLASS_CAPABILITY 3u /* capability fragment, slot 64 bytes */
#define CYRINX_CONTROL_ACK_SLOT_BYTES 8u
#define CYRINX_CONTROL_BEACON_SLOT_BYTES 16u
#define CYRINX_CONTROL_CAPABILITY_SLOT_BYTES 64u
#define CYRINX_CONTROL_MAX_PAYLOAD_BYTES 64u
/* class_mask bits: 1u << class */
#define CYRINX_CONTROL_CLASS_MASK_ALL 0xEu

/* ---------------- Geometries ----------------
 * Named by symbol duration / detector skip in milliseconds at 48 kHz. */
#define CYRINX_CONTROL_GEOMETRY_S120_K45 1u
#define CYRINX_CONTROL_GEOMETRY_S240_K165 2u
#define CYRINX_CONTROL_GEOMETRY_S360_K285 3u
#define CYRINX_CONTROL_GEOMETRY_COUNT 3u

#define CYRINX_CONTROL_GEOMETRY_ABI_VERSION 1u
#define CYRINX_CONTROL_GEOMETRY_V1_SIZE 104u

typedef struct cyrinx_control_geometry {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t id;                  /* CYRINX_CONTROL_GEOMETRY_* */
    uint32_t wire_version;        /* CYRINX_CONTROL_WIRE_VERSION */
    uint32_t sample_rate;         /* CYRINX_CONTROL_SAMPLE_RATE */
    uint32_t symbol_samples;      /* symbol duration */
    uint32_t skip_samples;        /* receiver ignores this much of each symbol */
    uint32_t chirp_samples;       /* preamble chirp length */
    uint32_t chirp_ramp_samples;  /* raised-cosine ramp at each chirp end */
    uint32_t gap_samples;         /* silence between chirp and first symbol */
    uint32_t symbol_ramp_samples; /* raised-cosine ramp at each symbol end */
    uint32_t tone_count;          /* 128 */
    uint32_t blocks_per_symbol;   /* 8 */
    uint32_t reserved0;
    double low_hz;              /* lowest tone and chirp start */
    double high_hz;             /* highest tone and chirp end */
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
 * (mfsk.modulate with this geometry's symbol duration, trailing pad removed).
 * payload_len is 0..the class slot (shorter payloads are zero-padded, with
 * the true length in the length field); payload may be NULL only when
 * payload_len is 0. Returns INVALID_ARGUMENT for an unknown class, a payload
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

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_CONTROL_H */
