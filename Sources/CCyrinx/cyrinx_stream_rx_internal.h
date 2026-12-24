/* Internal (non-installed) entry points of the streaming receiver: test
 * instrumentation, and what the live link needs to run two receivers on the
 * same audio. Not part of the public ABI surface.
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

/* Two receivers of different profiles on the same audio (cyrinx_link.c).
 * Worker calls, for a context whose queued events have all been drained. */

/* Make this receiver stop after every frame it queues with no valid block,
 * until released: the other receiver may be about to read that frame, and then
 * trying its echoes here is wasted work. Set once, before the first push. */
void cyrinx_internal_stream_rx_pair(cyrinx_stream_rx_t *rx);

/* Let a stopped receiver go on; returns whether it was stopped. */
bool cyrinx_internal_stream_rx_release(cyrinx_stream_rx_t *rx);

/* Whether this receiver may still queue a frame whose chirp starts at, or up
 * to CYRINX_STREAM_RX_PEAK_SEARCH_LAGS after, `start`. */
bool cyrinx_internal_stream_rx_may_read(const cyrinx_stream_rx_t *rx, uint64_t start);

/* Another receiver read the frame [start, end): drop a pending candidate for
 * the same chirp without decoding it, resume the scan no earlier than where
 * that frame's data starts, and take later chirps inside the frame as this
 * receiver takes them inside a frame of its own (delivered only with a valid
 * block). No effect when this receiver has delivered a later frame. */
void cyrinx_internal_stream_rx_read_elsewhere(cyrinx_stream_rx_t *rx, uint64_t start, uint64_t end);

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
