/* Test support for the streaming receiver: fault injection for the real-time-path
 * negative controls, and receivers for several profiles. See diagnostics.c. */
#ifndef CYRINX_STREAM_RX_DIAGNOSTICS_H
#define CYRINX_STREAM_RX_DIAGNOSTICS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "cyrinx/cyrinx_stream_rx.h"

/* Make each later push perform one forbidden operation. */
#define CYRINX_TEST_STREAM_RX_FAULT_ALLOCATE 1u
#define CYRINX_TEST_STREAM_RX_FAULT_CORRELATE 2u
#define CYRINX_TEST_STREAM_RX_FAULT_FFT 4u
/* Make the next frame decode report a decoder resource failure, once. */
#define CYRINX_TEST_STREAM_RX_FAULT_DECODE_RESOURCE_ONCE 8u

void cyrinx_test_stream_rx_set_faults(cyrinx_stream_rx_t *rx, uint32_t flags);

/* A receiver that listens for any of `count` profiles, given one after another. */
cyrinx_abi_status_t cyrinx_test_stream_rx_create_shapes(const cyrinx_profile_v2_t *profiles, uint32_t count,
                                                        uint32_t follow,
                                                        const cyrinx_stream_rx_config_t *config,
                                                        cyrinx_stream_rx_t **out_rx);

/* cyrinx_bulk_choice.h over `count` rounds: a control burst measured as heard_db, then one long frame of
 * the signal asked for. A dense frame keeps share_ok of its blocks, a sturdy one all of them. */
void cyrinx_test_bulk_choice(const double *heard_db, const double *share_ok, uint32_t count, bool *dense);
uint32_t cyrinx_test_bulk_choice_profile(bool dense, uint32_t blocks, uint32_t frames);

/* Give the receiver a store for blocks that fail. The caller frees it, after the receiver. */
void *cyrinx_test_stream_rx_add_copies(cyrinx_stream_rx_t *rx);

/* Count in *cuts the frames that a gap cuts off, as the live link is told of them. */
void cyrinx_test_stream_rx_count_cuts(cyrinx_stream_rx_t *rx, uint32_t *cuts);

/* How many channel estimates the echo-following receiver makes for one frame, with the limit of a live link
 * or without. */
int cyrinx_test_echo_solves(const cyrinx_profile_v2_t *profile, const float *samples, size_t count,
                            bool live);

#endif /* CYRINX_STREAM_RX_DIAGNOSTICS_H */
