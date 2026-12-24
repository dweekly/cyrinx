/* Test-only: one step of the simulated air between two live links (LinkVirtualChannel.swift). In C
 * because it runs for every sample of every simulated exchange, where unoptimized Swift took a
 * fifth of the whole suite's time. */
#ifndef CYRINX_TEST_LINK_CHANNEL_H
#define CYRINX_TEST_LINK_CHANNEL_H

#include <stddef.h>
#include <stdint.h>

/* Samples `first` up to but not including `end` of the far end's clock are lost. */
typedef struct {
    int64_t first;
    int64_t end;
} cyrinx_test_lost_span_t;

typedef struct {
    const float *own; /* what this end has rendered so far */
    int64_t own_count;
    const float *far; /* what the other end has rendered so far */
    int64_t far_count;
    double far_rate;    /* the far clock's samples per sample of this one */
    const float *noise; /* a power of two of samples, read in a loop */
    int64_t noise_mask; /* that count minus one */
    int64_t noise_offset;
    int64_t delay;      /* the direct path, in samples */
    int64_t echo_delay; /* the echo's further delay */
    int64_t self_delay; /* own speaker to own microphone */
    float gain;
    float echo_gain;
    float self_gain;
    float noise_rms;
} cyrinx_test_link_air_t;

/* Write what this end's microphone hears at its samples start..<start + count. */
void cyrinx_test_link_capture(const cyrinx_test_link_air_t *air, const cyrinx_test_lost_span_t *lost,
                              size_t lost_count, int64_t start, int64_t count, float *out);

#endif /* CYRINX_TEST_LINK_CHANNEL_H */
