/* Cyrinx canonical link measurements (C3-20a): the sounding sweep, its inverse
 * filter and the impulse response recovered from a recording of it. A port of
 * scratch/hw20k/freqresp.py make_ess and scratch/garage/acquire.py deconvolve;
 * see cyrinx/cyrinx_measure.h. */
#include "cyrinx_measure_internal.h"

#include <math.h>
#include <string.h>

#define CYRINX_MEASURE_PI 3.14159265358979323846264338327950288

_Static_assert(sizeof(cyrinx_measure_ir_input_t) == CYRINX_MEASURE_IR_INPUT_V1_SIZE, "ir input v1 size");
_Static_assert(offsetof(cyrinx_measure_ir_input_t, capture) == 24, "ir input v1 layout");
_Static_assert(offsetof(cyrinx_measure_ir_input_t, room_tone) == 56, "ir input v1 layout");
_Static_assert(sizeof(cyrinx_measure_ir_result_t) == CYRINX_MEASURE_IR_RESULT_V1_SIZE, "ir result v1 size");
_Static_assert(offsetof(cyrinx_measure_ir_result_t, capture_samples) == 24, "ir result v1 layout");
_Static_assert(offsetof(cyrinx_measure_ir_result_t, horizon_ms) == 88, "ir result v1 layout");

/* ---------------- The sounding sweep ---------------- */

/* freqresp.make_ess with f0, f1 and duration fixed to version 1. */
static void ess_v1(double amplitude, float *out) {
    const uint32_t n = CYRINX_MEASURE_ESS_V1_SAMPLES, r = CYRINX_MEASURE_ESS_V1_FADE_SAMPLES;
    const double dur = (double)n / CYRINX_MEASURE_SAMPLE_RATE;
    const double w0 = 2.0 * CYRINX_MEASURE_PI * CYRINX_MEASURE_ESS_V1_START_HZ;
    const double w1 = 2.0 * CYRINX_MEASURE_PI * CYRINX_MEASURE_ESS_V1_END_HZ;
    const double k = dur * w0 / log(w1 / w0);
    const double l = log(w1 / w0) / dur;
    for (uint32_t i = 0; i < n; ++i) {
        double t = (double)i / CYRINX_MEASURE_SAMPLE_RATE;
        double env = 1.0;
        uint32_t from_edge = i < r ? i : (i >= n - r ? n - 1 - i : r);
        if (from_edge < r)
            env = 0.5 - 0.5 * cos(CYRINX_MEASURE_PI * (double)from_edge / (double)r);
        out[i] = (float)(amplitude * sin(k * (exp(t * l) - 1.0)) * env);
    }
}

cyrinx_abi_status_t cyrinx_measure_ess_v1_render(double amplitude, float *out, size_t out_cap) {
    if (out == NULL || out_cap < CYRINX_MEASURE_ESS_V1_SAMPLES || !isfinite(amplitude) || amplitude <= 0.0 ||
        amplitude > 1.0)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    ess_v1(amplitude, out);
    return CYRINX_STATUS_OK;
}

struct cyrinx_measure_sounder {
    cyrinx_measure_mem mem;
    double amplitude;
    double *inverse; /* CYRINX_MEASURE_ESS_V1_SAMPLES */
};

const double *cyrinx_measure_sounder_inverse(const cyrinx_measure_sounder_t *s, size_t *length) {
    *length = CYRINX_MEASURE_ESS_V1_SAMPLES;
    return s->inverse;
}

bool cyrinx_measure_convolve(const cyrinx_measure_mem *mem, const double *a, uint64_t na, const double *b,
                             uint64_t nb, double **out, int *out_nfft) {
    return cyrinx_measure_convolve_band(mem, a, na, b, nb, NULL, out, out_nfft);
}

