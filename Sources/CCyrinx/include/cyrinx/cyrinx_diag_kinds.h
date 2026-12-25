/* Cyrinx 3.0 structured diagnostics: modem, transmitter, session, control and
 * route record kinds (C3-26, C core part). Experimental.
 *
 * These kinds use the record format, recorder and reader of cyrinx_diag.h and
 * follow its threading rules: every cyrinx_diag_record_* function here is a
 * producer call, real-time safe, whose work is bounded by the record's size
 * and, for the batch and control records, one SHA-256 of the payload given.
 * docs/DIAGNOSTICS.md lists every kind's payload fields in order.
 *
 * No record holds payload bytes. A batch or control record keeps a payload's
 * length and SHA-256 only. The SHA-256 of a short or guessable payload can be
 * confirmed by anyone who guesses it; pass no payload to record neither.
 */
#ifndef CYRINX_DIAG_KINDS_H
#define CYRINX_DIAG_KINDS_H

#include "cyrinx_batch.h"
#include "cyrinx_diag.h"
#include "cyrinx_profiles.h"
#include "cyrinx_session.h"
#include "cyrinx_stream_tx.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Kind numbers, in the numbering of cyrinx_diag.h. */
#define CYRINX_DIAG_KIND_PROFILE 2u        /* cyrinx_diag_profile_record_t */
#define CYRINX_DIAG_KIND_BATCH 3u          /* cyrinx_diag_batch_record_t */
#define CYRINX_DIAG_KIND_TX_EVENT 4u       /* cyrinx_stream_tx_event_t */
#define CYRINX_DIAG_KIND_TX_SNAPSHOT 5u    /* cyrinx_stream_tx_snapshot_t */
#define CYRINX_DIAG_KIND_SESSION_STEP 6u   /* cyrinx_diag_session_step_record_t */
#define CYRINX_DIAG_KIND_SESSION_COMMIT 7u /* cyrinx_diag_session_commit_record_t */
#define CYRINX_DIAG_KIND_CONTROL 8u        /* cyrinx_diag_control_record_t */
#define CYRINX_DIAG_KIND_ROUTE 9u          /* cyrinx_diag_route_record_t */

/* What a recorded profile is being used for. */
#define CYRINX_DIAG_PROFILE_USAGE_UNSPECIFIED 0u
#define CYRINX_DIAG_PROFILE_USAGE_TRANSMIT 1u
#define CYRINX_DIAG_PROFILE_USAGE_RECEIVE 2u
#define CYRINX_DIAG_PROFILE_USAGE_SESSION_ACTIVE 3u

/* A v2 profile (cyrinx_abi_accepts with CYRINX_PROFILE_V2_SIZE and version)
 * and its usage (CYRINX_DIAG_PROFILE_USAGE_*). The profile is recorded as
 * given: it is not validated against the registry, so a stale or altered
 * profile can be recorded and seen. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_record_profile(cyrinx_diag_recorder_t *recorder,
                                                          uint32_t time_domain, uint64_t time, uint32_t usage,
                                                          const cyrinx_profile_v2_t *profile);

#define CYRINX_DIAG_BATCH_DECODE 1u
#define CYRINX_DIAG_BATCH_ENCODE 2u
/* Validity-mask entries a batch record keeps; later blocks are counted in
 * blocks_total but marked by mask_truncated. */
#define CYRINX_DIAG_MAX_MASK_BITS 512u

/* One batch call: operation (CYRINX_DIAG_BATCH_*), the status it returned,
 * its result (accepted per its prefix), the ordered validity mask it wrote
 * (block_validity_len entries, each nonzero entry recorded as valid; NULL
 * only with 0), and the payload it produced or consumed. Of the payload only
 * the length and SHA-256 are recorded; pass NULL and 0 to record neither
 * (payload_hashed is then 0). */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_record_batch(
    cyrinx_diag_recorder_t *recorder, uint32_t time_domain, uint64_t time, uint32_t operation,
    cyrinx_abi_status_t status, const cyrinx_batch_result_t *result, const uint8_t *block_validity,
    size_t block_validity_len, const uint8_t *payload, size_t payload_len);

/* A transmitter event or snapshot, as the transmitter wrote it (prefix
 * accepted per its V1 size and ABI version). */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_record_tx_event(cyrinx_diag_recorder_t *recorder,
                                                           uint32_t time_domain, uint64_t time,
                                                           const cyrinx_stream_tx_event_t *event);
CYRINX_API cyrinx_abi_status_t cyrinx_diag_record_tx_snapshot(cyrinx_diag_recorder_t *recorder,
                                                              uint32_t time_domain, uint64_t time,
                                                              const cyrinx_stream_tx_snapshot_t *snapshot);

