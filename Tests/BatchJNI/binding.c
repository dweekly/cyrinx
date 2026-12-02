// The test JNI binding of the C batch PHY (plan item C3-07): profiles, one-frame encode and decode,
// and the result, for Kotlin on a host JVM and on Android. This is conformance plumbing, not the
// production audio adapter. Ownership and the exceptions each call raises are in README.md.
//
// Every call crosses JNI once: arrays and direct buffers are pinned or read once per operation,
// never per sample or per block. A session owns one native allocation, freed by close().
#include "Profiles.h"
#include <jni.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// ---- Test hooks -------------------------------------------------------------------------------
// This library is built for tests only, so the hooks are always compiled in. Each is off until a
// test sets it: a result version reported in place of the one the C core wrote, and an allocation
// count after which the binding's own allocations fail.
static int hook_result_version = -1;
static int hook_allocations_left = -1;

static void *binding_alloc(size_t size) {
    if (hook_allocations_left == 0)
        return NULL;
    if (hook_allocations_left > 0)
        hook_allocations_left--;
    return calloc(1, size ? size : 1);
}

JNIEXPORT void JNICALL Java_cyrinx_batch_Native_setTestHooks(JNIEnv *env, jclass cls, jint result_version,
                                                             jint allocations) {
    (void)env;
    (void)cls;
    hook_result_version = result_version;
    hook_allocations_left = allocations;
}

// ---- Exceptions -------------------------------------------------------------------------------
static void throw_named(JNIEnv *env, const char *name, const char *message) {
    jclass cls = (*env)->FindClass(env, name);
    if (cls)
        (*env)->ThrowNew(env, cls, message);
}

// A C status as cyrinx.batch.CyrinxStatusException(status, message).
static void throw_status(JNIEnv *env, int32_t status, const char *message) {
    jclass cls = (*env)->FindClass(env, "cyrinx/batch/CyrinxStatusException");
    jmethodID ctor = cls ? (*env)->GetMethodID(env, cls, "<init>", "(ILjava/lang/String;)V") : NULL;
    jstring text = ctor ? (*env)->NewStringUTF(env, message) : NULL;
    jobject error = text ? (*env)->NewObject(env, cls, ctor, (jint)status, text) : NULL;
    if (error)
        (*env)->Throw(env, (jthrowable)error);
}

// ---- Profiles ---------------------------------------------------------------------------------
// A profile crosses JNI as its fields: ten ints, then the scrambler and receiver codes, six doubles
// and the 32-byte identity, in the order of BatchProfile's constructor (CyrinxBatch.kt).
enum { PROFILE_INTS = 10, PROFILE_DOUBLES = 6 };

static jobject profile_object(JNIEnv *env, const cyrinx_profile_v2_t *p, uint64_t frame, uint64_t payload) {
    jclass cls = (*env)->FindClass(env, "cyrinx/batch/BatchProfile");
    jmethodID ctor = cls ? (*env)->GetMethodID(env, cls, "<init>", "([I[D[BJJ)V") : NULL;
    if (!ctor)
        return NULL;
    jint ints[PROFILE_INTS] = {(jint)p->id,           (jint)p->classification, (jint)p->modulation,
                               (jint)p->code_rate,    (jint)p->fft_size,       (jint)p->cyclic_prefix,
                               (jint)p->sample_rate,  (jint)p->pilot_every,    (jint)p->symbol_count,
                               (jint)p->block_count};
    jdouble doubles[PROFILE_DOUBLES] = {p->low_frequency_hz, p->high_frequency_hz, p->amplitude,
                                        p->clip_sigma,       p->chirp_f0,          p->chirp_f1};
    jintArray int_array = (*env)->NewIntArray(env, PROFILE_INTS + 2);
    jdoubleArray double_array = int_array ? (*env)->NewDoubleArray(env, PROFILE_DOUBLES) : NULL;
    jbyteArray identity = double_array ? (*env)->NewByteArray(env, 32) : NULL;
    if (!identity)
        return NULL;
    jint scrambler = (jint)p->payload_scrambler;
    (*env)->SetIntArrayRegion(env, int_array, 0, PROFILE_INTS, ints);
    jint receiver = (jint)p->receiver;
    (*env)->SetIntArrayRegion(env, int_array, PROFILE_INTS, 1, &scrambler);
    (*env)->SetIntArrayRegion(env, int_array, PROFILE_INTS + 1, 1, &receiver);
    (*env)->SetDoubleArrayRegion(env, double_array, 0, PROFILE_DOUBLES, doubles);
    (*env)->SetByteArrayRegion(env, identity, 0, 32, (const jbyte *)p->identity_sha256);
    return (*env)->NewObject(env, cls, ctor, int_array, double_array, identity, (jlong)frame, (jlong)payload);
}

