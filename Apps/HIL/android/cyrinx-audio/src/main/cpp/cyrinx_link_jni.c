/* JNI binding of the C live link (cyrinx_link.h) for the Android audio adapter.
 *
 * Each Kotlin call reaches one C call plus bounded copies; the binding makes no protocol
 * decision. Real-time entry points: linkPush and linkDeclareGap (capture thread) and
 * linkRender (render thread) use a direct ByteBuffer bound once before the thread started,
 * convert PCM16 through scratch allocated at bind time, and create no JNI object, take no lock
 * and allocate nothing. Every other call belongs to the link's worker thread.
 */
#include <cyrinx/cyrinx_link.h>
#include <jni.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define BUFFER_FLOAT 0
#define BUFFER_PCM16 1
#define BINDING_NOT_BOUND (-100)

#define EVENT_LONGS 22
#define SNAPSHOT_LONGS 25
#define MAILBOX_LONGS 5

typedef struct binding {
    int encoding;
    void *buffer;
    size_t capacity; /* frames */
    float *scratch;  /* PCM16 conversion, capacity * channels floats */
} binding_t;

typedef struct link_handle {
    cyrinx_link_t *link;
    uint32_t channels;
    binding_t capture;
    binding_t render;
} link_handle_t;

static link_handle_t *from(jlong ptr) {
    return (link_handle_t *)(intptr_t)ptr;
}

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkCreate(
    JNIEnv *env, jclass cls, jint bearer, jint tx_profile, jint rx_profile, jint second_rx_profile,
    jint channels, jint geometry,
    jlong seed, jint max_message, jlongArray out_handle) {
    (void)cls;
    if (!out_handle || (*env)->GetArrayLength(env, out_handle) < 1 || tx_profile < 0 || rx_profile < 0 ||
        second_rx_profile < 0 || channels < 1 || channels > 2 || max_message <= 0 || bearer < 0 || geometry < 0 || seed == 0)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    cyrinx_link_config_t config;
    cyrinx_link_config_init(&config);
    if (bearer > 0)
        config.bearer = (uint32_t)bearer;
    config.tx_profile_id = (uint32_t)tx_profile;
    config.rx_profile_id = (uint32_t)rx_profile;
    config.second_rx_profile_id = (uint32_t)second_rx_profile;
    config.channel_count = (uint32_t)channels;
    if (geometry > 0)
        config.control_geometry = (uint32_t)geometry;
    config.random_seed = (uint64_t)seed;
    config.max_message_bytes = (uint32_t)max_message;
    link_handle_t *handle = calloc(1, sizeof(*handle));
    if (!handle)
        return CYRINX_STATUS_ERR_INTERNAL;
    handle->channels = (uint32_t)channels;
    cyrinx_abi_status_t status = cyrinx_link_create(&config, &handle->link);
    if (status != CYRINX_STATUS_OK) {
        free(handle);
        return status;
    }
    jlong value = (jlong)(intptr_t)handle;
    (*env)->SetLongArrayRegion(env, out_handle, 0, 1, &value);
    return CYRINX_STATUS_OK;
}

/* Worker, after every audio thread has stopped. */
JNIEXPORT void JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkDestroy(JNIEnv *env, jclass cls, jlong ptr) {
    (void)env;
    (void)cls;
    link_handle_t *handle = from(ptr);
    if (!handle)
        return;
    cyrinx_link_destroy(handle->link);
    free(handle->capture.scratch);
    free(handle->render.scratch);
    free(handle);
}

static jint bind(JNIEnv *env, binding_t *binding, jobject buffer, jint encoding, jint capacity_frames,
                 uint32_t channels) {
    if (!buffer || capacity_frames <= 0 || (encoding != BUFFER_FLOAT && encoding != BUFFER_PCM16))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    size_t sample_bytes = encoding == BUFFER_FLOAT ? sizeof(float) : sizeof(int16_t);
    void *address = (*env)->GetDirectBufferAddress(env, buffer);
    jlong bytes = (*env)->GetDirectBufferCapacity(env, buffer);
    if (!address || bytes < 0 || (uint64_t)bytes < (uint64_t)capacity_frames * channels * sample_bytes)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    float *scratch = NULL;
    if (encoding == BUFFER_PCM16) {
        scratch = calloc((size_t)capacity_frames * channels, sizeof(float));
        if (!scratch)
            return CYRINX_STATUS_ERR_INTERNAL;
    }
    free(binding->scratch);
    binding->scratch = scratch;
    binding->buffer = address;
    binding->capacity = (size_t)capacity_frames;
    binding->encoding = encoding;
    return CYRINX_STATUS_OK;
}

