/* Internal (non-installed) entry points of the stream transmitter, for the
 * live link: a message that must not start late. Not part of the public ABI
 * surface.
 *
 * The deadline is on the caller's clock. Render checks it where the message
 * begins, lead-in included, and once more before the first frame sample, less
 * the silence that came before it. So no stall between the caller's decision
 * to send and the first sample that can be heard plays the message late. */
#ifndef CYRINX_STREAM_TX_INTERNAL_H
#define CYRINX_STREAM_TX_INTERNAL_H

#include <stdatomic.h>

#include "cyrinx/cyrinx_stream_tx.h"

/* cyrinx_stream_tx_enqueue, but the message ends CANCELLED with no sample
 * rendered if it would begin after `start_by`; 0 means it may begin any time. */
cyrinx_abi_status_t cyrinx_internal_stream_tx_enqueue(cyrinx_stream_tx_t *tx,
                                                      const cyrinx_profile_v2_t *profile,
                                                      const uint8_t *payload, size_t payload_len,
                                                      uint64_t start_by, uint64_t *out_message);

/* cyrinx_stream_tx_render. The caller's clock is the later of the transmitter's
 * plus `offset` and `*other` (not used when NULL), which is read after a
 * message is taken up, not before: the render thread may stall as well. */
cyrinx_abi_status_t cyrinx_internal_stream_tx_render(cyrinx_stream_tx_t *tx, float *out, size_t sample_count,
                                                     uint64_t offset, const _Atomic uint64_t *other);

#endif /* CYRINX_STREAM_TX_INTERNAL_H */
