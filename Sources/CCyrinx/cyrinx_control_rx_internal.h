/* Internal (non-installed) entry points of the control receiver, for the live
 * link. Not part of the public ABI surface. */
#ifndef CYRINX_CONTROL_RX_INTERNAL_H
#define CYRINX_CONTROL_RX_INTERNAL_H

#include <stdbool.h>

#include "cyrinx/cyrinx_control.h"

/* Worker. Where the chirp of the frame now being located or awaited starts, on
 * the earlier channel that was timed. False while the receiver is only
 * searching. *out_awaited is the length of the frame it is awaiting: the shorter
 * ones have been tried and are not what was sent. 0 while the chirp is being
 * located. */
bool cyrinx_internal_control_rx_candidate(const cyrinx_control_rx_t *rx, uint64_t *out_start,
                                          uint64_t *out_awaited);

/* Worker. That chirp has been located and is far above the detection threshold: twice or more. */
bool cyrinx_internal_control_rx_clear(const cyrinx_control_rx_t *rx);

#endif /* CYRINX_CONTROL_RX_INTERNAL_H */
