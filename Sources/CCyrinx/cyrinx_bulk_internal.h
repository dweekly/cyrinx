/* Internal (non-installed) bulk-PHY entry points that take a payload scrambler
 * mode. The 2.x cyrinx_bulk_config layout is frozen and has no room for the
 * mode, so the v2 batch layer reaches the modulator and demodulator through
 * these. The public 2.x entry points call them with
 * CYRINX_PAYLOAD_SCRAMBLER_NONE and are otherwise unchanged. Not part of the
 * public ABI surface. */
#ifndef CYRINX_BULK_INTERNAL_H
#define CYRINX_BULK_INTERNAL_H

#include "cyrinx/cyrinx_bulk.h"
#include "cyrinx/cyrinx_profiles.h"

/* True for a scrambler mode this library implements. */
bool cyrinx_internal_payload_scrambler_supported(uint32_t payload_scrambler);

/* As cyrinx_bulk_modulate, with the framed bits (each block's payload and CRC)
 * XORed with the mode's mask before convolutional coding. Returns -1 for an
 * unsupported mode. */
long cyrinx_internal_bulk_modulate(const cyrinx_bulk_config *cfg, uint32_t payload_scrambler,
                                   const uint8_t *payload, size_t payload_len, float *wave_out,
                                   size_t wave_cap, double *data_freq_out);

/* True for a receiver (cyrinx_receiver_t) this library implements. */
bool cyrinx_internal_receiver_supported(uint32_t receiver);

/* As cyrinx_bulk_demodulate2_auto_v1_with_block_validity, with the scrambler
 * mode's mask removed from the decoded framed bits before the CRC checks, and
 * with the receiver chosen per call:
 *
 * - CYRINX_RECEIVER_RELEASED_V1: exactly the released automatic receiver.
 * - CYRINX_RECEIVER_CLOCK_CORRECTED_COHERENT_V1: the clock offset is estimated
 *   on `rx` (the synchronization channel) from the frame's two training
 *   symbols in CYRINX_RECEIVER_CLOCK_PASSES passes, searching
 *   +/- CYRINX_RECEIVER_CLOCK_MAX_ABS_PPM; every channel is resampled by the
 *   total from its original samples; the released automatic two-input
 *   selection then runs with the coherent pilot timing fit in place of the
 *   released one. A capture with no frame to estimate from is demodulated as
 *   given.
 *
 * Returns -1 for an unsupported scrambler mode or receiver, before any output
 * is written. */
long cyrinx_internal_bulk_demodulate2_auto_v1_with_block_validity(
    const cyrinx_bulk_config *cfg, uint32_t payload_scrambler, uint32_t receiver, const float *rx,
    size_t rx_len, const float *rx2, size_t rx2_len, uint8_t *out_payload, size_t out_cap, int *blocks_ok,
    int *blocks_total, double *evm_rms, uint8_t *block_valid_out, size_t block_valid_cap,
    cyrinx_bulk_diversity_diagnostics *diagnostics);

/* Search bound of the clock-offset estimate, in parts per million. Consumer
 * audio clocks are specified to about +/-50 ppm each, so two devices can differ
 * by about 100; the bound leaves margin beyond that. It is the bound the
 * research decoder used for the 2026-11-30 ladder results this receiver was
 * promoted on (scratch/garage/clock_offset.py MAX_ABS_PPM). */
#define CYRINX_RECEIVER_CLOCK_MAX_ABS_PPM 150.0
/* Estimate passes: the second estimate is taken on the capture as corrected by
 * the first, where each symbol is less smeared, and the two are summed. */
#define CYRINX_RECEIVER_CLOCK_PASSES 2

/* out[i] = in evaluated at time i * (1 + ppm * 1e-6), by Kaiser-windowed
 * (beta 5) sinc interpolation over 128 taps with a 1024-phase table. Samples
 * outside the input read as zero. Returns in_len, or -1 on invalid input or
 * allocation failure. */
long cyrinx_internal_clock_resample(const float *in, size_t in_len, double ppm, float *out, size_t out_cap);

/* Estimate the clock offset of the frame the decoder would synchronize on in
 * `rx`, from its two training symbols: a clock offset slides the second
 * symbol against the first by ppm * 1e-6 * (nfft + cp) samples, a phase ramp
 * across frequency in the ratio of the two channel estimates; the slide that
 * best explains it is found by search within +/- max_abs_ppm. *ppm_out uses
 * the resampler's convention: resampling by it removes the offset.
 * *coherence_out (optional) is the fraction of training energy the best slide
 * explains, 0 to 1. Returns 0, or -1 when the config is invalid or no frame
 * fits. */
int cyrinx_internal_estimate_clock_offset(const cyrinx_bulk_config *cfg, const float *rx, size_t rx_len,
                                          double max_abs_ppm, double *ppm_out, double *coherence_out);

/* How much of the frame's band the estimate rests on. */
typedef struct {
    int used_bins;         /* bins the training symbols occupy */
    double effective_bins; /* (sum |c_k|)^2 / sum |c_k|^2 over the cross-symbol products */
} cyrinx_internal_clock_evidence;

/* As cyrinx_internal_estimate_clock_offset, distinguishing a resource failure
 * (-2) from no fitting frame (-1), and reporting the evidence when
 * evidence_out is non-NULL. */
int cyrinx_internal_estimate_clock_offset_evidence(const cyrinx_bulk_config *cfg, const float *rx,
                                                   size_t rx_len, double max_abs_ppm, double *ppm_out,
                                                   double *coherence_out,
                                                   cyrinx_internal_clock_evidence *evidence_out);

/* Up to `passes` estimates, each on the capture as corrected so far and summed;
 * every correction is resampled from the original `rx` into `work` (rx_len
 * samples). Returns 1 with the total in *ppm_out when `work` holds the
 * corrected capture, 0 with *ppm_out = 0 when no correction applies (no
 * estimate, or below 0.05 ppm), and -1 on invalid arguments or allocation
 * failure. */
int cyrinx_internal_clock_correct(const cyrinx_bulk_config *cfg, const float *rx, size_t rx_len,
                                  double max_abs_ppm, int passes, float *work, double *ppm_out);

#endif /* CYRINX_BULK_INTERNAL_H */
