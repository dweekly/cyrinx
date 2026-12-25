/* The compact control frame: control geometry 4. Internal to the C core.
 *
 * One coded OFDM frame carries a whole control message: 0.64 s for a slot of up to 16 bytes, 0.81 s
 * for 64 and 1.15 s for the text classes' 140 and 248. The public description is in
 * cyrinx/cyrinx_control.h and docs/CONTROL_BEARER.md.
 * The reference modem is scratch/spikes/control_frame_c2/compact_ofdm.py.
 */
#ifndef CYRINX_CONTROL_COMPACT_H
#define CYRINX_CONTROL_COMPACT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "cyrinx/cyrinx_control.h"
#include "cyrinx/cyrinx_fft.h"

enum {
    COMPACT_FFT = 4096,
    COMPACT_PREFIX = 4096, /* cyclic prefix, 85.3 ms */
    COMPACT_SYMBOL = COMPACT_PREFIX + COMPACT_FFT,
    COMPACT_CHIRP = 4096,
    COMPACT_GAP = 2048,
    COMPACT_FIRST_BIN = 171, /* 2 to 10 kHz */
    COMPACT_CARRIERS = 683,
    COMPACT_PILOT_EVERY = 8,
    COMPACT_PILOTS = 86,
    COMPACT_DATA = COMPACT_CARRIERS - COMPACT_PILOTS,
    COMPACT_TRAINING = 2,
    COMPACT_MAX_DATA_SYMBOLS = 4,
    COMPACT_MAX_LLR = 2 * COMPACT_DATA * COMPACT_MAX_DATA_SYMBOLS,
    /* Each symbol is read this many samples early, inside its cyclic prefix, so sound that arrives
     * before the strongest path does not reach into the next symbol. */
    COMPACT_BACKOFF = 512,
    COMPACT_MAX_BODY = (COMPACT_TRAINING + COMPACT_MAX_DATA_SYMBOLS) * COMPACT_SYMBOL
};

/* Data symbols and total samples of a frame with this slot size. */
uint32_t compact_data_symbols(uint32_t slot);
uint64_t compact_frame_samples(uint32_t slot);

/* Write the symbols that follow the chirp and gap. out holds
 * compact_frame_samples(slot) - COMPACT_CHIRP - COMPACT_GAP samples. */
void compact_encode_symbols(const uint8_t *payload, uint32_t payload_len, uint32_t slot, double amplitude,
                            float *out);

/* How good one channel's path is, carrier by carrier. */
typedef struct compact_path {
    double snr[COMPACT_CARRIERS];
    double re[COMPACT_CARRIERS]; /* the signal's phase, as a unit vector */
    double im[COMPACT_CARRIERS];
    double change_re[COMPACT_CARRIERS]; /* between the two training symbols: mostly noise */
    double change_im[COMPACT_CARRIERS];
} compact_path_t;

/* What the second attempt at a frame needs (compact_rescue_bits). */
typedef struct compact_rescue {
    double profile[COMPACT_FFT];       /* how much sound arrives at each delay */
    double agree_re[COMPACT_CARRIERS]; /* how alike the channel is on two carriers this far apart */
    double agree_im[COMPACT_CARRIERS];
    double gain[COMPACT_CARRIERS]; /* the room's and devices' smooth response */
    double factor_re[COMPACT_PILOTS][COMPACT_PILOTS];
    double factor_im[COMPACT_PILOTS][COMPACT_PILOTS];
    double unsure[COMPACT_CARRIERS]; /* channel power that the pilots leave open */
    double spare_re[COMPACT_FFT / 2 + 1];
    double spare_im[COMPACT_FFT / 2 + 1];
} compact_rescue_t;

/* Receiver working memory, allocated once. */
typedef struct compact_work {
    double time[COMPACT_FFT];
    double re[COMPACT_FFT / 2 + 1];
    double im[COMPACT_FFT / 2 + 1];
    double channel_re[COMPACT_CARRIERS];
    double channel_im[COMPACT_CARRIERS];
    double raw_noise[COMPACT_CARRIERS];
    double noise[COMPACT_CARRIERS];
    double first_re[COMPACT_CARRIERS]; /* the first training symbol's channel estimate */
    double first_im[COMPACT_CARRIERS];
    compact_path_t path[CYRINX_CONTROL_RX_MAX_CHANNELS]; /* set by compact_measure */
    float resampled[COMPACT_MAX_BODY];
    double llr[CYRINX_CONTROL_RX_MAX_CHANNELS][COMPACT_MAX_LLR];
    double combined[COMPACT_MAX_LLR];
    compact_rescue_t rescue;
} compact_work_t;

/* Soft bits of one channel's frame. frame points at the located chirp start, with
 * compact_frame_samples(slot) samples readable. A steady stretch or squeeze of the frame, from motion
 * or a clock offset, is measured between the training symbols and removed. With llr NULL only the channel
 * is measured, for compact_measure. */
void compact_soft_bits(compact_work_t *work, cyrinx_rfft_plan *plan, const float *frame, uint32_t slot,
                       double *llr);

/* Soft bits for a frame that compact_soft_bits could not get through, because the device moved too far
 * while it lasted: the channel is worked out anew for each data symbol. Adds them to llr, so that a second
 * channel's can be put on top. They are on another scale than compact_soft_bits', so never add those.
 * False, with llr unchanged, when the training symbols are silent; noise gets soft bits that mean nothing,
 * and the message's checks refuse it. Overwrites the work of compact_soft_bits
 * but not path. */
bool compact_rescue_bits(compact_work_t *work, cyrinx_rfft_plan *plan, const float *frame,
                         uint32_t data_symbols, double *llr);

/* Measure the path of `channel`, the one compact_soft_bits read last. */
void compact_measure(compact_work_t *work, uint32_t channel);

/* The event's effective_snr_db, from the measured channels in `channels` (bit c: channel c). Of two, the
 * better one alone or both together, whichever is more. Together, noise that they share does not average
 * out, so a channel that repeats the other, at whatever level, adds nothing. The order of the channels
 * makes no difference. */
double compact_effective_snr_db(const compact_work_t *work, uint32_t channels);

/* Decode soft bits. True when the CRC, type, length and padding are all right. */
bool compact_decide(const double *llr, uint32_t slot, uint8_t *payload, uint32_t *payload_len);

#endif /* CYRINX_CONTROL_COMPACT_H */
