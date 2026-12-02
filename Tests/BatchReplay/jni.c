#include "Profiles.h"
#include <jni.h>
#include <stdlib.h>

static jbyteArray copy_bytes(JNIEnv *env, const uint8_t *data, jsize count) {
    jbyteArray array = (*env)->NewByteArray(env, count);
    if (array)
        (*env)->SetByteArrayRegion(env, array, 0, count, (const jbyte *)data);
    return array;
}

// Registered profiles are looked up through the v2 type in the whole registry, so the scrambled
// and desk profiles are reachable.
// Returns the registry's status. The ID is the registry's unsigned key, carried in a jint as its
// bit pattern, so every registry key can be asked for.
static int32_t lookup_registered(jint id, cyrinx_profile_v2_t *profile) {
    *profile = (cyrinx_profile_v2_t){.struct_size = CYRINX_PROFILE_V2_SIZE,
                                     .abi_version = CYRINX_PROFILE_V2_ABI_VERSION};
    const cyrinx_profile_v2_t before = *profile;
    int32_t status = cyrinx_profile_v2_get_by_id_all((uint32_t)id, profile);
    // A rejected lookup leaves its output unchanged (cyrinx_profiles.h). One that wrote it is
    // reported as INT32_MIN, which no case expects, rather than as a clean refusal.
    return status == CYRINX_STATUS_OK || memcmp(&before, profile, sizeof before) == 0 ? status : INT32_MIN;
}

// The IDs of one view of the registry: the v2 view (scrambled profiles included) or, with
// `all`, the whole registry (desk profiles included). profileIDs below keeps the v1 view.
static jintArray registered_ids(JNIEnv *env, bool all) {
    jsize count = (jsize)(all ? cyrinx_profile_v2_get_count_all() : cyrinx_profile_v2_get_count());
    jintArray ids = (*env)->NewIntArray(env, count);
    if (!ids)
        return NULL;
    for (jsize i = 0; i < count; i++) {
        cyrinx_profile_v2_t profile = {.struct_size = CYRINX_PROFILE_V2_SIZE,
                                       .abi_version = CYRINX_PROFILE_V2_ABI_VERSION};
        cyrinx_abi_status_t status = all ? cyrinx_profile_v2_get_by_index_all((size_t)i, &profile)
                                         : cyrinx_profile_v2_get_by_index((size_t)i, &profile);
        if (status != CYRINX_STATUS_OK) {
            (*env)->ThrowNew(env, (*env)->FindClass(env, "java/lang/IllegalStateException"),
                             "registry lookup");
            return NULL;
        }
        jint id = (jint)profile.id;
        (*env)->SetIntArrayRegion(env, ids, i, 1, &id);
        if ((*env)->ExceptionCheck(env))
            return NULL;
    }
    return ids;
}

JNIEXPORT jintArray JNICALL Java_Replay_allProfileIDs(JNIEnv *env, jobject self) {
    (void)self;
    return registered_ids(env, false);
}

JNIEXPORT jintArray JNICALL Java_Replay_everyProfileID(JNIEnv *env, jobject self) {
    (void)self;
    return registered_ids(env, true);
}

JNIEXPORT jintArray JNICALL Java_Replay_profileIDs(JNIEnv *env, jobject self) {
    (void)self;
    jsize count = (jsize)cyrinx_profile_get_count();
    jintArray ids = (*env)->NewIntArray(env, count);
    if (!ids)
        return NULL;
    for (jsize i = 0; i < count; i++) {
        cyrinx_profile_t profile = {.struct_size = CYRINX_PROFILE_V1_SIZE,
                                    .abi_version = CYRINX_PROFILE_ABI_VERSION};
        if (cyrinx_profile_get_by_index((size_t)i, &profile) != CYRINX_STATUS_OK) {
            (*env)->ThrowNew(env, (*env)->FindClass(env, "java/lang/IllegalStateException"),
                             "registry lookup");
            return NULL;
        }
        jint id = (jint)profile.id;
        (*env)->SetIntArrayRegion(env, ids, i, 1, &id);
        if ((*env)->ExceptionCheck(env))
            return NULL;
    }
    return ids;
}