/* Before the capture thread starts: `capacity_frames` interleaved frames of `channels`. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkBindCapture(JNIEnv *env, jclass cls, jlong ptr,
                                                                               jobject buffer, jint encoding,
                                                                               jint capacity_frames) {
    (void)cls;
    link_handle_t *handle = from(ptr);
    return handle ? bind(env, &handle->capture, buffer, encoding, capacity_frames, handle->channels)
                  : CYRINX_STATUS_ERR_INVALID_ARGUMENT;
}

/* Before the render thread starts: mono, `capacity_frames` samples. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkBindRender(JNIEnv *env, jclass cls, jlong ptr,
                                                                              jobject buffer, jint encoding,
                                                                              jint capacity_frames) {
    (void)cls;
    link_handle_t *handle = from(ptr);
    return handle ? bind(env, &handle->render, buffer, encoding, capacity_frames, 1u)
                  : CYRINX_STATUS_ERR_INVALID_ARGUMENT;
}

/* Capture thread. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkPush(JNIEnv *env, jclass cls, jlong ptr,
                                                                        jint frames) {
    (void)env;
    (void)cls;
    link_handle_t *handle = from(ptr);
    if (!handle || frames < 0)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    binding_t *b = &handle->capture;
    if (!b->buffer)
        return BINDING_NOT_BOUND;
    if ((size_t)frames > b->capacity)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    const float *samples = b->buffer;
    if (b->encoding == BUFFER_PCM16) {
        const int16_t *pcm = b->buffer;
        size_t count = (size_t)frames * handle->channels;
        for (size_t i = 0; i < count; i++)
            b->scratch[i] = (float)pcm[i] / 32768.0f;
        samples = b->scratch;
    }
    return cyrinx_link_push_capture(handle->link, samples, (size_t)frames);
}

/* Capture thread. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkDeclareGap(JNIEnv *env, jclass cls, jlong ptr,
                                                                              jlong missing) {
    (void)env;
    (void)cls;
    link_handle_t *handle = from(ptr);
    if (!handle || missing < 0)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    return cyrinx_link_declare_gap(handle->link, (uint64_t)missing);
}

/* Render thread: write `frames` mono samples to the bound buffer. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkRender(JNIEnv *env, jclass cls, jlong ptr,
                                                                          jint frames) {
    (void)env;
    (void)cls;
    link_handle_t *handle = from(ptr);
    if (!handle || frames < 0)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    binding_t *b = &handle->render;
    if (!b->buffer)
        return BINDING_NOT_BOUND;
    if ((size_t)frames > b->capacity)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    float *out = b->encoding == BUFFER_PCM16 ? b->scratch : (float *)b->buffer;
    cyrinx_abi_status_t status = cyrinx_link_render(handle->link, out, (size_t)frames);
    if (status == CYRINX_STATUS_OK && b->encoding == BUFFER_PCM16) {
        int16_t *pcm = b->buffer;
        for (jint i = 0; i < frames; i++) {
            float v = out[i] * 32767.0f;
            pcm[i] = (int16_t)(v > 32767.0f ? 32767.0f : (v < -32768.0f ? -32768.0f : v));
        }
    }
    return status;
}

/* ---------------- Worker ---------------- */

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkStart(JNIEnv *env, jclass cls, jlong ptr) {
    (void)env;
    (void)cls;
    return from(ptr) ? cyrinx_link_start(from(ptr)->link, NULL) : CYRINX_STATUS_ERR_INVALID_ARGUMENT;
}

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkStop(JNIEnv *env, jclass cls, jlong ptr) {
    (void)env;
    (void)cls;
    return from(ptr) ? cyrinx_link_stop(from(ptr)->link, NULL) : CYRINX_STATUS_ERR_INVALID_ARGUMENT;
}

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkDisconnect(JNIEnv *env, jclass cls, jlong ptr) {
    (void)env;
    (void)cls;
    return from(ptr) ? cyrinx_link_disconnect(from(ptr)->link, NULL) : CYRINX_STATUS_ERR_INVALID_ARGUMENT;
}

