/* Cyrinx canonical link measurements (C3-20a): the clock offset between two
 * devices, through the estimator the clock-corrected batch receiver uses. See
 * cyrinx/cyrinx_measure.h. */
#include "cyrinx_measure_internal.h"

#include <math.h>
#include <string.h>

#include "cyrinx_bulk_internal.h"
#include "cyrinx_profiles_internal.h"

_Static_assert(sizeof(cyrinx_measure_clock_result_t) == CYRINX_MEASURE_CLOCK_RESULT_V1_SIZE,
               "clock result v1 size");
_Static_assert(offsetof(cyrinx_measure_clock_result_t, ppm) == 24, "clock result v1 layout");
_Static_assert(offsetof(cyrinx_measure_clock_result_t, effective_bin_fraction) == 40,
               "clock result v1 layout");

/* Below this the codec's correction loop applies nothing (cyrinx_bulk.c
 * CYRINX_CLOCK_MIN_APPLY_PPM); the measurement follows the same loop. */
#define MIN_APPLY_PPM 0.05

cyrinx_abi_status_t cyrinx_measure_internal_clock_offset_config(const cyrinx_bulk_config *cfg,
                                                                const cyrinx_measure_channel_t *recording,
                                                                double max_abs_ppm,
                                                                const cyrinx_measure_allocator_t *allocator,
                                                                cyrinx_measure_clock_result_t *out_result) {
    uint64_t n = 0;
    cyrinx_measure_mem mem;
    cyrinx_bulk_geometry g;
    if (cfg == NULL || recording == NULL || out_result == NULL || !isfinite(max_abs_ppm) ||
        max_abs_ppm <= 0.0 || max_abs_ppm > CYRINX_MEASURE_MAX_CLOCK_PPM ||
        !cyrinx_measure_channel_ok(recording, &n) || !cyrinx_measure_mem_init(&mem, allocator) ||
        cyrinx_bulk_compute_geometry(cfg, &g) != 0 || g.frame_samples <= 0 ||
        !cyrinx_abi_accepts(out_result, CYRINX_MEASURE_CLOCK_RESULT_V1_SIZE,
                            CYRINX_MEASURE_CLOCK_RESULT_ABI_VERSION))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;

    cyrinx_measure_clock_result_t r;
    memset(&r, 0, sizeof(r));
    r.struct_size = CYRINX_MEASURE_CLOCK_RESULT_V1_SIZE;
    r.abi_version = CYRINX_MEASURE_CLOCK_RESULT_ABI_VERSION;
    r.recording_samples = n;

    float *x = cyrinx_measure_alloc(&mem, (size_t)n, sizeof(float));
    float *work = cyrinx_measure_alloc(&mem, (size_t)n, sizeof(float));
    if (x == NULL || work == NULL) {
        cyrinx_measure_free(&mem, x);
        cyrinx_measure_free(&mem, work);
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    const float *p = recording->samples + recording->first_sample;
    bool finite = true, nonzero = false, varies = false;
    for (uint64_t i = 0; i < n; ++i) {
        x[i] = p[i * recording->stride];
        if (!isfinite(x[i])) {
            finite = false;
            continue;
        }
        nonzero = nonzero || x[i] != 0.0f;
        varies = varies || x[i] != x[0];
    }
    cyrinx_abi_status_t status = CYRINX_STATUS_OK;
    if (!finite) {
        r.validity = CYRINX_MEASURE_INVALID_NONFINITE;
    } else if (n < (uint64_t)g.frame_samples) {
        r.validity = CYRINX_MEASURE_INVALID_TOO_SHORT;
    } else if (!nonzero) {
        r.validity = CYRINX_MEASURE_INVALID_SILENT;
    } else if (!varies) {
        r.validity = CYRINX_MEASURE_INVALID_NO_VARIATION;
    } else {
        /* cyrinx_internal_clock_correct's loop, with the first pass's evidence
         * checked and a resource failure kept apart from a missing frame. */
        const float *current = x;
        double total = 0.0;
        for (int pass = 0; pass < CYRINX_MEASURE_CLOCK_PASSES && status == CYRINX_STATUS_OK; ++pass) {
            double step = 0.0, coherence = 0.0;
            cyrinx_internal_clock_evidence evidence = {0, 0.0};
            int e = cyrinx_internal_estimate_clock_offset_evidence(
                cfg, current, (size_t)n, max_abs_ppm, &step, &coherence, pass == 0 ? &evidence : NULL);
            if (e == -2) {
                status = CYRINX_STATUS_ERR_INTERNAL;
                break;
            }
            if (e != 0) {
                if (pass == 0)
                    r.validity = CYRINX_MEASURE_NOT_APPLICABLE; /* no frame of this geometry fits */
                break;
            }
            if (pass == 0) {
                r.coherence = coherence;
                r.effective_bin_fraction =
                    evidence.used_bins > 0 ? evidence.effective_bins / (double)evidence.used_bins : 0.0;
                if (r.effective_bin_fraction < CYRINX_MEASURE_CLOCK_MIN_EFFECTIVE_BIN_FRACTION ||
                    r.coherence < CYRINX_MEASURE_CLOCK_MIN_COHERENCE) {
                    /* A tone (few bins) or noise (no coherence), not the frame's training. */
                    r.validity = CYRINX_MEASURE_NOT_APPLICABLE;
                    break;
                }
                r.validity = CYRINX_MEASURE_VALID;
            }
            r.passes = (uint32_t)pass + 1u;
            total += step;
            if (fabs(total) < MIN_APPLY_PPM) {
                current = x;
                break;
            }
            /* Always from the original, so filter error does not compound. */
            if (cyrinx_internal_clock_resample(x, (size_t)n, total, work, (size_t)n) < 0) {
                status = CYRINX_STATUS_ERR_INTERNAL;
                break;
            }
            current = work;
            if (fabs(step) < MIN_APPLY_PPM)
                break;
        }
        if (r.validity == CYRINX_MEASURE_VALID) {
            r.ppm = current == x ? 0.0 : total;
        } else {
            r.coherence = 0.0;
            r.effective_bin_fraction = 0.0;
            r.passes = 0;
        }
    }
    cyrinx_measure_free(&mem, x);
    cyrinx_measure_free(&mem, work);
    if (status == CYRINX_STATUS_OK)
        memcpy(out_result, &r, sizeof(r));
    return status;
}

cyrinx_abi_status_t cyrinx_measure_clock_offset(const cyrinx_profile_v2_t *profile,
                                                const cyrinx_measure_channel_t *recording, double max_abs_ppm,
                                                const cyrinx_measure_allocator_t *allocator,
                                                cyrinx_measure_clock_result_t *out_result) {
    if (profile == NULL || cyrinx_profile_v2_validate(profile) != CYRINX_STATUS_OK)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    cyrinx_profile_t view;
    cyrinx_bulk_config cfg;
    cyrinx_internal_profile_v1_view(profile, &view);
    if (cyrinx_internal_profile_to_bulk_config(&view, &cfg) != CYRINX_STATUS_OK)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    return cyrinx_measure_internal_clock_offset_config(&cfg, recording, max_abs_ppm, allocator, out_result);
}
