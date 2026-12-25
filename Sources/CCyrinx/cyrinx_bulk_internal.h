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
 *   given. If two different inputs leave blocks missing, `rx2` is decoded alone
 *   and the missing blocks that are valid there are added; the error and the
 *   diagnostics stay those of the first decode.
 *
 * CYRINX_RECEIVER_ECHO_FOLLOWING_EXPERIMENTAL is accepted and treated as the
 * clock-corrected receiver; cyrinx_internal_bulk_demodulate_echo_following does the rest.
 *
 * Returns -1 for an unsupported scrambler mode or receiver, before any output
 * is written. */
long cyrinx_internal_bulk_demodulate2_auto_v1_with_block_validity(
    const cyrinx_bulk_config *cfg, uint32_t payload_scrambler, uint32_t receiver, const float *rx,
    size_t rx_len, const float *rx2, size_t rx2_len, uint8_t *out_payload, size_t out_cap, int *blocks_ok,
    int *blocks_total, double *evm_rms, uint8_t *block_valid_out, size_t block_valid_cap,
    cyrinx_bulk_diversity_diagnostics *diagnostics);

/* The same, and `soft` (optional) gets what the first decode knew of the frame's 2 * (info_bits + 6) coded
 * bits: log(P0 / P1) of each, 0 where punctured. It is written only when the return value is not negative. */
long cyrinx_internal_bulk_demodulate_soft(const cyrinx_bulk_config *cfg, uint32_t payload_scrambler,
                                          uint32_t receiver, const float *rx, size_t rx_len, const float *rx2,
                                          size_t rx2_len, uint8_t *out_payload, size_t out_cap,
                                          int *blocks_ok, int *blocks_total, double *evm_rms,
                                          uint8_t *block_valid_out, size_t block_valid_cap,
                                          cyrinx_bulk_diversity_diagnostics *diagnostics, double *soft);

/* Decode such soft bits into payload and validity. Returns the valid blocks, or -1 if out of memory. */
int cyrinx_internal_bulk_decode_coded(const cyrinx_bulk_config *cfg, uint32_t payload_scrambler,
                                      const double *full, uint8_t *payload, uint8_t *valid);

/* ---- Adding up the copies of a block: cyrinx_bulk_combine.c ---- */
#define CYRINX_COMBINE_BITS (2 * 8 * (CYRINX_BULK_CRC_BLOCK + 4)) /* coded bits of one block */
#define CYRINX_COMBINE_SLOTS 64
#define CYRINX_COMBINE_ADDED 2 /* the validity of a block that was read by adding up copies, instead of 1 */
typedef struct {
    uint32_t used;   /* 0: free; otherwise larger means later */
    uint32_t sounds; /* added up here */
    uint64_t end;    /* the sample after the last one of them */
    int8_t soft[CYRINX_COMBINE_BITS];
} cyrinx_combine_slot;
/* Blocks that failed before. It starts as zeros. */
typedef struct {
    uint32_t clock;
    cyrinx_combine_slot slot[CYRINX_COMBINE_SLOTS];
} cyrinx_combine_store;

/* Go on with a frame that has blocks missing: add up the copies of a block that it holds, and what `store`
 * has of it. `soft`, `payload` and `valid` are the results of a decode with blocks_ok valid blocks. Blocks
 * that become valid are added to them, with validity CYRINX_COMBINE_ADDED; a valid one never changes. Then
 * the store keeps what is still missing and forgets what is not. `at` is the first sample of the sound, in a
 * count that goes on: a sound found twice is not added to itself. Returns the number of valid blocks. Or -1
 * if out of memory, with nothing changed. */
int cyrinx_internal_bulk_combine(cyrinx_combine_store *store, const cyrinx_bulk_config *cfg,
                                 uint32_t payload_scrambler, const double *soft, uint64_t at,
                                 uint8_t *payload, uint8_t *valid, int blocks_ok);

/* Search bound of the clock-offset estimate, in parts per million. Consumer
 * audio clocks are specified to about +/-50 ppm each, so two devices can differ
 * by about 100; the bound leaves margin beyond that. It is the bound the
 * research decoder used for the 2026-11-30 ladder results this receiver was
 * promoted on (scratch/garage/clock_offset.py MAX_ABS_PPM). */
#define CYRINX_RECEIVER_CLOCK_MAX_ABS_PPM 150.0
/* Estimate passes: the second estimate is taken on the capture as corrected by
 * the first, where each symbol is less smeared, and the two are summed. */
#define CYRINX_RECEIVER_CLOCK_PASSES 2
/* That search has settled when its last step was small and explained most of the training energy.
 * Otherwise the receiver searches again, wider and in more passes, for a device that is moving:
 * 1000 ppm is 34 cm/s, and passes add up. The wide result must explain this much more. */
