/* Cyrinx canonical link measurements (C3-20a): delay spread by Lundeby
 * truncation and the energy arriving after candidate guards. A port of
 * scratch/garage/delay_spread.py measure() and band_spread.guard_ratio_db; see
 * cyrinx/cyrinx_measure.h. */
#include "cyrinx_measure_internal.h"

#include <float.h>
#include <math.h>
#include <string.h>

_Static_assert(sizeof(cyrinx_measure_decay_reading_t) == 40, "decay reading v1 size");
_Static_assert(sizeof(cyrinx_measure_decay_result_t) == CYRINX_MEASURE_DECAY_RESULT_V1_SIZE,
               "decay result v1 size");
_Static_assert(offsetof(cyrinx_measure_decay_result_t, horizon_ms) == 32, "decay result v1 layout");
_Static_assert(offsetof(cyrinx_measure_decay_result_t, readings) == 88, "decay result v1 layout");
_Static_assert(sizeof(cyrinx_measure_guard_energy_t) == 40, "guard energy v1 size");

static const double thresholds_db[CYRINX_MEASURE_DECAY_THRESHOLDS] = {-10.0, -15.0, -20.0};

/* Crossing times (ms) of an already backward-integrated curve `remaining` of
 * length n, exactly as delay_spread._crossings_from_remaining (and so
 * freqresp.delay_spread): normalize to the curve's start, take the first
 * sample below threshold + offset, or the window length when none is. */
static void crossings(const double *remaining, uint64_t n, double offset_db, double out_ms[3],
                      uint64_t out_index[3]) {
    const double sr = CYRINX_MEASURE_SAMPLE_RATE;
    const double start = remaining[0] + 1e-300;
    for (int t = 0; t < 3; ++t) {
        const double limit = thresholds_db[t] + offset_db;
        uint64_t at = n;
        for (uint64_t i = 0; i < n; ++i) {
            if (10.0 * log10(remaining[i] / start + 1e-300) < limit) {
                at = i;
                break;
            }
        }
        out_ms[t] = (double)at / sr * 1000.0;
        if (out_index != NULL)
            out_index[t] = at;
    }
}

/* Backward integral of x^2 over its first n samples into `remaining`. */
static void backward_energy(const double *x, uint64_t n, double *remaining) {
    double acc = 0.0;
    for (uint64_t i = n; i-- > 0;) {
        acc += x[i] * x[i];
        remaining[i] = acc;
    }
}

static void crossings_of(const double *x, uint64_t n, double *work, double out_ms[3]) {
    backward_energy(x, n, work);
    crossings(work, n, 0.0, out_ms, NULL);
}

/* delay_spread._fit_decay. Returns false when the response offers no decay
 * above the noise margin long enough to regress. */
static bool fit_decay(const double *tail, uint64_t n, double noise_power, double *energy_db, double *slope,
                      double *intercept, double *fit_start_ms, double *fit_end_ms) {
    const uint64_t block = CYRINX_MEASURE_DECAY_SMOOTHING_SAMPLES;
    const uint64_t blocks = n / block;
    if (blocks < CYRINX_MEASURE_DECAY_MIN_REGRESSION_BLOCKS)
        return false;
    const double floor_db = 10.0 * log10(noise_power > 1e-300 ? noise_power : 1e-300);
    uint64_t usable = 0, last = 0;
    for (uint64_t b = 0; b < blocks; ++b) {
        double e = 0.0;
        for (uint64_t k = 0; k < block; ++k)
            e += tail[b * block + k] * tail[b * block + k];
        e /= (double)block;
        energy_db[b] = 10.0 * log10(e > 1e-300 ? e : 1e-300);
        if (energy_db[b] > floor_db + CYRINX_MEASURE_DECAY_NOISE_MARGIN_DB) {
            usable++;
            last = b;
        }
    }
    if (usable < CYRINX_MEASURE_DECAY_MIN_REGRESSION_BLOCKS)
        return false;
    /* Least-squares line through (block centre in ms, energy dB) for blocks 0..last. */
    const double ms_per_block = (double)block * 1000.0 / CYRINX_MEASURE_SAMPLE_RATE;
    const double m = (double)(last + 1);
    double st = 0.0, sy = 0.0;
    for (uint64_t b = 0; b <= last; ++b) {
        st += ((double)b + 0.5) * ms_per_block;
        sy += energy_db[b];
    }
    const double mt = st / m, my = sy / m;
    double stt = 0.0, sty = 0.0;
    for (uint64_t b = 0; b <= last; ++b) {
        const double dt = ((double)b + 0.5) * ms_per_block - mt;
        stt += dt * dt;
        sty += dt * (energy_db[b] - my);
    }
    if (stt <= 0.0)
        return false;
    *slope = sty / stt;
    *intercept = my - *slope * mt;
    if (-*slope < CYRINX_MEASURE_DECAY_MIN_SLOPE_DB_PER_MS)
        return false;
    *fit_start_ms = 0.5 * ms_per_block;
    *fit_end_ms = ((double)last + 0.5) * ms_per_block;
    return true;
}

