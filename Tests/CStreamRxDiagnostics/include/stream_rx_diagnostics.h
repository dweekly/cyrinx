/* Test support: fault injection for the streaming receiver's real-time-path
 * negative controls. See diagnostics.c. */
#ifndef CYRINX_STREAM_RX_DIAGNOSTICS_H
#define CYRINX_STREAM_RX_DIAGNOSTICS_H

#include <stdint.h>

#include "cyrinx/cyrinx_stream_rx.h"

/* Make each later push perform one forbidden operation. */
#define CYRINX_TEST_STREAM_RX_FAULT_ALLOCATE 1u
#define CYRINX_TEST_STREAM_RX_FAULT_CORRELATE 2u
#define CYRINX_TEST_STREAM_RX_FAULT_FFT 4u

void cyrinx_test_stream_rx_set_faults(cyrinx_stream_rx_t *rx, uint32_t flags);

#endif /* CYRINX_STREAM_RX_DIAGNOSTICS_H */
