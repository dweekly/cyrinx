/* Cyrinx FFT-plan interface.
 *
 * A thin abstraction over the FFT backend so the DSP code never hardcodes one.
 * The default/portable backend is KISS FFT (BSD-3, vendored under kissfft/),
 * compiled in double precision (-Dkiss_fft_scalar=double) so the C reference
 * agrees with the numpy oracle to ~1e-9 (well within the golden float tol).
 * On Apple platforms, compiling with CYRINX_FFT_ACCELERATE defined selects
 * Apple's Accelerate instead; the package's default build does not define it.
 * scripts/test-accelerate.sh builds and tests that backend.
 *
 * Threads. A plan holds its own work buffers, so one plan must not be used by
 * two threads at once; give each thread its own. Creating a plan allocates.
 * Transforming can too: KISS FFT takes temporary memory for a size with a prime
 * factor above 5. Sizes that are powers of two, as the profiles use, do not.
 *
 * Conventions match numpy.fft so the golden vectors transfer directly:
 *   - irfft: inverse real FFT, input is the Hermitian half-spectrum of length
 *     nfft/2+1 (DC..Nyquist), output is nfft real samples, NORMALIZED by 1/nfft
 *     (KISS is unnormalized; we divide).
 *   - rfft: forward real FFT, nfft real samples in, half-spectrum of length
 *     nfft/2+1 out, unnormalized.
 */
#ifndef CYRINX_FFT_H
#define CYRINX_FFT_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct cyrinx_irfft_plan cyrinx_irfft_plan;

/* Create an inverse-real-FFT plan for size nfft (must be even). NULL on error. */
cyrinx_irfft_plan *cyrinx_irfft_create(int nfft);

/* Inverse real FFT, numpy.irfft semantics. freq_re/freq_im are the half-spectrum
 * (nfft/2+1 entries); time_out receives nfft real samples (1/nfft normalized). */
void cyrinx_irfft(cyrinx_irfft_plan *plan, const double *freq_re, const double *freq_im, double *time_out);

void cyrinx_irfft_destroy(cyrinx_irfft_plan *plan);

typedef struct cyrinx_rfft_plan cyrinx_rfft_plan;

/* Create a forward-real-FFT plan for size nfft (must be even). NULL on error. */
cyrinx_rfft_plan *cyrinx_rfft_create(int nfft);

/* time_in: nfft real samples; freq_re/freq_im receive the half-spectrum
 * (nfft/2+1 entries). Unnormalized, matching numpy.rfft. */
void cyrinx_rfft(cyrinx_rfft_plan *plan, const double *time_in, double *freq_re, double *freq_im);

void cyrinx_rfft_destroy(cyrinx_rfft_plan *plan);

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_FFT_H */
