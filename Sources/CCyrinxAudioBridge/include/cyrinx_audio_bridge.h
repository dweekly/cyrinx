/* Cyrinx Apple audio adapter: the real-time PCM bridge (C3-14). Experimental,
 * internal to the Swift package; not part of the installed C API.
 *
 * The bridge is what an audio callback calls. It holds no DSP and no policy:
 * on the input side it copies the device's planar PCM into the streaming
 * receiver's producer endpoint (cyrinx_stream_rx_push), turning reported
 * discontinuities into cyrinx_stream_rx_declare_gap; on the output side it
 * calls cyrinx_stream_tx_render and copies the result to the output channels
 * the caller selected, writing silence to the others. It is written in C so
 * that the callback path runs no Swift runtime code and can count what it
 * sees with C11 atomics.
 *
 * Threads.
 *   - Capture thread: cyrinx_audio_bridge_capture only. One at a time.
 *   - Render thread: cyrinx_audio_bridge_render only. One at a time.
 *   - Control thread: everything else. set_routing, arm, disarm,
 *     request_break, post_notice, take_notices, take_overloads, counters and
 *     active_calls may run while the capture and render threads are running. create, destroy,
 *     attach_rx, attach_tx and set_input_map require the bridge to be disarmed
 *     and no capture or render call to be in progress (active_calls == 0).
 * Any thread may call post_notice (for example a property listener).
 *
 * Real-time path. capture and render do not allocate, lock, wait, log or call
 * application code. They copy samples through scratch storage allocated by
 * create, in pieces of at most scratch_frames, so a callback of any length is
 * accepted. Their work is proportional to the frame count.
 */
#ifndef CYRINX_AUDIO_BRIDGE_H
#define CYRINX_AUDIO_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#include "cyrinx/cyrinx_link.h"
#include "cyrinx/cyrinx_stream_rx.h"
#include "cyrinx/cyrinx_stream_tx.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Output channels the routing mask can address. */
#define CYRINX_AUDIO_BRIDGE_MAX_OUTPUT_CHANNELS 32u
/* Receiver channels: mono or a primary/secondary pair. */
#define CYRINX_AUDIO_BRIDGE_MAX_CAPTURE_CHANNELS 2u
/* Input map entry meaning "no device channel". */
#define CYRINX_AUDIO_BRIDGE_NO_CHANNEL UINT32_MAX

/* Notice bits a listener can post for the control thread to read. */
#define CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE 1u        /* default device or stream layout changed */
#define CYRINX_AUDIO_BRIDGE_NOTICE_RATE 2u         /* nominal sample rate changed */
#define CYRINX_AUDIO_BRIDGE_NOTICE_OVERLOAD 4u     /* the device reported a processor overload */
#define CYRINX_AUDIO_BRIDGE_NOTICE_INTERRUPTION 8u /* the OS interrupted or resumed audio */
#define CYRINX_AUDIO_BRIDGE_NOTICE_DEVICE_DEAD 16u /* the device went away */

typedef struct cyrinx_audio_bridge_counters {
    /* Capture side. */
    uint64_t capture_callbacks;
    uint64_t capture_frames;          /* frames the device delivered to capture */
    uint64_t capture_disarmed_frames; /* frames delivered while disarmed; declared as a gap once armed */
    uint64_t capture_overflow_calls;  /* calls in which the receiver's ingress ring was full */
    uint64_t capture_timestamp_gaps;  /* device time jumped forward: frames were lost */
    uint64_t capture_timestamp_gap_frames;
    uint64_t capture_timestamp_backsteps; /* device time went backwards or overlapped */
    uint64_t capture_breaks;              /* continuity breaks declared on request */
    uint64_t capture_dropped_calls;       /* calls whose samples could not be read (a missing channel
                                           * or a device read error), declared missing */
    uint64_t capture_device_errors;       /* device read errors (AudioUnitRender failed) */
    uint64_t capture_clipped_samples[2];  /* per receiver channel, |x| >= 1 */
    uint64_t capture_nonfinite_samples;
    uint64_t capture_duplicated_calls; /* stereo calls whose two channels were bit-identical */
    uint64_t capture_max_frames;       /* largest single capture call */
    /* Render side. */
    uint64_t render_callbacks;
    uint64_t render_frames;
    uint64_t render_silent_frames;   /* rendered while disarmed or with no transmitter */
    uint64_t render_errors;          /* cyrinx_stream_tx_render failures (silence written) */
    uint64_t render_clipped_samples; /* transmitter samples with |x| > 1 */
    uint64_t render_max_frames;
    /* Control. */
    uint64_t notices_posted;
} cyrinx_audio_bridge_counters_t;

