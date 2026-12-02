/* Cyrinx canonical link measurements (C3-20a): shared helpers and the passive
 * room-tone analysis. See cyrinx/cyrinx_measure.h. */
#include "cyrinx_measure_internal.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#define CYRINX_MEASURE_PI 3.14159265358979323846264338327950288

_Static_assert(sizeof(kiss_fft_scalar) == sizeof(double), "the measurements need double-precision KISS FFT");

_Static_assert(sizeof(cyrinx_measure_channel_t) == 32, "channel v1 size");
_Static_assert(offsetof(cyrinx_measure_channel_t, sample_count) == 8, "channel v1 layout");
_Static_assert(offsetof(cyrinx_measure_channel_t, stride) == 24, "channel v1 layout");
_Static_assert(sizeof(cyrinx_measure_band_t) == 16, "band v1 size");
_Static_assert(sizeof(cyrinx_measure_passive_input_t) == CYRINX_MEASURE_PASSIVE_INPUT_V1_SIZE,
               "passive input v1 size");
_Static_assert(offsetof(cyrinx_measure_passive_input_t, clip_threshold) == 24, "passive input v1 layout");
_Static_assert(offsetof(cyrinx_measure_passive_input_t, bands) == 32, "passive input v1 layout");
_Static_assert(offsetof(cyrinx_measure_passive_input_t, channels) == 288, "passive input v1 layout");
_Static_assert(sizeof(cyrinx_measure_passive_channel_t) == 336, "passive channel v1 size");
_Static_assert(offsetof(cyrinx_measure_passive_channel_t, mean) == 48, "passive channel v1 layout");
_Static_assert(offsetof(cyrinx_measure_passive_channel_t, band_power) == 80, "passive channel v1 layout");
_Static_assert(sizeof(cyrinx_measure_channel_pair_t) == 80, "channel pair v1 size");
_Static_assert(offsetof(cyrinx_measure_channel_pair_t, differing_samples) == 16, "channel pair v1 layout");
_Static_assert(offsetof(cyrinx_measure_channel_pair_t, covariance) == 56, "channel pair v1 layout");
_Static_assert(sizeof(cyrinx_measure_passive_result_t) == CYRINX_MEASURE_PASSIVE_RESULT_V1_SIZE,
               "passive result v1 size");
_Static_assert(offsetof(cyrinx_measure_passive_result_t, channels) == 16, "passive result v1 layout");
_Static_assert(offsetof(cyrinx_measure_passive_result_t, pair) == 688, "passive result v1 layout");

/* ---------------- Shared helpers ---------------- */

static void *default_allocate(void *user, size_t bytes) {
    (void)user;
    return malloc(bytes);
}

static void default_release(void *user, void *pointer) {
    (void)user;
    free(pointer);
}

bool cyrinx_measure_mem_init(cyrinx_measure_mem *m, const cyrinx_measure_allocator_t *allocator) {
    if (allocator != NULL) {
        if (allocator->allocate == NULL || allocator->release == NULL)
            return false;
        m->a = *allocator;
    } else {
        m->a.allocate = default_allocate;
        m->a.release = default_release;
        m->a.user = NULL;
    }
    return true;
}

void *cyrinx_measure_alloc(const cyrinx_measure_mem *m, size_t count, size_t size) {
    if (count == 0 || size == 0 || count > SIZE_MAX / size)
        return NULL;
    return m->a.allocate(m->a.user, count * size);
}

void cyrinx_measure_free(const cyrinx_measure_mem *m, void *pointer) {
    if (pointer != NULL)
        m->a.release(m->a.user, pointer);
}

bool cyrinx_measure_channel_absent(const cyrinx_measure_channel_t *c) {
    return c->samples == NULL && c->sample_count == 0 && c->first_sample == 0 && c->stride == 0 &&
           c->reserved0 == 0;
}

bool cyrinx_measure_channel_ok(const cyrinx_measure_channel_t *c, uint64_t *logical) {
    if (c->samples == NULL || c->stride == 0 || c->reserved0 != 0 || c->first_sample >= c->sample_count ||
        c->sample_count > SIZE_MAX / sizeof(float))
        return false;
    uint64_t n = (c->sample_count - c->first_sample - 1) / c->stride + 1;
    if (n > CYRINX_MEASURE_MAX_CAPTURE_SAMPLES)
        return false;
    *logical = n;
    return true;
}

void cyrinx_measure_channel_read(const cyrinx_measure_channel_t *c, uint64_t logical, double *out) {
    const float *p = c->samples + c->first_sample;
    for (uint64_t i = 0; i < logical; ++i)
        out[i] = (double)p[i * c->stride];
}

