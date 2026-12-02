/* JNI binding of the C streaming receiver and transmitter for the Android audio adapter (C3-15).
 *
 * Every Kotlin call reaches exactly one C call, plus bounded copies. The binding makes no modem
 * decision: it converts sample formats, copies events into Java-owned arrays and returns the C
 * status. Handles are pointers to the small structures below, passed to Kotlin as jlong.
 *
 * Real-time entry points. rxPush, rxDeclareGap and txRender run on the capture and render
 * threads. They read or write a direct ByteBuffer whose address was bound once before the
 * thread started (rxBindBuffer, txBindBuffer), convert PCM16 through scratch storage allocated
 * at bind time, and create no JNI object, take no lock and allocate nothing.
 */
#include <cyrinx/cyrinx_batch.h>
#include <cyrinx/cyrinx_profiles.h>
#include <cyrinx/cyrinx_stream_rx.h>
#include <cyrinx/cyrinx_stream_tx.h>
#include <jni.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* Sample encodings of a bound buffer; the Kotlin side uses the same values. */
#define BUFFER_FLOAT 0
#define BUFFER_PCM16 1

/* A status the C core never returns, for misuse the binding detects itself. */
#define BINDING_NOT_BOUND (-100)

typedef struct rx_handle {
    cyrinx_stream_rx_t *rx;
    uint32_t channels;
    int encoding;
    void *buffer;     /* direct ByteBuffer address, bound once */
    size_t capacity;  /* frames the bound buffer holds */
    float *scratch;   /* PCM16 conversion target, capacity * channels floats */
} rx_handle_t;

typedef struct tx_handle {
    cyrinx_stream_tx_t *tx;
    int encoding;
    void *buffer;
    size_t capacity;
    float *scratch;
} tx_handle_t;

/* The whole registry, so desk profiles 11 to 15 (outside the v2 view) are reachable. */
static int lookup_profile(jint id, cyrinx_profile_v2_t *profile) {
    *profile = (cyrinx_profile_v2_t){.struct_size = CYRINX_PROFILE_V2_SIZE,
                                     .abi_version = CYRINX_PROFILE_V2_ABI_VERSION};
    if (id < 0)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    return cyrinx_profile_v2_get_by_id_all((uint32_t)id, profile);
}

static void set_longs(JNIEnv *env, jlongArray array, const jlong *values, jsize count) {
    if (array && (*env)->GetArrayLength(env, array) >= count)
        (*env)->SetLongArrayRegion(env, array, 0, count, values);
}

/* ---------------- Profiles ---------------- */

JNIEXPORT jintArray JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_profileIds(JNIEnv *env, jclass cls) {
    (void)cls;
    jsize count = (jsize)cyrinx_profile_v2_get_count_all();
    jintArray ids = (*env)->NewIntArray(env, count);
    if (!ids)
        return NULL;
    for (jsize i = 0; i < count; i++) {
        cyrinx_profile_v2_t profile = {.struct_size = CYRINX_PROFILE_V2_SIZE,
                                       .abi_version = CYRINX_PROFILE_V2_ABI_VERSION};
        jint id = -1;
        if (cyrinx_profile_v2_get_by_index_all((size_t)i, &profile) == CYRINX_STATUS_OK)
            id = (jint)profile.id;
        (*env)->SetIntArrayRegion(env, ids, i, 1, &id);
    }
    return ids;
}

