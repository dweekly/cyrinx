/* Apple audio-unit callbacks for the real-time PCM bridge (C3-14). See
 * include/cyrinx_audio_bridge.h. The callbacks run on the audio unit's
 * real-time thread: they touch only memory allocated by
 * cyrinx_audio_bridge_unit_create and call AudioUnitRender plus the bridge.
 */
#if defined(__APPLE__)
#include "cyrinx_audio_bridge.h"

#include <TargetConditionals.h>
#include <stdlib.h>

struct cyrinx_audio_bridge_unit {
    cyrinx_audio_bridge_t *bridge;
    AudioUnit unit;
    uint32_t channel_count;
    uint32_t max_frames;
    AudioBufferList *list;  /* channel_count non-interleaved buffers */
    float *samples;         /* channel_count * max_frames */
    const float **channels; /* channel_count pointers into samples */
};

cyrinx_audio_bridge_unit_t *cyrinx_audio_bridge_unit_create(cyrinx_audio_bridge_t *bridge, AudioUnit unit,
                                                            uint32_t channel_count, uint32_t max_frames) {
    if (bridge == NULL || unit == NULL || channel_count > CYRINX_AUDIO_BRIDGE_MAX_OUTPUT_CHANNELS)
        return NULL;
    cyrinx_audio_bridge_unit_t *context = calloc(1, sizeof(*context));
    if (context == NULL)
        return NULL;
    context->bridge = bridge;
    context->unit = unit;
    context->channel_count = channel_count;
    context->max_frames = max_frames;
    if (channel_count > 0 && max_frames > 0) {
        size_t list_bytes = offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer) * channel_count;
        context->list = calloc(1, list_bytes);
        context->samples = calloc((size_t)channel_count * max_frames, sizeof(float));
        context->channels = calloc(channel_count, sizeof(float *));
        if (context->list == NULL || context->samples == NULL || context->channels == NULL) {
            cyrinx_audio_bridge_unit_destroy(context);
            return NULL;
        }
        context->list->mNumberBuffers = channel_count;
        for (uint32_t c = 0; c < channel_count; c++)
            context->channels[c] = context->samples + (size_t)c * max_frames;
    }
    return context;
}

void cyrinx_audio_bridge_unit_destroy(cyrinx_audio_bridge_unit_t *context) {
    if (context == NULL)
        return;
    free(context->list);
    free(context->samples);
    free((void *)context->channels);
    free(context);
}

/* ---- BEGIN REAL-TIME CAPTURE PATH ---- */

/* The host time the audio system attached to a callback, 0 when it gave none. */
static uint64_t host_time_of(const AudioTimeStamp *timestamp) {
    if (timestamp == NULL || (timestamp->mFlags & kAudioTimeStampHostTimeValid) == 0)
        return 0;
    return timestamp->mHostTime;
}

OSStatus cyrinx_audio_bridge_input_proc(void *refCon, AudioUnitRenderActionFlags *flags,
                                        const AudioTimeStamp *timestamp, UInt32 bus, UInt32 frames,
                                        AudioBufferList *data) {
    (void)data;
    cyrinx_audio_bridge_unit_t *context = refCon;
    int has_time = timestamp != NULL && (timestamp->mFlags & kAudioTimeStampSampleTimeValid) != 0;
    double sample_time = has_time ? timestamp->mSampleTime : 0.0;
    uint64_t host_time = host_time_of(timestamp);
    OSStatus status = noErr;
    if (frames > context->max_frames || context->list == NULL) {
        status = kAudioUnitErr_TooManyFramesToProcess;
    } else {
        for (uint32_t c = 0; c < context->channel_count; c++) {
            AudioBuffer *buffer = &context->list->mBuffers[c];
            buffer->mNumberChannels = 1;
            buffer->mDataByteSize = frames * (UInt32)sizeof(float);
            buffer->mData = (void *)context->channels[c];
        }
        status = AudioUnitRender(context->unit, flags, timestamp, bus, frames, context->list);
    }
    if (status != noErr) {
        cyrinx_audio_bridge_note_device_error(context->bridge);
        (void)cyrinx_audio_bridge_capture_timed(context->bridge, NULL, 0, frames, sample_time, has_time,
                                                host_time);
        return noErr;
    }
    (void)cyrinx_audio_bridge_capture_timed(context->bridge, context->channels, context->channel_count,
                                            frames, sample_time, has_time, host_time);
    return noErr;
}

/* ---- END REAL-TIME CAPTURE PATH ---- */

/* ---- BEGIN REAL-TIME RENDER PATH ---- */

OSStatus cyrinx_audio_bridge_output_proc(void *refCon, AudioUnitRenderActionFlags *flags,
                                         const AudioTimeStamp *timestamp, UInt32 bus, UInt32 frames,
                                         AudioBufferList *data) {
    (void)flags;
    (void)bus;
    cyrinx_audio_bridge_unit_t *context = refCon;
    if (data == NULL)
        return noErr;
    int has_time = timestamp != NULL && (timestamp->mFlags & kAudioTimeStampSampleTimeValid) != 0;
    double sample_time = has_time ? timestamp->mSampleTime : 0.0;
    uint64_t host_time = host_time_of(timestamp);
    float *channels[CYRINX_AUDIO_BRIDGE_MAX_OUTPUT_CHANNELS];
    uint32_t count = data->mNumberBuffers;
    if (count > CYRINX_AUDIO_BRIDGE_MAX_OUTPUT_CHANNELS)
        count = CYRINX_AUDIO_BRIDGE_MAX_OUTPUT_CHANNELS;
    for (uint32_t c = 0; c < count; c++) {
        AudioBuffer *buffer = &data->mBuffers[c];
        int usable = buffer->mData != NULL && buffer->mDataByteSize >= frames * sizeof(float);
        channels[c] = usable ? (float *)buffer->mData : NULL;
    }
    (void)cyrinx_audio_bridge_render_timed(context->bridge, channels, count, frames, sample_time, has_time,
                                           host_time);
    return noErr;
}

/* ---- END REAL-TIME RENDER PATH ---- */

#if TARGET_OS_OSX
OSStatus cyrinx_audio_bridge_property_listener(AudioObjectID object, UInt32 count,
                                               const AudioObjectPropertyAddress *addresses, void *bridge) {
    (void)object;
    if (bridge == NULL)
        return noErr;
    uint32_t bits = 0;
    for (UInt32 i = 0; i < count; i++) {
        switch (addresses[i].mSelector) {
        case kAudioDevicePropertyNominalSampleRate:
            bits |= CYRINX_AUDIO_BRIDGE_NOTICE_RATE;
            break;
        case kAudioDeviceProcessorOverload:
            bits |= CYRINX_AUDIO_BRIDGE_NOTICE_OVERLOAD;
            break;
        case kAudioDevicePropertyDeviceIsAlive:
            bits |= CYRINX_AUDIO_BRIDGE_NOTICE_DEVICE_DEAD;
            break;
        default:
            bits |= CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE;
            break;
        }
    }
    cyrinx_audio_bridge_post_notice(bridge, bits);
    return noErr;
}
#endif

#endif /* __APPLE__ */
