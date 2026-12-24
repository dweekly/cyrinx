/* Control bearer transmit and geometry queries (C3-12). See cyrinx/cyrinx_control.h.
 *
 * A direct port of scratch/hw20k/mfsk.py modulate(), evaluated in the same
 * order of double-precision operations so the float output agrees with the
 * reference to rounding.
 */
#include "cyrinx/cyrinx_control.h"

#include <math.h>
#include <string.h>

#include "cyrinx/cyrinx_bulk.h"
#include "cyrinx/cyrinx_rs16.h"
#include "cyrinx_control_wire.h"

_Static_assert(sizeof(cyrinx_control_geometry_t) == CYRINX_CONTROL_GEOMETRY_V1_SIZE, "geometry v1 size");
_Static_assert(offsetof(cyrinx_control_geometry_t, low_hz) == 56, "geometry v1 layout");
_Static_assert(offsetof(cyrinx_control_geometry_t, max_erasures) == 96, "geometry v1 layout");

cyrinx_abi_status_t cyrinx_control_geometry_get(uint32_t geometry_id, cyrinx_control_geometry_t *out) {
    if (!cyrinx_abi_accepts(out, CYRINX_CONTROL_GEOMETRY_V1_SIZE, CYRINX_CONTROL_GEOMETRY_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    const geometry_row_t *g = find_geometry(geometry_id);
    if (g == NULL) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    cyrinx_control_geometry_t v;
    memset(&v, 0, sizeof v);
    v.struct_size = CYRINX_CONTROL_GEOMETRY_V1_SIZE;
    v.abi_version = CYRINX_CONTROL_GEOMETRY_ABI_VERSION;
    v.id = g->id;
    v.wire_version = g->compact ? CYRINX_CONTROL_WIRE_VERSION_COMPACT : CYRINX_CONTROL_WIRE_VERSION;
    v.sample_rate = SAMPLE_RATE;
    v.symbol_samples = g->symbol_samples;
    v.skip_samples = g->skip_samples;
    v.chirp_samples = g->chirp_samples;
    v.chirp_ramp_samples = CHIRP_RAMP;
    v.gap_samples = g->gap_samples;
    v.symbol_ramp_samples = g->compact ? 0 : SYMBOL_RAMP;
    v.tone_count = g->compact ? COMPACT_CARRIERS : TONES;
    v.blocks_per_symbol = g->compact ? 0 : BLOCKS;
    v.low_hz = LOW_HZ;
    v.high_hz = g->compact ? COMPACT_HIGH_HZ : HIGH_HZ;
    v.amplitude = g->amplitude;
    v.erasure_ratio = g->compact ? 0.0 : ERASURE_RATIO;
    v.detection_threshold = DEFAULT_THRESHOLD;
    v.max_erasures = g->compact ? 0 : RS_PARITY;
    memcpy(out, &v, sizeof v);
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_control_frame_samples(uint32_t geometry_id, uint32_t message_class,
                                                 uint64_t *out_samples) {
    const geometry_row_t *g = find_geometry(geometry_id);
    if (g == NULL) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    const uint32_t slot = class_slot(g, message_class);
    if (out_samples == NULL || slot == 0) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    *out_samples = frame_samples_for(g, slot);
    return CYRINX_STATUS_OK;
}

/* ---------------- Transmit ---------------- */

/* Body nibbles -> interleaved RS stream (mfsk._frame_nibbles, _rs_stream). */
static void build_stream(const uint8_t *payload, size_t payload_len, uint32_t slot, uint8_t *stream,
                         layout_t *out_layout) {
    const layout_t l = class_layout(slot);
    uint8_t body[MAX_BODY];
    memset(body, 0, sizeof body);
    body[0] = (uint8_t)(payload_len & 0xFFu);
    body[1] = (uint8_t)((payload_len >> 8) & 0xFFu);
    if (payload_len > 0) {
        memcpy(body + 2, payload, payload_len);
    }
    const uint32_t crc = cyrinx_bulk_crc32(body, 2u + slot);
    for (uint32_t i = 0; i < 4; ++i) {
        body[2u + slot + i] = (uint8_t)((crc >> (8u * i)) & 0xFFu);
    }
    uint8_t nibbles[MAX_CODEWORDS * RS_K];
    memset(nibbles, 0, sizeof nibbles);
    for (uint32_t i = 0; i < l.body_len; ++i) {
        nibbles[2u * i] = body[i] & 0xFu;
        nibbles[2u * i + 1u] = (uint8_t)(body[i] >> 4);
    }
    uint8_t codewords[MAX_CODEWORDS][RS_N];
    for (uint32_t c = 0; c < l.codewords; ++c) {
        (void)cyrinx_rs16_encode(nibbles + c * RS_K, RS_N, codewords[c]);
    }
    memset(stream, 0, MAX_STREAM);
    for (uint32_t p = 0; p < RS_N; ++p) {
        for (uint32_t c = 0; c < l.codewords; ++c) {
            stream[p * l.codewords + c] = codewords[c][p];
        }
    }
    *out_layout = l;
}

/* Sum of a symbol's eight sines at sample n (before normalization). */
static double symbol_raw(const uint8_t *nibbles, uint32_t n) {
    const double t = (double)n / (double)SAMPLE_RATE;
    double s = 0.0;
    for (uint32_t b = 0; b < BLOCKS; ++b) {
        const double w = CONTROL_TWO_PI * tone_hz((uint32_t)nibbles[b] * BLOCKS + b);
        s += sin(w * t);
    }
    return s;
}

cyrinx_abi_status_t cyrinx_control_encode(uint32_t geometry_id, uint32_t message_class,
                                          const uint8_t *payload, size_t payload_len, float *out_pcm,
                                          size_t out_capacity, size_t *out_written) {
    const geometry_row_t *g = find_geometry(geometry_id);
    if (g == NULL) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    const uint32_t slot = class_slot(g, message_class);
    if (slot == 0 || payload_len > slot || (payload == NULL && payload_len != 0) ||
        (out_pcm == NULL && out_capacity != 0)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    const uint64_t total = frame_samples_for(g, slot);
    if (out_capacity < total) {
        if (out_written != NULL) {
            *out_written = (size_t)total;
        }
        return CYRINX_STATUS_ERR_BUFFER_TOO_SMALL;
    }
    uint8_t copy[CYRINX_CONTROL_MAX_PAYLOAD_BYTES]; /* the caller's payload may lie in out_pcm */
    if (payload_len > 0) {
        memcpy(copy, payload, payload_len);
    }
    size_t o = 0;
    for (uint32_t i = 0; i < g->chirp_samples; ++i) {
        out_pcm[o++] = (float)chirp_sample(g, i, g->amplitude);
    }
    for (uint32_t i = 0; i < g->gap_samples; ++i) {
        out_pcm[o++] = 0.0f;
    }
    if (g->compact) {
        compact_encode_symbols(copy, (uint32_t)payload_len, slot, g->amplitude, out_pcm + o);
        if (out_written != NULL) {
            *out_written = (size_t)total;
        }
        return CYRINX_STATUS_OK;
    }
    uint8_t stream[MAX_STREAM];
    layout_t l;
    build_stream(copy, payload_len, slot, stream, &l);
    const uint32_t slen = g->symbol_samples;
    for (uint32_t s = 0; s < l.symbols; ++s) {
        const uint8_t *nib = stream + (size_t)s * BLOCKS;
        /* mfsk.modulate: sig / (max|sig| + 1e-12) * AMP, then the ramp. The
         * sum is evaluated twice (peak, then output) rather than stored, so
         * encode needs no buffer; both passes compute identical values. */
        double peak = 0.0;
        for (uint32_t n = 0; n < slen; ++n) {
            const double v = fabs(symbol_raw(nib, n));
            if (v > peak) {
                peak = v;
            }
        }
        const double denom = peak + 1e-12;
        for (uint32_t n = 0; n < slen; ++n) {
            const double v = (symbol_raw(nib, n) / denom) * AMPLITUDE;
            out_pcm[o++] = (float)(v * ramp_env(n, slen, SYMBOL_RAMP));
        }
    }
    if (out_written != NULL) {
        *out_written = o;
    }
    return CYRINX_STATUS_OK;
}
