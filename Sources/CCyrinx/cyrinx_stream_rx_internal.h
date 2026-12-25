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
#include "cyrinx_bulk_internal.h"

#define CYRINX_STREAM_RX_FAULT_ALLOCATE_IN_PUSH 1u
#define CYRINX_STREAM_RX_FAULT_CORRELATE_IN_PUSH 2u
#define CYRINX_STREAM_RX_FAULT_FFT_IN_PUSH 4u
/* The next frame decode reports what the decoder reports when it cannot get
 * its work buffers (ERR_DECODE with selection reason RESOURCE_FAILURE); the
 * flag clears itself. */
#define CYRINX_STREAM_RX_FAULT_DECODE_RESOURCE_ONCE 8u

/* Most kinds of frame one receiver listens for. */
#define CYRINX_INTERNAL_STREAM_RX_MAX_SHAPES 4u

/* cyrinx_stream_rx_create for a receiver that listens for any of `count` profiles. They must have the same
 * sample rate and preamble chirp, and be impossible to mistake for each other: guard intervals at least
 * 1,024 samples apart, or equal ones with another modulation, code rate or symbol count. They must also
 * have the same transform size and different numbers (ERR_INVALID_ARGUMENT otherwise). A frame with a valid
 * block is reported as soon as its own length is in and that decode has run, and the event's profile_id says
 * which profile it was. A frame of which no block could be read is reported as the longest one, once that
 * length is in, unless a readable frame that began inside it has been reported by then. The caller's buffers
 * for drain must fit the largest profile. Bit i of `follow`: when profiles[i]'s own receiver leaves a frame
 * of it unfinished, decode it again following echoes (CYRINX_RECEIVER_ECHO_FOLLOWING_EXPERIMENTAL), which
 * takes most of a second of processor time or more. A frame of which nothing was read may be the start of a
 * longer one; then this waits until the sound has ended. Of two marked profiles
 * that are both shorter than a third, the longer must last long enough to hear, before it is tried, whether
 * the sound ended with the shorter (ERR_INVALID_ARGUMENT). */
cyrinx_abi_status_t cyrinx_internal_stream_rx_create_shapes(const cyrinx_profile_v2_t *const *profiles,
                                                            uint32_t count, uint32_t follow,
                                                            const cyrinx_stream_rx_config_t *config,
                                                            const cyrinx_stream_rx_allocator_t *allocator,
                                                            cyrinx_stream_rx_t **out_rx);

/* Keep the blocks that fail in `store`, and add them up with their later copies
 * (cyrinx_internal_bulk_combine). The caller owns the store, which this empties. It must outlive the
 * receiver, and serve no other. Without one, as after create, or with NULL, nothing is added up. Exclusive,
 * like reset. */
void cyrinx_internal_stream_rx_set_store(cyrinx_stream_rx_t *rx, cyrinx_combine_store *store);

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

/* Worker. Where the chirp of a frame starts whose sound may still be arriving; ask for index 0, 1, ...
 * until false. With several profiles, those come first that were not readable at a shorter length and may
 * still be longer, without those known to be echoes of a delivered frame. The last is the one being located
 * or awaited, whatever it is. None while the receiver is only searching. */
bool cyrinx_internal_stream_rx_candidate(const cyrinx_stream_rx_t *rx, uint32_t index, uint64_t *out_start);

/* Worker. Whether the sound that begins with the chirp at `start`, a candidate, goes on with symbols of one
 * of the profiles: 1 or 0, or -1 while that takes more audio, at most the chirp and two symbols. An echo or a
 * knock that was taken for a chirp does not. */
int cyrinx_internal_stream_rx_has_symbols(const cyrinx_stream_rx_t *rx, uint64_t start);

/* Worker. The frame the search has stopped at, only once its start is final: it is awaited, not being
 * located. With several profiles that is until the shortest one's length is in. */
bool cyrinx_internal_stream_rx_located(const cyrinx_stream_rx_t *rx, uint64_t *out_start);

/* Worker. Give up that frame, which the caller knows is something else, and search again from `resume`
 * (or just past the detection, if later). Without this a real frame that follows would go unnoticed
 * until the false one's whole length had been received. The audio since then is still held. */
void cyrinx_internal_stream_rx_dismiss(cyrinx_stream_rx_t *rx, uint64_t resume);

/* Worker. With several profiles: give up the frames that were not readable at a shorter length and still
 * wait for a longer one, if their chirp starts before `until` and the longest would last at least to
 * `reaches`. The caller knows of something else in that time. True when there was one. */
bool cyrinx_internal_stream_rx_dismiss_waiting(cyrinx_stream_rx_t *rx, uint64_t until, uint64_t reaches);

/* Called in process(), before a gap makes the receiver give up the frame whose chirp starts at `start`;
 * `located` is as in cyrinx_internal_stream_rx_located. Returning true says that it is no frame: the
 * receiver dismisses it and searches the audio before the gap on from *out_resume. With several profiles it
 * is also called for each frame that waited for a longer one when the gap came. That is only a notice: the
 * search has long gone on behind such a frame, so the answer is ignored. No call is made for one that would
 * not have been reported either, such as an echo inside a frame that was. */
typedef bool (*cyrinx_internal_stream_rx_cut_fn)(void *context, uint64_t start, bool located,
                                                 uint64_t *out_resume);

/* Exclusive, like reset, which keeps it. */
void cyrinx_internal_stream_rx_on_cut(cyrinx_stream_rx_t *rx, cyrinx_internal_stream_rx_cut_fn cut,
                                      void *context);

#endif /* CYRINX_STREAM_RX_INTERNAL_H */
