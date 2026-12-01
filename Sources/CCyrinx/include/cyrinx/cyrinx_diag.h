/* Cyrinx 3.0 structured diagnostics (C3-26, C core part). Experimental.
 *
 * A recorder keeps a bounded ring of self-describing diagnostic records: the
 * versions in use, the profile in use, batch decode and encode results,
 * transmitter events and snapshots, session steps and commits, control
 * message summaries, route facts supplied by a platform adapter, gaps and
 * overflows, and short notes. docs/DIAGNOSTICS.md describes every kind, the
 * support bundle built from drained records and what is never recorded.
 *
 * Record format (version CYRINX_DIAG_RECORD_FORMAT_VERSION). Every record is
 * a 32-byte little-endian header followed by its payload:
 *   offset  0  u16 kind            CYRINX_DIAG_KIND_*
 *   offset  2  u16 schema_version  of this kind's payload, from 1
 *   offset  4  u32 payload_bytes   at most CYRINX_DIAG_MAX_READ_PAYLOAD_BYTES
 *   offset  8  u64 sequence        per recorder, from 1, one per record attempt
 *   offset 16  u64 time            on the clock named by time_domain
 *   offset 24  u32 source_id       the recorder's configured source
 *   offset 28  u16 time_domain     CYRINX_DIAG_TIME_*
 *   offset 30  u16 flags           zero; readers ignore bits they do not know
 * Payload fields are little-endian, in the order documented per kind in
 * docs/DIAGNOSTICS.md; doubles are their IEEE-754 bit patterns, strings and
 * byte strings a u16 length then the bytes, repeated groups the entries
 * counted by an earlier field.
 *
 * Compatibility rules, which let an older reader skip what it does not know:
 *   - a kind's schema version grows only by appending payload fields, so a
 *     reader decodes the fields it knows and ignores any bytes after them;
 *   - a change that is not an append takes a new kind number;
 *   - a reader skips a kind it does not know, using payload_bytes.
 * Records are never split, so a reader can always find the next one.
 *
 * Nothing recorded holds payload bytes: a batch or control record carries a
 * payload's length and SHA-256 only. The SHA-256 of a short or guessable
 * payload can be confirmed by anyone who guesses it (docs/DIAGNOSTICS.md).
 *
 * Threads. One producer and one consumer per recorder:
 *   - producer (real-time safe): the cyrinx_diag_record_* functions. They do
 *     not allocate, lock, wait, log or call back into the application; their
 *     work is bounded by the record's size and, for the batch and control
 *     records, a SHA-256 of the payload given. At most one thread may be
 *     inside a producer call at a time; give each producing thread its own
 *     recorder.
 *   - consumer: cyrinx_diag_recorder_drain and cyrinx_diag_recorder_snapshot.
 *     At most one thread at a time; may run concurrently with the producer.
 *   - exclusive: create, reset and destroy, with no other call in progress.
 * The decoding functions (cyrinx_diag_next_record, cyrinx_diag_decode) touch
 * only the bytes they are given and are callable from any thread.
 *
 * Overflow policy: drop the newest. A record that does not fit in the ring's
 * free space is not stored; its sequence number is still consumed, so the
 * gap in sequence numbers shows where it was, and the recorder counts it
 * exactly (records_dropped, bytes_dropped, first and last dropped sequence).
 * The producer never overwrites a record the consumer has not drained.
 *
 * Receiver records. cyrinx_stream_rx.h (C3-09) is not yet on main. Kind
 * numbers CYRINX_DIAG_KIND_RESERVED_RX_EVENT and _RX_SNAPSHOT are reserved
 * for its event and snapshot; when it lands they are added as new kinds with
 * their own record functions, decoding into cyrinx_stream_rx_event_t and
 * cyrinx_stream_rx_snapshot_t as the transmitter kinds decode into its
 * structures. A reader built before then skips them like any unknown kind.
 */
#ifndef CYRINX_DIAG_H
#define CYRINX_DIAG_H

#include "cyrinx_base.h"
#include "cyrinx_batch.h"
#include "cyrinx_profiles.h"
#include "cyrinx_session.h"
#include "cyrinx_stream_tx.h"