// The frame length and payload capacity of a profile, from the C capacity query, which also
// validates the profile. Returns the C status.
static int32_t profile_capacity(cyrinx_profile_v2_t *profile, uint64_t *frame, uint64_t *payload) {
    uint8_t byte = 0;
    float sample = 0;
    cyrinx_batch_result_t result = {.struct_size = sizeof(result), .abi_version = CYRINX_BATCH_RESULT_ABI_VERSION};
    int32_t status = cyrinx_batch_encode_v2(profile, &byte, 0, &sample, 0, &result);
    if (status != CYRINX_STATUS_ERR_BUFFER_TOO_SMALL)
        return status == CYRINX_STATUS_OK ? CYRINX_STATUS_ERR_INTERNAL : status;
    *frame = result.logical_frame_samples;
    *payload = result.payload_bytes_required;
    return CYRINX_STATUS_OK;
}

static jobject lookup(JNIEnv *env, int32_t status, cyrinx_profile_v2_t *profile) {
    uint64_t frame = 0, payload = 0;
    if (status == CYRINX_STATUS_OK)
        status = profile_capacity(profile, &frame, &payload);
    if (status != CYRINX_STATUS_OK) {
        throw_status(env, status, status == CYRINX_STATUS_ERR_NOT_FOUND ? "profile not registered"
                                                                         : "profile lookup");
        return NULL;
    }
    return profile_object(env, profile, frame, payload);
}

JNIEXPORT jint JNICALL Java_cyrinx_batch_Native_profileCount(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    return (jint)cyrinx_profile_v2_get_count_all();
}

JNIEXPORT jobject JNICALL Java_cyrinx_batch_Native_profileAt(JNIEnv *env, jclass cls, jint index) {
    (void)cls;
    cyrinx_profile_v2_t profile = {.struct_size = CYRINX_PROFILE_V2_SIZE,
                                   .abi_version = CYRINX_PROFILE_V2_ABI_VERSION};
    int32_t status = index < 0 ? CYRINX_STATUS_ERR_NOT_FOUND : cyrinx_profile_v2_get_by_index_all((size_t)index, &profile);
    return lookup(env, status, &profile);
}

JNIEXPORT jobject JNICALL Java_cyrinx_batch_Native_profileById(JNIEnv *env, jclass cls, jint id) {
    (void)cls;
    cyrinx_profile_v2_t profile = {.struct_size = CYRINX_PROFILE_V2_SIZE,
                                   .abi_version = CYRINX_PROFILE_V2_ABI_VERSION};
    // The registry key is unsigned; a jint carries its bit pattern, so every key can be asked for.
    int32_t status = cyrinx_profile_v2_get_by_id_all((uint32_t)id, &profile);
    return lookup(env, status, &profile);
}

// One of the replay's fixed test geometries (Tests/BatchReplay/Profiles.h), as a v2 profile with no
// scrambler, whose identity is its v1 identity. Only the replay uses it, to give this binding the
// same fixtures as the other probes; an unknown key throws IllegalArgumentException.
JNIEXPORT jobject JNICALL Java_cyrinx_batch_Native_testGeometry(JNIEnv *env, jclass cls, jint key) {
    (void)cls;
    cyrinx_profile_t v1;
    if (!replay_profile(key, &v1)) {
        throw_named(env, "java/lang/IllegalArgumentException", "unknown test geometry");
        return NULL;
    }
    cyrinx_profile_v2_t profile = {.struct_size = CYRINX_PROFILE_V2_SIZE,
                                   .abi_version = CYRINX_PROFILE_V2_ABI_VERSION,
                                   .id = v1.id,
                                   .classification = v1.classification,
                                   .modulation = v1.modulation,
                                   .code_rate = v1.code_rate,
                                   .low_frequency_hz = v1.low_frequency_hz,
                                   .high_frequency_hz = v1.high_frequency_hz,
                                   .fft_size = v1.fft_size,
                                   .cyclic_prefix = v1.cyclic_prefix,
                                   .sample_rate = v1.sample_rate,
                                   .pilot_every = v1.pilot_every,
                                   .symbol_count = v1.symbol_count,
                                   .block_count = v1.block_count,
                                   .amplitude = v1.amplitude,
                                   .clip_sigma = v1.clip_sigma,
                                   .chirp_f0 = v1.chirp_f0,
                                   .chirp_f1 = v1.chirp_f1,
                                   .payload_scrambler = CYRINX_PAYLOAD_SCRAMBLER_NONE};
    memcpy(profile.identity_sha256, v1.identity_sha256, 32);
    return lookup(env, CYRINX_STATUS_OK, &profile);
}