static void all_readings(cyrinx_measure_decay_result_t *r, uint32_t validity) {
    r->validity = validity;
    for (int t = 0; t < 3; ++t) {
        memset(&r->readings[t], 0, sizeof(r->readings[t]));
        r->readings[t].validity = validity;
        r->readings[t].threshold_db = thresholds_db[t];
    }
}

static double min3(double a, double b, double c) {
    return a < b ? (a < c ? a : c) : (b < c ? b : c);
}

static double max3(double a, double b, double c) {
    return a > b ? (a > c ? a : c) : (b > c ? b : c);
}

static cyrinx_abi_status_t delay_spread_mem(const cyrinx_measure_mem *mem, const double *tail,
                                            size_t tail_samples, double noise_power, uint32_t support,
                                            double horizon_ms, cyrinx_measure_decay_result_t *out_result) {
    if (tail == NULL || out_result == NULL || tail_samples > CYRINX_MEASURE_MAX_CAPTURE_SAMPLES ||
        !isfinite(noise_power) || noise_power < 0.0 || !isfinite(horizon_ms) || horizon_ms < 0.0 ||
        (support != CYRINX_MEASURE_SUPPORT_OK && support != CYRINX_MEASURE_SUPPORT_RECORDING_ENDED_EARLY))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    if (!cyrinx_abi_accepts(out_result, CYRINX_MEASURE_DECAY_RESULT_V1_SIZE,
                            CYRINX_MEASURE_DECAY_RESULT_ABI_VERSION))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;

    cyrinx_measure_decay_result_t r;
    memset(&r, 0, sizeof(r));
    r.struct_size = CYRINX_MEASURE_DECAY_RESULT_V1_SIZE;
    r.abi_version = CYRINX_MEASURE_DECAY_RESULT_ABI_VERSION;
    r.support = support;
    r.tail_samples = tail_samples;
    r.horizon_ms = horizon_ms;
    r.noise_power = noise_power;
    const uint64_t n = tail_samples;

    bool finite = true, energetic = false;
    double total = 0.0;
    for (uint64_t i = 0; i < n; ++i) {
        if (!isfinite(tail[i])) {
            finite = false;
            break;
        }
        total += tail[i] * tail[i];
    }
    /* Silent means no integrated energy: samples whose squares all underflow
     * leave no energy curve to cross (delay_spread.measure says the same). */
    energetic = total > 0.0;
    /* Energy that overflows a double cannot be integrated either. */
    if (!isfinite(total))
        finite = false;
    if (!finite || n < 2 || !energetic) {
        all_readings(&r, !finite
                             ? CYRINX_MEASURE_INVALID_NONFINITE
                             : (n < 2 ? CYRINX_MEASURE_INVALID_TOO_SHORT : CYRINX_MEASURE_INVALID_SILENT));
        memcpy(out_result, &r, sizeof(r));
        return CYRINX_STATUS_OK;
    }

    double *work = cyrinx_measure_alloc(mem, (size_t)n, sizeof(double));
    double *corrected = cyrinx_measure_alloc(mem, (size_t)n, sizeof(double));
    double *energy_db =
        cyrinx_measure_alloc(mem, (size_t)(n / CYRINX_MEASURE_DECAY_SMOOTHING_SAMPLES + 1), sizeof(double));
    if (work == NULL || corrected == NULL || energy_db == NULL) {
        cyrinx_measure_free(mem, work);
        cyrinx_measure_free(mem, corrected);
        cyrinx_measure_free(mem, energy_db);
        return CYRINX_STATUS_ERR_INTERNAL;
    }

    const double sr = CYRINX_MEASURE_SAMPLE_RATE;
    r.noise_fraction = noise_power * (double)n / (total > 1e-300 ? total : 1e-300);
    const bool negligible = r.noise_fraction < CYRINX_MEASURE_DECAY_NEGLIGIBLE_NOISE_FRACTION;
    uint64_t used = n;
    bool truncated = false;
    bool done = false;
    if (!negligible) {
        double slope = 0.0, intercept = 0.0, start_ms = 0.0, end_ms = 0.0;
        if (!fit_decay(tail, n, noise_power, energy_db, &slope, &intercept, &start_ms, &end_ms)) {
            all_readings(&r, CYRINX_MEASURE_UNSUPPORTED_FIT);
            done = true;
        } else {
            r.fit_slope_db_per_ms = slope;
            r.fit_start_ms = start_ms;
            r.fit_end_ms = end_ms;
            const double floor_db = 10.0 * log10(noise_power > 1e-300 ? noise_power : 1e-300);
            double cross = (floor_db + CYRINX_MEASURE_DECAY_NOISE_MARGIN_DB - intercept) / slope;
            double window_ms = 1000.0 * (double)n / sr;
            double t_ms = cross > 0.0 ? cross : 0.0;
            if (t_ms > window_ms)
                t_ms = window_ms;
            r.truncation_ms = t_ms;
            uint64_t cut = (uint64_t)(t_ms * sr / 1000.0);
            if (cut < CYRINX_MEASURE_DECAY_MIN_REGRESSION_BLOCKS) {
                all_readings(&r, CYRINX_MEASURE_NOISE_LIMITED);
                done = true;
            } else {
                used = cut;
                truncated = true;
            }
        }
    }

    if (!done) {
        r.truncated = truncated ? 1u : 0u;
        double primary[3], lower[3], upper[3], denoised[3], shorter[3], longer[3];
        uint64_t primary_index[3];
        backward_energy(tail, used, work);
        crossings(work, used, 0.0, primary, primary_index);
        crossings(work, used, -CYRINX_MEASURE_DECAY_THRESHOLD_SENSITIVITY_DB, lower, NULL);
        crossings(work, used, CYRINX_MEASURE_DECAY_THRESHOLD_SENSITIVITY_DB, upper, NULL);
        for (uint64_t i = 0; i < used; ++i) {
            double c = work[i] - noise_power * (double)(used - i);
            corrected[i] = c > 1e-300 ? c : 1e-300;
        }
        crossings(corrected, used, 0.0, denoised, NULL);
        if (truncated) {
            uint64_t span = (uint64_t)(0.1 * (double)used);
            if (span < 1)
                span = 1;
            uint64_t short_len = used > span ? used - span : 0;
            if (short_len < CYRINX_MEASURE_DECAY_MIN_REGRESSION_BLOCKS)
                short_len = CYRINX_MEASURE_DECAY_MIN_REGRESSION_BLOCKS;
            uint64_t long_len = used + span < n ? used + span : n;
            crossings_of(tail, short_len, work, shorter);
            crossings_of(tail, long_len, work, longer);
        } else {
            memcpy(shorter, primary, sizeof(primary));
            memcpy(longer, primary, sizeof(primary));
        }
        bool any = false;
        uint32_t first_state = 0;
        bool uniform = true;
        for (int t = 0; t < 3; ++t) {
            cyrinx_measure_decay_reading_t *rd = &r.readings[t];
            rd->threshold_db = thresholds_db[t];
            const double v = primary[t];
            /* On the window's last sample or not reached at all (delay_spread.py:
             * value >= observed_ms - one sample), compared by index so rounding
             * cannot move the boundary with the window length. */
            const bool at_edge = primary_index[t] + 1 >= used;
            if (at_edge) {
                rd->validity = (!truncated && support == CYRINX_MEASURE_SUPPORT_OK)
                                   ? CYRINX_MEASURE_UNRESOLVED_AT_HORIZON
                                   : CYRINX_MEASURE_WINDOW_LIMITED;
            } else {
                rd->validity = CYRINX_MEASURE_VALID;
                rd->truncated = truncated ? 1u : 0u;
                rd->ms = v;
                double lo = min3(v, shorter[t], longer[t]), hi = max3(v, shorter[t], longer[t]);
                lo = min3(lo, lower[t], upper[t]);
                hi = max3(hi, lower[t], upper[t]);
                rd->ms_low = lo < denoised[t] ? lo : denoised[t];
                rd->ms_high = hi > denoised[t] ? hi : denoised[t];
                any = true;
            }
            if (t == 0)
                first_state = rd->validity;
            else if (rd->validity != first_state)
                uniform = false;
        }
        /* delay_spread.measure: OK when any threshold has a figure; otherwise the
         * single state they share, or WINDOW_LIMITED when they differ. */
        r.validity = any ? CYRINX_MEASURE_VALID : (uniform ? first_state : CYRINX_MEASURE_WINDOW_LIMITED);
    }

    cyrinx_measure_free(mem, work);
    cyrinx_measure_free(mem, corrected);
    cyrinx_measure_free(mem, energy_db);
    memcpy(out_result, &r, sizeof(r));
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_measure_delay_spread(const double *tail, size_t tail_samples, double noise_power,
                                                uint32_t support, double horizon_ms,
                                                const cyrinx_measure_allocator_t *allocator,
                                                cyrinx_measure_decay_result_t *out_result) {
    cyrinx_measure_mem mem;
    if (!cyrinx_measure_mem_init(&mem, allocator))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    return delay_spread_mem(&mem, tail, tail_samples, noise_power, support, horizon_ms, out_result);
}

/* x scaled by 2^-exponent, squared; 0 when |x| is under the peak by more than
 * 2^-510 (energy about 3,070 dB down), so the cutoff is relative to the peak
 * and every square kept is a normal double. ldexp applies the exponent to the
 * sample itself, so no multiplier overflows for a subnormal peak. */
static double scaled_square(double x, int exponent, double cutoff) {
    if (!(fabs(x) >= cutoff))
        return 0.0;
    const double y = ldexp(x, -exponent);
    return y * y;
}

static void guard_energy_core(const double *tail, uint64_t n, double noise_power, const uint32_t *guards,
                              uint32_t guard_count, cyrinx_measure_guard_energy_t *out) {
    /* Every output is a ratio of energies, so the samples are scaled by a
     * power of two that brings the peak near 1 (exact: no rounding) before
     * squaring, and the results do not depend on the recording's gain beyond
     * rounding. A sample more than 2^-510 under the peak in amplitude (about
     * 3,070 dB in energy) is outside the measurable range: it counts as zero,
     * and a late share whose sum is zero while such samples are present is
     * NOISE_LIMITED, never a valid zero. */
    double peak = 0.0;
    for (uint64_t i = 0; i < n; ++i)
        if (fabs(tail[i]) > peak)
            peak = fabs(tail[i]);
    int exponent = 0;
    if (peak > 0.0)
        (void)frexp(peak, &exponent);
    const double cutoff = ldexp(peak, -510);
    noise_power = ldexp(noise_power, -2 * exponent);
#define SQ(x) scaled_square((x), exponent, cutoff)
    bool unresolved = false;
    uint64_t last_unresolved = 0;
    double total = 0.0;
    for (uint64_t i = 0; i < n; ++i) {
        total += SQ(tail[i]);
        if (tail[i] != 0.0 && SQ(tail[i]) == 0.0) {
            unresolved = true;
            last_unresolved = i;
        }
    }
    for (uint32_t g = 0; g < guard_count; ++g) {
        cyrinx_measure_guard_energy_t e;
        memset(&e, 0, sizeof(e));
        const uint64_t guard = guards[g];
        e.guard_samples = guards[g];
        if (guard >= n) {
            e.validity = CYRINX_MEASURE_WINDOW_LIMITED;
            e.ser_validity = CYRINX_MEASURE_WINDOW_LIMITED;
            out[g] = e;
            continue;
        }
        /* Late energy after the guard, measured from the main tap. */
        double late = 0.0;
        for (uint64_t i = guard; i < n; ++i)
            late += SQ(tail[i]);
        /* Energy above the noise must exceed what summation error alone could
         * leave behind: a response sitting at the floor is noise-limited, not a
         * zero late share. */
        const double roundoff = CYRINX_MEASURE_ENERGY_ROUNDOFF * (total + noise_power * (double)n);
        const double total_c = total - noise_power * (double)n;
        const double late_c = late - noise_power * (double)(n - guard);
        e.late_fraction_raw = total > 0.0 ? late / total : 0.0;
        if (total_c <= roundoff) {
            e.validity = CYRINX_MEASURE_NOISE_LIMITED;
        } else {
            e.validity = CYRINX_MEASURE_VALID;
            /* late is summed on its own, so its tolerance scales with the late
             * energy, not the whole window's (a tiny echo after a strong tap). */
            const double late_roundoff =
                CYRINX_MEASURE_ENERGY_ROUNDOFF * (late + noise_power * (double)(n - guard));
            e.late_fraction = late_c > late_roundoff ? late_c / total_c : 0.0;
            if (e.late_fraction > 1.0)
                e.late_fraction = 1.0;
            if (late == 0.0 && unresolved && last_unresolved >= guard)
                e.validity = CYRINX_MEASURE_NOISE_LIMITED; /* late energy below the measurable range */
        }
        /* band_spread.guard_ratio_db: the best guard-long window against the rest. */
        double window = 0.0, best = 0.0;
        uint64_t best_start = 0;
        for (uint64_t i = 0; i < guard; ++i)
            window += SQ(tail[i]);
        best = window;
        for (uint64_t i = guard; i < n; ++i) {
            window += SQ(tail[i]) - SQ(tail[i - guard]);
            if (window > best) {
                best = window;
                best_start = i - guard + 1u;
            }
        }
        /* The energy outside the best window is summed directly, not taken as
         * total - best: a quiet echo after a strong tap would otherwise vanish
         * into the subtraction's roundoff. Its tolerance scales with its own
         * energy and expected noise. */
        double inside = 0.0, outside = 0.0;
        for (uint64_t i = 0; i < n; ++i) {
            if (i >= best_start && i < best_start + guard)
                inside += SQ(tail[i]);
            else
                outside += SQ(tail[i]);
        }
        const double inside_c = inside - noise_power * (double)guard;
        const double outside_c = outside - noise_power * (double)(n - guard);
        const double inside_roundoff =
            CYRINX_MEASURE_ENERGY_ROUNDOFF * (inside + noise_power * (double)guard);
        const double outside_roundoff =
            CYRINX_MEASURE_ENERGY_ROUNDOFF * (outside + noise_power * (double)(n - guard));
        if (inside_c <= inside_roundoff || outside_c <= outside_roundoff) {
            e.ser_validity = CYRINX_MEASURE_NOISE_LIMITED;
        } else {
            e.ser_validity = CYRINX_MEASURE_VALID;
            e.signal_to_echo_db = 10.0 * (log10(inside_c) - log10(outside_c)); /* no quotient overflow */
        }
        out[g] = e;
    }
}
#undef SQ

cyrinx_abi_status_t cyrinx_measure_guard_energy(const double *tail, size_t tail_samples, double noise_power,
                                                const uint32_t *guards, uint32_t guard_count,
                                                cyrinx_measure_guard_energy_t *out) {
    if (tail == NULL || guards == NULL || out == NULL || tail_samples < 1 ||
        tail_samples > CYRINX_MEASURE_MAX_CAPTURE_SAMPLES || guard_count < 1 ||
        guard_count > CYRINX_MEASURE_MAX_GUARDS || !isfinite(noise_power) || noise_power < 0.0)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    for (uint32_t g = 0; g < guard_count; ++g)
        if (guards[g] < 1)
            return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    double total = 0.0;
    for (size_t i = 0; i < tail_samples; ++i) {
        if (!isfinite(tail[i]))
            return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
        total += tail[i] * tail[i];
    }
    if (!isfinite(total))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    guard_energy_core(tail, tail_samples, noise_power, guards, guard_count, out);
    return CYRINX_STATUS_OK;
}

/* ---------------- Policy: guard recommendation ---------------- */

_Static_assert(sizeof(cyrinx_measure_guard_policy_input_t) == CYRINX_MEASURE_GUARD_POLICY_INPUT_V1_SIZE,
               "guard policy input v1 size");
_Static_assert(offsetof(cyrinx_measure_guard_policy_input_t, guards) == 32, "guard policy input v1 layout");
_Static_assert(sizeof(cyrinx_measure_guard_policy_result_t) == CYRINX_MEASURE_GUARD_POLICY_RESULT_V1_SIZE,
               "guard policy result v1 size");

cyrinx_abi_status_t cyrinx_measure_guard_policy(const cyrinx_measure_guard_policy_input_t *input,
                                                cyrinx_measure_guard_policy_result_t *out_result) {
    if (input == NULL || out_result == NULL ||
        !cyrinx_abi_accepts(input, CYRINX_MEASURE_GUARD_POLICY_INPUT_V1_SIZE,
                            CYRINX_MEASURE_GUARD_POLICY_INPUT_ABI_VERSION) ||
        !cyrinx_abi_accepts(out_result, CYRINX_MEASURE_GUARD_POLICY_RESULT_V1_SIZE,
                            CYRINX_MEASURE_GUARD_POLICY_RESULT_ABI_VERSION))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    if (input->policy_version != CYRINX_MEASURE_GUARD_POLICY_V1 || input->guard_count < 1 ||
        input->guard_count > CYRINX_MEASURE_MAX_GUARDS || input->reserved0 != 0 ||
        !isfinite(input->max_late_fraction) || input->max_late_fraction < 0.0 ||
        input->max_late_fraction >= 1.0 ||
        (input->support != CYRINX_MEASURE_SUPPORT_OK &&
         input->support != CYRINX_MEASURE_SUPPORT_RECORDING_ENDED_EARLY))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    for (uint32_t g = 0; g < input->guard_count; ++g) {
        const cyrinx_measure_guard_energy_t *e = &input->guards[g];
        if (e->guard_samples < 1 || e->reserved0 != 0)
            return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
        if (e->validity == CYRINX_MEASURE_VALID &&
            (!isfinite(e->late_fraction) || e->late_fraction < 0.0 || e->late_fraction > 1.0))
            return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
        for (uint32_t h = 0; h < g; ++h)
            if (input->guards[h].guard_samples == e->guard_samples)
                return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }

    cyrinx_measure_guard_policy_result_t r;
    memset(&r, 0, sizeof(r));
    r.struct_size = CYRINX_MEASURE_GUARD_POLICY_RESULT_V1_SIZE;
    r.abi_version = CYRINX_MEASURE_GUARD_POLICY_RESULT_ABI_VERSION;
    r.policy_version = CYRINX_MEASURE_GUARD_POLICY_V1;
    r.max_late_fraction = input->max_late_fraction;
    /* Ascending order without sorting the caller's array: repeatedly take the
     * smallest guard larger than the last one taken. */
    uint32_t last = 0;
    bool recommended = false, any_valid = false;
    double smallest = 1.0;
    for (uint32_t step = 0; step < input->guard_count; ++step) {
        const cyrinx_measure_guard_energy_t *next = NULL;
        for (uint32_t g = 0; g < input->guard_count; ++g) {
            const cyrinx_measure_guard_energy_t *e = &input->guards[g];
            if (e->guard_samples > last && (next == NULL || e->guard_samples < next->guard_samples))
                next = e;
        }
        last = next->guard_samples;
        if (next->validity != CYRINX_MEASURE_VALID) {
            r.candidates_skipped++;
            continue;
        }
        r.candidates_valid++;
        if (!any_valid || next->late_fraction < smallest)
            smallest = next->late_fraction;
        any_valid = true;
        if (!recommended && next->late_fraction <= input->max_late_fraction) {
            recommended = true;
            r.guard_samples = next->guard_samples;
            r.late_fraction = next->late_fraction;
        }
    }
    if (input->support != CYRINX_MEASURE_SUPPORT_OK || !any_valid) {
        r.decision = CYRINX_MEASURE_GUARD_INSUFFICIENT_EVIDENCE;
        r.guard_samples = 0;
        r.late_fraction = 0.0;
    } else if (!recommended) {
        r.decision = CYRINX_MEASURE_GUARD_NONE_MEETS_THRESHOLD;
        r.late_fraction = smallest;
    } else {
        r.decision = CYRINX_MEASURE_GUARD_RECOMMENDED;
    }
    memcpy(out_result, &r, sizeof(r));
    return CYRINX_STATUS_OK;
}
