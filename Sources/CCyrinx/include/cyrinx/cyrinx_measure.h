/* Cyrinx canonical link measurements (C3-20a). Experimental.
 *
 * Measurements a device makes of its own acoustic route and of a link, from
 * PCM the caller supplies. Nothing here plays or records audio, decodes a
 * payload, or reads expected bytes: every input is a recording plus, for the
 * active measurements, the known sounding waveform. docs/MEASUREMENTS.md
 * describes each field and which outputs are measurements and which are
 * policy.
 *
 * Conventions shared by every entry point:
 *
 * - Sample rate. Every recording is 48 kHz (CYRINX_MEASURE_SAMPLE_RATE).
 * - Channels. A recording channel is a strided view (cyrinx_measure_channel_t)
 *   with the same arithmetic as the batch decoder's channel view: raw
 *   sample_count N, first_sample F < N and stride S >= 1 give
 *   (N - F - 1) / S + 1 logical samples.
 * - Versioned structures. Inputs and results begin with struct_size and
 *   abi_version and follow cyrinx_base.h's acceptance contract. Reserved
 *   fields must be zero.
 * - Errors write nothing. An entry point that returns anything other than
 *   CYRINX_STATUS_OK leaves every output untouched. Misuse (a NULL pointer, a
 *   wrong version, a limit exceeded) returns
 *   CYRINX_STATUS_ERR_INVALID_ARGUMENT; an allocation failure returns
 *   CYRINX_STATUS_ERR_INTERNAL.
 * - A recording that cannot support a number is not an error. The call returns
 *   CYRINX_STATUS_OK and the affected result carries a validity state other
 *   than CYRINX_MEASURE_VALID; its numeric fields are then zero and must not
 *   be read. Evidence counts (non-finite and clipped samples) are filled in
 *   whatever the validity.
 * - Memory. Entry points that need working memory take an optional allocator.
 *   NULL means the C library's malloc and free; an allocator with either
 *   callback NULL is misuse. Nothing else allocates. An allocator must return
 *   memory aligned for double (16 bytes is enough). Calls may run
 *   concurrently only if the allocator is thread-safe.
 *
 * Reference implementation: scratch/hw20k/freqresp.py (Welch spectra); parity
 * is checked by scratch/garage/test_measure_parity.py.
 */
#ifndef CYRINX_MEASURE_H
#define CYRINX_MEASURE_H

#include "cyrinx_base.h"

