/* Control bearer wire format, version 1 (C3-12). Internal to the C core.
 *
 * Constants and helpers shared by the control encoder (cyrinx_control.c) and
 * receiver (cyrinx_control_rx.c). The public description of the format is in
 * cyrinx/cyrinx_control.h; every value here matches scratch/hw20k/mfsk.py.
 */
#ifndef CYRINX_CONTROL_WIRE_H
#define CYRINX_CONTROL_WIRE_H

#include <math.h>
#include <stdbool.h>
#include <stdint.h>

#include "cyrinx/cyrinx_control.h"
#include "cyrinx_control_compact.h"

/* ---------------- Wire constants (version 1) ---------------- */
enum {
    SAMPLE_RATE = 48000,
    CHIRP_SAMPLES = 5760, /* int(0.120 * 48000) */
    CHIRP_RAMP = 384,     /* int(0.008 * 48000) */
    GAP_SAMPLES = 2400,   /* int(0.050 * 48000) */
    SYMBOL_RAMP = 288,    /* int(0.006 * 48000) */
    TONES = 128,
    BLOCKS = 8,
    TONES_PER_BLOCK = 16,
    RS_N = 15,
    RS_K = 11,
    RS_PARITY = 4,
    MAX_BODY = CYRINX_CONTROL_CAPABILITY_SLOT_BYTES + 6, /* the largest class sent as tones */
    MAX_BASE_NIBBLES = 2 * MAX_BODY,
    MAX_CODEWORDS = (MAX_BASE_NIBBLES + RS_K - 1) / RS_K,
    MAX_STREAM = ((MAX_CODEWORDS * RS_N + BLOCKS - 1) / BLOCKS) * BLOCKS,
    MAX_SYMBOLS = MAX_STREAM / BLOCKS,
    CLASS_COUNT = 5
};
#define LOW_HZ 2000.0
#define HIGH_HZ 15000.0
#define AMPLITUDE 0.6
#define COMPACT_HIGH_HZ 10000.0
#define COMPACT_AMPLITUDE 0.5 /* the peak of the bulk profiles, and of the frame as tried on air */
#define ERASURE_RATIO 1.3
/* Below the lowest true-chirp correlation the C3-11 spike measured in its
 * rooms (0.15); provisional until a held-out comparison (docs/CONTROL_BEARER.md). */
#define DEFAULT_THRESHOLD 0.12
#define CONTROL_TWO_PI 6.283185307179586 /* numpy's 2 * np.pi */
#define CONTROL_PI 3.141592653589793     /* numpy's np.pi */

typedef struct geometry_row {
    uint32_t id;
    bool compact; /* the coded OFDM frame of cyrinx_control_compact.h, not MFSK */
    uint32_t symbol_samples;
    uint32_t skip_samples;
    uint32_t chirp_samples;
    uint32_t gap_samples;
    double chirp_start_hz;
    double chirp_end_hz;
    double amplitude;
} geometry_row_t;

static const geometry_row_t k_control_geometries[CYRINX_CONTROL_GEOMETRY_COUNT] = {
    {CYRINX_CONTROL_GEOMETRY_S120_K45, false, 5760u, 2160u, CHIRP_SAMPLES, GAP_SAMPLES, LOW_HZ, HIGH_HZ,
     AMPLITUDE},
    {CYRINX_CONTROL_GEOMETRY_S240_K165, false, 11520u, 7920u, CHIRP_SAMPLES, GAP_SAMPLES, LOW_HZ, HIGH_HZ,
     AMPLITUDE},
    {CYRINX_CONTROL_GEOMETRY_S360_K285, false, 17280u, 13680u, CHIRP_SAMPLES, GAP_SAMPLES, LOW_HZ, HIGH_HZ,
     AMPLITUDE},
    {CYRINX_CONTROL_GEOMETRY_COMPACT, true, COMPACT_SYMBOL, COMPACT_PREFIX, COMPACT_CHIRP, COMPACT_GAP,
     COMPACT_HIGH_HZ, LOW_HZ, COMPACT_AMPLITUDE},
};