int cyrinx_measure_pow2_at_least(uint64_t n) {
    uint64_t p = 4;
    while (p < n)
        p <<= 1;
    return (int)p;
}

bool cyrinx_measure_fft_init(cyrinx_measure_fft *f, const cyrinx_measure_mem *m, int nfft) {
    size_t fwd = 0, inv = 0;
    memset(f, 0, sizeof(*f));
    kiss_fftr_alloc(nfft, 0, NULL, &fwd);
    kiss_fftr_alloc(nfft, 1, NULL, &inv);
    /* Round the first plan up so the second starts 16-byte aligned. */
    size_t fwd_padded = (fwd + 15u) & ~(size_t)15u;
    unsigned char *mem = cyrinx_measure_alloc(m, fwd_padded + inv, 1);
    if (mem == NULL)
        return false;
    size_t len = fwd;
    f->forward = kiss_fftr_alloc(nfft, 0, mem, &len);
    len = inv;
    f->inverse = kiss_fftr_alloc(nfft, 1, mem + fwd_padded, &len);
    if (f->forward == NULL || f->inverse == NULL) {
        cyrinx_measure_free(m, mem);
        memset(f, 0, sizeof(*f));
        return false;
    }
    f->nfft = nfft;
    f->memory = mem;
    return true;
}

void cyrinx_measure_fft_free(cyrinx_measure_fft *f, const cyrinx_measure_mem *m) {
    cyrinx_measure_free(m, f->memory);
    memset(f, 0, sizeof(*f));
}

void cyrinx_measure_rfft(const cyrinx_measure_fft *f, const double *time, kiss_fft_cpx *freq) {
    kiss_fftr(f->forward, time, freq);
}

void cyrinx_measure_irfft(const cyrinx_measure_fft *f, const kiss_fft_cpx *freq, double *time) {
    kiss_fftri(f->inverse, freq, time);
    const double scale = 1.0 / (double)f->nfft;
    for (int i = 0; i < f->nfft; ++i)
        time[i] *= scale;
}

double cyrinx_measure_db(double power) {
    return power > 0.0 ? 10.0 * log10(power) : -400.0;
}

/* ---------------- Passive ---------------- */

bool cyrinx_measure_band_ok(const cyrinx_measure_band_t *b) {
    return isfinite(b->lo_hz) && isfinite(b->hi_hz) && b->lo_hz >= 0.0 && b->lo_hz < b->hi_hz &&
           b->hi_hz <= CYRINX_MEASURE_SAMPLE_RATE / 2.0;
}

bool cyrinx_measure_threshold_ok(double t) {
    return isfinite(t) && t > 0.0;
}

/* Level, clipping and spectrum of one channel. `x` holds n samples and is
 * overwritten (DC removed). `seg`/`spec`/`acc` are Welch work buffers. */
