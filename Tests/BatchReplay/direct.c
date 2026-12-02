#include "Packet.h"
#include "Profiles.h"
#include <stdio.h>
#include <stdlib.h>

// direct PROFILE CAPTURE LAYOUT [FAULT]
//
// LAYOUT is 1 (mono), 2 (two channels interleaved) or planar (two channels, the first half of
// the file then the second). FAULT is one of the names in Profiles.h, applied to this call.
int main(int argc, char **argv) {
    // A registered profile goes through the v2 type and entry point, a test geometry through
    // the v1 ones, so both are exercised.
    cyrinx_profile_t profile;
    cyrinx_profile_v2_t registered;
    if (argc != 4 && argc != 5)
        return 1;
    int fault = REPLAY_FAULT_NONE;
    if (argc == 5 && !replay_fault(argv[4], &fault))
        return 1;
    bool by_id = replay_names_registered(argv[1]);
    int key = 0;
    int32_t lookup = CYRINX_STATUS_OK;
    if (by_id ? !replay_registered(argv[1], &registered, &lookup)
              : !(replay_key(argv[1], &key) && replay_profile(key, &profile)))
        return 1;
    bool planar = strcmp(argv[3], "planar") == 0;
    uint32_t channels = planar ? 2 : (uint32_t)atoi(argv[3]);
    if (!planar && strcmp(argv[3], "1") != 0 && strcmp(argv[3], "2") != 0)
        return 1;
    FILE *file = fopen(argv[2], "rb");
    if (!file || fseek(file, 0, SEEK_END))
        return 1;
    long size = ftell(file);
    // An interleaved capture may end inside a frame: the decoder aligns the channels itself. A
    // planar capture holds two channels of equal length.
    if (size <= 0 || (size_t)size % sizeof(float) || (planar && (size_t)size % (2 * sizeof(float))) ||
        fseek(file, 0, SEEK_SET))
        return 1;
    float *samples = malloc((size_t)size);
    if (!samples || fread(samples, 1, (size_t)size, file) != (size_t)size)
        return 1;
    fclose(file);
    uint64_t count = (size_t)size / sizeof(float);
    cyrinx_batch_input_t input = {
        .struct_size = sizeof(input),
        .abi_version = CYRINX_BATCH_INPUT_ABI_VERSION,
        .channel_count = channels,
        .channels = {{samples, count, 0, channels, CYRINX_BATCH_ROLE_PRIMARY},
                     {samples, count, 1, channels, CYRINX_BATCH_ROLE_SECONDARY}}};
    if (planar) {
        input.channels[0] = (cyrinx_batch_channel_view_t){samples, count / 2, 0, 1, CYRINX_BATCH_ROLE_PRIMARY};
        input.channels[1] =
            (cyrinx_batch_channel_view_t){samples + count / 2, count / 2, 0, 1, CYRINX_BATCH_ROLE_SECONDARY};
    }
    cyrinx_batch_result_t result = {.struct_size = sizeof(result),
                                    .abi_version = CYRINX_BATCH_RESULT_ABI_VERSION};
    uint8_t header[REPLAY_HEADER_BYTES];
    if (lookup != CYRINX_STATUS_OK) {
        // An ID the registry does not hold is a result: the status, and nothing written.
        replay_header(header, lookup, &result);
        free(samples);
        return fwrite(header, 1, sizeof header, stdout) == sizeof header ? 0 : 1;
    }
    if (by_id)
        replay_damage_profile(fault, &registered.struct_size, &registered.abi_version,
                              registered.identity_sha256, CYRINX_PROFILE_V2_SIZE);
    else
        replay_damage_profile(fault, &profile.struct_size, &profile.abi_version, profile.identity_sha256,
                              CYRINX_PROFILE_V1_SIZE);
    size_t blocks = by_id ? registered.block_count : profile.block_count, capacity = blocks * 256;
    uint8_t *payload = calloc(capacity, 1), *mask = calloc(blocks, 1);
    if (!payload || !mask)
        return 1;
    if (fault != REPLAY_FAULT_NONE) {
        // Every fault is refused, and a refusal writes neither buffer.
        memset(payload, REPLAY_SENTINEL, capacity);
        memset(mask, REPLAY_SENTINEL, blocks);
    }
    size_t offered = fault == REPLAY_FAULT_SHORT_CAPACITY ? capacity - 1 : capacity;
    bool rejects = replay_rejects_profile(fault);
    cyrinx_batch_result_t before;
    if (rejects) {
        replay_sentinel_result(&result);
        before = result;
    }
    int status = by_id ? cyrinx_batch_decode_v2(&registered, &input, payload, offered, mask, blocks, &result)
                       : cyrinx_batch_decode(&profile, &input, payload, offered, mask, blocks, &result);
    free(samples);
    if (fault != REPLAY_FAULT_NONE && !(replay_untouched(payload, capacity) && replay_untouched(mask, blocks)))
        return 1;
    if (rejects) {
        // A rejected profile writes no result field either; the record then carries the status alone.
        if (memcmp(&before, &result, sizeof result) != 0)
            return 1;
        result = (cyrinx_batch_result_t){.struct_size = sizeof(result),
                                         .abi_version = CYRINX_BATCH_RESULT_ABI_VERSION};
    }
    // A rejected input is a result too: the header carries the status and nothing follows it.
    replay_header(header, status, &result);
    bool ok = fwrite(header, 1, sizeof header, stdout) == sizeof header;
    if (ok && status == CYRINX_STATUS_OK)
        ok = fwrite(mask, 1, blocks, stdout) == blocks && fwrite(payload, 1, capacity, stdout) == capacity;
    free(mask);
    free(payload);
    return ok ? 0 : 1;
}