static inline const geometry_row_t *find_geometry(uint32_t id) {
    for (uint32_t i = 0; i < CYRINX_CONTROL_GEOMETRY_COUNT; ++i) {
        if (k_control_geometries[i].id == id) {
            return &k_control_geometries[i];
        }
    }
    return NULL;
}

/* Payload bytes of a class at a geometry; 0 when the geometry does not have it. */
static inline uint32_t class_slot(const geometry_row_t *g, uint32_t message_class) {
    switch (message_class) {
    case CYRINX_CONTROL_CLASS_ACK:
        return CYRINX_CONTROL_ACK_SLOT_BYTES;
    case CYRINX_CONTROL_CLASS_BEACON:
        return CYRINX_CONTROL_BEACON_SLOT_BYTES;
    case CYRINX_CONTROL_CLASS_CAPABILITY:
        return CYRINX_CONTROL_CAPABILITY_SLOT_BYTES;
    case CYRINX_CONTROL_CLASS_TEXT:
        return g->compact ? CYRINX_CONTROL_TEXT_SLOT_BYTES : 0;
    case CYRINX_CONTROL_CLASS_LONG_TEXT:
        return g->compact ? CYRINX_CONTROL_LONG_TEXT_SLOT_BYTES : 0;
    default:
        return 0;
    }
}

/* Frame layout of a class: body bytes, codewords, symbols. */
typedef struct layout {
    uint32_t body_len;
    uint32_t base_nibbles;
    uint32_t codewords;
    uint32_t stream;
    uint32_t symbols;
} layout_t;

static inline layout_t class_layout(uint32_t slot) {
    layout_t l;
    l.body_len = slot + 6u;
    l.base_nibbles = 2u * l.body_len;
    l.codewords = (l.base_nibbles + RS_K - 1u) / RS_K;
    l.stream = ((l.codewords * RS_N + BLOCKS - 1u) / BLOCKS) * BLOCKS;
    l.symbols = l.stream / BLOCKS;
    return l;
}

static inline uint64_t frame_samples_for(const geometry_row_t *g, uint32_t slot) {
    if (g->compact) {
        return compact_frame_samples(slot);
    }
    return (uint64_t)CHIRP_SAMPLES + GAP_SAMPLES + (uint64_t)class_layout(slot).symbols * g->symbol_samples;
}

static inline double tone_hz(uint32_t k) {
    /* numpy: F_LO + (F_HI - F_LO) * arange(N) / (N - 1), left to right */
    return LOW_HZ + ((HIGH_HZ - LOW_HZ) * (double)k) / (double)(TONES - 1);
}

/* ---------------- Waveform helpers ---------------- */

/* Raised-cosine ramp value at position i of a length-n signal with r-sample
 * ramps (mfsk._ramp / _chirp: env[:r] = 0.5 - 0.5 cos(pi k / r), mirrored). */
static inline double ramp_env(uint64_t i, uint64_t n, uint32_t r) {
    uint64_t k;
    if (i < r) {
        k = i;
    } else if (i >= n - r) {
        k = n - 1u - i;
    } else {
        return 1.0;
    }
    return 0.5 - 0.5 * cos((CONTROL_PI * (double)k) / (double)r);
}

/* The geometry's chirp at amplitude amp, sample i (mfsk._chirp). */
static inline double chirp_sample(const geometry_row_t *g, uint32_t i, double amp) {
    const double t = (double)i / (double)SAMPLE_RATE;
    const double f0 = g->chirp_start_hz;
    const double half_sweep = 0.5 * (g->chirp_end_hz - g->chirp_start_hz);
    const double seconds = (double)g->chirp_samples / (double)SAMPLE_RATE;
    const double phase = f0 * t + ((half_sweep * t) * t) / seconds;
    return amp * sin(CONTROL_TWO_PI * phase) * ramp_env(i, g->chirp_samples, CHIRP_RAMP);
}

#endif /* CYRINX_CONTROL_WIRE_H */