#ifdef __cplusplus
extern "C" {
#endif

/* ---------------- Limits ---------------- */

#define CYRINX_MEASURE_SAMPLE_RATE 48000u
#define CYRINX_MEASURE_MAX_CHANNELS 2u
#define CYRINX_MEASURE_MAX_BANDS 16u
/* Longest recording any entry point accepts, in logical samples: 30 s. The
 * sweep deconvolution works on one FFT of the next power of two at or above
 * the recording plus the sweep, at most 2^21 points here, and needs about 48
 * bytes per point (about 100 MB at the limit). */
#define CYRINX_MEASURE_MAX_CAPTURE_SAMPLES 1440000u
/* Welch segment length bounds for the passive spectrum (powers of two). */
#define CYRINX_MEASURE_MIN_WELCH_NFFT 256u
#define CYRINX_MEASURE_MAX_WELCH_NFFT 65536u
/* Largest lag searched when testing whether two channels carry one microphone. */
#define CYRINX_MEASURE_MAX_DUPLICATE_LAG 256u
/* Two channels are copies of one microphone when, after the best scale, the
 * part of one that the other does not explain is at most this fraction of its
 * energy (-40 dB). Two microphones of one phone measured 0.4 to 0.6
 * correlation (docs/spikes/rank-5-pixel-mac-20260718.md), a residual near
 * 0.6; the Moto G's two channels on 2026-11-30 differed in 17 of 324000
 * samples by one 16-bit step, a residual near 1e-10. */
#define CYRINX_MEASURE_DUPLICATE_MAX_RESIDUAL 1e-4

/* ---------------- Validity ---------------- */

/* Why a result has no number. Stored as uint32_t. */
#define CYRINX_MEASURE_VALID 0u
#define CYRINX_MEASURE_INVALID_NONFINITE 1u     /* the recording holds NaN or infinity */
#define CYRINX_MEASURE_INVALID_TOO_SHORT 2u     /* too few samples for this measurement */
#define CYRINX_MEASURE_INVALID_SILENT 3u        /* every sample is exactly zero */
#define CYRINX_MEASURE_INVALID_CLIPPED 4u       /* samples at or beyond the clip threshold */
#define CYRINX_MEASURE_NOISE_LIMITED 5u         /* the signal does not stand clear of the noise */
#define CYRINX_MEASURE_WINDOW_LIMITED 6u        /* the decay is not reached in the window analysed */
#define CYRINX_MEASURE_UNRESOLVED_AT_HORIZON 7u /* not reached by the declared horizon */
#define CYRINX_MEASURE_UNSUPPORTED_FIT 8u       /* no diffuse decay to regress */
#define CYRINX_MEASURE_NOT_APPLICABLE 9u        /* the input needed for it was not supplied */
#define CYRINX_MEASURE_INVALID_NO_VARIATION 10u /* constant over the samples compared */

/* ---------------- Shared types ---------------- */

typedef struct cyrinx_measure_allocator {
    void *(*allocate)(void *user, size_t bytes);
    void (*release)(void *user, void *pointer);
    void *user;
} cyrinx_measure_allocator_t;

typedef struct cyrinx_measure_channel {
    const float *samples; /* base pointer of the backing storage */
    /* Eight-byte aligned so the pointer above occupies eight bytes on 32-bit ABIs too. */
    CYRINX_ALIGN8 uint64_t sample_count; /* raw samples readable from `samples` */
    uint64_t first_sample;               /* raw offset of the first logical sample */
    uint32_t stride;                     /* >= 1 */
    uint32_t reserved0;                  /* must be zero */
} cyrinx_measure_channel_t;

/* A frequency band, lo_hz <= f <= hi_hz, with 0 <= lo_hz < hi_hz <= 24000. */
typedef struct cyrinx_measure_band {
    double lo_hz;
    double hi_hz;
} cyrinx_measure_band_t;

/* ---------------- Passive: room tone ---------------- */

/* How two channels relate. Stored as uint32_t. */
#define CYRINX_MEASURE_CHANNELS_DISTINCT 0u
#define CYRINX_MEASURE_CHANNELS_DUPLICATE 1u         /* one microphone, same timing */
#define CYRINX_MEASURE_CHANNELS_DELAYED_DUPLICATE 2u /* one microphone, shifted */
#define CYRINX_MEASURE_CHANNELS_UNDETERMINED 3u      /* one channel cannot be measured */

#define CYRINX_MEASURE_PASSIVE_INPUT_ABI_VERSION 1u
#define CYRINX_MEASURE_PASSIVE_INPUT_V1_SIZE 352u

typedef struct cyrinx_measure_passive_input {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t channel_count;     /* 1 or 2 */
    uint32_t welch_nfft;        /* Welch segment, a power of two within the limits */
    uint32_t band_count;        /* 1..CYRINX_MEASURE_MAX_BANDS; each must hold a Welch bin centre */
    uint32_t max_duplicate_lag; /* 0..CYRINX_MEASURE_MAX_DUPLICATE_LAG */
    double clip_threshold;      /* finite, > 0: |sample| >= this counts as clipped */
    cyrinx_measure_band_t bands[CYRINX_MEASURE_MAX_BANDS];
    cyrinx_measure_channel_t channels[CYRINX_MEASURE_MAX_CHANNELS];
} cyrinx_measure_passive_input_t;

typedef struct cyrinx_measure_passive_channel {
    uint32_t validity; /* VALID, INVALID_NONFINITE, _TOO_SHORT, _SILENT, _CLIPPED */
    uint32_t reserved0;
    uint64_t sample_count;        /* logical samples examined */
    uint64_t nonfinite_count;     /* evidence: NaN or infinite samples */
    uint64_t clipped_count;       /* evidence: finite samples with |x| >= clip_threshold */
    uint64_t longest_clipped_run; /* evidence: longest run of consecutive clipped samples */
    uint64_t welch_segments;      /* segments averaged into the spectrum */
    double mean;                  /* DC offset */
    double rms;                   /* sqrt(mean(x^2)), DC included */
    double rms_dbfs;              /* 20 log10(rms): 0 dB is a full-scale constant */
    double peak_abs;              /* max |x| */
    /* Power in each band, in sample units squared: the part of the variance
     * (DC removed) that falls in the band, from a Hann-windowed Welch spectrum
     * with 50% overlap. A full-scale sine inside one band reads 0.5. */
    double band_power[CYRINX_MEASURE_MAX_BANDS];
    double band_power_db[CYRINX_MEASURE_MAX_BANDS]; /* 10 log10(band_power); -400 for zero */
} cyrinx_measure_passive_channel_t;

typedef struct cyrinx_measure_channel_pair {
    uint32_t duplication; /* CYRINX_MEASURE_CHANNELS_* */
    /* VALID; NOT_APPLICABLE for one channel; INVALID_NONFINITE or INVALID_SILENT
     * when either channel's compared samples are (non-finite first);
     * INVALID_TOO_SHORT when fewer than welch_nfft samples are common;
     * INVALID_NO_VARIATION when either is constant over them. Clipping does
     * not stop the comparison. */
    uint32_t validity;
    int32_t best_lag; /* lag of best |correlation|: channel 1 sample i+lag pairs with channel 0 sample i */
    uint32_t reserved0;
    uint64_t differing_samples;  /* raw samples that differ at lag 0 (zero when NONFINITE) */
    double zero_lag_correlation; /* Pearson correlation at lag 0 */
    double best_correlation;     /* signed correlation at best_lag, each lag centred on its own overlap */
    double residual_fraction;    /* 1 - best_correlation^2 */
    double max_abs_difference;   /* max |ch0 - ch1| at lag 0 */
    double covariance[3];        /* c00, c01, c11 at lag 0, centred on the compared samples' means */
} cyrinx_measure_channel_pair_t;

#define CYRINX_MEASURE_PASSIVE_RESULT_ABI_VERSION 1u
#define CYRINX_MEASURE_PASSIVE_RESULT_V1_SIZE 768u

typedef struct cyrinx_measure_passive_result {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t channel_count;
    uint32_t band_count;
    cyrinx_measure_passive_channel_t channels[CYRINX_MEASURE_MAX_CHANNELS];
    cyrinx_measure_channel_pair_t pair;
} cyrinx_measure_passive_result_t;

/* Room-tone level, noise spectrum per band, clipping and non-finite evidence
 * for each channel, and for two channels whether they carry one microphone.
 * Channels may differ in length; the pair is compared over the common first
 * samples (as many as the shorter holds), with means taken over those. A band
 * holding no Welch bin centre at welch_nfft is misuse, not a zero. */
CYRINX_API cyrinx_abi_status_t cyrinx_measure_passive(const cyrinx_measure_passive_input_t *input,
                                                      const cyrinx_measure_allocator_t *allocator,
                                                      cyrinx_measure_passive_result_t *out_result);

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_MEASURE_H */
