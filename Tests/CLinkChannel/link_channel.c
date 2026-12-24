/* Test-only. See include/link_channel.h. */
#include "link_channel.h"

#include <stdbool.h>

/* The same result on every machine: never fuse a multiply and an add. */
#pragma STDC FP_CONTRACT OFF

static bool is_lost(const cyrinx_test_lost_span_t *lost, size_t lost_count, int64_t i) {
    for (size_t k = 0; k < lost_count; ++k) {
        if (i >= lost[k].first && i < lost[k].end) {
            return true;
        }
    }
    return false;
}

/* The far end's rendering at fractional position `t` of its clock, 0 outside what exists. */
static float far_sample(const cyrinx_test_link_air_t *air, const cyrinx_test_lost_span_t *lost,
                        size_t lost_count, double t) {
    if (t < 0) {
        return 0;
    }
    int64_t i = (int64_t)t;
    if (i + 1 >= air->far_count || is_lost(lost, lost_count, i) || is_lost(lost, lost_count, i + 1)) {
        return 0;
    }
    float fraction = (float)(t - (double)i);
    return air->far[i] * (1 - fraction) + air->far[i + 1] * fraction;
}

void cyrinx_test_link_capture(const cyrinx_test_link_air_t *air, const cyrinx_test_lost_span_t *lost,
                              size_t lost_count, int64_t start, int64_t count, float *out) {
    for (int64_t k = 0; k < count; ++k) {
        int64_t n = start + k;
        double direct = (double)(n - air->delay) * air->far_rate;
        double echo = (double)(n - air->delay - air->echo_delay) * air->far_rate;
        float value = air->gain * far_sample(air, lost, lost_count, direct);
        value += air->echo_gain * far_sample(air, lost, lost_count, echo);
        int64_t own = n - air->self_delay;
        if (own >= 0 && own < air->own_count) {
            value += air->self_gain * air->own[own];
        }
        if (air->noise_rms > 0) {
            value += air->noise_rms * air->noise[(n + air->noise_offset) & air->noise_mask];
        }
        out[k] = value;
    }
}