/* Where and when the latest armed call in one direction happened. `position`
 * is the sink's sample position of the call's first frame: for capture, the
 * receiver's (or link's) capture clock, declared gaps included; for render,
 * the transmitter's (or link's) render clock. `host_time` is the host clock
 * (mach_absolute_time units on Apple platforms) the audio system attached to
 * the call, 0 when it gave none. `sample_time` is the device's sample time
 * for the call, valid when has_sample_time is nonzero. A call made while the
 * bridge is disarmed, or with no sink attached, records nothing. */
typedef struct cyrinx_audio_bridge_anchor {
    uint64_t calls; /* anchors recorded in this direction; 0: none yet, the rest is zero */
    uint64_t position;
    uint64_t host_time;
    double sample_time;
    uint32_t has_sample_time;
    uint32_t frames;
} cyrinx_audio_bridge_anchor_t;

typedef struct cyrinx_audio_bridge_timing {
    cyrinx_audio_bridge_anchor_t capture;
    cyrinx_audio_bridge_anchor_t render;
} cyrinx_audio_bridge_timing_t;

typedef struct cyrinx_audio_bridge cyrinx_audio_bridge_t;

/* Allocate a bridge with scratch for scratch_frames frames per piece
 * (1..1048576). Returns NULL on a bad argument or allocation failure. The
 * bridge starts disarmed, routing to channel 0, input map {0, NO_CHANNEL}. */
cyrinx_audio_bridge_t *_Nullable cyrinx_audio_bridge_create(uint32_t scratch_frames);
void cyrinx_audio_bridge_destroy(cyrinx_audio_bridge_t *_Nullable bridge);

/* Exclusive. The receiver's channel count must equal the number of mapped
 * input channels; the bridge does not own either context. NULL detaches. */
void cyrinx_audio_bridge_attach_rx(cyrinx_audio_bridge_t *_Nonnull bridge, cyrinx_stream_rx_t *_Nullable rx);
void cyrinx_audio_bridge_attach_tx(cyrinx_audio_bridge_t *_Nonnull bridge, cyrinx_stream_tx_t *_Nullable tx);

/* Exclusive. Attach a live link (cyrinx_link.h) instead of a receiver and a
 * transmitter: capture then goes to cyrinx_link_push_capture and
 * cyrinx_link_declare_gap, render comes from cyrinx_link_render. While a link
 * is attached, attached rx and tx contexts are not used. The link's
 * channel_count must equal the number of mapped input channels; the bridge
 * does not own it. NULL detaches. */
void cyrinx_audio_bridge_attach_link(cyrinx_audio_bridge_t *_Nonnull bridge, cyrinx_link_t *_Nullable link);

/* Exclusive. Device channel index feeding receiver channel 0 (primary) and 1
 * (secondary, or CYRINX_AUDIO_BRIDGE_NO_CHANNEL for mono). Returns 0, or -1 if
 * primary is NO_CHANNEL. */
int cyrinx_audio_bridge_set_input_map(cyrinx_audio_bridge_t *_Nonnull bridge, uint32_t primary,
                                      uint32_t secondary);

/* Any time. Bit c set: output channel c carries the transmitter's signal;
 * clear: silence. */