static void passive_channel(double *x, uint64_t n, const cyrinx_measure_passive_input_t *in,
                            const cyrinx_measure_fft *fft, double *seg, kiss_fft_cpx *spec, double *acc,
                            const double *window, double window_power, cyrinx_measure_passive_channel_t *r) {
    memset(r, 0, sizeof(*r));
    r->sample_count = n;
    uint64_t run = 0;
    bool any_nonzero = false;
    for (uint64_t i = 0; i < n; ++i) {
        double v = x[i];
        if (!isfinite(v)) {
            r->nonfinite_count++;
            run = 0;
            continue;
        }
        if (v != 0.0)
            any_nonzero = true;
        if (fabs(v) >= in->clip_threshold) {
            r->clipped_count++;
            if (++run > r->longest_clipped_run)
                r->longest_clipped_run = run;
        } else {
            run = 0;
        }
    }
    const uint64_t nfft = in->welch_nfft;
    if (r->nonfinite_count > 0) {
        r->validity = CYRINX_MEASURE_INVALID_NONFINITE;
        return;
    }
    if (n < nfft) {
        r->validity = CYRINX_MEASURE_INVALID_TOO_SHORT;
        return;
    }
    if (!any_nonzero) {
        r->validity = CYRINX_MEASURE_INVALID_SILENT;
        return;
    }
    if (r->clipped_count > 0) {
        r->validity = CYRINX_MEASURE_INVALID_CLIPPED;
        return;
    }
    double sum = 0.0, sumsq = 0.0, peak = 0.0;
    for (uint64_t i = 0; i < n; ++i) {
        sum += x[i];
        sumsq += x[i] * x[i];
        if (fabs(x[i]) > peak)
            peak = fabs(x[i]);
    }
    const double mean = sum / (double)n;
    r->mean = mean;
    r->rms = sqrt(sumsq / (double)n);
    r->rms_dbfs = r->rms > 0.0 ? 20.0 * log10(r->rms) : -400.0;
    r->peak_abs = peak;
    for (uint64_t i = 0; i < n; ++i)
        x[i] -= mean;

    /* Welch: Hann (numpy.hanning), 50% overlap, as freqresp._welch. */
    const uint64_t half = nfft / 2;
    memset(acc, 0, (size_t)(half + 1) * sizeof(double));
    uint64_t segments = 0;
    for (uint64_t start = 0; start + nfft <= n; start += half) {
        for (uint64_t k = 0; k < nfft; ++k)
            seg[k] = x[start + k] * window[k];
        cyrinx_measure_rfft(fft, seg, spec);
        for (uint64_t k = 0; k <= half; ++k)
            acc[k] += spec[k].r * spec[k].r + spec[k].i * spec[k].i;
        segments++;
    }
    r->welch_segments = segments;
    /* Mean |X_k|^2 over segments, one-sided, scaled to variance units. */
    const double norm = 1.0 / ((double)segments * (double)nfft * window_power);
    for (uint32_t b = 0; b < in->band_count; ++b) {
        double p = 0.0;
        for (uint64_t k = 0; k <= half; ++k) {
            double f = (double)k * CYRINX_MEASURE_SAMPLE_RATE / (double)nfft;
            if (f < in->bands[b].lo_hz || f > in->bands[b].hi_hz)
                continue;
            p += (k == 0 || k == half ? 1.0 : 2.0) * acc[k];
        }
        r->band_power[b] = p * norm;
        r->band_power_db[b] = cyrinx_measure_db(r->band_power[b]);
    }
    r->validity = CYRINX_MEASURE_VALID;
}

/* Raw evidence of the two channels at lag 0. */
static void pair_raw(const double *a, const double *b, uint64_t n, cyrinx_measure_channel_pair_t *p) {
    for (uint64_t i = 0; i < n; ++i) {
        double d = fabs(a[i] - b[i]);
        if (a[i] != b[i])
            p->differing_samples++;
        if (d > p->max_abs_difference)
            p->max_abs_difference = d;
    }
}

/* Pearson correlation of a[i] with b[i + lag] over their overlap, each centred
 * on its own mean over that overlap. False when either side has no variation
 * there. Covariances (population) go to cov[3] when it is non-NULL. */
static bool lag_correlation(const double *a, const double *b, uint64_t n, int64_t lag, double *out,
                            double cov[3]) {
    const uint64_t shift = lag >= 0 ? (uint64_t)lag : (uint64_t)(-lag);
    const uint64_t a0 = lag >= 0 ? 0 : shift, b0 = lag >= 0 ? shift : 0, len = n - shift;
    double ma = 0.0, mb = 0.0;
    for (uint64_t i = 0; i < len; ++i) {
        ma += a[a0 + i];
        mb += b[b0 + i];
    }
    ma /= (double)len;
    mb /= (double)len;
    double ab = 0.0, aa = 0.0, bb = 0.0;
    for (uint64_t i = 0; i < len; ++i) {
        const double x = a[a0 + i] - ma, y = b[b0 + i] - mb;
        ab += x * y;
        aa += x * x;
        bb += y * y;
    }
    if (cov != NULL) {
        cov[0] = aa / (double)len;
        cov[1] = ab / (double)len;
        cov[2] = bb / (double)len;
    }
    if (!(aa > 0.0) || !(bb > 0.0))
        return false;
    double c = ab / sqrt(aa * bb);
    *out = c > 1.0 ? 1.0 : (c < -1.0 ? -1.0 : c); /* rounding can step past +/-1 */
    return true;
}

