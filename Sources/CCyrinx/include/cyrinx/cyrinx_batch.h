/* Cyrinx 3.0 batch capture contract.
 *
 * One-shot encode/decode of a complete capture against a validated profile,
 * wrapping the 2.x bulk PHY behind versioned, fixed-width structures.
 *
 * Channel model: each input channel is an explicit strided view — base
 * pointer, raw sample count, first-sample offset, stride, role. Mono, planar
 * stereo, and interleaved stereo all use the same checked frame-count
 * formula; nothing is inferred from pointer aliasing. Views may alias the
 * same backing storage (interleaved stereo is two views into one buffer with
 * offsets 0 and 1 and stride 2).
 *
 * Sample-count vocabulary: "raw" counts index the backing storage; "logical"
 * counts are per-channel samples after applying offset and stride. A view
 * with raw sample_count N, first_sample F < N, and stride S yields
 * ceil((N - F) / S) logical samples.
 *
 * Block validity is caller-provided storage, sized by the profile's block
 * count with no fixed maximum. On CYRINX_STATUS_ERR_BUFFER_TOO_SMALL the
 * result's capacity fields (payload_bytes_required, block_validity_required,
 * blocks_total, logical_* fields) are written so the caller can resize; the
 * payload and validity buffers themselves are untouched. To ask only for the
 * sizes, pass zero capacities; the buffer pointers must still not be NULL.
 * Every other rejection writes no output at all. CYRINX_STATUS_ERR_DECODE is
 * not a rejection; see below.
 *
 * Decode outcome classes: a capture that demodulates returns
 * CYRINX_STATUS_OK with the ordered validity mask recording exactly which
 * blocks were CRC-valid — zero valid blocks (an unsyncable or silent
 * capture) is still an ordered OK result, which is the
 * partial-block-recovery contract. CYRINX_STATUS_ERR_DECODE is reserved for
 * the demodulator failing to produce a result at all, for example for want of
 * memory (selection_reason is then CYRINX_BULK_AUTO_REASON_RESOURCE_FAILURE).
 * The result carries the retained evidence (selection, input evidence) with
 * produced bytes zero. The validity buffer may have been cleared; use neither
 * it nor the payload buffer.
 *
 * The v1 result reports no timing fields: propagation delay and symbol
 * timing are not measured by this decode path, and placeholders must not be
 * represented as measurements.
 */
#ifndef CYRINX_BATCH_H
#define CYRINX_BATCH_H

#include "cyrinx_base.h"
#include "cyrinx_profiles.h"

