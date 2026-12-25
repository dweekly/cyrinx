/* Cyrinx 3.0 profile registry and identity (C3-04).
 *
 * A profile freezes one complete physical-layer configuration behind a stable
 * on-wire ID and a 32-byte SHA-256 identity digest. The canonical registry
 * source is Tests/Fixtures/profiles/cyrinx_profiles_v1.json; the C table
 * below it is proved field-for-field and digest-for-digest against that JSON
 * by CyrinxProfileRegistryTests. The Android library reads profiles from this
 * registry through JNI; it keeps no table of its own.
 *
 * Identity boundary (recorded decision): the identity digest covers the
 * physical/wire parameters only — band, FFT/CP/sample rate, pilot spacing,
 * symbol count, modulation, code rate, and transmitter constraints. It
 * deliberately excludes: `id` (a registry key, not a wire parameter),
 * `classification` (mutable evidence metadata; requalifying a profile must
 * not change its wire identity), and `block_count` (derived from geometry).
 * The digest is SHA-256 over the domain-separated big-endian serialization
 * produced by cyrinx_profile_serialize_identity_v1, so it is identical on
 * every architecture and endianness.
 *
 * Scrambled profiles (docs/SCRAMBLER_PLAN.md) live in a separately named v2
 * type, cyrinx_profile_v2_t, with its own lookup, identity and validation
 * functions. The v1 type and every v1 function keep their layout and results:
 * the v1 view holds the five unscrambled profiles and no others. The v2 view
 * holds those five, unchanged, and their scrambled twins; its canonical source
 * is Tests/Fixtures/profiles/cyrinx_profiles_v2.json, proved against the C
 * table by CyrinxProfileV2IdentityTests.
 *
 * A v2 profile also names the receiver its frames are decoded with
 * (cyrinx_receiver_t). Desk profiles 11 to 18 (docs/DESK_PROFILES.md) name the
 * clock-corrected receiver. They are in neither the v1 nor the v2 view, which
 * keep their counts, but in a third, whole-registry view
 * (cyrinx_profile_v2_get_count_all and its lookups), and the same JSON file.
 */
#ifndef CYRINX_PROFILES_H
#define CYRINX_PROFILES_H

#include "cyrinx_base.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Data bits one tone carries in one symbol: 1, 2, 4, 6 and 8, in this order. */
typedef enum {
    CYRINX_MODULATION_BPSK = 0,
    CYRINX_MODULATION_QPSK = 1,
    CYRINX_MODULATION_16QAM = 2,
    CYRINX_MODULATION_64QAM = 3,
    CYRINX_MODULATION_256QAM = 4
} cyrinx_modulation_t;

/* Error-correction rate: 1_2 sends two bits for each bit of data, 5_6 sends six
 * for every five. */
typedef enum {
    CYRINX_CODE_RATE_1_2 = 0,
    CYRINX_CODE_RATE_2_3 = 1,
    CYRINX_CODE_RATE_3_4 = 2,
    CYRINX_CODE_RATE_5_6 = 3
} cyrinx_code_rate_t;

/* Evidence classification. Mutable metadata, never part of identity. */
typedef enum {
    CYRINX_CLASSIFICATION_COMPATIBILITY = 0,
    CYRINX_CLASSIFICATION_QUALIFIED = 1,
    CYRINX_CLASSIFICATION_EXPERIMENTAL = 2,
    CYRINX_CLASSIFICATION_INTERNAL_TEST_FIXTURE = 3
} cyrinx_classification_t;

#define CYRINX_PROFILE_ABI_VERSION 1u
/* Named v1 layout size; the acceptance minimum per cyrinx_abi_accepts.
 * Frozen: _Static_asserts in cyrinx_profiles.c pin every field offset. */
#define CYRINX_PROFILE_V1_SIZE 128u