/* Compare two channels over their common first n samples (raw, finite). */
static void pair_measure(const double *a, const double *b, uint64_t n, uint32_t max_lag,
                         cyrinx_measure_channel_pair_t *p) {
    double zero = 0.0;
    if (!lag_correlation(a, b, n, 0, &zero, p->covariance)) {
        /* A channel that does not vary gives no evidence either way. */
        memset(p->covariance, 0, sizeof(p->covariance));
        p->validity = CYRINX_MEASURE_INVALID_NO_VARIATION;
        p->duplication = CYRINX_MEASURE_CHANNELS_UNDETERMINED;
        return;
    }
    p->zero_lag_correlation = zero;
    /* Never search past half the overlap: a lag must leave most samples paired. */
    int64_t limit = (int64_t)max_lag;
    if ((uint64_t)limit > n / 2)
        limit = (int64_t)(n / 2);
    double best = zero;
    int64_t best_lag = 0;
    for (int64_t lag = -limit; lag <= limit; ++lag) {
        double c = 0.0;
        if (lag == 0 || !lag_correlation(a, b, n, lag, &c, NULL))
            continue;
        if (fabs(c) > fabs(best)) {
            best = c;
            best_lag = lag;
        }
    }
    p->best_lag = (int32_t)best_lag;
    p->best_correlation = best;
    p->residual_fraction = 1.0 - best * best;
    double zero_residual = 1.0 - zero * zero;
    if (zero_residual <= CYRINX_MEASURE_DUPLICATE_MAX_RESIDUAL)
        p->duplication = CYRINX_MEASURE_CHANNELS_DUPLICATE;
    else if (p->residual_fraction <= CYRINX_MEASURE_DUPLICATE_MAX_RESIDUAL)
        p->duplication = CYRINX_MEASURE_CHANNELS_DELAYED_DUPLICATE;
    else
        p->duplication = CYRINX_MEASURE_CHANNELS_DISTINCT;
    p->validity = CYRINX_MEASURE_VALID;
}

/* The pair's state from the samples themselves: NONFINITE before SILENT,
 * whichever channel holds them; VALID otherwise. */
static uint32_t pair_samples_state(const double *a, const double *b, uint64_t n) {
    bool nonzero_a = false, nonzero_b = false;
    for (uint64_t i = 0; i < n; ++i) {
        if (!isfinite(a[i]) || !isfinite(b[i]))
            return CYRINX_MEASURE_INVALID_NONFINITE;
        nonzero_a = nonzero_a || a[i] != 0.0;
        nonzero_b = nonzero_b || b[i] != 0.0;
    }
    return nonzero_a && nonzero_b ? CYRINX_MEASURE_VALID : CYRINX_MEASURE_INVALID_SILENT;
}

/* Whether a band holds at least one Welch bin centre at this segment length. */
static bool band_has_bin(const cyrinx_measure_band_t *band, uint32_t nfft) {
    for (uint32_t k = 0; k <= nfft / 2; ++k) {
        double f = (double)k * CYRINX_MEASURE_SAMPLE_RATE / (double)nfft;
        if (f >= band->lo_hz && f <= band->hi_hz)
            return true;
    }
    return false;
}

static bool passive_input_ok(const cyrinx_measure_passive_input_t *in, uint64_t logical[2]) {
    if (!cyrinx_abi_accepts(in, CYRINX_MEASURE_PASSIVE_INPUT_V1_SIZE,
                            CYRINX_MEASURE_PASSIVE_INPUT_ABI_VERSION))
        return false;
    if (in->channel_count < 1 || in->channel_count > CYRINX_MEASURE_MAX_CHANNELS)
        return false;
    uint32_t nfft = in->welch_nfft;
    if (nfft < CYRINX_MEASURE_MIN_WELCH_NFFT || nfft > CYRINX_MEASURE_MAX_WELCH_NFFT ||
        (nfft & (nfft - 1)) != 0)
        return false;
    if (in->band_count < 1 || in->band_count > CYRINX_MEASURE_MAX_BANDS)
        return false;
    if (in->max_duplicate_lag > CYRINX_MEASURE_MAX_DUPLICATE_LAG ||
        !cyrinx_measure_threshold_ok(in->clip_threshold))
        return false;
    for (uint32_t b = 0; b < in->band_count; ++b)
        if (!cyrinx_measure_band_ok(&in->bands[b]) || !band_has_bin(&in->bands[b], nfft))
            return false;
    for (uint32_t c = 0; c < in->channel_count; ++c)
        if (!cyrinx_measure_channel_ok(&in->channels[c], &logical[c]))
            return false;
    return true;
}

