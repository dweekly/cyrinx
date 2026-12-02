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
 * Reference implementations: scratch/hw20k/freqresp.py (the sweep, the
 * deconvolution, Welch spectra) and scratch/garage/acquire.py (the observation
 * horizon); parity is checked by scratch/garage/test_measure_parity.py.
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
 * the recording plus the sweep, at most 2^21 points here; at the limit it held
 * 148,042,376 bytes of working memory at once on a 64-bit build (measured with
 * a counting allocator in review), beside the caller's PCM and output. */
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
/* Impulse-response window limits, in samples after and before the main tap. */
#define CYRINX_MEASURE_MAX_HORIZON_SAMPLES 96000u
#define CYRINX_MEASURE_MAX_PRE_TAP_SAMPLES 4800u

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
/* Relative bound on FFT-convolution roundoff: well above double rounding over
 * a 2^20-point transform (about 20 * 2.2e-16), far below any recorded noise. */
#define CYRINX_MEASURE_FFT_ROUNDOFF 1e-12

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

/* ---------------- Active: the sounding sweep ---------------- */

/* The canonical sounding waveform, version 1: Farina's exponential sine sweep
 * as scratch/hw20k/freqresp.py make_ess defines it. 60 Hz to 23.5 kHz over
 * 6.0 s at 48 kHz, with 20 ms raised-cosine fades at each end. */
#define CYRINX_MEASURE_ESS_V1_START_HZ 60.0
#define CYRINX_MEASURE_ESS_V1_END_HZ 23500.0
#define CYRINX_MEASURE_ESS_V1_SAMPLES 288000u
#define CYRINX_MEASURE_ESS_V1_FADE_SAMPLES 960u

/* Write the version-1 sweep at `amplitude` (finite, 0 < amplitude <= 1) to
 * `out` (CYRINX_MEASURE_ESS_V1_SAMPLES samples). */
CYRINX_API cyrinx_abi_status_t cyrinx_measure_ess_v1_render(double amplitude, float *out, size_t out_cap);

/* A sweep and its inverse filter, made once and reused for every recording of
 * that sweep. The inverse filter is scaled so that the sweep deconvolved by it
 * peaks at 1: a recording through a path of unit gain yields an impulse
 * response whose main tap is 1, whatever the amplitude. Not thread-safe to
 * destroy while in use; otherwise read-only after creation and safe to share. */
typedef struct cyrinx_measure_sounder cyrinx_measure_sounder_t;

CYRINX_API cyrinx_abi_status_t cyrinx_measure_sounder_create(double amplitude,
                                                             const cyrinx_measure_allocator_t *allocator,
                                                             cyrinx_measure_sounder_t **out_sounder);
CYRINX_API void cyrinx_measure_sounder_destroy(cyrinx_measure_sounder_t *sounder);

/* Whether a recording covered the requested horizon after the main tap. */
#define CYRINX_MEASURE_SUPPORT_OK 0u
#define CYRINX_MEASURE_SUPPORT_RECORDING_ENDED_EARLY 1u

#define CYRINX_MEASURE_IR_INPUT_ABI_VERSION 1u
#define CYRINX_MEASURE_IR_INPUT_V1_SIZE 88u

typedef struct cyrinx_measure_ir_input {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t horizon_samples;         /* 1..CYRINX_MEASURE_MAX_HORIZON_SAMPLES after the main tap */
    uint32_t pre_tap_samples;         /* 0..CYRINX_MEASURE_MAX_PRE_TAP_SAMPLES before it */
    double clip_threshold;            /* finite, > 0 */
    cyrinx_measure_channel_t capture; /* a recording of the sounder's sweep */
    /* Room tone at the same gain, longer than the sweep. Optional: a NULL
     * `samples` with every other field zero means none, and the noise fields
     * of the result are then NOT_APPLICABLE. */
    cyrinx_measure_channel_t room_tone;
} cyrinx_measure_ir_input_t;

#define CYRINX_MEASURE_IR_RESULT_ABI_VERSION 1u
#define CYRINX_MEASURE_IR_RESULT_V1_SIZE 120u

