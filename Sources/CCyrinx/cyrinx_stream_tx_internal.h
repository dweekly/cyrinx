/* Internal (non-installed) entry points of the stream transmitter, for the
 * live link: a message that must not start late. Not part of the public ABI
 * surface.
 *
 * The deadline is on the caller's clock, which render is given on each call as
 * its distance from the transmitter's own (`ahead`). It is checked by render
 * where the message would begin, lead-in included, so no stall between the
 * caller's decision to send and the first sample can play it late. */
#ifndef CYRINX_STREAM_TX_INTERNAL_H
#define CYRINX_STREAM_TX_INTERNAL_H

#include "cyrinx/cyrinx_stream_tx.h"

/* cyrinx_stream_tx_enqueue, but the message ends CANCELLED with no sample
 * rendered if it would begin after `start_by`; 0 means it may begin any time. */
cyrinx_abi_status_t cyrinx_internal_stream_tx_enqueue(cyrinx_stream_tx_t *tx,
                                                      const cyrinx_profile_v2_t *profile,
                                                      const uint8_t *payload, size_t payload_len,
                                                      uint64_t start_by, uint64_t *out_message);

/* cyrinx_stream_tx_render, with the caller's clock `ahead` samples ahead of
 * the transmitter's at the first sample of this call. */
cyrinx_abi_status_t cyrinx_internal_stream_tx_render(cyrinx_stream_tx_t *tx, float *out, size_t sample_count,
                                                     uint64_t ahead);

#endif /* CYRINX_STREAM_TX_INTERNAL_H */