JNIEXPORT jfloatArray JNICALL Java_Replay_encode(JNIEnv *env, jobject self, jint id, jbyteArray bytes) {
    (void)self;
    cyrinx_profile_v2_t profile;
    if (!bytes || lookup_registered(id, &profile) != CYRINX_STATUS_OK) {
        (*env)->ThrowNew(env, (*env)->FindClass(env, "java/lang/IllegalArgumentException"),
                         "unknown profile or null payload");
        return NULL;
    }
    jsize count = (*env)->GetArrayLength(env, bytes);
    uint8_t byte = 0;
    float sample = 0;
    cyrinx_batch_result_t result = {.struct_size = sizeof(result),
                                    .abi_version = CYRINX_BATCH_RESULT_ABI_VERSION};
    if (cyrinx_batch_encode_v2(&profile, &byte, 0, &sample, 0, &result) !=
            CYRINX_STATUS_ERR_BUFFER_TOO_SMALL ||
        (uint64_t)count > result.payload_bytes_required || result.logical_frame_samples > INT32_MAX) {
        (*env)->ThrowNew(env, (*env)->FindClass(env, "java/lang/IllegalArgumentException"),
                         "invalid encode capacity");
        return NULL;
    }
    jsize frames = (jsize)result.logical_frame_samples;
    jfloatArray output = (*env)->NewFloatArray(env, frames);
    if (!output)
        return NULL;
    jfloat *samples = (*env)->GetFloatArrayElements(env, output, NULL);
    if (!samples)
        return NULL;
    jbyte *input = count ? (*env)->GetByteArrayElements(env, bytes, NULL) : NULL;
    if (count && !input) {
        (*env)->ReleaseFloatArrayElements(env, output, samples, JNI_ABORT);
        return NULL;
    }
    int status = cyrinx_batch_encode_v2(&profile, count ? (uint8_t *)input : &byte, (size_t)count, samples,
                                        (size_t)frames, &result);
    if (input)
        (*env)->ReleaseByteArrayElements(env, bytes, input, JNI_ABORT);
    (*env)->ReleaseFloatArrayElements(env, output, samples, status ? JNI_ABORT : 0);
    if (status) {
        (*env)->ThrowNew(env, (*env)->FindClass(env, "java/lang/IllegalStateException"),
                         "batch encode failed");
        return NULL;
    }
    return output;
}