typedef struct cyrinx_measure_ir_result {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t validity;       /* VALID, INVALID_NONFINITE, _TOO_SHORT, _SILENT, _NO_VARIATION, _CLIPPED */
    uint32_t support;        /* CYRINX_MEASURE_SUPPORT_*; meaningful when validity is VALID */
    uint32_t noise_validity; /* VALID, NOT_APPLICABLE, INVALID_NONFINITE, _TOO_SHORT, _SILENT,
                              * _NO_VARIATION, _CLIPPED */
    uint32_t reserved0;
    uint64_t capture_samples;    /* logical samples in the capture */
    uint64_t capture_nonfinite;  /* evidence */
    uint64_t capture_clipped;    /* evidence */
    uint64_t peak_index;         /* main tap's index in the full deconvolution */
    uint64_t ir_length;          /* samples written to the impulse response */
    uint64_t peak_offset;        /* main tap's index within the impulse response */
    uint64_t room_tone_samples;  /* logical samples in the room tone, 0 when none */
    uint64_t noise_samples_used; /* deconvolved room-tone samples averaged */
    double horizon_ms;           /* observed span after the main tap */
    double peak_value;           /* impulse response at the main tap (signed) */
    double noise_power;          /* room tone after identical deconvolution, mean power per sample */
    double peak_to_noise_db;     /* 10 log10(peak_value^2 / noise_power); needs a VALID noise */
} cyrinx_measure_ir_result_t;

/* Recover the impulse response from a recording of the sounder's sweep, as
 * scratch/garage/acquire.py deconvolve does: remove the mean, convolve with
 * the inverse filter, take the largest |value| as the main tap, and keep
 * pre_tap_samples before it and up to horizon_samples after it, but never past
 * the last fully overlapped sample (the recording's end). With a room tone,
 * also its power after identical processing (DC removed, convolved with the
 * inverse filter, fully overlapped interior only), which is the noise floor
 * the delay-spread readout needs.
 *
 * A capture shorter than the sweep is INVALID_TOO_SHORT, and so is one whose
 * main tap falls past its last sample (the sweep was cut off) or before the
 * sweep's length into it (the recording began after the sweep did); a constant
 * capture or room tone is INVALID_NO_VARIATION, and so is a room tone whose
 * processed interior power per sample is at most CYRINX_MEASURE_FFT_ROUNDOFF^2
 * times the product of the tone's and the inverse filter's energies, which FFT
 * roundoff alone can produce from an exactly zero interior; a room tone no longer
 * than the sweep has no fully overlapped interior and its noise is
 * INVALID_TOO_SHORT. A clipped capture or room tone is INVALID_CLIPPED: a
 * clipped sweep spreads distortion products that the deconvolution reads as
 * echo.
 *
 * `ir_out` is optional. When non-NULL its capacity must be at least
 * pre_tap_samples + horizon_samples, and on a VALID result ir_length samples
 * are written, the main tap at peak_offset. */
CYRINX_API cyrinx_abi_status_t cyrinx_measure_impulse_response(const cyrinx_measure_sounder_t *sounder,
                                                               const cyrinx_measure_ir_input_t *input,
                                                               double *ir_out, size_t ir_cap,
                                                               cyrinx_measure_ir_result_t *out_result);

/* As cyrinx_measure_impulse_response, with the capture and the room tone both
 * limited to `band` (lo_hz <= f <= hi_hz, as for the passive bands) by a
 * zero-phase mask applied in the deconvolution's frequency domain, and the
 * main tap found anew within the band. scratch/garage/band_spread.py masks the
 * raw recordings at their own length instead; on three retained links (Mac
 * self path, Mac to Pixel, Pixel to Mac) the two agree in every band of
 * band_spread.py to within 0.07 ms of delay spread, 0.06 dB of signal-to-echo
 * ratio and 0.004 dB of peak-to-noise (docs/MEASUREMENTS.md). Its peak-to-noise
 * figure is the band's signal-to-noise ratio. A band too narrow to hold any
 * bin of the deconvolution leaves nothing, which is INVALID_SILENT. */
CYRINX_API cyrinx_abi_status_t cyrinx_measure_impulse_response_band(const cyrinx_measure_sounder_t *sounder,
                                                                    const cyrinx_measure_ir_input_t *input,
                                                                    const cyrinx_measure_band_t *band,
                                                                    double *ir_out, size_t ir_cap,
                                                                    cyrinx_measure_ir_result_t *out_result);

/* ---------------- Active: delay spread and guard energy ---------------- */

/* The delay-spread readout of scratch/garage/delay_spread.py, version 1: the
 * times at which the remaining backward-integrated (Schroeder) energy of an
 * impulse response, measured from its main tap, falls below -10, -15 and
 * -20 dB, with Lundeby truncation at the noise floor when the noise is not
 * negligible, and an explicit state wherever the recording cannot support a
 * figure. Its constants, with the reasons for each, are in that file. */