#ifdef __cplusplus
extern "C" {
#endif

#define CYRINX_BATCH_ROLE_PRIMARY 0u
#define CYRINX_BATCH_ROLE_SECONDARY 1u

typedef struct cyrinx_batch_channel_view {
    const float *samples; /* base pointer of the backing storage */
    /* Eight-byte aligned so the pointer above occupies eight bytes on 32-bit ABIs too. */
    CYRINX_ALIGN8 uint64_t sample_count; /* raw samples readable from `samples` */
    uint64_t first_sample;               /* raw offset of this channel's first sample */
    uint32_t stride;                     /* >= 1 raw samples between logical samples */
    uint32_t role;                       /* CYRINX_BATCH_ROLE_* */
} cyrinx_batch_channel_view_t;

#define CYRINX_BATCH_INPUT_ABI_VERSION 1u
#define CYRINX_BATCH_INPUT_V1_SIZE 80u

typedef struct cyrinx_batch_input {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t channel_count; /* 1 (primary) or 2 (primary + secondary) */
    uint32_t reserved0;     /* must be zero */
    cyrinx_batch_channel_view_t channels[2];
} cyrinx_batch_input_t;

#define CYRINX_BATCH_RESULT_ABI_VERSION 1u
#define CYRINX_BATCH_RESULT_V1_SIZE 136u

typedef struct cyrinx_batch_result {
    uint32_t struct_size;
    uint32_t abi_version;

    uint32_t profile_id;
    uint32_t selected_receiver;       /* CYRINX_BULK_DIVERSITY_* */
    uint32_t selection_reason;        /* CYRINX_BULK_AUTO_REASON_* */
    uint32_t blocks_total;            /* profile block count */
    uint32_t blocks_ok;               /* decode: CRC-valid blocks; encode: blocks_total;
                                       * 0 when the sizes only were reported */
    uint32_t block_validity_required; /* caller capacity needed, in bytes */

    uint64_t payload_bytes_required;  /* decode: caller payload capacity needed */
    uint64_t logical_frame_samples;   /* logical samples one frame occupies;
                                       * also encode's required out_samples
                                       * capacity */
    uint64_t logical_samples_decoded; /* decode: per-channel logical samples
                                       * handed to the demodulator (the
                                       * aligned minimum across channels) */
    uint64_t payload_bytes_produced;  /* decode only; 0 for encode */
    uint64_t samples_produced;        /* encode only; 0 for decode */

    uint32_t clipping_evidence;  /* |sample| >= 0.999 among decoded samples */
    uint32_t nonfinite_evidence; /* NaN/Inf among decoded samples */

    double evm_rms;
    double primary_holdout_pilot_rms;
    double mrc_holdout_pilot_rms;

    uint8_t profile_identity_sha256[32];
} cyrinx_batch_result_t;

/* Decode one frame from a capture: the one at the strongest chirp on the
 * primary channel, or at a clear earlier arrival of it just before. It does not
 * look for further frames, or try another chirp when that one fails. The
 * profile must pass cyrinx_profile_validate (a stale identity digest is
 * rejected). Every channel must hold at least one frame of logical samples
 * (logical_frame_samples); a shorter capture is
 * CYRINX_STATUS_ERR_INVALID_ARGUMENT. `out_result` may be NULL;
 * the capacity fields and evidence are then not reported.
 *
 * `block_validity` is required caller storage: on success entry [i] is exactly
 * 0 or 1 for block i in payload order, for all blocks_total entries. The whole
 * frame payload is written either way. The bytes of a block whose entry is 0
 * failed their checksum: they are not data, so read the mask before the
 * payload.
 *
 * Error precedence: the NULL arguments, then profile validation, then the input
 * (its sample pointers included) and result structures and the capture's
 * length, then capacity
 * (CYRINX_STATUS_ERR_BUFFER_TOO_SMALL, capacity fields written to
 * out_result), then decode (CYRINX_STATUS_ERR_DECODE, evidence written).
 * CYRINX_STATUS_ERR_INTERNAL, with nothing written, means that copying the
 * input ran out of memory. */
CYRINX_API cyrinx_abi_status_t cyrinx_batch_decode(const cyrinx_profile_t *profile,
                                                   const cyrinx_batch_input_t *input, uint8_t *out_payload,
                                                   size_t out_payload_cap, uint8_t *block_validity,
                                                   size_t block_validity_cap,
                                                   cyrinx_batch_result_t *out_result);

/* Encode one frame. A payload shorter than the profile's frame payload is
 * zero-padded to the frame boundary (documented contract, mirrored by the
 * decode side returning the padded frame payload). The frame does not record
 * the original length; put it in the payload if the receiver needs it. A
 * payload longer than the frame payload is
 * CYRINX_STATUS_ERR_INVALID_ARGUMENT, and `payload` must not be NULL even when
 * payload_len is 0. Writes the frame's samples to out_samples and, when
 * out_result is non-NULL, the produced counts. When out_cap is too small,
 * returns CYRINX_STATUS_ERR_BUFFER_TOO_SMALL with the needed number of samples
 * in logical_frame_samples of a non-NULL out_result.
 *
 * Caution: a v1 profile has no scrambler. In digital loopback on every v1
 * profile, an all-zero frame and a 128-byte payload padded this way decoded
 * no CRC-valid blocks, including the block holding the payload. Longer
 * payloads can survive the padding; the boundary is uncharacterized. Callers
 * that need a short payload recovered should use a scrambled profile through
 * cyrinx_batch_encode_v2, or fill the frame with varied bytes themselves. See
 * docs/NEGATIVE_FINDINGS.md entry 26. */
CYRINX_API cyrinx_abi_status_t cyrinx_batch_encode(const cyrinx_profile_t *profile, const uint8_t *payload,
                                                   size_t payload_len, float *out_samples, size_t out_cap,
                                                   cyrinx_batch_result_t *out_result);

/* As cyrinx_batch_decode and cyrinx_batch_encode, for a v2 profile, which may
 * be scrambled and may name another receiver. The profile must pass
 * cyrinx_profile_v2_validate. Decode uses the profile's receiver
 * (cyrinx_receiver_t); a profile with CYRINX_RECEIVER_RELEASED_V1 decodes
 * exactly as before receivers existed. Encode does not depend on it. Error
 * precedence, the capacity query, the input and result structures and every
 * count are the same as for the v1 entry points; an unscrambled v2 profile
 * produces and decodes the same waveform as its v1 form. The result's
 * identity digest is the v2 profile's, so it tells a scrambled profile from
 * its unscrambled twin.
 *
 * A decoder is told its profile by the caller. Decoding a capture with the
 * twin of the profile that made it demodulates normally and returns
 * CYRINX_STATUS_OK with no CRC-valid blocks. */
CYRINX_API cyrinx_abi_status_t cyrinx_batch_decode_v2(const cyrinx_profile_v2_t *profile,
                                                      const cyrinx_batch_input_t *input, uint8_t *out_payload,
                                                      size_t out_payload_cap, uint8_t *block_validity,
                                                      size_t block_validity_cap,
                                                      cyrinx_batch_result_t *out_result);

CYRINX_API cyrinx_abi_status_t cyrinx_batch_encode_v2(const cyrinx_profile_v2_t *profile,
                                                      const uint8_t *payload, size_t payload_len,
                                                      float *out_samples, size_t out_cap,
                                                      cyrinx_batch_result_t *out_result);

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_BATCH_H */
