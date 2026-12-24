/* Cyrinx canonical link measurements (C3-20a): two-way acoustic ranging. A port
 * of scratch/garage/rangefind.py chirp(), envelope(), arrivals() and its
 * distance arithmetic; see cyrinx/cyrinx_measure.h. */
#include "cyrinx_measure_internal.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "kiss_fft.h"

#define CYRINX_MEASURE_PI 3.14159265358979323846264338327950288

_Static_assert(sizeof(cyrinx_measure_arrivals_input_t) == CYRINX_MEASURE_ARRIVALS_INPUT_V1_SIZE,
               "arrivals input v1 size");
_Static_assert(offsetof(cyrinx_measure_arrivals_input_t, mask_arrivals) == 24, "arrivals input v1 layout");
_Static_assert(offsetof(cyrinx_measure_arrivals_input_t, recording) == 32, "arrivals input v1 layout");
_Static_assert(sizeof(cyrinx_measure_arrivals_result_t) == CYRINX_MEASURE_ARRIVALS_RESULT_V1_SIZE,
               "arrivals result v1 size");
_Static_assert(sizeof(cyrinx_measure_range_assumptions_t) == 32, "range assumptions v1 size");
_Static_assert(sizeof(cyrinx_measure_range_result_t) == CYRINX_MEASURE_RANGE_RESULT_V1_SIZE,
               "range result v1 size");

static void chirp_v1(uint32_t shape, double *out) {
    const uint32_t n = CYRINX_MEASURE_CHIRP_V1_SAMPLES, ramp = 192; /* 4 ms */
    const double dur = (double)n / CYRINX_MEASURE_SAMPLE_RATE;
    const double f0 = shape == CYRINX_MEASURE_CHIRP_RISING ? CYRINX_MEASURE_CHIRP_V1_LOW_HZ
                                                           : CYRINX_MEASURE_CHIRP_V1_HIGH_HZ;
    const double f1 = shape == CYRINX_MEASURE_CHIRP_RISING ? CYRINX_MEASURE_CHIRP_V1_HIGH_HZ
                                                           : CYRINX_MEASURE_CHIRP_V1_LOW_HZ;
    for (uint32_t i = 0; i < n; ++i) {
        const double t = (double)i / CYRINX_MEASURE_SAMPLE_RATE;
        double env = 1.0;
        uint32_t edge = i < ramp ? i : (i >= n - ramp ? n - 1 - i : ramp);
        if (edge < ramp)
            env = 0.5 - 0.5 * cos(CYRINX_MEASURE_PI * (double)edge / (double)ramp);
        out[i] = sin(2.0 * CYRINX_MEASURE_PI * (f0 * t + 0.5 * (f1 - f0) * t * t / dur)) * env;
    }
}

cyrinx_abi_status_t cyrinx_measure_chirp_v1_render(uint32_t shape, float *out, size_t out_cap) {
    if (out == NULL || out_cap < CYRINX_MEASURE_CHIRP_V1_SAMPLES ||
        (shape != CYRINX_MEASURE_CHIRP_RISING && shape != CYRINX_MEASURE_CHIRP_FALLING))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    double tmp[CYRINX_MEASURE_CHIRP_V1_SAMPLES];
    chirp_v1(shape, tmp);
    for (uint32_t i = 0; i < CYRINX_MEASURE_CHIRP_V1_SAMPLES; ++i)
        out[i] = (float)tmp[i];
    return CYRINX_STATUS_OK;
}

