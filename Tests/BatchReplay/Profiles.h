#ifndef CYRINX_REPLAY_PROFILES_H
#define CYRINX_REPLAY_PROFILES_H

#include "cyrinx/cyrinx_batch.h"
#include <errno.h>
#include <stdlib.h>
#include <string.h>

// A probe is told its profile in one of two ways: a key naming one of the fixed test geometries
// below, or "registered:<id>" naming a profile in the library's registry. A registered profile
// is looked up through the v2 type in the whole registry, so scrambled and desk profiles are reachable.
#define REPLAY_REGISTERED_PREFIX "registered:"

// Whether the argument is of the "registered:<id>" form at all. An argument of that form that
// names no registered profile is an error, never a test geometry.
static inline bool replay_names_registered(const char *argument) {
    return strncmp(argument, REPLAY_REGISTERED_PREFIX, strlen(REPLAY_REGISTERED_PREFIX)) == 0;
}

// Byte written into output buffers before a call, so a probe can tell whether the call wrote them.
enum { REPLAY_SENTINEL = 0xa5 };

// A v2 profile filled with the sentinel apart from its version header.
static inline void replay_sentinel_profile(cyrinx_profile_v2_t *profile) {
    memset(profile, REPLAY_SENTINEL, sizeof *profile);
    profile->struct_size = CYRINX_PROFILE_V2_SIZE;
    profile->abi_version = CYRINX_PROFILE_V2_ABI_VERSION;
}

// Look up the registered profile a "registered:<id>" argument names. False for a malformed ID,
// and for a rejected lookup that wrote its output.
// A well-formed ID is looked up and the registry's status lands in `status`: CYRINX_STATUS_OK, or
// CYRINX_STATUS_ERR_NOT_FOUND for an ID that is not registered, which every binding reports as a
// result rather than refusing the argument.
static inline bool replay_registered(const char *argument, cyrinx_profile_v2_t *out, int32_t *status) {
    const char *digits = argument + strlen(REPLAY_REGISTERED_PREFIX);
    char *end = NULL;
    // Where unsigned long is 32 bits, an ID past the largest key saturates to that key; ERANGE
    // tells the two apart, so the first value beyond the largest key is refused everywhere.
    errno = 0;
    unsigned long id = strtoul(digits, &end, 10);
    if (*digits < '0' || *digits > '9' || *end != '\0' || errno == ERANGE || id > UINT32_MAX) {
        return false;
    }
    // The body starts as a sentinel, so a rejected lookup that cleared it is caught too.
    replay_sentinel_profile(out);
    const cyrinx_profile_v2_t before = *out;
    *status = cyrinx_profile_v2_get_by_id_all((uint32_t)id, out);
    // A rejected lookup leaves its output unchanged (cyrinx_profiles.h); one that wrote it fails
    // the probe rather than being reported as a clean refusal.
    return *status == CYRINX_STATUS_OK || memcmp(&before, out, sizeof before) == 0;
}

// Faults a probe applies to its own call, so that every binding is asked the same wrong question
// and must report the same answer. The runner names them; see scripts/check-batch-replay.py.
enum {
    REPLAY_FAULT_NONE = 0,
    REPLAY_FAULT_STALE_HASH = 1,        // one identity byte changed after the lookup
    REPLAY_FAULT_WRONG_ABI = 2,         // a profile ABI version the library does not implement
    REPLAY_FAULT_UNDERSIZED_PREFIX = 3, // a profile struct_size one byte short of the version's size
    REPLAY_FAULT_SHORT_CAPACITY = 4,    // a payload buffer one byte short of the profile's frame
};

// The fault an argument names. False for anything that names none.
static inline bool replay_fault(const char *argument, int *out) {
    static const char *const names[] = {"none", "stale-hash", "wrong-abi", "undersized-prefix",
                                        "short-capacity"};
    for (int i = 0; i < (int)(sizeof(names) / sizeof(names[0])); i++) {
        if (strcmp(argument, names[i]) == 0) {
            *out = i;
            return true;
        }
    }
    return false;
}

