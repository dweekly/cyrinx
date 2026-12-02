/* Research wrapper: the clock-offset correction and the coherent pilot timing fit.
 *
 * Both now live in the codec (Sources/CCyrinx/cyrinx_bulk.c), where the
 * clock-corrected receiver uses them per decode (see
 * cyrinx_internal_bulk_demodulate2_auto_v1_with_block_validity). This file
 * keeps the research entry points that clock_offset.py, ladder.py and
 * blind_replay.py call, as thin wrappers over the codec's internal functions,
 * and one switch the shipped library does not have: a process-wide choice of
 * pilot fit for the codec's released entry points (cyrinx_bulk_demodulate and
 * the rest), so that an older capture can be replayed through the released
 * receiver with only the fit changed.
 *
 * It textually includes the codec source so that the switch reaches the
 * released receiver's fit through the CYRINX_PILOT_PHASE_FIT hook, and it is
 * built only into the research dylib (see scratch/garage/README.md). It defines
 * no fit, resampler or estimate of its own.
 */
static void cyrinx_research_fit_dispatch(double *ewr, double *ewi, const double *weights, int n,
                                         int pilot_every, double *slope_out, double *cpe_out);
#define CYRINX_PILOT_PHASE_FIT cyrinx_research_fit_dispatch
#include "../../Sources/CCyrinx/cyrinx_bulk.c"

#define CYRINX_RESEARCH_FIT_SHIPPED 0
#define CYRINX_RESEARCH_FIT_COHERENT 1

static _Atomic int cyrinx_research_fit_mode = CYRINX_RESEARCH_FIT_SHIPPED;

/* Select the pilot timing fit used by the released receiver in every decode
 * through this library: 0 = the released fit (default; the library then
 * decodes exactly as the codec), 1 = the coherent fit. Returns the previous
 * mode, or -1 for an unknown mode. Process-wide; meant for offline replay, not
 * concurrent use. The clock-corrected receiver always uses the coherent fit and
 * is not affected. */
int cyrinx_research_set_pilot_fit(int mode) {
    if (mode != CYRINX_RESEARCH_FIT_SHIPPED && mode != CYRINX_RESEARCH_FIT_COHERENT)
        return -1;
    return atomic_exchange(&cyrinx_research_fit_mode, mode);
}

static void cyrinx_research_fit_dispatch(double *ewr, double *ewi, const double *weights, int n,
                                         int pilot_every, double *slope_out, double *cpe_out) {
    if (atomic_load(&cyrinx_research_fit_mode) == CYRINX_RESEARCH_FIT_COHERENT)
        cyrinx_fit_pilot_phase_coherent(ewr, ewi, weights, n, pilot_every, slope_out, cpe_out);
    else
        cyrinx_fit_pilot_phase(ewr, ewi, weights, n, pilot_every, slope_out, cpe_out);
}

/* See cyrinx_internal_clock_resample. */
long cyrinx_research_resample(const float *in, size_t in_len, double ppm, float *out, size_t out_cap) {
    return cyrinx_internal_clock_resample(in, in_len, ppm, out, out_cap);
}

/* See cyrinx_internal_estimate_clock_offset. */
int cyrinx_research_estimate_clock_offset(const cyrinx_bulk_config *cfg, const float *rx, size_t rx_len,
                                          double max_abs_ppm, double *ppm_out, double *coherence_out) {
    return cyrinx_internal_estimate_clock_offset(cfg, rx, rx_len, max_abs_ppm, ppm_out, coherence_out);
}

/* Decode one single-microphone frame after estimating and removing its clock
 * offset (cyrinx_internal_clock_correct with `passes` passes), through the
 * released single-microphone receiver and whichever fit the switch above
 * selects. *ppm_out (optional) receives the total correction applied; 0 when
 * none could be estimated and the capture was decoded as given. */
long cyrinx_research_demodulate_clock_corrected(const cyrinx_bulk_config *cfg, const float *rx, size_t rx_len,
                                                double max_abs_ppm, int passes, uint8_t *out_payload,
                                                size_t out_cap, int *blocks_ok, int *blocks_total,
                                                double *evm_rms, uint8_t *block_valid_out,
                                                size_t block_valid_cap, double *ppm_out) {
    if (ppm_out != NULL)
        *ppm_out = 0.0;
    if (rx == NULL || passes < 1 || passes > 4)
        return -1;
    float *work = (float *)malloc(rx_len * sizeof(float));
    if (work == NULL)
        return -1;
    double ppm = 0.0;
    int corrected = cyrinx_internal_clock_correct(cfg, rx, rx_len, max_abs_ppm, passes, work, &ppm);
    if (corrected < 0) {
        free(work);
        return -1;
    }
    if (ppm_out != NULL)
        *ppm_out = ppm;
    long n = cyrinx_bulk_demodulate_with_block_validity(cfg, corrected ? work : rx, rx_len, out_payload,
                                                        out_cap, blocks_ok, blocks_total, evm_rms,
                                                        block_valid_out, block_valid_cap);
    free(work);
    return n;
}

/* Two-microphone form of the decode above. The clock offset is estimated on
 * `rx` (the microphone that also carries synchronization), both captures are
 * resampled by it, and the pair goes to the codec's two-microphone
 * maximal-ratio decoder (not the automatic selection). Both captures must be
 * the same length. */
long cyrinx_research_demodulate2_clock_corrected(const cyrinx_bulk_config *cfg, const float *rx,
                                                 const float *rx2, size_t rx_len, double max_abs_ppm,
                                                 int passes, uint8_t *out_payload, size_t out_cap,
                                                 int *blocks_ok, int *blocks_total, double *evm_rms,
                                                 uint8_t *block_valid_out, size_t block_valid_cap,
                                                 double *ppm_out) {
    if (ppm_out != NULL)
        *ppm_out = 0.0;
    if (rx == NULL || rx2 == NULL || passes < 1 || passes > 4)
        return -1;
    float *work = (float *)malloc(rx_len * sizeof(float));
    float *work2 = (float *)malloc(rx_len * sizeof(float));
    double ppm = 0.0;
    int corrected = work == NULL || work2 == NULL
                        ? -1
                        : cyrinx_internal_clock_correct(cfg, rx, rx_len, max_abs_ppm, passes, work, &ppm);
    if (corrected > 0 && cyrinx_internal_clock_resample(rx2, rx_len, ppm, work2, rx_len) < 0)
        corrected = -1;
    if (corrected < 0) {
        free(work);
        free(work2);
        return -1;
    }
    if (ppm_out != NULL)
        *ppm_out = ppm;
    long n = cyrinx_bulk_demodulate2_with_block_validity(cfg, corrected ? work : rx, rx_len,
                                                         corrected ? work2 : rx2, rx_len, out_payload, out_cap,
                                                         blocks_ok, blocks_total, evm_rms, block_valid_out,
                                                         block_valid_cap);
    free(work);
    free(work2);
    return n;
}