static int compare_double(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

/* Magnitude of the analytic matched-filter output (rangefind.envelope) for
 * x (n samples) against the chirp, into env (n samples). */
static bool envelope(const cyrinx_measure_mem *mem, const double *x, uint64_t n, uint32_t shape,
                     double *env) {
    const uint64_t m = CYRINX_MEASURE_CHIRP_V1_SAMPLES;
    const int nfft = cyrinx_measure_pow2_at_least(n + m);
    cyrinx_measure_fft fft;
    size_t clen = 0;
    kiss_fft_alloc(nfft, 1, NULL, &clen);
    double *time = cyrinx_measure_alloc(mem, (size_t)nfft, sizeof(double));
    kiss_fft_cpx *sx = cyrinx_measure_alloc(mem, (size_t)nfft / 2 + 1, sizeof(kiss_fft_cpx));
    kiss_fft_cpx *sr = cyrinx_measure_alloc(mem, (size_t)nfft / 2 + 1, sizeof(kiss_fft_cpx));
    kiss_fft_cpx *full = cyrinx_measure_alloc(mem, (size_t)nfft, sizeof(kiss_fft_cpx));
    kiss_fft_cpx *out = cyrinx_measure_alloc(mem, (size_t)nfft, sizeof(kiss_fft_cpx));
    void *cmem = cyrinx_measure_alloc(mem, clen, 1);
    bool have_fft = time != NULL && sx != NULL && sr != NULL && full != NULL && out != NULL && cmem != NULL &&
                    cyrinx_measure_fft_init(&fft, mem, nfft);
    bool ok = false;
    if (have_fft) {
        size_t len = clen;
        kiss_fft_cfg inverse = kiss_fft_alloc(nfft, 1, cmem, &len);
        if (inverse != NULL) {
            memset(time, 0, (size_t)nfft * sizeof(double));
            memcpy(time, x, (size_t)n * sizeof(double));
            cyrinx_measure_rfft(&fft, time, sx);
            memset(time, 0, (size_t)nfft * sizeof(double));
            chirp_v1(shape, time);
            cyrinx_measure_rfft(&fft, time, sr);
            const int half = nfft / 2;
            memset(full, 0, (size_t)nfft * sizeof(kiss_fft_cpx));
            for (int k = 0; k <= half; ++k) {
                /* X * conj(R); the negative frequencies zeroed and 1..half-1 doubled. */
                double re = sx[k].r * sr[k].r + sx[k].i * sr[k].i;
                double im = sx[k].i * sr[k].r - sx[k].r * sr[k].i;
                double w = (k == 0 || k == half) ? 1.0 : 2.0;
                full[k].r = w * re;
                full[k].i = w * im;
            }
            kiss_fft(inverse, full, out);
            for (uint64_t i = 0; i < n; ++i)
                env[i] = hypot(out[i].r, out[i].i) / (double)nfft;
            ok = true;
        }
        cyrinx_measure_fft_free(&fft, mem);
    }
    cyrinx_measure_free(mem, time);
    cyrinx_measure_free(mem, sx);
    cyrinx_measure_free(mem, sr);
    cyrinx_measure_free(mem, full);
    cyrinx_measure_free(mem, out);
    cyrinx_measure_free(mem, cmem);
    return ok;
}

static bool arrivals_input_ok(const cyrinx_measure_arrivals_input_t *in, uint64_t *n) {
    if (!cyrinx_abi_accepts(in, CYRINX_MEASURE_ARRIVALS_INPUT_V1_SIZE,
                            CYRINX_MEASURE_ARRIVALS_INPUT_ABI_VERSION))
        return false;
    if ((in->shape != CYRINX_MEASURE_CHIRP_RISING && in->shape != CYRINX_MEASURE_CHIRP_FALLING) ||
        in->max_count < 1 || in->max_count > CYRINX_MEASURE_MAX_CHIRPS ||
        in->period_samples < 3 || /* 0.4 of it must blank at least one sample */
        in->period_samples > CYRINX_MEASURE_MAX_CAPTURE_SAMPLES ||
        in->mask_count > CYRINX_MEASURE_MAX_CHIRPS || (in->mask_count > 0 && in->mask_arrivals == NULL))
        return false;
    for (uint32_t i = 0; i < in->mask_count; ++i)
        if (!isfinite(in->mask_arrivals[i]))
            return false;
    return cyrinx_measure_channel_ok(&in->recording, n);
}

/* The samples blanked around arrival `t` of the other shape: [int(t) - blank, int(t) + blank) within the
 * recording, as numpy clamps a slice. False when none are. */
static bool blanked_range(double t, uint64_t n, uint64_t *out_lo, uint64_t *out_hi) {
    const double lo = trunc(t) - CYRINX_MEASURE_CHIRP_BLANK_SAMPLES;
    const double hi = trunc(t) + CYRINX_MEASURE_CHIRP_BLANK_SAMPLES;
    if (hi <= 0.0 || lo >= (double)n)
        return false;
    *out_lo = lo > 0.0 ? (uint64_t)lo : 0;
    *out_hi = hi < (double)n ? (uint64_t)hi : n;
    return true;
}

static bool is_blanked(const cyrinx_measure_arrivals_input_t *input, uint64_t n, uint64_t i) {
    uint64_t lo = 0, hi = 0;
    for (uint32_t k = 0; k < input->mask_count; ++k)
        if (blanked_range(input->mask_arrivals[k], n, &lo, &hi) && i >= lo && i < hi)
            return true;
    return false;
}

cyrinx_abi_status_t cyrinx_measure_chirp_arrivals(const cyrinx_measure_arrivals_input_t *input,
                                                  const cyrinx_measure_allocator_t *allocator,
                                                  double *out_arrivals, size_t out_cap,
                                                  cyrinx_measure_arrivals_result_t *out_result) {
    uint64_t n = 0;
    cyrinx_measure_mem mem;
    if (input == NULL || out_arrivals == NULL || out_result == NULL || !arrivals_input_ok(input, &n) ||
        out_cap < input->max_count || !cyrinx_measure_mem_init(&mem, allocator) ||
        !cyrinx_abi_accepts(out_result, CYRINX_MEASURE_ARRIVALS_RESULT_V1_SIZE,
                            CYRINX_MEASURE_ARRIVALS_RESULT_ABI_VERSION))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    cyrinx_measure_arrivals_result_t r;
    memset(&r, 0, sizeof(r));
    r.struct_size = CYRINX_MEASURE_ARRIVALS_RESULT_V1_SIZE;
    r.abi_version = CYRINX_MEASURE_ARRIVALS_RESULT_ABI_VERSION;
    r.recording_samples = n;

    double *x = cyrinx_measure_alloc(&mem, (size_t)n, sizeof(double));
    if (x == NULL)
        return CYRINX_STATUS_ERR_INTERNAL;
    cyrinx_measure_channel_read(&input->recording, n, x);
    bool finite = true, nonzero = false, varies = false;
    for (uint64_t i = 0; i < n; ++i) {
        if (!isfinite(x[i])) {
            finite = false;
            continue;
        }
        nonzero = nonzero || x[i] != 0.0;
        varies = varies || x[i] != x[0];
    }
    if (!finite || n < CYRINX_MEASURE_CHIRP_V1_SAMPLES || !nonzero || !varies) {
        /* A constant recording's ends alone make a matched-filter peak; it holds no chirp. */
        r.validity = !finite                               ? CYRINX_MEASURE_INVALID_NONFINITE
                     : n < CYRINX_MEASURE_CHIRP_V1_SAMPLES ? CYRINX_MEASURE_INVALID_TOO_SHORT
                     : !nonzero                            ? CYRINX_MEASURE_INVALID_SILENT
                                                           : CYRINX_MEASURE_INVALID_NO_VARIATION;
        cyrinx_measure_free(&mem, x);
        memcpy(out_result, &r, sizeof(r));
        return CYRINX_STATUS_OK;
    }
    double *mf = cyrinx_measure_alloc(&mem, (size_t)n, sizeof(double));
    double *work = cyrinx_measure_alloc(&mem, (size_t)n, sizeof(double));
    bool ok = mf != NULL && work != NULL && envelope(&mem, x, n, input->shape, mf);
    cyrinx_measure_free(&mem, x);
    if (!ok) {
        cyrinx_measure_free(&mem, mf);
        cyrinx_measure_free(&mem, work);
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    /* Median (numpy: the mean of the two middle values for an even count). */
    memcpy(work, mf, (size_t)n * sizeof(double));
    qsort(work, (size_t)n, sizeof(double), compare_double);
    const double median = (n % 2) ? work[n / 2] : 0.5 * (work[n / 2 - 1] + work[n / 2]);
    r.envelope_median = median;
    r.strongest_peak = work[n - 1];
    const double floor = CYRINX_MEASURE_CHIRP_FLOOR_RATIO * median;

    memcpy(work, mf, (size_t)n * sizeof(double));
    for (uint32_t k = 0; k < input->mask_count; ++k) {
        uint64_t lo = 0, hi = 0;
        if (!blanked_range(input->mask_arrivals[k], n, &lo, &hi))
            continue;
        for (uint64_t i = lo; i < hi; ++i)
            work[i] = 0.0;
    }
    const uint64_t guard = (uint64_t)(0.4 * (double)input->period_samples);
    uint32_t found = 0;
    while (found < input->max_count) {
        uint64_t peak = 0;
        for (uint64_t i = 1; i < n; ++i)
            if (work[i] > work[peak])
                peak = i;
        if (work[peak] < floor || work[peak] == 0.0)
            break;
        const uint64_t blo = peak > guard ? peak - guard : 0, bhi = peak + guard < n ? peak + guard : n;
        if (peak < 2 || peak > n - 2) {
            /* At the recording's edge it cannot be placed between samples: pass over this chirp. */
            for (uint64_t i = blo; i < bhi; ++i)
                work[i] = 0.0;
            continue;
        }
        const uint64_t lookback = CYRINX_MEASURE_CHIRP_LOOKBACK_SAMPLES;
        const uint64_t lo = peak > lookback + 1 ? peak - lookback : 1;
        uint64_t first = peak;
        for (uint64_t i = lo; i < peak; ++i) {
            if (mf[i] >= CYRINX_MEASURE_CHIRP_FIRST_ARRIVAL_FRACTION * mf[peak] && mf[i] >= mf[i - 1] &&
                mf[i] >= mf[i + 1] && !is_blanked(input, n, i)) {
                first = i;
                break;
            }
        }
        const double a = mf[first - 1], b = mf[first], cc = mf[first + 1];
        /* Placed between samples only at a true peak, which the start of a stretch cleared above need not be,
         * with both neighbors outside the blanks. Then it moves by at most half a sample. */
        const bool placed =
            b >= a && b >= cc && !is_blanked(input, n, first - 1) && !is_blanked(input, n, first + 1);
        const double denom = placed ? a - 2.0 * b + cc : 0.0;
        out_arrivals[found++] = (double)first + (denom < 0.0 ? 0.5 * (a - cc) / denom : 0.0);
        for (uint64_t i = blo; i < bhi; ++i)
            work[i] = 0.0;
    }
    qsort(out_arrivals, found, sizeof(double), compare_double);
    r.count = found;
    r.validity = CYRINX_MEASURE_VALID;
    cyrinx_measure_free(&mem, mf);
    cyrinx_measure_free(&mem, work);
    memcpy(out_result, &r, sizeof(r));
    return CYRINX_STATUS_OK;
}

static bool assumptions_ok(const cyrinx_measure_range_assumptions_t *a) {
    return a != NULL && isfinite(a->temperature_c) && a->temperature_c > -273.15 &&
           isfinite(a->self_distance_a_m) && a->self_distance_a_m >= 0.0 && isfinite(a->self_distance_b_m) &&
           a->self_distance_b_m >= 0.0 && isfinite(a->max_clock_offset_ppm) && a->max_clock_offset_ppm >= 0.0;
}

static double speed_of_sound(double temperature_c) {
    return 331.3 * sqrt(1.0 + temperature_c / 273.15);
}

cyrinx_abi_status_t cyrinx_measure_two_way_range(double a_hears_a, double a_hears_b, double b_hears_a,
                                                 double b_hears_b,
                                                 const cyrinx_measure_range_assumptions_t *assumptions,
                                                 cyrinx_measure_range_result_t *out_result) {
    if (out_result == NULL || !assumptions_ok(assumptions) || !isfinite(a_hears_a) || !isfinite(a_hears_b) ||
        !isfinite(b_hears_a) || !isfinite(b_hears_b) ||
        !cyrinx_abi_accepts(out_result, CYRINX_MEASURE_RANGE_RESULT_V1_SIZE,
                            CYRINX_MEASURE_RANGE_RESULT_ABI_VERSION))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    cyrinx_measure_range_result_t r;
    memset(&r, 0, sizeof(r));
    r.struct_size = CYRINX_MEASURE_RANGE_RESULT_V1_SIZE;
    r.abi_version = CYRINX_MEASURE_RANGE_RESULT_ABI_VERSION;
    const double c = speed_of_sound(assumptions->temperature_c);
    const double fs = CYRINX_MEASURE_SAMPLE_RATE;
    const double gap_a = a_hears_b - a_hears_a, gap_b = b_hears_b - b_hears_a;
    r.speed_of_sound_m_s = c;
    r.self_distance_term_m = 0.5 * (assumptions->self_distance_a_m + assumptions->self_distance_b_m);
    r.distance_m = c / 2.0 * (gap_a - gap_b) / fs + r.self_distance_term_m;
    const double larger = fabs(gap_a) > fabs(gap_b) ? fabs(gap_a) : fabs(gap_b);
    r.clock_error_bound_m = c / 2.0 * assumptions->max_clock_offset_ppm * 1e-6 * larger / fs;
    r.pairs = 1;
    r.validity = CYRINX_MEASURE_VALID;
    memcpy(out_result, &r, sizeof(r));
    return CYRINX_STATUS_OK;
}

/* ---------------- Pairing ---------------- */

_Static_assert(sizeof(cyrinx_measure_beepbeep_input_t) == CYRINX_MEASURE_BEEPBEEP_INPUT_V1_SIZE,
               "beepbeep input v1 size");
_Static_assert(offsetof(cyrinx_measure_beepbeep_input_t, assumptions) == 48, "beepbeep input v1 layout");
_Static_assert(offsetof(cyrinx_measure_beepbeep_input_t, a_own) == 80, "beepbeep input v1 layout");
_Static_assert(offsetof(cyrinx_measure_beepbeep_input_t, b_other) == 104, "beepbeep input v1 layout");

/* numpy.median of n values (n >= 1); sorts `v` in place. */
static double median_of(double *v, size_t n) {
    qsort(v, n, sizeof(double), compare_double);
    return (n % 2) ? v[n / 2] : 0.5 * (v[n / 2 - 1] + v[n / 2]);
}

/* numpy.argmin(|v - x|): the first index of the smallest distance. */
static uint32_t nearest(const double *v, uint32_t n, double x) {
    uint32_t best = 0;
    for (uint32_t i = 1; i < n; ++i)
        if (fabs(v[i] - x) < fabs(v[best] - x))
            best = i;
    return best;
}

static bool list_ok(const double *v, uint32_t n, uint32_t min) {
    if (n < min || n > CYRINX_MEASURE_MAX_CHIRPS || v == NULL)
        return false;
    for (uint32_t i = 0; i < n; ++i)
        if (!isfinite(v[i]) || (i > 0 && v[i] < v[i - 1]))
            return false;
    return true;
}

/* rangefind.estimate's distances_for: the distances from one matching of B's
 * chirps across the two recordings (match_k[j] is the index in a_other of B's
 * chirp j, or -1). Writes them to dist and returns their count. */
static uint32_t distances_for(const cyrinx_measure_beepbeep_input_t *in, const int32_t *match_k, double c,
                              double self_term, double *dist, double *scratch) {
    const double fs = CYRINX_MEASURE_SAMPLE_RATE;
    uint32_t m = 0;
    for (uint32_t j = 0; j < in->b_own_count; ++j)
        if (match_k[j] >= 0)
            scratch[m++] = in->a_other[match_k[j]] - in->b_own[j];
    const double offset = median_of(scratch, m);
    /* candidates[i] = (t, residual), keyed by A's chirp i, in first-insertion order. */
    uint32_t order[CYRINX_MEASURE_MAX_CHIRPS];
    double cand_t[CYRINX_MEASURE_MAX_CHIRPS], cand_r[CYRINX_MEASURE_MAX_CHIRPS];
    bool present[CYRINX_MEASURE_MAX_CHIRPS] = {false};
    uint32_t keys = 0;
    for (uint32_t q = 0; q < in->b_other_count; ++q) {
        const double t = in->b_other[q];
        const uint32_t i = nearest(in->a_own, in->a_own_count, t + offset);
        if (!present[i]) {
            present[i] = true;
            order[keys++] = i;
        }
        cand_t[i] = t;
        cand_r[i] = in->a_own[i] - (t + offset);
    }
    for (uint32_t q = 0; q < keys; ++q)
        scratch[q] = cand_r[order[q]];
    const double typical = median_of(scratch, keys);
    const double lo = (double)in->min_separation_samples, hi = (double)in->a_period_samples;
    uint32_t count = 0;
    for (uint32_t j = 0; j < in->b_own_count; ++j) {
        if (match_k[j] < 0)
            continue;
        for (uint32_t q = 0; q < keys; ++q) {
            const uint32_t i = order[q];
            if (!(fabs(cand_r[i] - typical) < (double)in->consistency_samples))
                continue;
            const double on_a = in->a_other[match_k[j]] - in->a_own[i];
            const double on_b = in->b_own[j] - cand_t[i];
            if (!(lo < on_a && on_a < hi && lo < on_b && on_b < hi))
                continue;
            const double d = c / 2.0 * (on_a - on_b) / fs + self_term;
            if (CYRINX_MEASURE_RANGE_MIN_M < d && d < in->max_range_m)
                dist[count++] = d;
        }
    }
    return count;
}

cyrinx_abi_status_t cyrinx_measure_beepbeep(const cyrinx_measure_beepbeep_input_t *input,
                                            const cyrinx_measure_allocator_t *allocator,
                                            cyrinx_measure_range_result_t *out_result) {
    cyrinx_measure_mem mem;
    if (input == NULL || out_result == NULL || !cyrinx_measure_mem_init(&mem, allocator) ||
        !cyrinx_abi_accepts(input, CYRINX_MEASURE_BEEPBEEP_INPUT_V1_SIZE,
                            CYRINX_MEASURE_BEEPBEEP_INPUT_ABI_VERSION) ||
        !cyrinx_abi_accepts(out_result, CYRINX_MEASURE_RANGE_RESULT_V1_SIZE,
                            CYRINX_MEASURE_RANGE_RESULT_ABI_VERSION))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    if (!list_ok(input->a_own, input->a_own_count, 2) || !list_ok(input->a_other, input->a_other_count, 1) ||
        !list_ok(input->b_own, input->b_own_count, 2) || !list_ok(input->b_other, input->b_other_count, 1) ||
        input->consistency_samples < 1 || input->reserved0 != 0 ||
        input->min_separation_samples >= input->a_period_samples || !isfinite(input->max_range_m) ||
        input->max_range_m <= 0.0 || !assumptions_ok(&input->assumptions))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;

    /* At most one distance per (B chirp, A chirp) pairing. */
    const size_t cap = (size_t)CYRINX_MEASURE_MAX_CHIRPS * CYRINX_MEASURE_MAX_CHIRPS;
    double *dist = cyrinx_measure_alloc(&mem, cap, sizeof(double));
    double *scratch = cyrinx_measure_alloc(&mem, cap, sizeof(double));
    double *best = cyrinx_measure_alloc(&mem, cap, sizeof(double));
    if (dist == NULL || scratch == NULL || best == NULL) {
        cyrinx_measure_free(&mem, dist);
        cyrinx_measure_free(&mem, scratch);
        cyrinx_measure_free(&mem, best);
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    const double c = speed_of_sound(input->assumptions.temperature_c);
    const double self_term =
        0.5 * (input->assumptions.self_distance_a_m + input->assumptions.self_distance_b_m);
    uint32_t best_count = 0;
    int32_t match_k[CYRINX_MEASURE_MAX_CHIRPS];
    for (uint32_t h = 0; h < input->a_other_count; ++h) {
        for (uint32_t p = 0; p < input->b_own_count; ++p) {
            const double trial = input->a_other[h] - input->b_own[p];
            uint32_t matched = 0;
            for (uint32_t j = 0; j < input->b_own_count; ++j) {
                const double at = input->b_own[j] + trial;
                const uint32_t k = nearest(input->a_other, input->a_other_count, at);
                match_k[j] =
                    fabs(input->a_other[k] - at) < (double)input->consistency_samples ? (int32_t)k : -1;
                matched += match_k[j] >= 0 ? 1u : 0u;
            }
            /* A matching seen before gives the same distances, so it cannot win again. */
            if (matched < 2)
                continue;
            const uint32_t found = distances_for(input, match_k, c, self_term, dist, scratch);
            if (found > best_count) {
                best_count = found;
                memcpy(best, dist, found * sizeof(double));
            }
        }
    }
    cyrinx_measure_range_result_t r;
    memset(&r, 0, sizeof(r));
    r.struct_size = CYRINX_MEASURE_RANGE_RESULT_V1_SIZE;
    r.abi_version = CYRINX_MEASURE_RANGE_RESULT_ABI_VERSION;
    r.speed_of_sound_m_s = c;
    r.self_distance_term_m = self_term;
    if (best_count == 0) {
        r.validity = CYRINX_MEASURE_NOT_APPLICABLE;
    } else {
        r.validity = CYRINX_MEASURE_VALID;
        r.pairs = best_count;
        r.distance_m = median_of(best, best_count); /* sorts best */
        r.spread_m = best[best_count - 1] - best[0];
        /* Every gap used is shorter than A's period. */
        r.clock_error_bound_m = c / 2.0 * input->assumptions.max_clock_offset_ppm * 1e-6 *
                                (double)input->a_period_samples / CYRINX_MEASURE_SAMPLE_RATE;
    }
    cyrinx_measure_free(&mem, dist);
    cyrinx_measure_free(&mem, scratch);
    cyrinx_measure_free(&mem, best);
    memcpy(out_result, &r, sizeof(r));
    return CYRINX_STATUS_OK;
}