#define CYRINX_RECEIVER_CLOCK_SETTLED_PPM 5.0
#define CYRINX_RECEIVER_CLOCK_SETTLED_COHERENCE 0.7
#define CYRINX_RECEIVER_CLOCK_WIDE_ABS_PPM 1000.0
#define CYRINX_RECEIVER_CLOCK_WIDE_PASSES 6
#define CYRINX_RECEIVER_CLOCK_WIDE_GAIN 0.05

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

/* Up to `passes` estimates, each on the capture as corrected so far and summed;
 * every correction is resampled from the original `rx` into `work` (rx_len
 * samples). Returns 1 with the total in *ppm_out when `work` holds the
 * corrected capture, 0 with *ppm_out = 0 when no correction applies (no
 * estimate, or below 0.05 ppm), and -1 on invalid arguments or allocation
 * failure. */
int cyrinx_internal_clock_correct(const cyrinx_bulk_config *cfg, const float *rx, size_t rx_len,
                                  double max_abs_ppm, int passes, float *work, double *ppm_out);

/* What cyrinx_internal_bulk_demodulate_echo_following did, for tests and the research scripts. */
typedef struct {
    int shipped; /* blocks the clock-corrected receiver had already verified */
    int inputs;  /* microphones used */
    int starts, rounds, solves;
    double speed[2]; /* of the echoes, metres a second, as last fitted for each microphone */
    double ppm;
} cyrinx_echo_report;

/* As above with CYRINX_RECEIVER_ECHO_FOLLOWING_EXPERIMENTAL: the clock-corrected receiver, and then,
 * for a frame it could not finish, the slower one of cyrinx_bulk_echo.c. `report` may be NULL. */
long cyrinx_internal_bulk_demodulate_echo_following(const cyrinx_bulk_config *cfg, uint32_t payload_scrambler,
                                                    const float *rx, size_t rx_len, const float *rx2,
                                                    size_t rx2_len, uint8_t *out_payload, size_t out_cap,
                                                    int *blocks_ok, int *blocks_total, double *evm_rms,
                                                    uint8_t *block_valid_out, size_t block_valid_cap,
                                                    cyrinx_bulk_diversity_diagnostics *diagnostics,
                                                    cyrinx_echo_report *report);

/* The slower one alone, going on from another receiver's result on the same samples: `payload` and `valid`
 * hold it, with blocks_ok valid blocks. It ends after about `work` points of channel estimates, or by its own
 * rules if `work` is 0. Returns the number of blocks that are valid now. */
int cyrinx_internal_bulk_follow_echoes(const cyrinx_bulk_config *cfg, uint32_t payload_scrambler,
                                       const float *rx, size_t rx_len, const float *rx2, size_t rx2_len,
                                       uint8_t *payload, uint8_t *valid, int blocks_ok, double work,
                                       cyrinx_echo_report *report);

/* Pieces of cyrinx_bulk.c that cyrinx_bulk_echo.c shares. */
#define CYRINX_CLOCK_TAPS 128    /* resampler filter length, samples */
#define CYRINX_CLOCK_PHASES 1024 /* fractional-delay table resolution */

/* The rate-1/2 code's generators, for the register (newest input << 6) | state. */
#define CYRINX_CONV_G0 0171 /* octal 171 == 121 */
#define CYRINX_CONV_G1 0133 /* octal 133 == 91 */

/* n unit-magnitude symbols with phases drawn from `seed`: the training symbols and pilots. */
void cyrinx_internal_phase_symbols(uint64_t seed, int n, double *re, double *im);
void cyrinx_internal_scramble_framed_bits(uint32_t payload_scrambler, uint8_t *bits, size_t n);
/* Sum over i of (re + j im)[i] * exp(j (start + step i)). */
void cyrinx_internal_sum_with_ramp(const double *re, const double *im, double start, double step, int n,
                                   double *sum_re, double *sum_im);
/* The clock-corrected receiver's correction and synchronization: the clock offset, and where the first
 * training symbol starts in the capture resampled by it. *table receives the resampler's filters, row p
 * reading p / CYRINX_CLOCK_PHASES of a sample after tap CYRINX_CLOCK_TAPS / 2 - 1; the caller frees it,
 * also after a failure. Returns 0, or -1 when no frame fits or memory runs out. */
int cyrinx_internal_clock_front(const cyrinx_bulk_config *cfg, const float *rx, size_t rx_len, double **table,
                                double *ppm_out, int *base_out);

#endif /* CYRINX_BULK_INTERNAL_H */