/* connection: the only link connection the message may go to, or 0 for whichever is active. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkSend(JNIEnv *env, jclass cls, jlong ptr,
                                                                        jlong connection, jbyteArray payload,
                                                                        jint flags,
                                                                        jlongArray out_command) {
    (void)cls;
    link_handle_t *handle = from(ptr);
    if (!handle || !payload || flags < 0 || connection < 0)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    jsize length = (*env)->GetArrayLength(env, payload);
    jbyte *bytes = (*env)->GetByteArrayElements(env, payload, NULL);
    if (!bytes)
        return CYRINX_STATUS_ERR_INTERNAL;
    uint64_t command = 0;
    cyrinx_abi_status_t status =
        connection == 0
            ? cyrinx_link_send(handle->link, (const uint8_t *)bytes, (size_t)length, (uint32_t)flags, &command)
            : cyrinx_link_send_on(handle->link, (uint64_t)connection, (const uint8_t *)bytes, (size_t)length,
                                  (uint32_t)flags, &command);
    (*env)->ReleaseByteArrayElements(env, payload, bytes, JNI_ABORT);
    if (status == CYRINX_STATUS_OK && out_command && (*env)->GetArrayLength(env, out_command) >= 1) {
        jlong value = (jlong)command;
        (*env)->SetLongArrayRegion(env, out_command, 0, 1, &value);
    }
    return status;
}

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkCancel(JNIEnv *env, jclass cls, jlong ptr,
                                                                          jlong transfer) {
    (void)env;
    (void)cls;
    return from(ptr) ? cyrinx_link_cancel(from(ptr)->link, (uint64_t)transfer, NULL)
                     : CYRINX_STATUS_ERR_INVALID_ARGUMENT;
}

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkService(JNIEnv *env, jclass cls, jlong ptr) {
    (void)env;
    (void)cls;
    return from(ptr) ? cyrinx_link_service(from(ptr)->link) : CYRINX_STATUS_ERR_INVALID_ARGUMENT;
}

/* out (EVENT_LONGS): kind, status, state, reason, outcome, direction, role, peer wire id, local
 * wire id, fragments total, fragments valid, fragment mask, sequence, tick, command, transfer,
 * connection, peer, bytes, sample first, sample end, value. sha256: 32 bytes. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkPollEvent(JNIEnv *env, jclass cls, jlong ptr,
                                                                             jlongArray out, jbyteArray sha256) {
    (void)cls;
    link_handle_t *handle = from(ptr);
    if (!handle || !out || !sha256 || (*env)->GetArrayLength(env, out) < EVENT_LONGS ||
        (*env)->GetArrayLength(env, sha256) < 32)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    cyrinx_link_event_t e;
    memset(&e, 0, sizeof(e));
    e.struct_size = CYRINX_LINK_EVENT_V1_SIZE;
    e.abi_version = CYRINX_LINK_ABI_VERSION;
    cyrinx_abi_status_t status = cyrinx_link_poll_event(handle->link, &e);
    if (status != CYRINX_STATUS_OK)
        return status;
    jlong v[EVENT_LONGS] = {e.kind,
                            e.status,
                            e.state,
                            e.reason,
                            e.outcome,
                            e.direction,
                            e.role,
                            e.peer_wire_id,
                            e.local_wire_id,
                            e.fragments_total,
                            e.fragments_valid,
                            e.fragment_mask,
                            (jlong)e.sequence,
                            (jlong)e.tick,
                            (jlong)e.command,
                            (jlong)e.transfer,
                            (jlong)e.connection,
                            (jlong)e.peer,
                            (jlong)e.bytes,
                            (jlong)e.sample_first,
                            (jlong)e.sample_end,
                            (jlong)e.value};
    (*env)->SetLongArrayRegion(env, out, 0, EVENT_LONGS, v);
    (*env)->SetByteArrayRegion(env, sha256, 0, 32, (const jbyte *)e.sha256);
    return CYRINX_STATUS_OK;
}

/* out: transfer, connection, peer, peer wire id, length of the oldest received message. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkMailboxPeek(JNIEnv *env, jclass cls,
                                                                               jlong ptr, jlongArray out) {
    (void)cls;
    link_handle_t *handle = from(ptr);
    if (!handle || !out || (*env)->GetArrayLength(env, out) < MAILBOX_LONGS)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    cyrinx_link_mailbox_entry_t entry = {0};
    entry.struct_size = CYRINX_LINK_MAILBOX_ENTRY_V1_SIZE;
    entry.abi_version = CYRINX_LINK_ABI_VERSION;
    cyrinx_abi_status_t status = cyrinx_link_mailbox_peek_entry(handle->link, &entry);
    if (status != CYRINX_STATUS_OK)
        return status;
    jlong v[MAILBOX_LONGS] = {(jlong)entry.transfer, (jlong)entry.connection, (jlong)entry.peer,
                              (jlong)entry.peer_wire_id, (jlong)entry.length};
    (*env)->SetLongArrayRegion(env, out, 0, MAILBOX_LONGS, v);
    return CYRINX_STATUS_OK;
}

/* Copy a received message out of the mailbox. out_length[0] receives its size, also when
 * `out` is too small (BUFFER_TOO_SMALL, the entry stays). */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkClaim(JNIEnv *env, jclass cls, jlong ptr,
                                                                         jlong transfer, jbyteArray out,
                                                                         jintArray out_length) {
    (void)cls;
    link_handle_t *handle = from(ptr);
    if (!handle || !out || !out_length || (*env)->GetArrayLength(env, out_length) < 1)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    jsize capacity = (*env)->GetArrayLength(env, out);
    jbyte *bytes = (*env)->GetByteArrayElements(env, out, NULL);
    if (!bytes)
        return CYRINX_STATUS_ERR_INTERNAL;
    size_t length = 0;
    cyrinx_abi_status_t status =
        cyrinx_link_claim(handle->link, (uint64_t)transfer, (uint8_t *)bytes, (size_t)capacity, &length);
    (*env)->ReleaseByteArrayElements(env, out, bytes, status == CYRINX_STATUS_OK ? 0 : JNI_ABORT);
    jint n = (jint)length;
    (*env)->SetIntArrayRegion(env, out_length, 0, 1, &n);
    return status;
}