void cyrinx_audio_bridge_set_routing(cyrinx_audio_bridge_t *_Nonnull bridge, uint32_t mask);
uint32_t cyrinx_audio_bridge_routing(const cyrinx_audio_bridge_t *_Nonnull bridge);

/* Any time. Armed, capture pushes to the receiver and render pulls from the
 * transmitter; disarmed, capture drops (and later declares) what it is given
 * and render writes silence. */
void cyrinx_audio_bridge_arm(cyrinx_audio_bridge_t *_Nonnull bridge);
void cyrinx_audio_bridge_disarm(cyrinx_audio_bridge_t *_Nonnull bridge);

/* Any time. The next capture call declares a zero-length gap before its
 * samples: a break in continuity with no samples known to be missing (for
 * example after a route change). */
void cyrinx_audio_bridge_request_break(cyrinx_audio_bridge_t *_Nonnull bridge);

/* Any thread. OR notice bits into the pending set. */
void cyrinx_audio_bridge_post_notice(cyrinx_audio_bridge_t *_Nonnull bridge, uint32_t bits);
/* Control. Return and clear the pending notice bits. */
uint32_t cyrinx_audio_bridge_take_notices(cyrinx_audio_bridge_t *_Nonnull bridge);
/* Control. Return and clear how many posts carried the overload bit since the
 * last call: the pending set holds the bit once however often it was posted. */
uint32_t cyrinx_audio_bridge_take_overloads(cyrinx_audio_bridge_t *_Nonnull bridge);

/* Control. Capture and render calls currently in progress. */
uint32_t cyrinx_audio_bridge_active_calls(const cyrinx_audio_bridge_t *_Nonnull bridge);

void cyrinx_audio_bridge_counters(const cyrinx_audio_bridge_t *_Nonnull bridge,
                                  cyrinx_audio_bridge_counters_t *_Nonnull out);

/* Capture thread, real-time safe. `channels` holds channel_count planar
 * buffers of `frames` samples. sample_time is the device time of the first
 * frame, used only when has_sample_time is nonzero: a forward jump from the
 * previous call's end is declared as that many missing frames, a backward
 * step or overlap as a zero-length break. Returns 0, or 1 when the receiver
 * dropped samples (ingress full, recorded by the receiver as an overflow gap),
 * the call was dropped for a missing channel, or the bridge was disarmed after
 * capture had begun (declared as a gap once re-armed). */
int cyrinx_audio_bridge_capture(cyrinx_audio_bridge_t *_Nonnull bridge,
                                const float *_Nullable const *_Nullable channels, uint32_t channel_count,
                                size_t frames, double sample_time, int has_sample_time);

/* Render thread, real-time safe. Writes `frames` samples to each of
 * channel_count planar buffers: the transmitter's output on routed channels,
 * silence elsewhere. A NULL buffer is skipped. Returns 0, or 1 when silence
 * was written because the bridge is disarmed, has no transmitter, or the
 * transmitter failed. */
int cyrinx_audio_bridge_render(cyrinx_audio_bridge_t *_Nonnull bridge,
                               float *_Nullable const *_Nullable channels, uint32_t channel_count,
                               size_t frames);

/* As cyrinx_audio_bridge_capture and cyrinx_audio_bridge_render, also
 * recording the call's host time (0: unknown) and sample position as the
 * direction's latest anchor. The writer never waits; see
 * cyrinx_audio_bridge_timing for the reader. Real-time safe. */
int cyrinx_audio_bridge_capture_timed(cyrinx_audio_bridge_t *_Nonnull bridge,
                                      const float *_Nullable const *_Nullable channels,
                                      uint32_t channel_count, size_t frames, double sample_time,
                                      int has_sample_time, uint64_t host_time);
int cyrinx_audio_bridge_render_timed(cyrinx_audio_bridge_t *_Nonnull bridge,
                                     float *_Nullable const *_Nullable channels, uint32_t channel_count,
                                     size_t frames, double sample_time, int has_sample_time,
                                     uint64_t host_time);

