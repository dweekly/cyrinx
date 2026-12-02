/* Shared helpers of the measurement files (cyrinx_measure*.c). Not public. */
#ifndef CYRINX_MEASURE_INTERNAL_H
#define CYRINX_MEASURE_INTERNAL_H

#include "cyrinx/cyrinx_measure.h"
#include "kiss_fftr.h"

/* The caller's allocator, or malloc/free when they passed none. */
typedef struct {
    cyrinx_measure_allocator_t a;
} cyrinx_measure_mem;

/* False when an allocator is given with either callback NULL. */
bool cyrinx_measure_mem_init(cyrinx_measure_mem *m, const cyrinx_measure_allocator_t *allocator);
/* NULL for a zero size, an overflowing count, or allocation failure. */
void *cyrinx_measure_alloc(const cyrinx_measure_mem *m, size_t count, size_t size);
void cyrinx_measure_free(const cyrinx_measure_mem *m, void *pointer);

/* Whether a channel view is well formed and within the sample limit; the
 * logical length goes to *logical. NULL samples are rejected. */
bool cyrinx_measure_channel_ok(const cyrinx_measure_channel_t *channel, uint64_t *logical);
/* An all-zero view (no channel supplied). */
bool cyrinx_measure_channel_absent(const cyrinx_measure_channel_t *channel);
/* Copy a view's logical samples into `out` as double. */
void cyrinx_measure_channel_read(const cyrinx_measure_channel_t *channel, uint64_t logical, double *out);

/* A real FFT pair of one power-of-two size whose plans live in caller memory. */
typedef struct {
    int nfft;
    kiss_fftr_cfg forward;
    kiss_fftr_cfg inverse;
    void *memory;
} cyrinx_measure_fft;

/* nfft must be an even power of two >= 4. Returns false on allocation failure. */
bool cyrinx_measure_fft_init(cyrinx_measure_fft *f, const cyrinx_measure_mem *m, int nfft);
void cyrinx_measure_fft_free(cyrinx_measure_fft *f, const cyrinx_measure_mem *m);
/* numpy.fft.rfft: nfft real samples to nfft/2+1 bins, unnormalized. */
void cyrinx_measure_rfft(const cyrinx_measure_fft *f, const double *time, kiss_fft_cpx *freq);
/* numpy.fft.irfft: nfft/2+1 bins to nfft samples, divided by nfft. */
void cyrinx_measure_irfft(const cyrinx_measure_fft *f, const kiss_fft_cpx *freq, double *time);

/* Smallest power of two >= n (n >= 1, n <= 2^30). */
int cyrinx_measure_pow2_at_least(uint64_t n);

/* Finite and > 0: a usable clip threshold. */
bool cyrinx_measure_threshold_ok(double threshold);

/* 10 log10(x), with -400 for x <= 0. */
double cyrinx_measure_db(double power);

#endif /* CYRINX_MEASURE_INTERNAL_H */