/* out: sample rate, frame samples, payload bytes, block count, payload scrambler, fft size,
 * cyclic prefix, symbol count. identity: 32 bytes. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_profileInfo(JNIEnv *env, jclass cls, jint id,
                                                                             jlongArray out,
                                                                             jbyteArray identity) {
    (void)cls;
    cyrinx_profile_v2_t profile;
    int status = lookup_profile(id, &profile);
    if (status != CYRINX_STATUS_OK)
        return status;
    uint8_t byte = 0;
    float sample = 0;
    cyrinx_batch_result_t result = {.struct_size = CYRINX_BATCH_RESULT_V1_SIZE,
                                    .abi_version = CYRINX_BATCH_RESULT_ABI_VERSION};
    status = cyrinx_batch_encode_v2(&profile, &byte, 0, &sample, 0, &result);
    if (status != CYRINX_STATUS_ERR_BUFFER_TOO_SMALL)
        return status == CYRINX_STATUS_OK ? CYRINX_STATUS_ERR_INTERNAL : status;
    jlong values[8] = {(jlong)profile.sample_rate,   (jlong)result.logical_frame_samples,
                       (jlong)result.payload_bytes_required, (jlong)profile.block_count,
                       (jlong)profile.payload_scrambler, (jlong)profile.fft_size,
                       (jlong)profile.cyclic_prefix, (jlong)profile.symbol_count};
    set_longs(env, out, values, 8);
    if (identity && (*env)->GetArrayLength(env, identity) >= 32)
        (*env)->SetByteArrayRegion(env, identity, 0, 32, (const jbyte *)profile.identity_sha256);
    return CYRINX_STATUS_OK;
}

/* ---------------- Receiver ---------------- */

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_rxCreate(JNIEnv *env, jclass cls,
                                                                          jint profile_id, jint channels,
                                                                          jlong ingress_frames,
                                                                          jlong history_frames,
                                                                          jint max_events, jdouble threshold,
                                                                          jlongArray out_handle) {
    (void)cls;
    cyrinx_profile_v2_t profile;
    int status = lookup_profile(profile_id, &profile);
    if (status != CYRINX_STATUS_OK)
        return status;
    if (channels < 1 || channels > 2 || ingress_frames < 0 || history_frames < 0 || max_events < 0)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    cyrinx_stream_rx_config_t config = {.struct_size = CYRINX_STREAM_RX_CONFIG_V1_SIZE,
                                        .abi_version = CYRINX_STREAM_RX_CONFIG_ABI_VERSION,
                                        .channel_count = (uint32_t)channels,
                                        .max_queued_events = (uint32_t)max_events,
                                        .ingress_capacity_frames = (uint64_t)ingress_frames,
                                        .history_capacity_frames = (uint64_t)history_frames,
                                        .detection_threshold = threshold};
    rx_handle_t *handle = calloc(1, sizeof(*handle));
    if (!handle)
        return CYRINX_STATUS_ERR_INTERNAL;
    status = cyrinx_stream_rx_create(&profile, &config, NULL, &handle->rx);
    if (status != CYRINX_STATUS_OK) {
        free(handle);
        return status;
    }
    handle->channels = (uint32_t)channels;
    jlong value = (jlong)(intptr_t)handle;
    set_longs(env, out_handle, &value, 1);
    return CYRINX_STATUS_OK;
}

