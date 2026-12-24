/* Internal (non-installed) entry points of the control receiver, for the live
 * link. Not part of the public ABI surface. */
#ifndef CYRINX_CONTROL_RX_INTERNAL_H
#define CYRINX_CONTROL_RX_INTERNAL_H

#include <stdbool.h>

#include "cyrinx/cyrinx_control.h"

/* Worker. Where the chirp of the frame now being located or awaited starts, on
 * the earlier channel that was timed. False while the receiver is only
 * searching. */
bool cyrinx_internal_control_rx_candidate(const cyrinx_control_rx_t *rx, uint64_t *out_start);

#endif /* CYRINX_CONTROL_RX_INTERNAL_H */