// Apply a profile fault to the prefix and identity every Cyrinx 3 profile begins with. The v1 and
// v2 layouts share those fields at the same offsets; `size` is the version's own size constant.
static inline void replay_damage_profile(int fault, uint32_t *struct_size, uint32_t *abi_version,
                                         uint8_t identity[32], uint32_t size) {
    if (fault == REPLAY_FAULT_STALE_HASH)
        identity[0] ^= 1;
    else if (fault == REPLAY_FAULT_WRONG_ABI)
        *abi_version += 1;
    else if (fault == REPLAY_FAULT_UNDERSIZED_PREFIX)
        *struct_size = size - 1;
}


static inline bool replay_untouched(const uint8_t *bytes, size_t count) {
    for (size_t i = 0; i < count; i++)
        if (bytes[i] != REPLAY_SENTINEL)
            return false;
    return true;
}

// Whether a fault makes the decoder reject the profile itself, so that it must write nothing,
// result included. A short capacity is different: it reports the capacity it needed.
static inline bool replay_rejects_profile(int fault) {
    return fault == REPLAY_FAULT_STALE_HASH || fault == REPLAY_FAULT_WRONG_ABI ||
           fault == REPLAY_FAULT_UNDERSIZED_PREFIX;
}

// A result filled with the sentinel apart from its version header, so a rejected call that wrote
// any field of it can be told from one that wrote none.
static inline void replay_sentinel_result(cyrinx_batch_result_t *result) {
    memset(result, REPLAY_SENTINEL, sizeof *result);
    result->struct_size = sizeof *result;
    result->abi_version = CYRINX_BATCH_RESULT_ABI_VERSION;
}

// The key of a test geometry: decimal digits and nothing else. False for anything that is not,
// so that a mistyped argument is refused and never read as key zero.
static inline bool replay_key(const char *argument, int *out) {
    char *end = NULL;
    long key = strtol(argument, &end, 10);
    if (*argument < '0' || *argument > '9' || *end != '\0' || key > 1000) {
        return false;
    }
    *out = (int)key;
    return true;
}

// Fixed test geometries. These keys are local to the replay runner.
enum { REPLAY_QPSK = 0, REPLAY_DESK = 1, REPLAY_CONTROL = 2, REPLAY_QAM16 = 3 };

static inline bool replay_profile(int key, cyrinx_profile_t *out) {
    const struct {
        double low, high;
        uint32_t fft, cp, symbols, blocks;
    } rows[] = {{1101.5625, 22992.1875, 2048, 768, 4, 1},
                {12000, 23000, 4096, 2048, 27, 10},
                {300, 11000, 16384, 8192, 3, 4},
                {1101.5625, 22992.1875, 2048, 768, 4, 4}};
    if (key < 0 || (size_t)key >= sizeof(rows) / sizeof(rows[0])) {
        return false;
    }
    *out = (cyrinx_profile_t){.struct_size = sizeof(*out),
                              .abi_version = CYRINX_PROFILE_ABI_VERSION,
                              .id = 0xf000u + (uint32_t)key,
                              .classification = CYRINX_CLASSIFICATION_INTERNAL_TEST_FIXTURE,
                              .modulation =
                                  key == REPLAY_QAM16 ? CYRINX_MODULATION_16QAM : CYRINX_MODULATION_QPSK,
                              .code_rate = key == REPLAY_QAM16 ? CYRINX_CODE_RATE_3_4 : CYRINX_CODE_RATE_1_2,
                              .low_frequency_hz = rows[key].low,
                              .high_frequency_hz = rows[key].high,
                              .fft_size = rows[key].fft,
                              .cyclic_prefix = rows[key].cp,
                              .sample_rate = 48000,
                              .pilot_every = 8,
                              .symbol_count = rows[key].symbols,
                              .block_count = rows[key].blocks,
                              .amplitude = 0.5,
                              .clip_sigma = 3.3,
                              .chirp_f0 = 2000,
                              .chirp_f1 = 16000};
    return cyrinx_profile_compute_identity(out, out->identity_sha256) == CYRINX_STATUS_OK;
}
#endif