/* Bind the direct buffer the capture thread reads into. Allocates the PCM16 scratch here, so
 * that rxPush never allocates. Call before the capture thread starts. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_rxBindBuffer(JNIEnv *env, jclass cls,
                                                                              jlong ptr, jobject buffer,
                                                                              jint encoding,
                                                                              jint capacity_frames) {
    (void)cls;
    rx_handle_t *handle = (rx_handle_t *)(intptr_t)ptr;
    if (!handle || !buffer || capacity_frames <= 0 ||
        (encoding != BUFFER_FLOAT && encoding != BUFFER_PCM16))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    size_t sample_bytes = encoding == BUFFER_FLOAT ? sizeof(float) : sizeof(int16_t);
    void *address = (*env)->GetDirectBufferAddress(env, buffer);
    jlong bytes = (*env)->GetDirectBufferCapacity(env, buffer);
    if (!address || bytes < 0 ||
        (uint64_t)bytes < (uint64_t)capacity_frames * handle->channels * sample_bytes)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    float *scratch = NULL;
    if (encoding == BUFFER_PCM16) {
        scratch = calloc((size_t)capacity_frames * handle->channels, sizeof(float));
        if (!scratch)
            return CYRINX_STATUS_ERR_INTERNAL;
    }
    free(handle->scratch);
    handle->scratch = scratch;
    handle->buffer = address;
    handle->capacity = (size_t)capacity_frames;
    handle->encoding = encoding;
    return CYRINX_STATUS_OK;
}

/* Capture thread. Push `frames` interleaved frames from the bound buffer. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_rxPush(JNIEnv *env, jclass cls, jlong ptr,
                                                                        jint frames) {
    (void)env;
    (void)cls;
    rx_handle_t *handle = (rx_handle_t *)(intptr_t)ptr;
    if (!handle || frames < 0)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    if (!handle->buffer)
        return BINDING_NOT_BOUND;
    if ((size_t)frames > handle->capacity)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    const float *samples = handle->buffer;
    if (handle->encoding == BUFFER_PCM16) {
        const int16_t *pcm = handle->buffer;
        size_t count = (size_t)frames * handle->channels;
        for (size_t i = 0; i < count; i++)
            handle->scratch[i] = (float)pcm[i] / 32768.0f;
        samples = handle->scratch;
    }
    return cyrinx_stream_rx_push(handle->rx, samples, (size_t)frames);
}

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_rxDeclareGap(JNIEnv *env, jclass cls,
                                                                              jlong ptr, jlong missing) {
    (void)env;
    (void)cls;
    rx_handle_t *handle = (rx_handle_t *)(intptr_t)ptr;
    if (!handle || missing < 0)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    return cyrinx_stream_rx_declare_gap(handle->rx, (uint64_t)missing);
}

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_rxProcess(JNIEnv *env, jclass cls,
                                                                           jlong ptr) {
    (void)env;
    (void)cls;
    rx_handle_t *handle = (rx_handle_t *)(intptr_t)ptr;
    return handle ? cyrinx_stream_rx_process(handle->rx) : CYRINX_STATUS_ERR_INVALID_ARGUMENT;
}

/* Worker. meta (16 longs): kind, status, profile id, selected receiver, selection reason,
 * blocks total, blocks ok, gap causes, generation, sequence, frame start, frame end, window
 * start, window end, gap start, gap end; payload bytes, clipping, nonfinite at 16..18.
 * metrics: evm, primary holdout, mrc holdout. identity: 32 bytes. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_rxDrain(JNIEnv *env, jclass cls, jlong ptr,
                                                                         jlongArray meta, jdoubleArray metrics,
                                                                         jbyteArray payload, jbyteArray mask,
                                                                         jbyteArray identity) {
    (void)cls;
    rx_handle_t *handle = (rx_handle_t *)(intptr_t)ptr;
    if (!handle || !meta || !metrics || !payload || !mask || !identity ||
        (*env)->GetArrayLength(env, meta) < 19 || (*env)->GetArrayLength(env, metrics) < 3 ||
        (*env)->GetArrayLength(env, identity) < 32)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    jsize payload_cap = (*env)->GetArrayLength(env, payload);
    jsize mask_cap = (*env)->GetArrayLength(env, mask);
    jbyte *payload_bytes = (*env)->GetByteArrayElements(env, payload, NULL);
    jbyte *mask_bytes = (*env)->GetByteArrayElements(env, mask, NULL);
    if (!payload_bytes || !mask_bytes) {
        if (payload_bytes)
            (*env)->ReleaseByteArrayElements(env, payload, payload_bytes, JNI_ABORT);
        if (mask_bytes)
            (*env)->ReleaseByteArrayElements(env, mask, mask_bytes, JNI_ABORT);
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    cyrinx_stream_rx_event_t event = {.struct_size = CYRINX_STREAM_RX_EVENT_V1_SIZE,
                                      .abi_version = CYRINX_STREAM_RX_EVENT_ABI_VERSION};
    int status = cyrinx_stream_rx_drain(handle->rx, &event, (uint8_t *)payload_bytes, (size_t)payload_cap,
                                        (uint8_t *)mask_bytes, (size_t)mask_cap);
    int copied = status == CYRINX_STATUS_OK ? 0 : JNI_ABORT;
    (*env)->ReleaseByteArrayElements(env, payload, payload_bytes, copied);
    (*env)->ReleaseByteArrayElements(env, mask, mask_bytes, copied);
    if (status != CYRINX_STATUS_OK && status != CYRINX_STATUS_ERR_BUFFER_TOO_SMALL)
        return status;
    jlong values[19] = {(jlong)event.kind,
                        (jlong)event.status,
                        (jlong)event.profile_id,
                        (jlong)event.selected_receiver,
                        (jlong)event.selection_reason,
                        (jlong)event.blocks_total,
                        (jlong)event.blocks_ok,
                        (jlong)event.gap_causes,
                        (jlong)event.generation,
                        (jlong)event.sequence,
                        (jlong)event.frame_start_sample,
                        (jlong)event.frame_end_sample,
                        (jlong)event.window_start_sample,
                        (jlong)event.window_end_sample,
                        (jlong)event.gap_start_sample,
                        (jlong)event.gap_end_sample,
                        (jlong)event.payload_bytes,
                        (jlong)event.clipping_evidence,
                        (jlong)event.nonfinite_evidence};
    (*env)->SetLongArrayRegion(env, meta, 0, 19, values);
    jdouble doubles[3] = {event.evm_rms, event.primary_holdout_pilot_rms, event.mrc_holdout_pilot_rms};
    (*env)->SetDoubleArrayRegion(env, metrics, 0, 3, doubles);
    (*env)->SetByteArrayRegion(env, identity, 0, 32, (const jbyte *)event.profile_identity_sha256);
    return status;
}

/* Worker. out (29 longs) in the order of cyrinx_stream_rx_snapshot_t's integer fields:
 * acquisition state, reacquiring, channels, generation, queued events, max queued events,
 * realtime violations, realtime violation site, producer position, consumer position, search
 * position, reacquire from, overflow events, overflow dropped samples, declared gaps, declared
 * gap samples, frames delivered, frames abandoned, ingress capacity, ingress high water, history
 * capacity, history high water, event queue high water, context bytes, detection blocks,
 * process blocked; then the detection threshold in parts per billion; then suppressed candidates
 * and suppressed duplicates. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_rxSnapshot(JNIEnv *env, jclass cls,
                                                                            jlong ptr, jlongArray out) {
    (void)cls;
    rx_handle_t *handle = (rx_handle_t *)(intptr_t)ptr;
    if (!handle || !out)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    cyrinx_stream_rx_snapshot_t s = {.struct_size = CYRINX_STREAM_RX_SNAPSHOT_V1_SIZE,
                                     .abi_version = CYRINX_STREAM_RX_SNAPSHOT_ABI_VERSION};
    int status = cyrinx_stream_rx_snapshot(handle->rx, &s);
    if (status != CYRINX_STATUS_OK)
        return status;
    jlong values[29] = {s.acquisition_state,
                        s.reacquiring,
                        s.channel_count,
                        s.generation,
                        s.queued_events,
                        s.max_queued_events,
                        s.realtime_violations,
                        s.realtime_violation_site,
                        (jlong)s.producer_position,
                        (jlong)s.consumer_position,
                        (jlong)s.search_position,
                        (jlong)s.reacquire_from_sample,
                        (jlong)s.overflow_events,
                        (jlong)s.overflow_dropped_samples,
                        (jlong)s.declared_gaps,
                        (jlong)s.declared_gap_samples,
                        (jlong)s.frames_delivered,
                        (jlong)s.frames_abandoned,
                        (jlong)s.ingress_capacity_frames,
                        (jlong)s.ingress_high_water_frames,
                        (jlong)s.history_capacity_frames,
                        (jlong)s.history_high_water_frames,
                        (jlong)s.event_queue_high_water,
                        (jlong)s.context_bytes,
                        (jlong)s.detection_blocks,
                        (jlong)s.process_blocked,
                        (jlong)(s.detection_threshold * 1e9 + 0.5),
                        (jlong)s.suppressed_candidates,
                        (jlong)s.suppressed_duplicates};
    set_longs(env, out, values, 29);
    return CYRINX_STATUS_OK;
}

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_rxReset(JNIEnv *env, jclass cls, jlong ptr) {
    (void)env;
    (void)cls;
    rx_handle_t *handle = (rx_handle_t *)(intptr_t)ptr;
    return handle ? cyrinx_stream_rx_reset(handle->rx) : CYRINX_STATUS_ERR_INVALID_ARGUMENT;
}

JNIEXPORT void JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_rxDestroy(JNIEnv *env, jclass cls,
                                                                           jlong ptr) {
    (void)env;
    (void)cls;
    rx_handle_t *handle = (rx_handle_t *)(intptr_t)ptr;
    if (!handle)
        return;
    cyrinx_stream_rx_destroy(handle->rx);
    free(handle->scratch);
    free(handle);
}

/* ---------------- Transmitter ---------------- */

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_txCreate(
    JNIEnv *env, jclass cls, jint max_messages, jint prepared_slots, jlong max_bytes, jint lead_in, jint gap,
    jint transition_gap, jint tail, jlongArray out_handle) {
    (void)cls;
    if (max_messages <= 0 || prepared_slots <= 0 || max_bytes <= 0 || lead_in < 0 || gap < 0 ||
        transition_gap < 0 || tail < 0)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    cyrinx_stream_tx_config_t config = {.struct_size = CYRINX_STREAM_TX_CONFIG_V1_SIZE,
                                        .abi_version = CYRINX_STREAM_TX_CONFIG_ABI_VERSION,
                                        .max_queue_messages = (uint32_t)max_messages,
                                        .prepared_slots = (uint32_t)prepared_slots,
                                        .max_queue_bytes = (uint64_t)max_bytes,
                                        .lead_in_samples = (uint32_t)lead_in,
                                        .gap_samples = (uint32_t)gap,
                                        .transition_gap_samples = (uint32_t)transition_gap,
                                        .tail_samples = (uint32_t)tail};
    tx_handle_t *handle = calloc(1, sizeof(*handle));
    if (!handle)
        return CYRINX_STATUS_ERR_INTERNAL;
    int status = cyrinx_stream_tx_create(&config, &handle->tx);
    if (status != CYRINX_STATUS_OK) {
        free(handle);
        return status;
    }
    jlong value = (jlong)(intptr_t)handle;
    set_longs(env, out_handle, &value, 1);
    return CYRINX_STATUS_OK;
}

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_txBindBuffer(JNIEnv *env, jclass cls,
                                                                              jlong ptr, jobject buffer,
                                                                              jint encoding,
                                                                              jint capacity_frames) {
    (void)cls;
    tx_handle_t *handle = (tx_handle_t *)(intptr_t)ptr;
    if (!handle || !buffer || capacity_frames <= 0 ||
        (encoding != BUFFER_FLOAT && encoding != BUFFER_PCM16))
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    size_t sample_bytes = encoding == BUFFER_FLOAT ? sizeof(float) : sizeof(int16_t);
    void *address = (*env)->GetDirectBufferAddress(env, buffer);
    jlong bytes = (*env)->GetDirectBufferCapacity(env, buffer);
    if (!address || bytes < 0 || (uint64_t)bytes < (uint64_t)capacity_frames * sample_bytes)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    float *scratch = NULL;
    if (encoding == BUFFER_PCM16) {
        scratch = calloc((size_t)capacity_frames, sizeof(float));
        if (!scratch)
            return CYRINX_STATUS_ERR_INTERNAL;
    }
    free(handle->scratch);
    handle->scratch = scratch;
    handle->buffer = address;
    handle->capacity = (size_t)capacity_frames;
    handle->encoding = encoding;
    return CYRINX_STATUS_OK;
}