bool cyrinx_measure_convolve_band(const cyrinx_measure_mem *mem, const double *a, uint64_t na,
                                  const double *b, uint64_t nb, const cyrinx_measure_band_t *band,
                                  double **out, int *out_nfft) {
    int nfft = cyrinx_measure_pow2_at_least(na + nb - 1);
    cyrinx_measure_fft fft;
    double *time = cyrinx_measure_alloc(mem, (size_t)nfft, sizeof(double));
    kiss_fft_cpx *sa = cyrinx_measure_alloc(mem, (size_t)nfft / 2 + 1, sizeof(kiss_fft_cpx));
    kiss_fft_cpx *sb = cyrinx_measure_alloc(mem, (size_t)nfft / 2 + 1, sizeof(kiss_fft_cpx));
    bool have_fft = time != NULL && sa != NULL && sb != NULL && cyrinx_measure_fft_init(&fft, mem, nfft);
    if (!have_fft) {
        cyrinx_measure_free(mem, time);
        cyrinx_measure_free(mem, sa);
        cyrinx_measure_free(mem, sb);
        return false;
    }
    memset(time, 0, (size_t)nfft * sizeof(double));
    memcpy(time, a, (size_t)na * sizeof(double));
    cyrinx_measure_rfft(&fft, time, sa);
    memset(time, 0, (size_t)nfft * sizeof(double));
    memcpy(time, b, (size_t)nb * sizeof(double));
    cyrinx_measure_rfft(&fft, time, sb);
    for (int k = 0; k <= nfft / 2; ++k) {
        double re = sa[k].r * sb[k].r - sa[k].i * sb[k].i;
        double im = sa[k].r * sb[k].i + sa[k].i * sb[k].r;
        if (band != NULL) {
            const double f = (double)k * CYRINX_MEASURE_SAMPLE_RATE / (double)nfft;
            if (f < band->lo_hz || f > band->hi_hz)
                re = im = 0.0;
        }
        sa[k].r = re;
        sa[k].i = im;
    }
    cyrinx_measure_irfft(&fft, sa, time);
    cyrinx_measure_fft_free(&fft, mem);
    cyrinx_measure_free(mem, sa);
    cyrinx_measure_free(mem, sb);
    *out = time;
    *out_nfft = nfft;
    return true;
}

