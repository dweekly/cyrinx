/* Reed-Solomon code over GF(16) for the control bearer
 * (cyrinx_control.h). Experimental.
 *
 * The code is the one the Python reference modem uses (scratch/hw20k/rs16.py):
 * GF(2^4) with primitive polynomial x^4 + x + 1, generator element 2, first
 * consecutive root 0, and CYRINX_RS16_PARITY = 4 parity symbols. A full
 * codeword is 15 nibbles (RS(15,11)); shorter codewords are shortened codes
 * with the same parity count (n = k + 4, 1 <= k <= 11). Symbols are nibbles,
 * one per byte, each 0..15.
 *
 * Coefficient order follows rs16.py: codeword[0] is the coefficient of the
 * highest power of x, and the encoder is systematic, so codeword[0..k) is the
 * message and codeword[k..n) the parity.
 *
 * The decoder corrects e symbol errors at unknown positions and f erasures at
 * known positions whenever 2e + f <= 4. In that budget the corrected codeword
 * is unique, so any correct decoder returns the same answer; the test suite
 * checks this decoder against rs16.py on committed vectors. Outside the budget
 * it either reports failure or returns a different codeword (a miscorrection);
 * a frame check above this layer must catch that.
 *
 * Neither function allocates, locks or keeps state; both are safe to call from
 * any thread. Work is bounded: at most 1 + 15 + 105 small linear solves of at
 * most four unknowns per decode.
 */
#ifndef CYRINX_RS16_H
#define CYRINX_RS16_H

#include "cyrinx_base.h"

#ifdef __cplusplus
extern "C" {
#endif

#define CYRINX_RS16_PARITY 4u
#define CYRINX_RS16_MAX_N 15u
#define CYRINX_RS16_MAX_K 11u

/* Encode k = codeword_len - 4 message nibbles into a systematic codeword of
 * codeword_len nibbles (5..15). message and codeword may be the same buffer.
 * Returns CYRINX_STATUS_ERR_INVALID_ARGUMENT, writing nothing, for a NULL
 * pointer, a length out of range or a message nibble above 15. */
CYRINX_API cyrinx_abi_status_t cyrinx_rs16_encode(const uint8_t *message, size_t codeword_len,
                                                  uint8_t *codeword);

/* Decode a received codeword of codeword_len nibbles (5..15) in place.
 * erasures lists erasure_count distinct positions (0..codeword_len-1, at most
 * 4); it may be NULL when erasure_count is 0. On success the buffer holds the
 * corrected codeword and *out_corrected (when non-NULL) the number of symbols
 * whose value changed. Returns:
 *   CYRINX_STATUS_OK                    corrected (or already a codeword);
 *   CYRINX_STATUS_ERR_DECODE            no codeword within the 2e + f <= 4
 *                                       budget; the buffer is unchanged;
 *   CYRINX_STATUS_ERR_INVALID_ARGUMENT  NULL codeword, bad length, a symbol
 *                                       above 15, or bad erasure list; the
 *                                       buffer is unchanged. */
CYRINX_API cyrinx_abi_status_t cyrinx_rs16_decode(uint8_t *codeword, size_t codeword_len,
                                                  const uint8_t *erasures, size_t erasure_count,
                                                  uint32_t *out_corrected);

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_RS16_H */