/* out (SNAPSHOT_LONGS): lifecycle, connection state, role, local wire id, peer wire id,
 * mailbox count, tick, captured, rendered, frames received, control received, self frames
 * gated, self frames by id, frames unparsed, fragments damaged, frames ignored, events dropped,
 * receiver overflows, transmissions, engine control rejected, carrier deferrals, render
 * underruns, transfers started, how clearly the peer is heard: least and most. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_LinkNative_linkSnapshot(JNIEnv *env, jclass cls, jlong ptr,
                                                                            jlongArray out) {
    (void)cls;
    link_handle_t *handle = from(ptr);
    if (!handle || !out || (*env)->GetArrayLength(env, out) < SNAPSHOT_LONGS)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    cyrinx_link_snapshot_t s;
    memset(&s, 0, sizeof(s));
    s.struct_size = CYRINX_LINK_SNAPSHOT_V1_SIZE;
    s.abi_version = CYRINX_LINK_ABI_VERSION;
    cyrinx_abi_status_t status = cyrinx_link_snapshot(handle->link, &s);
    if (status != CYRINX_STATUS_OK)
        return status;
    jlong v[SNAPSHOT_LONGS] = {s.lifecycle,
                               s.connection_state,
                               s.role,
                               s.local_wire_id,
                               s.peer_wire_id,
                               s.mailbox_count,
                               (jlong)s.tick,
                               (jlong)s.captured_samples,
                               (jlong)s.rendered_samples,
                               (jlong)s.frames_received,
                               (jlong)s.control_received,
                               (jlong)s.self_frames_gated,
                               (jlong)s.self_frames_by_id,
                               (jlong)s.frames_unparsed,
                               (jlong)s.fragments_damaged,
                               (jlong)s.frames_ignored,
                               (jlong)s.events_dropped,
                               (jlong)s.receiver_overflows,
                               (jlong)s.transmissions,
                               (jlong)s.engine_control_rejected,
                               (jlong)s.carrier_deferrals,
                               (jlong)s.render_underruns,
                               (jlong)s.transfers_started,
                               s.heard_least_cdb,
                               s.heard_most_cdb};
    (*env)->SetLongArrayRegion(env, out, 0, SNAPSHOT_LONGS, v);
    return CYRINX_STATUS_OK;
}
