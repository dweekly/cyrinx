/* Shared helpers of the measurement files (cyrinx_measure*.c). Not public. */
#ifndef CYRINX_MEASURE_INTERNAL_H
#define CYRINX_MEASURE_INTERNAL_H

#include "cyrinx/cyrinx_measure.h"
#include "cyrinx/cyrinx_bulk.h"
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

/* Finite, 0 <= lo < hi <= 24000. */
bool cyrinx_measure_band_ok(const cyrinx_measure_band_t *band);
/* Finite and > 0: a usable clip threshold. */
bool cyrinx_measure_threshold_ok(double threshold);

/* ---- cyrinx_measure_sweep.c ---- */

/* Inverse filter of a sounder, for the files that deconvolve. */
const double *cyrinx_measure_sounder_inverse(const cyrinx_measure_sounder_t *s, size_t *length);
/* Full linear convolution of a (na) with b (nb) through one FFT. *out is a new
 * buffer of the FFT size whose first na + nb - 1 samples are the result.
 * Returns false on allocation failure. */
bool cyrinx_measure_convolve(const cyrinx_measure_mem *mem, const double *a, uint64_t na, const double *b,
                             uint64_t nb, double **out, int *out_nfft);
/* As cyrinx_measure_convolve, with every bin outside `band` (when non-NULL)
 * zeroed before the inverse transform. */
bool cyrinx_measure_convolve_band(const cyrinx_measure_mem *mem, const double *a, uint64_t na,
                                  const double *b, uint64_t nb, const cyrinx_measure_band_t *band,
                                  double **out, int *out_nfft);
/* Count non-finite and clipped samples; return VALID, INVALID_NONFINITE,
 * INVALID_SILENT or INVALID_CLIPPED, removing the mean when VALID or CLIPPED. */
uint32_t cyrinx_measure_scan(double *x, uint64_t n, double clip, uint64_t *nonfinite, uint64_t *clipped);

/* ---- cyrinx_measure_clock.c ---- */

/* cyrinx_measure_clock_offset for a frame geometry given as a bulk-PHY config
 * rather than a registered profile. Research replay of unregistered
 * geometries uses it (scratch/garage/retained_measure.py); not public. */
cyrinx_abi_status_t cyrinx_measure_internal_clock_offset_config(const cyrinx_bulk_config *cfg,
                                                                const cyrinx_measure_channel_t *recording,
                                                                double max_abs_ppm,
                                                                const cyrinx_measure_allocator_t *allocator,
                                                                cyrinx_measure_clock_result_t *out_result);

/* 10 log10(x), with -400 for x <= 0. */
double cyrinx_measure_db(double power);

#endif /* CYRINX_MEASURE_INTERNAL_H */