// The C profile a BatchProfile's fields describe. The binding sets the ABI prefix itself, so a
// Kotlin caller can describe a profile but never mis-state its layout.
static bool profile_from(JNIEnv *env, jintArray ints, jdoubleArray doubles, jbyteArray identity,
                         cyrinx_profile_v2_t *out) {
    if (!ints || !doubles || !identity || (*env)->GetArrayLength(env, ints) != PROFILE_INTS + 2 ||
        (*env)->GetArrayLength(env, doubles) != PROFILE_DOUBLES || (*env)->GetArrayLength(env, identity) != 32) {
        throw_named(env, "java/lang/IllegalArgumentException", "profile fields");
        return false;
    }
    jint i[PROFILE_INTS + 2];
    jdouble d[PROFILE_DOUBLES];
    (*env)->GetIntArrayRegion(env, ints, 0, PROFILE_INTS + 2, i);
    (*env)->GetDoubleArrayRegion(env, doubles, 0, PROFILE_DOUBLES, d);
    *out = (cyrinx_profile_v2_t){.struct_size = CYRINX_PROFILE_V2_SIZE,
                                 .abi_version = CYRINX_PROFILE_V2_ABI_VERSION,
                                 .id = (uint32_t)i[0],
                                 .classification = (uint32_t)i[1],
                                 .modulation = (uint32_t)i[2],
                                 .code_rate = (uint32_t)i[3],
                                 .low_frequency_hz = d[0],
                                 .high_frequency_hz = d[1],
                                 .fft_size = (uint32_t)i[4],
                                 .cyclic_prefix = (uint32_t)i[5],
                                 .sample_rate = (uint32_t)i[6],
                                 .pilot_every = (uint32_t)i[7],
                                 .symbol_count = (uint32_t)i[8],
                                 .block_count = (uint32_t)i[9],
                                 .amplitude = d[2],
                                 .clip_sigma = d[3],
                                 .chirp_f0 = d[4],
                                 .chirp_f1 = d[5],
                                 .payload_scrambler = (uint32_t)i[10],
                                 .receiver = (uint32_t)i[11]};
    (*env)->GetByteArrayRegion(env, identity, 0, 32, (jbyte *)out->identity_sha256);
    return !(*env)->ExceptionCheck(env);
}

// ---- Sessions ---------------------------------------------------------------------------------
// One validated profile and the output storage its decodes need, allocated once when the session
// opens and freed once when it closes.
typedef struct {
    cyrinx_profile_v2_t profile;
    uint64_t frame_samples;
    uint64_t payload_bytes;
    uint8_t *payload;
    uint8_t *validity;
} session_t;

static void session_free(session_t *session) {
    if (session) {
        free(session->validity);
        free(session->payload);
        free(session);
    }
}

JNIEXPORT jlong JNICALL Java_cyrinx_batch_Native_open(JNIEnv *env, jclass cls, jintArray ints, jdoubleArray doubles,
                                                     jbyteArray identity) {
    (void)cls;
    cyrinx_profile_v2_t profile;
    if (!profile_from(env, ints, doubles, identity, &profile))
        return 0;
    uint64_t frame = 0, payload = 0;
    int32_t status = profile_capacity(&profile, &frame, &payload);
    if (status != CYRINX_STATUS_OK) {
        throw_status(env, status, "profile rejected");
        return 0;
    }
    session_t *session = binding_alloc(sizeof(*session));
    if (session) {
        session->payload = binding_alloc((size_t)payload);
        session->validity = session->payload ? binding_alloc(profile.block_count) : NULL;
    }
    if (!session || !session->payload || !session->validity) {
        // Nothing half-made survives: the caller holds no handle.
        session_free(session);
        throw_named(env, "java/lang/OutOfMemoryError", "batch session");
        return 0;
    }
    session->profile = profile;
    session->frame_samples = frame;
    session->payload_bytes = payload;
    return (jlong)(intptr_t)session;
}

JNIEXPORT void JNICALL Java_cyrinx_batch_Native_close(JNIEnv *env, jclass cls, jlong handle) {
    (void)env;
    (void)cls;
    session_free((session_t *)(intptr_t)handle);
}