/* Control (any non-real-time thread). The latest capture and render anchors,
 * each one consistent call (read under a sequence counter the real-time side
 * bumps around its write; the reader retries while a write is in progress).
 * Returns 0, or -1 when a consistent copy could not be read in a bounded
 * number of tries, in which case *out is zeroed. */
int cyrinx_audio_bridge_timing(const cyrinx_audio_bridge_t *_Nonnull bridge,
                               cyrinx_audio_bridge_timing_t *_Nonnull out);

/* Exclusive: no capture or render call in progress and none can start. Forgets
 * both anchors, so a device that starts again never has an anchor of its new
 * run paired with one of the last. Sample positions are kept. */
void cyrinx_audio_bridge_reset_timing(cyrinx_audio_bridge_t *_Nonnull bridge);

/* Exclusive, as above. The next capture call comes from another device: its
 * sample time is not compared with the last call's, so it declares no missing
 * frames. Whoever changes the device also requests a break. */
void cyrinx_audio_bridge_forget_device_time(cyrinx_audio_bridge_t *_Nonnull bridge);

/* Capture thread: count one device read error. The caller then passes the
 * lost call to cyrinx_audio_bridge_capture with NULL channels, which declares
 * its frames missing. */
void cyrinx_audio_bridge_note_device_error(cyrinx_audio_bridge_t *_Nonnull bridge);

#if defined(__APPLE__)
#include <AudioToolbox/AudioToolbox.h>
#include <TargetConditionals.h>

/* Apple audio-unit callbacks. Their refCon is a cyrinx_audio_bridge_unit_t,
 * which owns the preallocated AudioBufferList an input callback reads into. */
typedef struct cyrinx_audio_bridge_unit cyrinx_audio_bridge_unit_t;

/* Control. For an input unit: channel_count planar Float32 buffers of
 * max_frames each (the unit's MaximumFramesPerSlice). For an output unit
 * channel_count and max_frames are unused (pass 0). NULL on bad argument or
 * allocation failure. */
cyrinx_audio_bridge_unit_t *_Nullable cyrinx_audio_bridge_unit_create(cyrinx_audio_bridge_t *_Nonnull bridge,
                                                                      AudioUnit _Nonnull unit,
                                                                      uint32_t channel_count,
                                                                      uint32_t max_frames);
/* Control. The unit must be stopped. */
void cyrinx_audio_bridge_unit_destroy(cyrinx_audio_bridge_unit_t *_Nullable context);

/* kAudioOutputUnitProperty_SetInputCallback (AUHAL on macOS, RemoteIO bus 1
 * on iOS): AudioUnitRender into the preallocated buffers, then
 * cyrinx_audio_bridge_capture_timed with the timestamp's sample and host
 * times when it carries them. */
OSStatus cyrinx_audio_bridge_input_proc(void *_Nonnull refCon, AudioUnitRenderActionFlags *_Nonnull flags,
                                        const AudioTimeStamp *_Nonnull timestamp, UInt32 bus, UInt32 frames,
                                        AudioBufferList *_Nullable data);

/* kAudioUnitProperty_SetRenderCallback on a non-interleaved Float32 client
 * format: cyrinx_audio_bridge_render_timed into the unit's buffers, with the
 * timestamp's sample and host times. */
OSStatus cyrinx_audio_bridge_output_proc(void *_Nonnull refCon, AudioUnitRenderActionFlags *_Nonnull flags,
                                         const AudioTimeStamp *_Nonnull timestamp, UInt32 bus, UInt32 frames,
                                         AudioBufferList *_Nullable data);

#if TARGET_OS_OSX
/* AudioObjectPropertyListenerProc whose client data is the bridge: posts the
 * notice matching the property that changed. */
OSStatus cyrinx_audio_bridge_property_listener(AudioObjectID object, UInt32 count,
                                               const AudioObjectPropertyAddress *_Nonnull addresses,
                                               void *_Nullable bridge);
#endif
#endif

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_AUDIO_BRIDGE_H */
