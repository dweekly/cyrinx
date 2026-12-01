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
        double first = 0.0, coherence = 0.0, total = 0.0;
        if (cyrinx_internal_estimate_clock_offset(cfg, x, (size_t)n, max_abs_ppm, &first, &coherence) != 0) {
            /* No frame of this geometry fits the recording. */
            r.validity = CYRINX_MEASURE_NOT_APPLICABLE;
        } else {
            int applied = cyrinx_internal_clock_correct(cfg, x, (size_t)n, max_abs_ppm,
                                                        CYRINX_MEASURE_CLOCK_PASSES, work, &total);
            if (applied < 0) {
                status = CYRINX_STATUS_ERR_INTERNAL;
            } else {
                r.validity = CYRINX_MEASURE_VALID;
                r.passes = CYRINX_MEASURE_CLOCK_PASSES;
                r.ppm = applied == 1 ? total : 0.0;
                r.coherence = coherence;
            }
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