/* One session step: the input given and the result returned, both accepted
 * per their session ABI version 3 prefixes. Message bytes are not recorded:
 * the input's data (a received control message or bulk frame, or a message to
 * send) and each TX_CONTROL effect's control bytes appear as their length and
 * SHA-256, a TX_BULK effect as its length only. The input's output pointer is
 * not recorded. Rejected: effect_count above CYRINX_SESSION_MAX_EFFECTS; an
 * input data_len above CYRINX_SESSION_MAX_MESSAGE for SEND and BULK_RECEIVED
 * or above CYRINX_SESSION_CONTROL_MAX for any other input; the same bounds on
 * the length of a TX_BULK and any other effect; or NULL data with a nonzero
 * data_len. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_record_session_step(cyrinx_diag_recorder_t *recorder,
                                                               uint32_t time_domain, uint64_t time,
                                                               const cyrinx_session_input_t *input,
                                                               const cyrinx_session_step_result_t *result);

/* Changes kept per session commit record; the commit's full change_count is
 * recorded beside them. */
#define CYRINX_DIAG_MAX_SESSION_CHANGES 16u

/* One session commit (event envelope, session ABI version 3), with the
 * identities that travel in beacons removed: each change keeps its kind,
 * state, reason and handle; a lifecycle change is kept whole; a peer
 * found or updated change keeps its detail and the update bits of its value
 * (bits 48 and up) but not the peer's wire id or nonce; every other change
 * (the local identity, a lost peer, and kinds added later) has value and
 * detail zero. change_count above CYRINX_SESSION_MAX_CHANGES is rejected. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_record_session_commit(cyrinx_diag_recorder_t *recorder,
                                                                 uint32_t time_domain, uint64_t time,
                                                                 const cyrinx_session_event_t *event);

#define CYRINX_DIAG_DIRECTION_TRANSMIT 1u
#define CYRINX_DIAG_DIRECTION_RECEIVE 2u

/* One control-bearer message: direction (CYRINX_DIAG_DIRECTION_*), geometry,
 * message class and wire version as used, the status of the call, the
 * frame's length in samples, and the payload's length and SHA-256 (NULL and
 * 0 to record neither). */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_record_control(cyrinx_diag_recorder_t *recorder,
                                                          uint32_t time_domain, uint64_t time,
                                                          uint32_t direction, uint32_t geometry_id,
                                                          uint32_t message_class, uint32_t wire_version,
                                                          cyrinx_abi_status_t status, uint64_t frame_samples,
                                                          const uint8_t *payload, size_t payload_len);

/* Route facts from the platform adapter. */
#define CYRINX_DIAG_ROUTE_MAX_PAIRS 16u
#define CYRINX_DIAG_ROUTE_MAX_KEY_BYTES 31u
#define CYRINX_DIAG_ROUTE_MAX_VALUE_BYTES 63u

/* One key-value pair, NUL-terminated. A key is 1..CYRINX_DIAG_ROUTE_MAX_KEY_BYTES
 * bytes of lowercase ASCII letters, digits, '_', '.' and '-'. A value is
 * 0..CYRINX_DIAG_ROUTE_MAX_VALUE_BYTES bytes of UTF-8 with no control
 * characters. Values describe the local route (device, port, channel layout,
 * sample rate, processing mode); they must not carry anything a peer sent. */
typedef struct cyrinx_diag_route_pair {
    const char *key;
    const char *value;
} cyrinx_diag_route_pair_t;

/* A route description: 0..CYRINX_DIAG_ROUTE_MAX_PAIRS pairs, in the order
 * given (pairs may be NULL only with a count of 0). */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_record_route(cyrinx_diag_recorder_t *recorder,
                                                        uint32_t time_domain, uint64_t time,
                                                        const cyrinx_diag_route_pair_t *pairs,
                                                        uint32_t pair_count);

#define CYRINX_DIAG_PROFILE_RECORD_ABI_VERSION 1u
#define CYRINX_DIAG_PROFILE_RECORD_V1_SIZE 152u

typedef struct cyrinx_diag_profile_record {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t usage; /* CYRINX_DIAG_PROFILE_USAGE_* */
    uint32_t reserved0;
    cyrinx_profile_v2_t profile; /* prefix set to the v2 size and version */
} cyrinx_diag_profile_record_t;

#define CYRINX_DIAG_BATCH_RECORD_ABI_VERSION 1u
#define CYRINX_DIAG_BATCH_RECORD_V1_SIZE 272u

