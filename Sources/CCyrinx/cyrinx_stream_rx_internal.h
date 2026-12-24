/* Internal (non-installed) test instrumentation for the streaming receiver.
 * Not part of the public ABI surface.
 *
 * Fault injection exists so the real-time-path proof has negative controls:
 * each flag makes cyrinx_stream_rx_push perform one forbidden operation
 * through the same guarded entry point the worker uses, and the context's
 * violation counter must record it with the matching site. Production code
 * never sets these flags. */
#ifndef CYRINX_STREAM_RX_INTERNAL_H
#define CYRINX_STREAM_RX_INTERNAL_H

#include <stdbool.h>

#include "cyrinx/cyrinx_stream_rx.h"

#define CYRINX_STREAM_RX_FAULT_ALLOCATE_IN_PUSH 1u
#define CYRINX_STREAM_RX_FAULT_CORRELATE_IN_PUSH 2u
#define CYRINX_STREAM_RX_FAULT_FFT_IN_PUSH 4u
/* The next frame decode reports what the decoder reports when it cannot get
 * its work buffers (ERR_DECODE with selection reason RESOURCE_FAILURE); the
 * flag clears itself. */
#define CYRINX_STREAM_RX_FAULT_DECODE_RESOURCE_ONCE 8u

/* Set the fault flags read by the next producer calls. Exclusive, like reset. */
void cyrinx_internal_stream_rx_set_faults(cyrinx_stream_rx_t *rx, uint32_t flags);

/* Worker. Where the chirp of the frame now being located or awaited starts. False while the receiver
 * is only searching. */
bool cyrinx_internal_stream_rx_candidate(const cyrinx_stream_rx_t *rx, uint64_t *out_start);

/* Worker. The same, only once the start is final: the frame is awaited, not being located. */
bool cyrinx_internal_stream_rx_located(const cyrinx_stream_rx_t *rx, uint64_t *out_start);

/* Worker. Give up that frame, which the caller knows is something else, and search again from `resume`
 * (or just past the detection, if later). Without this a real frame that follows would go unnoticed
 * until the false one's whole length had been received. The audio since then is still held. */
void cyrinx_internal_stream_rx_dismiss(cyrinx_stream_rx_t *rx, uint64_t resume);

/* Called in process(), before a gap makes the receiver give up the frame whose chirp starts at `start`;
 * `located` is as in cyrinx_internal_stream_rx_located. Returning true says that it is no frame: the
 * receiver dismisses it and searches the audio before the gap on from *out_resume. */
typedef bool (*cyrinx_internal_stream_rx_cut_fn)(void *context, uint64_t start, bool located,
                                                 uint64_t *out_resume);

/* Exclusive, like reset, which keeps it. */
void cyrinx_internal_stream_rx_on_cut(cyrinx_stream_rx_t *rx, cyrinx_internal_stream_rx_cut_fn cut,
                                      void *context);

#endif /* CYRINX_STREAM_RX_INTERNAL_H */