#define CYRINX_MEASURE_DECAY_THRESHOLDS 3u /* -10, -15, -20 dB, in that order */
#define CYRINX_MEASURE_DECAY_NOISE_MARGIN_DB 10.0
#define CYRINX_MEASURE_DECAY_NEGLIGIBLE_NOISE_FRACTION 1e-3
#define CYRINX_MEASURE_DECAY_SMOOTHING_SAMPLES 240u /* 5 ms */
#define CYRINX_MEASURE_DECAY_MIN_REGRESSION_BLOCKS 8u
#define CYRINX_MEASURE_DECAY_THRESHOLD_SENSITIVITY_DB 1.0
#define CYRINX_MEASURE_DECAY_MIN_SLOPE_DB_PER_MS 0.01

typedef struct cyrinx_measure_decay_reading {
    uint32_t validity;  /* VALID, WINDOW_LIMITED, UNRESOLVED_AT_HORIZON, or the readout's state */
    uint32_t truncated; /* 1 when the tail was cut at the noise floor first */
    double threshold_db;
    double ms;      /* crossing time after the main tap */
    double ms_low;  /* the range of crossings under perturbations the measurement */
    double ms_high; /* cannot resolve; not a statistical confidence interval */
} cyrinx_measure_decay_reading_t;

#define CYRINX_MEASURE_DECAY_RESULT_ABI_VERSION 1u
#define CYRINX_MEASURE_DECAY_RESULT_V1_SIZE 208u

typedef struct cyrinx_measure_decay_result {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t validity;  /* VALID when at least one threshold has a figure */
    uint32_t support;   /* CYRINX_MEASURE_SUPPORT_* as given */
    uint32_t truncated; /* 1 when Lundeby truncation was applied */
    uint32_t reserved0;
    uint64_t tail_samples;
    double horizon_ms;
    double noise_power;
    double noise_fraction;      /* integrated noise over the window's energy */
    double truncation_ms;       /* where the tail was cut; 0 when not truncated */
    double fit_slope_db_per_ms; /* the decay regression; 0 when none was made */
    double fit_start_ms;
    double fit_end_ms;
    cyrinx_measure_decay_reading_t readings[CYRINX_MEASURE_DECAY_THRESHOLDS];
} cyrinx_measure_decay_result_t;

/* Delay spread of `tail`, an impulse response from its main tap onward (the
 * main tap is tail[0]), against `noise_power`, the room tone's power after the
 * same processing (0 for a generated response with no noise). `support` and
 * `horizon_ms` describe the window as cyrinx_measure_impulse_response
 * reported it: a crossing that would fall past the window is
 * UNRESOLVED_AT_HORIZON when the recording covered the horizon and
 * WINDOW_LIMITED when it did not or the tail was truncated; a crossing on the
 * window's last sample counts as past it. `allocator` as for the other entry
 * points. */
CYRINX_API cyrinx_abi_status_t cyrinx_measure_delay_spread(const double *tail, size_t tail_samples,
                                                           double noise_power, uint32_t support,
                                                           double horizon_ms,
                                                           const cyrinx_measure_allocator_t *allocator,
                                                           cyrinx_measure_decay_result_t *out_result);

/* The guards the sounding reports by default, in samples at 48 kHz: 5, 16,
 * 42.7, 85.3 and 170.7 ms. 768 is the registered profiles' cyclic prefix. */
#define CYRINX_MEASURE_MAX_GUARDS 8u
#define CYRINX_MEASURE_DEFAULT_GUARD_COUNT 5u
#define CYRINX_MEASURE_DEFAULT_GUARDS {240u, 768u, 2048u, 4096u, 8192u}
/* Energy above the noise counts only beyond this fraction of the energies
 * involved, the margin for summation error: a response at its noise floor is
 * NOISE_LIMITED rather than read as having no late energy. Each margin is
 * taken against the energy it guards (whole window, late part, inside and
 * outside the best window), and the samples are scaled by an exact power of
 * two before squaring, so the results do not depend on the recording's gain.
 * A sample more than 2^-510 under the peak in amplitude (about 3,070 dB in
 * energy) is outside the measurable range: a late share made only of such
 * samples is NOISE_LIMITED, not a valid zero. */
#define CYRINX_MEASURE_ENERGY_ROUNDOFF 1e-9