cyrinx_abi_status_t cyrinx_measure_passive(const cyrinx_measure_passive_input_t *input,
                                           const cyrinx_measure_allocator_t *allocator,
                                           cyrinx_measure_passive_result_t *out_result) {
    uint64_t logical[2] = {0, 0};
    if (input == NULL || out_result == NULL || !passive_input_ok(input, logical))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    if (!cyrinx_abi_accepts(out_result, CYRINX_MEASURE_PASSIVE_RESULT_V1_SIZE,
                            CYRINX_MEASURE_PASSIVE_RESULT_ABI_VERSION))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;

    cyrinx_measure_mem mem;
    if (!cyrinx_measure_mem_init(&mem, allocator))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    const uint32_t channels = input->channel_count;
    const uint64_t nfft = input->welch_nfft;
    double *x[2] = {NULL, NULL};
    double *seg = cyrinx_measure_alloc(&mem, nfft, sizeof(double));
    double *window = cyrinx_measure_alloc(&mem, nfft, sizeof(double));
    double *acc = cyrinx_measure_alloc(&mem, nfft / 2 + 1, sizeof(double));
    kiss_fft_cpx *spec = cyrinx_measure_alloc(&mem, nfft / 2 + 1, sizeof(kiss_fft_cpx));
    cyrinx_measure_fft fft;
    bool have_fft = cyrinx_measure_fft_init(&fft, &mem, (int)nfft);
    bool ok = seg != NULL && window != NULL && acc != NULL && spec != NULL && have_fft;
    for (uint32_t c = 0; ok && c < channels; ++c) {
        x[c] = cyrinx_measure_alloc(&mem, (size_t)logical[c], sizeof(double));
        ok = x[c] != NULL;
    }
    if (!ok) {
        for (uint32_t c = 0; c < 2; ++c)
            cyrinx_measure_free(&mem, x[c]);
        cyrinx_measure_free(&mem, seg);
        cyrinx_measure_free(&mem, window);
        cyrinx_measure_free(&mem, acc);
        cyrinx_measure_free(&mem, spec);
        if (have_fft)
            cyrinx_measure_fft_free(&fft, &mem);
        return CYRINX_STATUS_ERR_INTERNAL;
    }

    double window_power = 0.0;
    for (uint64_t k = 0; k < nfft; ++k) {
        window[k] = 0.5 - 0.5 * cos(2.0 * CYRINX_MEASURE_PI * (double)k / (double)(nfft - 1));
        window_power += window[k] * window[k];
    }

    cyrinx_measure_passive_result_t r;
    memset(&r, 0, sizeof(r));
    r.struct_size = CYRINX_MEASURE_PASSIVE_RESULT_V1_SIZE;
    r.abi_version = CYRINX_MEASURE_PASSIVE_RESULT_ABI_VERSION;
    r.channel_count = channels;
    r.band_count = input->band_count;

    for (uint32_t c = 0; c < channels; ++c)
        cyrinx_measure_channel_read(&input->channels[c], logical[c], x[c]);
    if (channels == 1) {
        r.pair.validity = CYRINX_MEASURE_NOT_APPLICABLE;
        r.pair.duplication = CYRINX_MEASURE_CHANNELS_UNDETERMINED;
    } else {
        /* Over the common first n samples, before the per-channel pass removes
         * each channel's own mean. Clipping does not stop the comparison: a
         * clipped duplicate is still a duplicate. */
        const uint64_t n = logical[0] < logical[1] ? logical[0] : logical[1];
        r.pair.validity = pair_samples_state(x[0], x[1], n);
        r.pair.duplication = CYRINX_MEASURE_CHANNELS_UNDETERMINED;
        if (r.pair.validity != CYRINX_MEASURE_INVALID_NONFINITE)
            pair_raw(x[0], x[1], n, &r.pair);
        /* As few common samples as one Welch segment cannot tell microphones
         * apart (any two-sample overlap correlates +/-1); lags are then bounded
         * by half of them, so every compared overlap is at least half a segment. */
        if (r.pair.validity == CYRINX_MEASURE_VALID && n < input->welch_nfft)
            r.pair.validity = CYRINX_MEASURE_INVALID_TOO_SHORT;
        if (r.pair.validity == CYRINX_MEASURE_VALID)
            pair_measure(x[0], x[1], n, input->max_duplicate_lag, &r.pair);
    }
    for (uint32_t c = 0; c < channels; ++c)
        passive_channel(x[c], logical[c], input, &fft, seg, spec, acc, window, window_power, &r.channels[c]);

    for (uint32_t c = 0; c < 2; ++c)
        cyrinx_measure_free(&mem, x[c]);
    cyrinx_measure_free(&mem, seg);
    cyrinx_measure_free(&mem, window);
    cyrinx_measure_free(&mem, acc);
    cyrinx_measure_free(&mem, spec);
    cyrinx_measure_fft_free(&fft, &mem);
    memcpy(out_result, &r, sizeof(r));
    return CYRINX_STATUS_OK;
}