typedef struct cyrinx_diag_batch_record {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t operation; /* CYRINX_DIAG_BATCH_* */
    int32_t status;     /* what the call returned */
    cyrinx_batch_result_t result;
    uint64_t payload_bytes;     /* length of the payload hashed */
    uint8_t payload_sha256[32]; /* zero when payload_hashed is 0 */
    uint32_t payload_hashed;    /* 1 when a payload was given */
    uint32_t mask_bits;         /* validity entries recorded */
    uint32_t mask_truncated;    /* 1 when more entries were given than recorded */
    uint32_t mask_length;       /* bytes of block_mask used: (mask_bits + 7) / 8 */
    uint8_t block_mask[64];     /* bit i (byte i / 8, bit i % 8) set when block i was valid */
} cyrinx_diag_batch_record_t;

/* A session effect without its message bytes. */
typedef struct cyrinx_diag_session_effect {
    uint32_t kind; /* cyrinx_session_effect_kind_t */
    uint32_t flags;
    uint64_t epoch;
    uint64_t token;
    uint64_t deadline;
    uint32_t length;            /* TX_CONTROL: bytes of the control message */
    uint32_t control_class;     /* TX_CONTROL: control bearer message class */
    uint8_t control_sha256[32]; /* SHA-256 of those bytes; zero when length is 0 */
} cyrinx_diag_session_effect_t;

#define CYRINX_DIAG_SESSION_STEP_RECORD_ABI_VERSION 1u
#define CYRINX_DIAG_SESSION_STEP_RECORD_V1_SIZE 1312u

typedef struct cyrinx_diag_session_step_record {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t input_kind; /* cyrinx_session_input_kind_t */
    int32_t input_status;
    uint64_t input_now;
    uint64_t input_epoch;
    uint64_t input_token;
    uint64_t input_handle;
    uint64_t input_value;
    uint32_t input_arg0;
    uint32_t input_arg1;
    uint64_t input_data_bytes;     /* the input's data_len */
    uint8_t input_data_sha256[32]; /* SHA-256 of the input's data; zero when not hashed */
    uint32_t input_data_hashed;    /* 1 when the input carried a data pointer */
    int32_t status;
    uint32_t reason;
    uint32_t disposition;
    uint32_t effect_count;
    uint32_t commit_count;
    uint64_t first_generation;
    uint64_t last_generation;
    uint64_t result_handle;
    uint64_t result_value;
    cyrinx_diag_session_effect_t effects[CYRINX_SESSION_MAX_EFFECTS]; /* effect_count valid */
} cyrinx_diag_session_step_record_t;

#define CYRINX_DIAG_SESSION_COMMIT_RECORD_ABI_VERSION 1u
#define CYRINX_DIAG_SESSION_COMMIT_RECORD_V1_SIZE 552u

typedef struct cyrinx_diag_session_commit_record {
    uint32_t struct_size;
    uint32_t abi_version;
    uint64_t epoch;
    uint64_t generation;
    uint64_t tick;             /* the input's `now` when the commit was made */
    uint32_t change_count;     /* changes in the commit */
    uint32_t changes_recorded; /* min(change_count, CYRINX_DIAG_MAX_SESSION_CHANGES) */
    cyrinx_session_change_t changes[CYRINX_DIAG_MAX_SESSION_CHANGES];
} cyrinx_diag_session_commit_record_t;

#define CYRINX_DIAG_CONTROL_RECORD_ABI_VERSION 1u
#define CYRINX_DIAG_CONTROL_RECORD_V1_SIZE 80u

typedef struct cyrinx_diag_control_record {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t direction; /* CYRINX_DIAG_DIRECTION_* */
    uint32_t geometry_id;
    uint32_t message_class;
    uint32_t wire_version;
    int32_t status;
    uint32_t payload_hashed;
    uint64_t payload_bytes;
    uint64_t frame_samples;
    uint8_t payload_sha256[32];
} cyrinx_diag_control_record_t;

typedef struct cyrinx_diag_route_entry {
    uint32_t key_length;
    uint32_t value_length;
    char key[CYRINX_DIAG_ROUTE_MAX_KEY_BYTES + 1];     /* NUL-terminated */
    char value[CYRINX_DIAG_ROUTE_MAX_VALUE_BYTES + 1]; /* NUL-terminated */
} cyrinx_diag_route_entry_t;

#define CYRINX_DIAG_ROUTE_RECORD_ABI_VERSION 1u
#define CYRINX_DIAG_ROUTE_RECORD_V1_SIZE 1680u

typedef struct cyrinx_diag_route_record {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t pair_count;
    uint32_t reserved0;
    cyrinx_diag_route_entry_t pairs[CYRINX_DIAG_ROUTE_MAX_PAIRS];
} cyrinx_diag_route_record_t;

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_DIAG_KINDS_H */