JNIEXPORT jfloatArray JNICALL Java_cyrinx_batch_Native_encode(JNIEnv *env, jclass cls, jlong handle,
                                                             jbyteArray bytes) {
    (void)cls;
    session_t *session = (session_t *)(intptr_t)handle;
    if (!bytes) {
        throw_named(env, "java/lang/NullPointerException", "payload");
        return NULL;
    }
    jsize count = (*env)->GetArrayLength(env, bytes);
    if ((uint64_t)count > session->payload_bytes || session->frame_samples > INT32_MAX) {
        throw_status(env, CYRINX_STATUS_ERR_INVALID_ARGUMENT, "payload longer than the frame");
        return NULL;
    }
    // The C entry point refuses a null payload, and an empty Java array may have no storage.
    uint8_t *payload = binding_alloc((size_t)count);
    float *samples = payload ? binding_alloc((size_t)session->frame_samples * sizeof(float)) : NULL;
    if (!samples) {
        free(payload);
        throw_named(env, "java/lang/OutOfMemoryError", "batch encode");
        return NULL;
    }
    (*env)->GetByteArrayRegion(env, bytes, 0, count, (jbyte *)payload);
    cyrinx_batch_result_t result = {.struct_size = sizeof(result), .abi_version = CYRINX_BATCH_RESULT_ABI_VERSION};
    int32_t status = cyrinx_batch_encode_v2(&session->profile, payload, (size_t)count, samples,
                                            (size_t)session->frame_samples, &result);
    jfloatArray output = NULL;
    if (status != CYRINX_STATUS_OK) {
        throw_status(env, status, "batch encode");
    } else {
        output = (*env)->NewFloatArray(env, (jsize)session->frame_samples);
        if (output)
            (*env)->SetFloatArrayRegion(env, output, 0, (jsize)session->frame_samples, samples);
    }
    free(samples);
    free(payload);
    return output;
}

// The samples of one channel argument: a direct buffer read in place, or a float array copied once.
typedef struct {
    const float *samples;
    uint64_t count;
    float *copy;
} channel_t;

static bool channel_from(JNIEnv *env, jobject buffer, jfloatArray array, channel_t *out) {
    *out = (channel_t){0};
    if (buffer) {
        // CyrinxBatch.kt has already refused heap buffers, foreign byte order and a size that is
        // not whole floats; an address that is not float-aligned is refused here.
        static const float no_samples = 0;
        void *address = (*env)->GetDirectBufferAddress(env, buffer);
        jlong bytes = (*env)->GetDirectBufferCapacity(env, buffer);
        if (bytes == 0) {
            // An empty buffer may have no address (an empty file mapping has none). It is an empty
            // channel, which the C core refuses with its own status, not a malformed buffer.
            out->samples = &no_samples;
            return true;
        }
        if (!address || bytes < 0 || bytes % (jlong)sizeof(float) || (uintptr_t)address % _Alignof(float)) {
            throw_named(env, "java/lang/IllegalArgumentException", "not a float-aligned direct buffer");
            return false;
        }
        out->samples = address;
        out->count = (uint64_t)bytes / sizeof(float);
        return true;
    }
    if (array) {
        jsize count = (*env)->GetArrayLength(env, array);
        out->copy = binding_alloc((size_t)count * sizeof(float));
        if (!out->copy) {
            throw_named(env, "java/lang/OutOfMemoryError", "batch decode input");
            return false;
        }
        (*env)->GetFloatArrayRegion(env, array, 0, count, out->copy);
        out->samples = out->copy;
        out->count = (uint64_t)count;
    }
    return true;
}

