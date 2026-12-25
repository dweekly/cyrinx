// The build renames the allocation calls of every source file, this one included, so that the
// codec's requests come here. The names below are the C library's again.
#undef malloc
#undef calloc
#undef realloc
#include <cyrinx/cyrinx_batch.h>
#include <cyrinx/cyrinx_profiles.h>
#include <cyrinx/cyrinx_bulk.h>
#include "cyrinx_bulk_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// memory PROFILE CHANNELS PPM FIRST EVERY
//
// Encode and decode one frame of a registered profile, the sound played by a clock that is PPM parts
// per million off, then do both again with one of the requests for memory refused that they make:
// number FIRST, and every EVERY-th after it. The codec must either say that it failed or give the
// complete result. The sanitizers this is built with end the run at any use of memory that was not
// granted, and report memory that a failure left behind.

static long requests;     // made by the call being tested
static long refused = -1; // the request to refuse, or -1

static int refuse(void) {
    return requests++ == refused;
}

void *cyrinx_test_malloc(size_t size) {
    return refuse() ? NULL : malloc(size);
}

void *cyrinx_test_calloc(size_t count, size_t size) {
    return refuse() ? NULL : calloc(count, size);
}

void *cyrinx_test_realloc(void *old, size_t size) {
    return refuse() ? NULL : realloc(old, size);
}

static void start(long request) {
    requests = 0;
    refused = request;
}

static int fault(const char *call, long request, const char *what) {
    printf("%s, request %ld refused: %s\n", call, request, what);
    return 1;
}

int main(int argc, char **argv) {
    if (argc != 6)
        return 2;
    const uint32_t channels = (uint32_t)atoi(argv[2]);
    const long first = atol(argv[4]), every = atol(argv[5]);
    cyrinx_profile_v2_t profile = {.struct_size = CYRINX_PROFILE_V2_SIZE,
                                   .abi_version = CYRINX_PROFILE_V2_ABI_VERSION};
    if (cyrinx_profile_v2_get_by_id_all((uint32_t)atoi(argv[1]), &profile) != CYRINX_STATUS_OK ||
        channels < 1 || channels > 2 || first < 0 || every < 1)
        return 2;

    // An encode with no room for its output says how much room it needs.
    const cyrinx_batch_result_t empty = {.struct_size = sizeof(empty),
                                         .abi_version = CYRINX_BATCH_RESULT_ABI_VERSION};
    cyrinx_batch_result_t result = empty;
    uint8_t byte = 0;
    float sample = 0;
    (void)cyrinx_batch_encode_v2(&profile, &byte, 0, &sample, 0, &result);
    const size_t payload_bytes = (size_t)result.payload_bytes_required;
    const size_t frame_samples = (size_t)result.logical_frame_samples;
    const size_t blocks = result.blocks_total;
    const size_t capture_samples = frame_samples + 6000;
    if (payload_bytes == 0 || frame_samples == 0 || blocks == 0)
        return 2;

    uint8_t *payload = malloc(payload_bytes);
    uint8_t *decoded = malloc(payload_bytes);
    uint8_t *valid = malloc(blocks);
    float *wave = malloc(frame_samples * sizeof(float));
    float *again = malloc(frame_samples * sizeof(float));
    float *capture = calloc(capture_samples, sizeof(float));
    if (!payload || !decoded || !valid || !wave || !again || !capture)
        return 2;
    for (size_t i = 0; i < payload_bytes; ++i)
        payload[i] = (uint8_t)(i * 37 + (i >> 8));

    int faults = 0;
    start(-1);
    if (cyrinx_batch_encode_v2(&profile, payload, payload_bytes, wave, frame_samples, &result) !=
        CYRINX_STATUS_OK)
        return 2;
    const long encode_requests = requests;
    for (long request = first; request < encode_requests; request += every) {
        start(request);
        result = empty;
        int32_t status =
            cyrinx_batch_encode_v2(&profile, payload, payload_bytes, again, frame_samples, &result);
        if (status == CYRINX_STATUS_OK && memcmp(again, wave, frame_samples * sizeof(float)) != 0)
            faults += fault("encode", request, "reported success with a different sound");
    }

    start(-1);
    if (cyrinx_internal_clock_resample(wave, frame_samples, atof(argv[3]), capture + 2000,
                                       capture_samples - 2000) <= 0)
        return 2;
    const cyrinx_batch_input_t input = {
        .struct_size = sizeof(input),
        .abi_version = CYRINX_BATCH_INPUT_ABI_VERSION,
        .channel_count = channels,
        .channels = {{capture, capture_samples, 0, 1, CYRINX_BATCH_ROLE_PRIMARY},
                     {capture, capture_samples, 0, 1, CYRINX_BATCH_ROLE_SECONDARY}}};
    long decode_requests = 1;
    for (long request = -1; request < decode_requests; request = request < 0 ? first : request + every) {
        start(request);
        result = empty;
        memset(decoded, 0, payload_bytes);
        memset(valid, 0, blocks);
        int32_t status =
            cyrinx_batch_decode_v2(&profile, &input, decoded, payload_bytes, valid, blocks, &result);
        if (request < 0) {
            decode_requests = requests;
            if (status != CYRINX_STATUS_OK)
                return 2;
        }
        if (status == CYRINX_STATUS_OK &&
            (result.blocks_ok != blocks || memcmp(decoded, payload, payload_bytes) != 0))
            faults += fault("decode", request, "reported success with an incomplete payload");
    }

    printf("profile %s, %u channel(s), %s ppm: of %ld encode and %ld decode requests, number %ld and "
           "every %ld after it refused in turn, %d fault(s)\n",
           argv[1], channels, argv[3], encode_requests, decode_requests, first, every, faults);
    free(payload);
    free(decoded);
    free(valid);
    free(wave);
    free(again);
    free(capture);
    return faults != 0;
}