/* Render thread. Render `frames` mono samples into the bound buffer. PCM16 output rounds to
 * nearest and saturates at full scale. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_txRender(JNIEnv *env, jclass cls, jlong ptr,
                                                                          jint frames) {
    (void)env;
    (void)cls;
    tx_handle_t *handle = (tx_handle_t *)(intptr_t)ptr;
    if (!handle || frames < 0)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    if (!handle->buffer)
        return BINDING_NOT_BOUND;
    if ((size_t)frames > handle->capacity)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    if (handle->encoding == BUFFER_FLOAT)
        return cyrinx_stream_tx_render(handle->tx, handle->buffer, (size_t)frames);
    int status = cyrinx_stream_tx_render(handle->tx, handle->scratch, (size_t)frames);
    if (status != CYRINX_STATUS_OK)
        return status;
    int16_t *pcm = handle->buffer;
    for (size_t i = 0; i < (size_t)frames; i++) {
        float value = handle->scratch[i] * 32767.0f;
        if (!(value > -32768.0f))
            value = value != value ? 0.0f : -32768.0f;
        if (value > 32767.0f)
            value = 32767.0f;
        pcm[i] = (int16_t)(value < 0 ? value - 0.5f : value + 0.5f);
    }
    return CYRINX_STATUS_OK;
}

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_txEnqueue(JNIEnv *env, jclass cls, jlong ptr,
                                                                           jint profile_id, jbyteArray payload,
                                                                           jlongArray out_message) {
    (void)cls;
    tx_handle_t *handle = (tx_handle_t *)(intptr_t)ptr;
    if (!handle || !payload)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    cyrinx_profile_v2_t profile;
    int status = lookup_profile(profile_id, &profile);
    if (status != CYRINX_STATUS_OK)
        return status;
    jsize count = (*env)->GetArrayLength(env, payload);
    jbyte *bytes = count ? (*env)->GetByteArrayElements(env, payload, NULL) : NULL;
    if (count && !bytes)
        return CYRINX_STATUS_ERR_INTERNAL;
    uint64_t message = 0;
    status = cyrinx_stream_tx_enqueue(handle->tx, &profile, (const uint8_t *)bytes, (size_t)count, &message);
    if (bytes)
        (*env)->ReleaseByteArrayElements(env, payload, bytes, JNI_ABORT);
    if (status == CYRINX_STATUS_OK) {
        jlong value = (jlong)message;
        set_longs(env, out_message, &value, 1);
    }
    return status;
}

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_txPrepare(JNIEnv *env, jclass cls, jlong ptr,
                                                                           jlongArray out_message) {
    (void)cls;
    tx_handle_t *handle = (tx_handle_t *)(intptr_t)ptr;
    if (!handle)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    uint64_t message = 0;
    int status = cyrinx_stream_tx_prepare(handle->tx, &message);
    if (status == CYRINX_STATUS_OK) {
        jlong value = (jlong)message;
        set_longs(env, out_message, &value, 1);
    }
    return status;
}

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_txCancel(JNIEnv *env, jclass cls, jlong ptr,
                                                                          jlong message) {
    (void)env;
    (void)cls;
    tx_handle_t *handle = (tx_handle_t *)(intptr_t)ptr;
    return handle ? cyrinx_stream_tx_cancel(handle->tx, (uint64_t)message) : CYRINX_STATUS_ERR_INVALID_ARGUMENT;
}

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_txFlush(JNIEnv *env, jclass cls, jlong ptr) {
    (void)env;
    (void)cls;
    tx_handle_t *handle = (tx_handle_t *)(intptr_t)ptr;
    return handle ? cyrinx_stream_tx_flush(handle->tx, NULL) : CYRINX_STATUS_ERR_INVALID_ARGUMENT;
}

/* Control thread. out (13 longs): kind, profile id, message, sequence, sample index, rendered
 * first, rendered count, frame samples, pre kind, pre samples, preamble samples, tail samples. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_txPollEvent(JNIEnv *env, jclass cls,
                                                                             jlong ptr, jlongArray out) {
    (void)cls;
    tx_handle_t *handle = (tx_handle_t *)(intptr_t)ptr;
    if (!handle || !out)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    cyrinx_stream_tx_event_t e = {.struct_size = CYRINX_STREAM_TX_EVENT_V1_SIZE,
                                  .abi_version = CYRINX_STREAM_TX_EVENT_ABI_VERSION};
    int status = cyrinx_stream_tx_poll_event(handle->tx, &e);
    if (status != CYRINX_STATUS_OK)
        return status;
    jlong values[12] = {e.kind,
                        e.profile_id,
                        (jlong)e.message,
                        (jlong)e.sequence,
                        (jlong)e.sample_index,
                        (jlong)e.rendered_first,
                        (jlong)e.rendered_count,
                        (jlong)e.frame_samples,
                        e.pre_kind,
                        e.pre_samples,
                        e.preamble_samples,
                        e.tail_samples};
    set_longs(env, out, values, 12);
    return CYRINX_STATUS_OK;
}

/* Control thread. out (19 longs) in the order of cyrinx_stream_tx_snapshot_t's fields. */
JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_txSnapshot(JNIEnv *env, jclass cls,
                                                                            jlong ptr, jlongArray out) {
    (void)cls;
    tx_handle_t *handle = (tx_handle_t *)(intptr_t)ptr;
    if (!handle || !out)
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    cyrinx_stream_tx_snapshot_t s = {.struct_size = CYRINX_STREAM_TX_SNAPSHOT_V1_SIZE,
                                     .abi_version = CYRINX_STREAM_TX_SNAPSHOT_ABI_VERSION};
    int status = cyrinx_stream_tx_snapshot(handle->tx, &s);
    if (status != CYRINX_STATUS_OK)
        return status;
    jlong values[19] = {s.render_state,
                        s.queued_messages,
                        (jlong)s.samples_rendered,
                        (jlong)s.active_message,
                        (jlong)s.queued_bytes,
                        (jlong)s.messages_accepted,
                        (jlong)s.messages_completed,
                        (jlong)s.messages_cancelled,
                        (jlong)s.underrun_samples,
                        (jlong)s.underrun_episodes,
                        (jlong)s.idle_samples,
                        (jlong)s.context_bytes,
                        s.prepared_in_use,
                        s.events_pending,
                        s.event_capacity,
                        s.max_frame_samples,
                        s.max_payload_bytes,
                        0,
                        0};
    set_longs(env, out, values, 19);
    return CYRINX_STATUS_OK;
}

JNIEXPORT jint JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_txReset(JNIEnv *env, jclass cls, jlong ptr) {
    (void)env;
    (void)cls;
    tx_handle_t *handle = (tx_handle_t *)(intptr_t)ptr;
    return handle ? cyrinx_stream_tx_reset(handle->tx) : CYRINX_STATUS_ERR_INVALID_ARGUMENT;
}

JNIEXPORT void JNICALL Java_com_dweekly_cyrinx_audio_CyrinxNative_txDestroy(JNIEnv *env, jclass cls,
                                                                           jlong ptr) {
    (void)env;
    (void)cls;
    tx_handle_t *handle = (tx_handle_t *)(intptr_t)ptr;
    if (!handle)
        return;
    cyrinx_stream_tx_destroy(handle->tx);
    free(handle->scratch);
    free(handle);
}