cyrinx_abi_status_t cyrinx_measure_sounder_create(double amplitude,
                                                  const cyrinx_measure_allocator_t *allocator,
                                                  cyrinx_measure_sounder_t **out_sounder) {
    if (out_sounder == NULL || !isfinite(amplitude) || amplitude <= 0.0 || amplitude > 1.0)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    cyrinx_measure_mem mem;
    if (!cyrinx_measure_mem_init(&mem, allocator))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    const uint32_t n = CYRINX_MEASURE_ESS_V1_SAMPLES;
    cyrinx_measure_sounder_t *s = cyrinx_measure_alloc(&mem, 1, sizeof(*s));
    float *sweep = cyrinx_measure_alloc(&mem, n, sizeof(float));
    double *x = cyrinx_measure_alloc(&mem, n, sizeof(double));
    double *inverse = cyrinx_measure_alloc(&mem, n, sizeof(double));
    double *conv = NULL;
    int nfft = 0;
    bool ok = s != NULL && sweep != NULL && x != NULL && inverse != NULL;
    if (ok) {
        ess_v1(amplitude, sweep);
        const double dur = (double)n / CYRINX_MEASURE_SAMPLE_RATE;
        const double l = log(CYRINX_MEASURE_ESS_V1_END_HZ / CYRINX_MEASURE_ESS_V1_START_HZ) / dur;
        for (uint32_t i = 0; i < n; ++i) {
            x[i] = (double)sweep[i];
            inverse[i] = (double)sweep[n - 1 - i] * exp(-((double)i / CYRINX_MEASURE_SAMPLE_RATE) * l);
        }
        ok = cyrinx_measure_convolve(&mem, x, n, inverse, n, &conv, &nfft);
    }
    if (ok) {
        double peak = 0.0;
        for (uint64_t i = 0; i < 2 * (uint64_t)n - 1; ++i)
            if (fabs(conv[i]) > peak)
                peak = fabs(conv[i]);
        ok = peak > 0.0 && isfinite(peak);
        for (uint32_t i = 0; ok && i < n; ++i)
            inverse[i] /= peak;
    }
    cyrinx_measure_free(&mem, conv);
    cyrinx_measure_free(&mem, sweep);
    cyrinx_measure_free(&mem, x);
    if (!ok) {
        cyrinx_measure_free(&mem, inverse);
        cyrinx_measure_free(&mem, s);
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    s->mem = mem;
    s->amplitude = amplitude;
    s->inverse = inverse;
    *out_sounder = s;
    return CYRINX_STATUS_OK;
}

void cyrinx_measure_sounder_destroy(cyrinx_measure_sounder_t *sounder) {
    if (sounder == NULL)
        return;
    cyrinx_measure_mem mem = sounder->mem;
    cyrinx_measure_free(&mem, sounder->inverse);
    cyrinx_measure_free(&mem, sounder);
}

/* ---------------- Impulse response ---------------- */

/* Evidence and the data checks shared by capture and room tone. Returns the
 * validity of the samples (VALID, NONFINITE, SILENT, NO_VARIATION, CLIPPED) and
 * removes the mean when VALID or CLIPPED. */
uint32_t cyrinx_measure_scan(double *x, uint64_t n, double clip, uint64_t *nonfinite, uint64_t *clipped) {
    uint64_t bad = 0, hot = 0;
    bool nonzero = false, varies = false;
    double sum = 0.0;
    for (uint64_t i = 0; i < n; ++i) {
        if (!isfinite(x[i])) {
            bad++;
            continue;
        }
        if (x[i] != 0.0)
            nonzero = true;
        if (x[i] != x[0])
            varies = true;
        if (fabs(x[i]) >= clip)
            hot++;
        sum += x[i];
    }
    if (nonfinite != NULL)
        *nonfinite = bad;
    if (clipped != NULL)
        *clipped = hot;
    if (bad > 0)
        return CYRINX_MEASURE_INVALID_NONFINITE;
    if (!nonzero)
        return CYRINX_MEASURE_INVALID_SILENT;
    if (!varies)
        return CYRINX_MEASURE_INVALID_NO_VARIATION;
    double mean = sum / (double)n;
    for (uint64_t i = 0; i < n; ++i)
        x[i] -= mean;
    return hot > 0 ? CYRINX_MEASURE_INVALID_CLIPPED : CYRINX_MEASURE_VALID;
}

static bool ir_input_ok(const cyrinx_measure_ir_input_t *in, uint64_t *n_capture, uint64_t *n_tone,
                        bool *has_tone) {
    if (!cyrinx_abi_accepts(in, CYRINX_MEASURE_IR_INPUT_V1_SIZE, CYRINX_MEASURE_IR_INPUT_ABI_VERSION))
        return false;
    if (in->horizon_samples < 1 || in->horizon_samples > CYRINX_MEASURE_MAX_HORIZON_SAMPLES ||
        in->pre_tap_samples > CYRINX_MEASURE_MAX_PRE_TAP_SAMPLES ||
        !cyrinx_measure_threshold_ok(in->clip_threshold))
        return false;
    if (!cyrinx_measure_channel_ok(&in->capture, n_capture))
        return false;
    *has_tone = !cyrinx_measure_channel_absent(&in->room_tone);
    *n_tone = 0;
    if (*has_tone && !cyrinx_measure_channel_ok(&in->room_tone, n_tone))
        return false;
    return true;
}

static cyrinx_abi_status_t impulse_response(const cyrinx_measure_sounder_t *sounder,
                                            const cyrinx_measure_ir_input_t *input,
                                            const cyrinx_measure_band_t *band, double *ir_out, size_t ir_cap,
                                            cyrinx_measure_ir_result_t *out_result) {
    uint64_t n_capture = 0, n_tone = 0;
    bool has_tone = false;
    if (sounder == NULL || input == NULL || out_result == NULL ||
        !ir_input_ok(input, &n_capture, &n_tone, &has_tone))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    if (!cyrinx_abi_accepts(out_result, CYRINX_MEASURE_IR_RESULT_V1_SIZE,
                            CYRINX_MEASURE_IR_RESULT_ABI_VERSION))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    const uint64_t window = (uint64_t)input->pre_tap_samples + input->horizon_samples;
    if (ir_out != NULL && ir_cap < window)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;

    const cyrinx_measure_mem *mem = &sounder->mem;
    size_t n_inv = 0;
    const double *inv = cyrinx_measure_sounder_inverse(sounder, &n_inv);
    cyrinx_measure_ir_result_t r;
    memset(&r, 0, sizeof(r));
    r.struct_size = CYRINX_MEASURE_IR_RESULT_V1_SIZE;
    r.abi_version = CYRINX_MEASURE_IR_RESULT_ABI_VERSION;
    r.capture_samples = n_capture;
    r.room_tone_samples = n_tone;
    r.noise_validity = has_tone ? CYRINX_MEASURE_VALID : CYRINX_MEASURE_NOT_APPLICABLE;

    double *full = NULL;
    int nfft = 0;
    /* The room tone first: every allocation that can fail happens before
     * anything is written to ir_out. */
    if (has_tone) {
        double *t = cyrinx_measure_alloc(mem, (size_t)n_tone, sizeof(double));
        if (t == NULL)
            return CYRINX_STATUS_ERR_INTERNAL;
        cyrinx_measure_channel_read(&input->room_tone, n_tone, t);
        uint32_t v = cyrinx_measure_scan(t, n_tone, input->clip_threshold, NULL, NULL);
        if (v == CYRINX_MEASURE_VALID && n_tone <= n_inv)
            v = CYRINX_MEASURE_INVALID_TOO_SHORT;
        if (v == CYRINX_MEASURE_VALID) {
            if (!cyrinx_measure_convolve_band(mem, t, n_tone, inv, n_inv, band, &full, &nfft)) {
                cyrinx_measure_free(mem, t);
                return CYRINX_STATUS_ERR_INTERNAL;
            }
            /* numpy 'valid' mode: indices n_inv - 1 .. n_tone - 1 of the full convolution. */
            double power = 0.0;
            const uint64_t used = n_tone - n_inv + 1;
            for (uint64_t i = n_inv - 1; i < n_tone; ++i)
                power += full[i] * full[i];
            cyrinx_measure_free(mem, full);
            full = NULL;
            /* FFT convolution leaves roundoff where the exact interior is zero
             * (a tone whose only samples meet the filter's zero endpoints).
             * Power within CYRINX_MEASURE_FFT_ROUNDOFF of the inputs' energy
             * bound is not a measurable noise floor. */
            double e_tone = 0.0, e_inv = 0.0;
            for (uint64_t i = 0; i < n_tone; ++i)
                e_tone += t[i] * t[i];
            for (size_t i = 0; i < n_inv; ++i)
                e_inv += inv[i] * inv[i];
            const double floor = CYRINX_MEASURE_FFT_ROUNDOFF * CYRINX_MEASURE_FFT_ROUNDOFF * e_tone * e_inv;
            if (power / (double)used > floor) {
                r.noise_power = power / (double)used;
                r.noise_samples_used = used;
            } else {
                v = CYRINX_MEASURE_INVALID_NO_VARIATION;
            }
        }
        cyrinx_measure_free(mem, t);
        r.noise_validity = v;
    }

    double *x = cyrinx_measure_alloc(mem, (size_t)n_capture, sizeof(double));
    if (x == NULL)
        return CYRINX_STATUS_ERR_INTERNAL;
    cyrinx_measure_channel_read(&input->capture, n_capture, x);
    r.validity =
        cyrinx_measure_scan(x, n_capture, input->clip_threshold, &r.capture_nonfinite, &r.capture_clipped);
    /* A recording shorter than the sweep cannot hold all of it. */
    if (r.validity == CYRINX_MEASURE_VALID && n_capture < n_inv)
        r.validity = CYRINX_MEASURE_INVALID_TOO_SHORT;
    if (r.validity == CYRINX_MEASURE_VALID) {
        if (!cyrinx_measure_convolve_band(mem, x, n_capture, inv, n_inv, band, &full, &nfft)) {
            cyrinx_measure_free(mem, x);
            return CYRINX_STATUS_ERR_INTERNAL;
        }
        const uint64_t n_full = n_capture + n_inv - 1;
        uint64_t peak = 0;
        double best = -1.0;
        for (uint64_t i = 0; i < n_full; ++i) {
            if (fabs(full[i]) > best) {
                best = fabs(full[i]);
                peak = i;
            }
        }
        if (!(best > 0.0)) {
            /* Nothing survived the band mask. */
            r.validity = CYRINX_MEASURE_INVALID_SILENT;
        } else if (peak >= n_capture || peak + 1 < n_inv) {
            /* Fully overlapped output runs from index n_inv - 1 to n_capture - 1
             * (acquire.deconvolve keeps the end). A main tap past it lies in the
             * filter's ramp-down; one before it means the recording began after
             * the sweep did, and only part of the sweep was deconvolved. */
            r.validity = CYRINX_MEASURE_INVALID_TOO_SHORT;
        } else {
            const uint64_t supported = n_capture - peak;
            const uint64_t lo = peak > input->pre_tap_samples ? peak - input->pre_tap_samples : 0;
            const uint64_t available =
                supported < input->horizon_samples ? supported : input->horizon_samples;
            r.peak_index = peak;
            r.peak_offset = peak - lo;
            r.ir_length = peak + available - lo;
            r.horizon_ms = 1000.0 * (double)available / CYRINX_MEASURE_SAMPLE_RATE;
            r.support = supported >= input->horizon_samples ? CYRINX_MEASURE_SUPPORT_OK
                                                            : CYRINX_MEASURE_SUPPORT_RECORDING_ENDED_EARLY;
            r.peak_value = full[peak];
            if (ir_out != NULL) /* nothing can fail from here on */
                memcpy(ir_out, full + lo, (size_t)r.ir_length * sizeof(double));
        }
        cyrinx_measure_free(mem, full);
    }
    cyrinx_measure_free(mem, x);
    if (r.validity == CYRINX_MEASURE_VALID && r.noise_validity == CYRINX_MEASURE_VALID)
        r.peak_to_noise_db = cyrinx_measure_db(r.peak_value * r.peak_value / r.noise_power);
    memcpy(out_result, &r, sizeof(r));
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_measure_impulse_response(const cyrinx_measure_sounder_t *sounder,
                                                    const cyrinx_measure_ir_input_t *input, double *ir_out,
                                                    size_t ir_cap, cyrinx_measure_ir_result_t *out_result) {
    return impulse_response(sounder, input, NULL, ir_out, ir_cap, out_result);
}

cyrinx_abi_status_t cyrinx_measure_impulse_response_band(const cyrinx_measure_sounder_t *sounder,
                                                         const cyrinx_measure_ir_input_t *input,
                                                         const cyrinx_measure_band_t *band, double *ir_out,
                                                         size_t ir_cap,
                                                         cyrinx_measure_ir_result_t *out_result) {
    if (band == NULL || !cyrinx_measure_band_ok(band))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    return impulse_response(sounder, input, band, ir_out, ir_cap, out_result);
}