static jobject result_object(JNIEnv *env, int32_t status, const cyrinx_batch_result_t *r, const uint8_t *validity,
                             jsize blocks, const uint8_t *payload, jsize bytes) {
    jclass cls = (*env)->FindClass(env, "cyrinx/batch/BatchResult");
    jmethodID ctor = cls ? (*env)->GetMethodID(env, cls, "<init>", "(II[B[I[J[D[B[B)V") : NULL;
    if (!ctor)
        return NULL;
    jint counts[8] = {(jint)r->profile_id,        (jint)r->selected_receiver,
                      (jint)r->selection_reason,  (jint)r->blocks_total,
                      (jint)r->blocks_ok,         (jint)r->block_validity_required,
                      (jint)r->clipping_evidence, (jint)r->nonfinite_evidence};
    jlong sizes[5] = {(jlong)r->payload_bytes_required, (jlong)r->logical_frame_samples,
                      (jlong)r->logical_samples_decoded, (jlong)r->payload_bytes_produced,
                      (jlong)r->samples_produced};
    jdouble metrics[3] = {r->evm_rms, r->primary_holdout_pilot_rms, r->mrc_holdout_pilot_rms};
    jbyteArray identity = (*env)->NewByteArray(env, 32);
    jintArray count_array = identity ? (*env)->NewIntArray(env, 8) : NULL;
    jlongArray size_array = count_array ? (*env)->NewLongArray(env, 5) : NULL;
    jdoubleArray metric_array = size_array ? (*env)->NewDoubleArray(env, 3) : NULL;
    jbyteArray mask = metric_array ? (*env)->NewByteArray(env, blocks) : NULL;
    jbyteArray data = mask ? (*env)->NewByteArray(env, bytes) : NULL;
    if (!data)
        return NULL;
    (*env)->SetByteArrayRegion(env, identity, 0, 32, (const jbyte *)r->profile_identity_sha256);
    (*env)->SetIntArrayRegion(env, count_array, 0, 8, counts);
    (*env)->SetLongArrayRegion(env, size_array, 0, 5, sizes);
    (*env)->SetDoubleArrayRegion(env, metric_array, 0, 3, metrics);
    (*env)->SetByteArrayRegion(env, mask, 0, blocks, (const jbyte *)validity);
    (*env)->SetByteArrayRegion(env, data, 0, bytes, (const jbyte *)payload);
    return (*env)->NewObject(env, cls, ctor, (jint)r->abi_version, (jint)status, identity, count_array, size_array,
                             metric_array, mask, data);
}

// decode(handle, primaryBuffer, primaryArray, secondaryBuffer, secondaryArray, interleaved)
// Exactly one of each buffer/array pair may be given; the secondary pair may be empty. A decode
// failure returns a result with status CYRINX_STATUS_ERR_DECODE and its evidence; CyrinxBatch.kt
// turns it into DecodeFailedException. Any other non-zero status throws CyrinxStatusException.
JNIEXPORT jobject JNICALL Java_cyrinx_batch_Native_decode(JNIEnv *env, jclass cls, jlong handle, jobject primary_buffer,
                                                         jfloatArray primary_array, jobject secondary_buffer,
                                                         jfloatArray secondary_array, jboolean interleaved) {
    (void)cls;
    session_t *session = (session_t *)(intptr_t)handle;
    channel_t first, second;
    if (!channel_from(env, primary_buffer, primary_array, &first))
        return NULL;
    if (!channel_from(env, secondary_buffer, secondary_array, &second)) {
        free(first.copy);
        return NULL;
    }
    bool two = interleaved || second.samples;
    uint32_t stride = interleaved ? 2 : 1;
    cyrinx_batch_input_t input = {
        .struct_size = sizeof(input),
        .abi_version = CYRINX_BATCH_INPUT_ABI_VERSION,
        .channel_count = two ? 2 : 1,
        .channels = {{first.samples, first.count, 0, stride, CYRINX_BATCH_ROLE_PRIMARY},
                     {interleaved ? first.samples : second.samples, interleaved ? first.count : second.count,
                      interleaved ? 1 : 0, stride, CYRINX_BATCH_ROLE_SECONDARY}}};
    cyrinx_batch_result_t result = {.struct_size = sizeof(result), .abi_version = CYRINX_BATCH_RESULT_ABI_VERSION};
    memset(session->payload, 0, (size_t)session->payload_bytes);
    memset(session->validity, 0, session->profile.block_count);
    int32_t status = cyrinx_batch_decode_v2(&session->profile, &input, session->payload, (size_t)session->payload_bytes,
                                            session->validity, session->profile.block_count, &result);
    free(second.copy);
    free(first.copy);
    if (hook_result_version >= 0)
        result.abi_version = (uint32_t)hook_result_version;
    if (status == CYRINX_STATUS_OK || status == CYRINX_STATUS_ERR_DECODE) {
        // A result written by a version this binding does not know is not read: its fields may
        // not mean what this binding would report them as.
        if (result.abi_version != CYRINX_BATCH_RESULT_ABI_VERSION) {
            throw_named(env, "java/lang/UnsupportedOperationException", "unknown batch result version");
            return NULL;
        }
        bool ok = status == CYRINX_STATUS_OK;
        return result_object(env, status, &result, session->validity, ok ? (jsize)session->profile.block_count : 0,
                             session->payload, ok ? (jsize)session->payload_bytes : 0);
    }
    throw_status(env, status, status == CYRINX_STATUS_ERR_INVALID_ARGUMENT ? "invalid input layout" : "batch decode");
    return NULL;
}