typedef struct cyrinx_profile {
    uint32_t struct_size;
    uint32_t abi_version;

    uint32_t id;             /* stable on-wire registry key */
    uint32_t classification; /* cyrinx_classification_t; evidence metadata */

    uint32_t modulation; /* cyrinx_modulation_t */
    uint32_t code_rate;  /* cyrinx_code_rate_t */

    double low_frequency_hz;
    double high_frequency_hz;

    uint32_t fft_size;
    uint32_t cyclic_prefix;
    uint32_t sample_rate;
    uint32_t pilot_every;
    uint32_t symbol_count;
    uint32_t block_count; /* derived from geometry at lookup; not identity */

    double amplitude;
    double clip_sigma;
    double chirp_f0;
    double chirp_f1;

    uint8_t identity_sha256[32];
} cyrinx_profile_t;

/* Canonical identity serialization v1: a fixed ASCII domain prefix followed
 * by the identity fields big-endian in declaration order (doubles as their
 * IEEE-754 bit patterns). 26 domain bytes + 76 field bytes. */
#define CYRINX_PROFILE_IDENTITY_V1_DOMAIN "cyrinx-profile-identity-v1"
#define CYRINX_PROFILE_IDENTITY_V1_SERIALIZED_SIZE 102u

/* Number of registered profiles. */
CYRINX_API size_t cyrinx_profile_get_count(void);

/* Copy the profile at 0-based `index` into the caller's structure. The caller
 * must pre-set struct_size and abi_version; acceptance and the no-output-on-
 * rejection guarantee follow the cyrinx_abi_header contract. Bytes beyond the
 * v1 prefix of an oversized caller structure are left unmodified, and the
 * caller's struct_size is preserved. Returns CYRINX_STATUS_ERR_NOT_FOUND for
 * an out-of-range index. */
CYRINX_API cyrinx_abi_status_t cyrinx_profile_get_by_index(size_t index, cyrinx_profile_t *out_profile);

/* As cyrinx_profile_get_by_index, keyed by the stable on-wire ID. */
CYRINX_API cyrinx_abi_status_t cyrinx_profile_get_by_id(uint32_t id, cyrinx_profile_t *out_profile);

/* Write the canonical identity byte stream (exactly
 * CYRINX_PROFILE_IDENTITY_V1_SERIALIZED_SIZE bytes) for `profile` to `out`.
 * Rejects a profile whose identity doubles are not all finite, and a
 * structure whose abi_version is CYRINX_PROFILE_V2_ABI_VERSION: a v2 profile
 * passed through this pointer type would otherwise be given the identity of
 * its unscrambled parent. */
CYRINX_API cyrinx_abi_status_t cyrinx_profile_serialize_identity_v1(const cyrinx_profile_t *profile,
                                                                    uint8_t *out, size_t out_cap);

/* SHA-256 of the canonical identity serialization. Writes exactly 32 bytes.
 * Same rejection rules as cyrinx_profile_serialize_identity_v1. */
CYRINX_API cyrinx_abi_status_t cyrinx_profile_compute_identity(const cyrinx_profile_t *profile,
                                                               uint8_t *out_digest32);

/* Full validation: ABI prefix, enum ranges, finite/positive parameter ranges,
 * band inside (0, Nyquist], geometry viability via
 * cyrinx_bulk_compute_geometry, block_count equal to the derived geometry,
 * and identity_sha256 equal to the recomputed digest. */
CYRINX_API cyrinx_abi_status_t cyrinx_profile_validate(const cyrinx_profile_t *profile);

/* ---------------- v2 profiles: payload scrambler ----------------
 *
 * A scrambled profile XORs its framed bits with a fixed pseudorandom mask
 * before convolutional coding, and the receiver removes the mask before the
 * CRC checks, so that payloads such as runs of zero bytes do not turn into a
 * waveform with a few tall peaks that the transmitter's clip destroys. */