typedef struct cyrinx_measure_guard_energy {
    uint32_t guard_samples;
    uint32_t validity;     /* of late_fraction: VALID, WINDOW_LIMITED, NOISE_LIMITED */
    uint32_t ser_validity; /* of signal_to_echo_db: VALID, WINDOW_LIMITED, NOISE_LIMITED */
    uint32_t reserved0;
    /* Energy arriving guard_samples or more after the main tap, as a fraction
     * of the window's energy, with the room tone's expected energy removed from
     * both. 0 means none above the noise. */
    double late_fraction;
    double late_fraction_raw; /* the same without the noise removed */
    /* Energy in the best guard-long window over the energy outside it, both
     * noise-corrected, in dB (band_spread.guard_ratio_db): the signal-to-echo
     * ratio an OFDM symbol with this guard would see if everything outside the
     * guard interfered. An estimate from the response, not a decode. */
    double signal_to_echo_db;
} cyrinx_measure_guard_energy_t;

/* Late energy and signal-to-echo ratio of `tail` (as for
 * cyrinx_measure_delay_spread) for each of `guard_count` guards (1 to
 * CYRINX_MEASURE_MAX_GUARDS, each >= 1 sample), written to out[0 ..
 * guard_count - 1]. A non-finite tail, or one whose energy overflows, is
 * misuse. */
CYRINX_API cyrinx_abi_status_t cyrinx_measure_guard_energy(const double *tail, size_t tail_samples,
                                                           double noise_power, const uint32_t *guards,
                                                           uint32_t guard_count,
                                                           cyrinx_measure_guard_energy_t *out);

/* ---------------- Policy: guard recommendation ---------------- */

/* A policy decision, not a measurement: which guard to use, given the late
 * energy measured for each candidate. Versioned separately from the
 * measurements so a change of rule is visible as a new version.
 *
 * Version 1: consider the candidates in ascending guard length, skip any whose
 * late_fraction is not VALID, and recommend the first whose late_fraction is at
 * or below max_late_fraction. A recording that did not cover its horizon
 * (support other than OK) gives INSUFFICIENT_EVIDENCE, because energy past the
 * window was not observed; so does a set with no valid candidate. Valid
 * candidates that all exceed the threshold give NONE_MEETS_THRESHOLD, with the
 * smallest late fraction seen. The threshold is the caller's: nothing here
 * chooses it. Each call judges one microphone. For a receiver that uses
 * several, the guard must pass on every one: take the smallest candidate whose
 * late fraction is VALID and at or below the threshold on all of them, and if
 * there is none there is no joint recommendation. Taking the longest of the
 * per-microphone recommendations is not the same: on a retained 2026-11-10
 * recording one Pixel microphone recommended 8192 samples at 1% while the
 * other had 1.19% late at 8192. */
#define CYRINX_MEASURE_GUARD_POLICY_V1 1u

#define CYRINX_MEASURE_GUARD_RECOMMENDED 0u
#define CYRINX_MEASURE_GUARD_NONE_MEETS_THRESHOLD 1u
#define CYRINX_MEASURE_GUARD_INSUFFICIENT_EVIDENCE 2u

#define CYRINX_MEASURE_GUARD_POLICY_INPUT_ABI_VERSION 1u
#define CYRINX_MEASURE_GUARD_POLICY_INPUT_V1_SIZE 352u

typedef struct cyrinx_measure_guard_policy_input {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t policy_version;  /* CYRINX_MEASURE_GUARD_POLICY_V1 */
    uint32_t guard_count;     /* 1..CYRINX_MEASURE_MAX_GUARDS */
    uint32_t support;         /* the impulse response's CYRINX_MEASURE_SUPPORT_* */
    uint32_t reserved0;       /* must be zero */
    double max_late_fraction; /* finite, 0 <= x < 1 */
    cyrinx_measure_guard_energy_t guards[CYRINX_MEASURE_MAX_GUARDS];
} cyrinx_measure_guard_policy_input_t;

#define CYRINX_MEASURE_GUARD_POLICY_RESULT_ABI_VERSION 1u
#define CYRINX_MEASURE_GUARD_POLICY_RESULT_V1_SIZE 48u

typedef struct cyrinx_measure_guard_policy_result {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t policy_version;
    uint32_t decision;           /* CYRINX_MEASURE_GUARD_* */
    uint32_t guard_samples;      /* the recommendation; 0 unless RECOMMENDED */
    uint32_t candidates_valid;   /* candidates with a VALID late fraction */
    uint32_t candidates_skipped; /* candidates without one */
    uint32_t reserved0;
    double late_fraction;     /* of the recommended guard, or the smallest seen */
    double max_late_fraction; /* the threshold applied */
} cyrinx_measure_guard_policy_result_t;

CYRINX_API cyrinx_abi_status_t cyrinx_measure_guard_policy(const cyrinx_measure_guard_policy_input_t *input,
                                                           cyrinx_measure_guard_policy_result_t *out_result);

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_MEASURE_H */