// decode(profile, primary, secondary, interleaved, fixture, fault). With `interleaved` the primary
// array holds both channels, sample by sample, and may end inside a frame: the C decoder aligns
// the channels. Otherwise `primary` is one channel and `secondary`, when given, the other.
// `fault` is one of REPLAY_FAULT_* (Profiles.h), applied to this call.
JNIEXPORT jobject JNICALL Java_Replay_decode(JNIEnv *env, jobject self, jint key, jfloatArray primary,
                                             jfloatArray secondary, jboolean interleaved, jboolean fixture,
                                             jint fault) {
    (void)self;
    // A test geometry is a v1 profile decoded by the v1 entry point; a registered profile is a
    // v2 profile decoded by the v2 entry point.
    cyrinx_profile_t profile = {0};
    cyrinx_profile_v2_t registered;
    if (!primary || (interleaved && secondary) || fault < REPLAY_FAULT_NONE ||
        fault > REPLAY_FAULT_SHORT_CAPACITY || (fixture && !replay_profile(key, &profile))) {
        (*env)->ThrowNew(env, (*env)->FindClass(env, "java/lang/IllegalArgumentException"),
                         "invalid replay input");
        return NULL;
    }
    jsize count = (*env)->GetArrayLength(env, primary);
    jsize second = secondary ? (*env)->GetArrayLength(env, secondary) : 0;
    if (!count || (secondary && !second)) {
        (*env)->ThrowNew(env, (*env)->FindClass(env, "java/lang/IllegalArgumentException"),
                         "invalid channel layout");
        return NULL;
    }
    // An ID the registry does not hold is the registry's status, reported like any other.
    int32_t status = fixture ? CYRINX_STATUS_OK : lookup_registered(key, &registered);
    if (fixture)
        replay_damage_profile(fault, &profile.struct_size, &profile.abi_version, profile.identity_sha256,
                              CYRINX_PROFILE_V1_SIZE);
    else
        replay_damage_profile(fault, &registered.struct_size, &registered.abi_version,
                              registered.identity_sha256, CYRINX_PROFILE_V2_SIZE);
    jsize blocks = status ? 0 : (jsize)(fixture ? profile.block_count : registered.block_count);
    jsize capacity = blocks * 256;
    // One spare byte each, so a lookup that found nothing still has storage to point at.
    uint8_t *payload = calloc((size_t)capacity + 1, 1), *mask = calloc((size_t)blocks + 1, 1);
    if (!payload || !mask) {
        free(mask);
        free(payload);
        (*env)->ThrowNew(env, (*env)->FindClass(env, "java/lang/OutOfMemoryError"), "replay output");
        return NULL;
    }
    if (fault != REPLAY_FAULT_NONE) {
        // Every fault is refused, and a refusal writes neither buffer.
        memset(payload, REPLAY_SENTINEL, (size_t)capacity);
        memset(mask, REPLAY_SENTINEL, (size_t)blocks);
    }
    cyrinx_batch_result_t result = {.struct_size = sizeof(result),
                                    .abi_version = CYRINX_BATCH_RESULT_ABI_VERSION};
    bool rejects = status == CYRINX_STATUS_OK && replay_rejects_profile(fault);
    cyrinx_batch_result_t before;
    if (rejects) {
        replay_sentinel_result(&result);
        before = result;
    }
    if (status == CYRINX_STATUS_OK) {
        jfloat *data = (*env)->GetFloatArrayElements(env, primary, NULL);
        jfloat *other = data && secondary ? (*env)->GetFloatArrayElements(env, secondary, NULL) : NULL;
        if (!data || (secondary && !other)) {
            if (data)
                (*env)->ReleaseFloatArrayElements(env, primary, data, JNI_ABORT);
            free(mask);
            free(payload);
            return NULL;
        }
        uint32_t stride = interleaved ? 2 : 1;
        cyrinx_batch_input_t input = {
            .struct_size = sizeof(input),
            .abi_version = CYRINX_BATCH_INPUT_ABI_VERSION,
            .channel_count = interleaved || secondary ? 2 : 1,
            .channels = {{data, (uint64_t)count, 0, stride, CYRINX_BATCH_ROLE_PRIMARY},
                         {interleaved ? data : other, (uint64_t)(interleaved ? count : second),
                          interleaved ? 1 : 0, stride, CYRINX_BATCH_ROLE_SECONDARY}}};
        size_t offered = (size_t)capacity - (fault == REPLAY_FAULT_SHORT_CAPACITY ? 1 : 0);
        status = fixture ? cyrinx_batch_decode(&profile, &input, payload, offered, mask, (size_t)blocks, &result)
                         : cyrinx_batch_decode_v2(&registered, &input, payload, offered, mask, (size_t)blocks,
                                                  &result);
        if (other)
            (*env)->ReleaseFloatArrayElements(env, secondary, other, JNI_ABORT);
        (*env)->ReleaseFloatArrayElements(env, primary, data, JNI_ABORT);
    }
    if (fault != REPLAY_FAULT_NONE &&
        !(replay_untouched(payload, (size_t)capacity) && replay_untouched(mask, (size_t)blocks))) {
        free(mask);
        free(payload);
        (*env)->ThrowNew(env, (*env)->FindClass(env, "java/lang/IllegalStateException"),
                         "a refused decode wrote its output buffers");
        return NULL;
    }
    if (rejects) {
        // A rejected profile writes no result field either; the record then carries the status alone.
        if (memcmp(&before, &result, sizeof result) != 0) {
            free(mask);
            free(payload);
            (*env)->ThrowNew(env, (*env)->FindClass(env, "java/lang/IllegalStateException"),
                             "a refused decode wrote its result");
            return NULL;
        }
        result = (cyrinx_batch_result_t){.struct_size = sizeof(result),
                                         .abi_version = CYRINX_BATCH_RESULT_ABI_VERSION};
    }
    // The status is part of the result: a rejected capture returns it with empty arrays, so the
    // caller sees which rejection it was. Only a failure of the binding itself throws.
    bool ok = status == CYRINX_STATUS_OK;
    jint counts[8] = {(jint)result.profile_id,        (jint)result.selected_receiver,
                      (jint)result.selection_reason,  (jint)result.blocks_total,
                      (jint)result.blocks_ok,         (jint)result.block_validity_required,
                      (jint)result.clipping_evidence, (jint)result.nonfinite_evidence};
    jlong sizes[4] = {(jlong)result.payload_bytes_required, (jlong)result.logical_frame_samples,
                      (jlong)result.logical_samples_decoded, (jlong)result.payload_bytes_produced};
    jdouble metrics[3] = {result.evm_rms, result.primary_holdout_pilot_rms, result.mrc_holdout_pilot_rms};
    jobject decoded = NULL;
    jclass cls = (*env)->FindClass(env, "Decoded");
    jmethodID ctor = cls ? (*env)->GetMethodID(env, cls, "<init>", "(I[B[B[B[I[J[D)V") : NULL;
    jbyteArray id = ctor ? copy_bytes(env, result.profile_identity_sha256, 32) : NULL;
    jbyteArray valid = id ? copy_bytes(env, mask, ok ? blocks : 0) : NULL;
    jbyteArray bytes = valid ? copy_bytes(env, payload, ok ? capacity : 0) : NULL;
    jintArray count_array = bytes ? (*env)->NewIntArray(env, 8) : NULL;
    jlongArray size_array = count_array ? (*env)->NewLongArray(env, 4) : NULL;
    jdoubleArray metric_array = size_array ? (*env)->NewDoubleArray(env, 3) : NULL;
    if (metric_array && !(*env)->ExceptionCheck(env)) {
        (*env)->SetIntArrayRegion(env, count_array, 0, 8, counts);
        (*env)->SetLongArrayRegion(env, size_array, 0, 4, sizes);
        (*env)->SetDoubleArrayRegion(env, metric_array, 0, 3, metrics);
        decoded = (*env)->NewObject(env, cls, ctor, (jint)status, id, valid, bytes, count_array, size_array,
                                    metric_array);
    }
    free(mask);
    free(payload);
    return decoded;
}