typedef enum {
    CYRINX_PAYLOAD_SCRAMBLER_NONE = 0,
    /* XOR exactly block_count * 260 * 8 framed bits: each block's 256 payload
     * bytes followed by its four big-endian CRC bytes, unpacked most
     * significant bit first. Mask bit i is the high bit of the i-th SplitMix64
     * output from CYRINX_PAYLOAD_SCRAMBLER_V1_SEED. The mask starts at bit
     * zero of the frame, runs across CRCs and block boundaries without a
     * reset, and restarts for each frame. Information padding, convolutional
     * termination and capacity fill are as in an unscrambled profile. */
    CYRINX_PAYLOAD_SCRAMBLER_FRAMED_BITS_V1 = 1
} cyrinx_payload_scrambler_t;

/* The receiver a v2 profile's frames are decoded with. The transmitted
 * waveform does not depend on it. docs/DESK_PROFILES.md describes the others.
 * The field that holds it was reserved and required to be zero before it was
 * named, so every profile made before then has the released receiver. */
typedef enum {
    /* The batch receiver as released: automatic two-input selection with the
     * released pilot timing fit and no clock-offset correction. */
    CYRINX_RECEIVER_RELEASED_V1 = 0,
    /* Estimate the sample-clock offset between the two devices from the
     * frame's two training symbols (two passes, searching +/-150 ppm; where
     * that does not settle, as with a moving device, a wider search of six
     * passes and +/-1000 ppm is kept if it fits better), resample
     * every channel by it, then run the released automatic two-input selection
     * with a coherent pilot timing fit that searches for the per-symbol slope
     * at which all pilots add in phase. A two-input frame still missing blocks
     * is decoded again from the second input alone, and blocks valid there are
     * added when the two decodes started at about the same place and agree on
     * every block that both read, of which there has to be one unless the first
     * read none. */
    CYRINX_RECEIVER_CLOCK_CORRECTED_COHERENT_V1 = 1,
    /* Experimental: no profile names it, and its results may change between
     * releases. The clock-corrected receiver first. A frame it leaves
     * unfinished is decoded again with a channel estimated for every symbol,
     * which follows echoes that change during the frame. Blocks already
     * verified are kept. The second part takes seconds of processor time and
     * tens of megabytes, and runs for 4-QAM and 16-QAM profiles only. */
    CYRINX_RECEIVER_ECHO_FOLLOWING_EXPERIMENTAL = 2
} cyrinx_receiver_t;

/* The eight ASCII bytes "CYRXSCR1". */
#define CYRINX_PAYLOAD_SCRAMBLER_V1_SEED 0x4359525853435231ull

#define CYRINX_PROFILE_V2_ABI_VERSION 2u
/* Named v2 layout size, the same on every target. Frozen: _Static_asserts in
 * cyrinx_profiles.c pin every field offset. */
#define CYRINX_PROFILE_V2_SIZE 136u

/* The v1 fields at their v1 offsets, then the scrambler mode and the receiver.
 * A v1 function given this structure rejects it, because its abi_version is 2. */
typedef struct cyrinx_profile_v2 {
    uint32_t struct_size;
    uint32_t abi_version;

    uint32_t id;
    uint32_t classification;

    uint32_t modulation;
    uint32_t code_rate;

    double low_frequency_hz;
    double high_frequency_hz;

    uint32_t fft_size;
    uint32_t cyclic_prefix;
    uint32_t sample_rate;
    uint32_t pilot_every;
    uint32_t symbol_count;
    uint32_t block_count;

    double amplitude;
    double clip_sigma;
    double chirp_f0;
    double chirp_f1;

    uint8_t identity_sha256[32];

    uint32_t payload_scrambler; /* cyrinx_payload_scrambler_t; in the identity when not NONE */
    /* cyrinx_receiver_t; in the identity when not RELEASED_V1. Named `reserved0`
     * and required to be zero before receivers existed; offset and size are
     * unchanged. */
    uint32_t receiver;
} cyrinx_profile_v2_t;