#ifdef __cplusplus
extern "C" {
#endif

/* ---------------- Record format ---------------- */
#define CYRINX_DIAG_RECORD_FORMAT_VERSION 1u
#define CYRINX_DIAG_RECORD_HEADER_BYTES 32u
/* The largest record, header included, this library writes. */
#define CYRINX_DIAG_MAX_RECORD_BYTES 2048u
/* The largest payload any reader accepts, for every version of the format. */
#define CYRINX_DIAG_MAX_READ_PAYLOAD_BYTES 65535u

/* Record kinds. Numbers are stable and never reused. */
#define CYRINX_DIAG_KIND_VERSIONS 1u       /* cyrinx_diag_versions_t */
#define CYRINX_DIAG_KIND_PROFILE 2u        /* cyrinx_diag_profile_record_t */
#define CYRINX_DIAG_KIND_BATCH 3u          /* cyrinx_diag_batch_record_t */
#define CYRINX_DIAG_KIND_TX_EVENT 4u       /* cyrinx_stream_tx_event_t */
#define CYRINX_DIAG_KIND_TX_SNAPSHOT 5u    /* cyrinx_stream_tx_snapshot_t */
#define CYRINX_DIAG_KIND_SESSION_STEP 6u   /* cyrinx_diag_session_step_record_t */
#define CYRINX_DIAG_KIND_SESSION_COMMIT 7u /* cyrinx_diag_session_commit_record_t */
#define CYRINX_DIAG_KIND_CONTROL 8u        /* cyrinx_diag_control_record_t */
#define CYRINX_DIAG_KIND_ROUTE 9u          /* cyrinx_diag_route_record_t */
#define CYRINX_DIAG_KIND_GAP 10u           /* cyrinx_diag_gap_record_t */
#define CYRINX_DIAG_KIND_NOTE 11u          /* cyrinx_diag_note_record_t */
#define CYRINX_DIAG_KIND_RESERVED_RX_EVENT 12u
#define CYRINX_DIAG_KIND_RESERVED_RX_SNAPSHOT 13u

/* Time domains: which clock a record's time is on. */
#define CYRINX_DIAG_TIME_NONE 0u         /* no time; the field is zero */
#define CYRINX_DIAG_TIME_SAMPLE_CLOCK 1u /* sample index on the recording source's audio stream */
#define CYRINX_DIAG_TIME_SESSION_TICK 2u /* the session engine's injected `now` */

/* Status of a record call that found the ring full. It is CYRINX_STATUS_ERR_BUSY. */
#define CYRINX_DIAG_STATUS_DROPPED CYRINX_STATUS_ERR_BUSY

/* ---------------- Recorder ---------------- */
#define CYRINX_DIAG_MIN_RING_BYTES 4096u
#define CYRINX_DIAG_MAX_RING_BYTES 67108864u /* 64 MiB */
/* create obtains one block of at most CYRINX_DIAG_RECORDER_FIXED_BYTES + ring_bytes. */
#define CYRINX_DIAG_RECORDER_FIXED_BYTES 8192u

#define CYRINX_DIAG_RECORDER_CONFIG_ABI_VERSION 1u
#define CYRINX_DIAG_RECORDER_CONFIG_V1_SIZE 24u

typedef struct cyrinx_diag_recorder_config {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t source_id;  /* stamped in every record; the caller's numbering */
    uint32_t ring_bytes; /* CYRINX_DIAG_MIN_RING_BYTES..CYRINX_DIAG_MAX_RING_BYTES */
    uint32_t reserved0;  /* must be zero */
    uint32_t reserved1;  /* must be zero */
} cyrinx_diag_recorder_config_t;

/* Optional allocator. `allocate` must return memory aligned to at least 8
 * bytes, or NULL; `deallocate` receives the same size. Called only from
 * create (and its failure path) and destroy. NULL selects malloc and free. */
typedef struct cyrinx_diag_allocator {
    void *(*allocate)(void *user, size_t bytes);
    void (*deallocate)(void *user, void *pointer, size_t bytes);
    void *user;
} cyrinx_diag_allocator_t;

#define CYRINX_DIAG_RECORDER_SNAPSHOT_ABI_VERSION 1u
#define CYRINX_DIAG_RECORDER_SNAPSHOT_V1_SIZE 104u

/* Each counter is exact. While a producer call runs concurrently the counters
 * are not one atomic view: each is the latest the producer has published. */
typedef struct cyrinx_diag_recorder_snapshot {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t source_id;
    uint32_t ring_bytes;
    uint64_t next_sequence;          /* sequence the next record attempt receives */
    uint64_t records_written;        /* stored in the ring */
    uint64_t records_dropped;        /* refused for lack of space */
    uint64_t bytes_dropped;          /* their encoded size */
    uint64_t records_drained;        /* copied out by drain */
    uint64_t records_discarded;      /* buffered records thrown away by reset */
    uint64_t first_dropped_sequence; /* 0 when none dropped */
    uint64_t last_dropped_sequence;  /* 0 when none dropped */
    uint64_t ring_used_bytes;        /* buffered, not yet drained */
    uint64_t ring_high_water_bytes;
    uint64_t context_bytes; /* obtained from the allocator at create */
} cyrinx_diag_recorder_snapshot_t;

typedef struct cyrinx_diag_recorder cyrinx_diag_recorder_t;

/* Create a recorder. Validates the configuration (prefix, ring size, reserved
 * fields zero) and obtains all memory. INVALID_ARGUMENT for a bad
 * configuration, INTERNAL when allocation fails; *out_recorder is written
 * only on success. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_recorder_create(const cyrinx_diag_recorder_config_t *config,
                                                           const cyrinx_diag_allocator_t *allocator,
                                                           cyrinx_diag_recorder_t **out_recorder);

/* Release a recorder. NULL is a no-op. Exclusive. */
CYRINX_API void cyrinx_diag_recorder_destroy(cyrinx_diag_recorder_t *recorder);

/* Discard every buffered record, counting them in records_discarded. Sequence
 * numbering continues: a sequence number is never reused by one recorder.
 * The other counters are kept. Exclusive. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_recorder_reset(cyrinx_diag_recorder_t *recorder);

/* Consumer. Write the counters (struct_size and abi_version preset). */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_recorder_snapshot(const cyrinx_diag_recorder_t *recorder,
                                                             cyrinx_diag_recorder_snapshot_t *out_snapshot);

/* Consumer. Move the oldest buffered records, whole and in order, into out
 * until the next would not fit or none is left. out_capacity must be at
 * least CYRINX_DIAG_MAX_RECORD_BYTES, so every call that finds a record
 * makes progress. Writes the bytes and records moved (zero when none were
 * buffered). INVALID_ARGUMENT for a NULL argument or a smaller capacity,
 * with nothing written. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_recorder_drain(cyrinx_diag_recorder_t *recorder, uint8_t *out,
                                                          size_t out_capacity, size_t *out_bytes,
                                                          uint32_t *out_records);

/* ---------------- Producer calls ----------------
 * Every call stamps the recorder's source, the next sequence number and the
 * given time. time_domain is a CYRINX_DIAG_TIME_* value; with
 * CYRINX_DIAG_TIME_NONE, time must be 0. Returns OK when stored,
 * CYRINX_DIAG_STATUS_DROPPED when the ring was full (counted, sequence
 * consumed), and INVALID_ARGUMENT for a NULL recorder or a bad argument, in
 * which case nothing is recorded and no sequence number is consumed. */

/* The version axes this library implements (no further input). */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_record_versions(cyrinx_diag_recorder_t *recorder,
                                                           uint32_t time_domain, uint64_t time);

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

/* One session step: the input given and the result returned. The input's
 * output pointer is not recorded. effect_count above
 * CYRINX_SESSION_MAX_EFFECTS is rejected. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_record_session_step(cyrinx_diag_recorder_t *recorder,
                                                               uint32_t time_domain, uint64_t time,
                                                               const cyrinx_session_input_t *input,
                                                               const cyrinx_session_step_result_t *result);

/* Changes kept per session commit record; the commit's full change_count is
 * recorded beside them. */
#define CYRINX_DIAG_MAX_SESSION_CHANGES 16u

/* One session commit (event envelope). change_count above
 * CYRINX_SESSION_MAX_CHANGES is rejected. */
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

/* Gap causes, a bit set. */
#define CYRINX_DIAG_GAP_CAPTURE_OVERFLOW 1u /* input samples lost to a full queue */
#define CYRINX_DIAG_GAP_DECLARED 2u         /* the adapter declared samples missing */
#define CYRINX_DIAG_GAP_RENDER_UNDERRUN 4u  /* output silence while data was due */
#define CYRINX_DIAG_GAP_ROUTE_CHANGE 8u     /* the audio route changed */
#define CYRINX_DIAG_GAP_INTERRUPTION 16u    /* the platform interrupted audio */
#define CYRINX_DIAG_GAP_EVENT_LOSS 32u      /* events or commits were not observed */
#define CYRINX_DIAG_GAP_ALL_CAUSES 63u

/* A gap, overflow or discontinuity: its causes (nonzero, within
 * CYRINX_DIAG_GAP_ALL_CAUSES), first affected position and length, on the
 * record's clock. A length of 0 marks a break in continuity with nothing
 * missing. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_record_gap(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                                      uint64_t time, uint32_t causes, uint64_t start,
                                                      uint64_t length);

#define CYRINX_DIAG_NOTE_MAX_BYTES 255u

/* A note: an application-chosen code and 0..CYRINX_DIAG_NOTE_MAX_BYTES bytes
 * of UTF-8 with no control characters (text may be NULL only with 0). Notes
 * are written by the application or library, never copied from a peer. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_record_note(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                                       uint64_t time, uint32_t code, const char *text,
                                                       size_t text_len);

/* ---------------- Reading records ---------------- */

/* The schema version of `kind` this library writes and decodes, or 0 for a
 * kind it does not know. */
CYRINX_API uint32_t cyrinx_diag_kind_schema_version(uint32_t kind);

/* A stable lowercase name for `kind` ("batch", "tx_event", ...), or NULL. */
CYRINX_API const char *cyrinx_diag_kind_name(uint32_t kind);

#define CYRINX_DIAG_RECORD_VIEW_ABI_VERSION 1u
#define CYRINX_DIAG_RECORD_VIEW_V1_SIZE 64u

/* One record's header, located in the caller's buffer. */
typedef struct cyrinx_diag_record_view {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t kind;
    uint32_t schema_version;
    uint64_t sequence;
    uint64_t time;
    uint32_t time_domain;
    uint32_t source_id;
    uint32_t flags;
    uint32_t payload_bytes;
    uint64_t payload_offset; /* offset of the payload in the buffer given */
    uint64_t record_bytes;   /* header plus payload */
} cyrinx_diag_record_view_t;

/* Read the record at *offset in data[0, length) and advance *offset past it.
 * Returns OK with the view written, NOT_FOUND when *offset == length (the end;
 * nothing written), and CYRINX_STATUS_ERR_DECODE, writing nothing and leaving
 * *offset, when the bytes at *offset are not a whole record: a truncated
 * header, a payload running past `length` or over
 * CYRINX_DIAG_MAX_READ_PAYLOAD_BYTES, or kind or schema version 0. The
 * record's kind is not checked: unknown kinds are returned for the caller to
 * skip. INVALID_ARGUMENT for a NULL offset or view, NULL data with a nonzero
 * length, a bad view prefix or *offset beyond length. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_next_record(const uint8_t *data, size_t length, size_t *offset,
                                                       cyrinx_diag_record_view_t *out_view);

/* Decode the payload of a record of a known kind into its structure (named
 * beside each CYRINX_DIAG_KIND_*, struct_size and abi_version preset; caller
 * bytes past that structure's V1 size are untouched). expected_kind must equal
 * the view's kind. The view is checked against `data` again, so a view that
 * does not describe a record inside it is rejected. Decodes the fields of the
 * schema version this library knows and ignores bytes after them.
 * Returns OK; UNSUPPORTED for a kind this library does not know (skip it);
 * CYRINX_STATUS_ERR_DECODE when the payload is shorter than its fields, a
 * count or length exceeds its bound, or a string is not valid; and
 * INVALID_ARGUMENT for NULL arguments, a kind mismatch or a bad prefix. On
 * any failure nothing is written. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_decode(const uint8_t *data, size_t length,
                                                  const cyrinx_diag_record_view_t *view,
                                                  uint32_t expected_kind, void *out_record);

/* ---------------- Decoded record structures ---------------- */

#define CYRINX_DIAG_VERSIONS_ABI_VERSION 1u
#define CYRINX_DIAG_VERSIONS_V1_SIZE 112u
#define CYRINX_DIAG_LIBRARY_VERSION_MAX_BYTES 31u

/* The independent version axes (ADR 0001) in this library. */
typedef struct cyrinx_diag_versions {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t record_format_version;        /* CYRINX_DIAG_RECORD_FORMAT_VERSION */
    uint32_t profile_abi_version;          /* CYRINX_PROFILE_V2_ABI_VERSION */
    uint32_t batch_result_abi_version;     /* CYRINX_BATCH_RESULT_ABI_VERSION */
    uint32_t stream_tx_abi_version;        /* CYRINX_STREAM_TX_EVENT_ABI_VERSION */
    uint32_t session_abi_version;          /* CYRINX_SESSION_ABI_VERSION */
    uint32_t control_wire_version;         /* CYRINX_CONTROL_WIRE_VERSION */
    uint32_t control_geometry_abi_version; /* CYRINX_CONTROL_GEOMETRY_ABI_VERSION */
    uint32_t bulk_policy_version;          /* CYRINX_BULK_AUTO_V1_POLICY_VERSION */
    uint32_t registered_profiles;          /* cyrinx_profile_v2_get_count_all() */
    uint32_t library_version_length;
    char library_version[32]; /* semantic version, NUL-terminated */
    /* SHA-256 over the identity digests of every registered profile, in
     * whole-registry order: one value that changes when any profile does. */
    uint8_t registry_sha256[32];
} cyrinx_diag_versions_t;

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

#define CYRINX_DIAG_SESSION_STEP_RECORD_ABI_VERSION 1u
#define CYRINX_DIAG_SESSION_STEP_RECORD_V1_SIZE 632u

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
    int32_t status;
    uint32_t reason;
    uint32_t disposition;
    uint32_t effect_count;
    uint64_t first_generation;
    uint64_t last_generation;
    uint64_t result_handle;
    uint64_t result_value;
    uint32_t commit_count;
    uint32_t reserved0;
    cyrinx_session_effect_t effects[CYRINX_SESSION_MAX_EFFECTS]; /* effect_count valid */
} cyrinx_diag_session_step_record_t;

#define CYRINX_DIAG_SESSION_COMMIT_RECORD_ABI_VERSION 1u
#define CYRINX_DIAG_SESSION_COMMIT_RECORD_V1_SIZE 544u

typedef struct cyrinx_diag_session_commit_record {
    uint32_t struct_size;
    uint32_t abi_version;
    uint64_t epoch;
    uint64_t generation;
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

#define CYRINX_DIAG_GAP_RECORD_ABI_VERSION 1u
#define CYRINX_DIAG_GAP_RECORD_V1_SIZE 32u

typedef struct cyrinx_diag_gap_record {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t causes; /* CYRINX_DIAG_GAP_* bits */
    uint32_t reserved0;
    uint64_t start;
    uint64_t length;
} cyrinx_diag_gap_record_t;

#define CYRINX_DIAG_NOTE_RECORD_ABI_VERSION 1u
#define CYRINX_DIAG_NOTE_RECORD_V1_SIZE 272u

typedef struct cyrinx_diag_note_record {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t code;
    uint32_t text_length;
    char text[CYRINX_DIAG_NOTE_MAX_BYTES + 1]; /* NUL-terminated */
} cyrinx_diag_note_record_t;

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_DIAG_H */