/* Identity of a v2 profile, by the first rule that applies:
 *
 * - receiver not CYRINX_RECEIVER_RELEASED_V1: the v3 serialization, its own
 *   domain prefix, the v1 identity fields, then the scrambler mode and the
 *   receiver, each as a big-endian 32-bit value. 26 domain bytes + 84 field
 *   bytes.
 * - scrambled: the v2 serialization, its own domain prefix, the v1 identity
 *   fields, then the scrambler mode as a big-endian 32-bit value. 26 domain
 *   bytes + 80 field bytes.
 * - otherwise: the v1 serialization, and so the digest the profile has in the
 *   v1 view.
 *
 * So every profile made before receivers existed keeps its stream and digest,
 * and no two of the three streams can be equal: their domains differ. */
#define CYRINX_PROFILE_IDENTITY_V2_DOMAIN "cyrinx-profile-identity-v2"
#define CYRINX_PROFILE_IDENTITY_V2_SERIALIZED_SIZE 106u
#define CYRINX_PROFILE_IDENTITY_V3_DOMAIN "cyrinx-profile-identity-v3"
#define CYRINX_PROFILE_IDENTITY_V3_SERIALIZED_SIZE 110u

/* Number of profiles in the v2 view: the v1 profiles and their scrambled twins.
 * This view does not grow when profiles with another receiver are registered;
 * cyrinx_profile_v2_get_count_all counts those too. */
CYRINX_API size_t cyrinx_profile_v2_get_count(void);

/* As cyrinx_profile_get_by_index and cyrinx_profile_get_by_id, over the v2
 * view. The caller pre-sets struct_size (at least CYRINX_PROFILE_V2_SIZE) and
 * abi_version (CYRINX_PROFILE_V2_ABI_VERSION). The first
 * cyrinx_profile_get_count() indices are the v1 profiles in the v1 order. A
 * profile outside the v2 view, such as desk profiles 11 to 18, is not found
 * here. */
CYRINX_API cyrinx_abi_status_t cyrinx_profile_v2_get_by_index(size_t index, cyrinx_profile_v2_t *out_profile);
CYRINX_API cyrinx_abi_status_t cyrinx_profile_v2_get_by_id(uint32_t id, cyrinx_profile_v2_t *out_profile);

/* The whole registry: the v2 view in its order, then every profile registered
 * with a receiver other than CYRINX_RECEIVER_RELEASED_V1 (desk profiles 11 to
 * 18, docs/DESK_PROFILES.md). Lookup contracts as for the v2 view. */
CYRINX_API size_t cyrinx_profile_v2_get_count_all(void);
CYRINX_API cyrinx_abi_status_t cyrinx_profile_v2_get_by_index_all(size_t index,
                                                                  cyrinx_profile_v2_t *out_profile);
CYRINX_API cyrinx_abi_status_t cyrinx_profile_v2_get_by_id_all(uint32_t id, cyrinx_profile_v2_t *out_profile);

/* Write the identity byte stream of a v2 profile, chosen as described above,
 * and its length: CYRINX_PROFILE_IDENTITY_V1_SERIALIZED_SIZE,
 * CYRINX_PROFILE_IDENTITY_V2_SERIALIZED_SIZE or
 * CYRINX_PROFILE_IDENTITY_V3_SERIALIZED_SIZE bytes. Rejects a bad ABI prefix,
 * an unsupported scrambler mode or receiver and non-finite identity doubles,
 * writing nothing; a buffer too small for the profile's stream returns
 * CYRINX_STATUS_ERR_BUFFER_TOO_SMALL, writing nothing. */
CYRINX_API cyrinx_abi_status_t cyrinx_profile_v2_serialize_identity(const cyrinx_profile_v2_t *profile,
                                                                    uint8_t *out, size_t out_cap,
                                                                    size_t *out_len);

/* SHA-256 of the stream cyrinx_profile_v2_serialize_identity writes. */
CYRINX_API cyrinx_abi_status_t cyrinx_profile_v2_compute_identity(const cyrinx_profile_v2_t *profile,
                                                                  uint8_t *out_digest32);

/* As cyrinx_profile_validate, for the v2 layout. Also rejects a scrambler mode
 * or a receiver this library does not implement. */
CYRINX_API cyrinx_abi_status_t cyrinx_profile_v2_validate(const cyrinx_profile_v2_t *profile);

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_PROFILES_H */
