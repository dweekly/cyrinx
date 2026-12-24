/* Internal record codec of the diagnostic records. Not installed. Each record kind is described by a table of
 * fields. The same table drives encoding (struct -> little-endian payload), decoding (payload -> struct) and
 * the field names other writers use, so the three cannot disagree.
 */
#ifndef CYRINX_DIAG_INTERNAL_H
#define CYRINX_DIAG_INTERNAL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "cyrinx/cyrinx_diag.h"
#include "cyrinx/cyrinx_diag_bundle.h"
#include "cyrinx/cyrinx_diag_kinds.h"

typedef enum {
    DIAG_F_U32 = 1,
    DIAG_F_I32 = 2,
    DIAG_F_U64 = 3,
    DIAG_F_F64 = 4,
    DIAG_F_BYTES = 5, /* fixed `capacity` bytes */
    DIAG_F_TEXT = 6,  /* u16 length + bytes; struct: u32 length at length_offset, chars + NUL at offset */
    DIAG_F_BLOB = 7,  /* u16 length + bytes; struct: u32 length at length_offset, bytes at offset */
    DIAG_F_GROUP = 8  /* entries counted by the u32 at length_offset (decoded earlier) */
} diag_field_type;

/* Text character classes. */
enum { DIAG_TEXT_UTF8 = 0, DIAG_TEXT_KEY = 1 };

typedef struct diag_field {
    const char *name;
    uint8_t type;
    uint8_t text_class;
    uint32_t offset;
    uint32_t length_offset;
    uint32_t capacity; /* BYTES: size; TEXT and BLOB: max bytes; GROUP: max entries */
    uint32_t stride;   /* GROUP: entry size */
    const struct diag_field *fields;
    uint32_t field_count;
} diag_field;

typedef struct diag_kind {
    uint32_t kind;
    uint32_t schema_version;
    const char *name;
    const diag_field *fields;
    uint32_t field_count;
    uint32_t struct_size; /* the decoded structure's V1 size */
    uint32_t struct_abi;  /* and its abi_version */
    /* Called after a successful decode: set embedded prefixes and check
     * invariants the table cannot express. Returns false to reject. */
    bool (*finish)(void *decoded);
} diag_kind;

#define DIAG_FIELD(name, type, s, m) {name, type, 0, (uint32_t)offsetof(s, m), 0, 0, 0, NULL, 0}
#define DIAG_U32(s, m) DIAG_FIELD(#m, DIAG_F_U32, s, m)
#define DIAG_I32(s, m) DIAG_FIELD(#m, DIAG_F_I32, s, m)
#define DIAG_U64(s, m) DIAG_FIELD(#m, DIAG_F_U64, s, m)
#define DIAG_F64(s, m) DIAG_FIELD(#m, DIAG_F_F64, s, m)
#define DIAG_NAMED_U32(name, s, m) DIAG_FIELD(name, DIAG_F_U32, s, m)
#define DIAG_NAMED_U64(name, s, m) DIAG_FIELD(name, DIAG_F_U64, s, m)
#define DIAG_BYTES(s, m, n) {#m, DIAG_F_BYTES, 0, (uint32_t)offsetof(s, m), 0, n, 0, NULL, 0}
#define DIAG_TEXT(s, m, len, cap, cls)                                                                       \
    {#m, DIAG_F_TEXT, cls, (uint32_t)offsetof(s, m), (uint32_t)offsetof(s, len), cap, 0, NULL, 0}
#define DIAG_BLOB(s, m, len, cap)                                                                            \
    {#m, DIAG_F_BLOB, 0, (uint32_t)offsetof(s, m), (uint32_t)offsetof(s, len), cap, 0, NULL, 0}
#define DIAG_GROUP(s, m, count, cap, entry, sub)                                                             \
    {#m,                                                                                                     \
     DIAG_F_GROUP,                                                                                           \
     0,                                                                                                      \
     (uint32_t)offsetof(s, m),                                                                               \
     (uint32_t)offsetof(s, count),                                                                           \
     cap,                                                                                                    \
     (uint32_t)sizeof(entry),                                                                                \
     sub,                                                                                                    \
     (uint32_t)(sizeof(sub) / sizeof(sub[0]))}
#define DIAG_COUNT(table) ((uint32_t)(sizeof(table) / sizeof(table[0])))

/* Every decoded structure, so a record can be decoded into scratch first and
 * a failed decode writes nothing to the caller. */
typedef union {
    cyrinx_diag_versions_t versions;
    cyrinx_diag_profile_record_t profile;
    cyrinx_diag_batch_record_t batch;
    cyrinx_stream_tx_event_t tx_event;
    cyrinx_stream_tx_snapshot_t tx_snapshot;
    cyrinx_diag_session_step_record_t step;
    cyrinx_diag_session_commit_record_t commit;
    cyrinx_diag_control_record_t control;
    cyrinx_diag_route_record_t route;
    cyrinx_diag_gap_record_t gap;
    cyrinx_diag_note_record_t note;
} diag_any_record;

/* The kinds of cyrinx_diag_kinds.h (cyrinx_diag_kinds.c). */
extern const diag_kind cyrinx_diag_internal_subsystem_kinds[];
extern const size_t cyrinx_diag_internal_subsystem_kind_count;

/* Whether every change of a decoded commit is already as the recorder's
 * identity redaction leaves it (cyrinx_diag_kinds.h). */
bool cyrinx_diag_internal_commit_redacted(const cyrinx_diag_session_commit_record_t *commit);

/* The bundle manifest's field table (cyrinx_diag_bundle.c). */
extern const diag_kind cyrinx_diag_internal_manifest;

/* A bundle's contents and where its sections lie, offsets from its start. */
typedef struct {
    cyrinx_diag_bundle_manifest_t manifest;
    uint64_t records_offset[CYRINX_DIAG_BUNDLE_MAX_SOURCES]; /* first record */
    uint64_t records_length[CYRINX_DIAG_BUNDLE_MAX_SOURCES];
    cyrinx_diag_raw_info_t raw[CYRINX_DIAG_BUNDLE_MAX_RAW_SECTIONS]; /* sha256 not computed */
    cyrinx_diag_bundle_info_t info;
} diag_parsed_bundle;

/* Validate a bundle's structure and, when verify_hashes is set, every hash,
 * and fill `out` (cyrinx_diag_bundle.c). Returns OK, INVALID_ARGUMENT for NULL
 * data, UNSUPPORTED or ERR_DECODE. */
cyrinx_abi_status_t cyrinx_diag_internal_bundle_parse(const uint8_t *data, size_t length, bool verify_hashes,
                                                      diag_parsed_bundle *out);

/* The recorder's producer-private staging structure, where a producer call
 * builds the record it is about to encode. */
diag_any_record *cyrinx_diag_internal_staging(cyrinx_diag_recorder_t *recorder);

/* Encode `source` as a record of `kind_number` and store it in the ring
 * (producer only). Returns OK, CYRINX_DIAG_STATUS_DROPPED, or
 * INVALID_ARGUMENT when the structure does not encode. */
cyrinx_abi_status_t cyrinx_diag_internal_emit(cyrinx_diag_recorder_t *recorder, uint32_t kind_number,
                                              uint32_t time_domain, uint64_t time, const void *source);

/* Whether a time domain and time are acceptable to a producer call. */
bool cyrinx_diag_internal_time_ok(uint32_t time_domain, uint64_t time);

/* The kind this library knows, or NULL. */
const diag_kind *cyrinx_diag_internal_kind(uint32_t kind);

/* Encode `src` (a decoded structure) as a payload. Returns the payload length,
 * or 0 with *ok false when a count or length exceeds its bound or does not fit
 * in cap. */
size_t cyrinx_diag_internal_encode(const diag_kind *kind, const void *src, uint8_t *out, size_t cap,
                                   bool *ok);

/* Decode a payload into `dst` (struct_size bytes, zeroed first; the prefix
 * is left as the caller set it). Returns false when the payload is too short
 * or any field is invalid; `dst` may then be partly written. */
bool cyrinx_diag_internal_decode(const diag_kind *kind, const uint8_t *payload, size_t length, void *dst);

/* Whether bytes[0, length) is UTF-8 with no control characters (C0, DEL). */
bool cyrinx_diag_internal_text_ok(const uint8_t *bytes, size_t length, int text_class);

static inline void cyrinx_diag_put_u16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
}
static inline void cyrinx_diag_put_u32(uint8_t *p, uint32_t v) {
    for (int i = 0; i < 4; ++i) {
        p[i] = (uint8_t)(v >> (8 * i));
    }
}
static inline void cyrinx_diag_put_u64(uint8_t *p, uint64_t v) {
    for (int i = 0; i < 8; ++i) {
        p[i] = (uint8_t)(v >> (8 * i));
    }
}
static inline uint16_t cyrinx_diag_get_u16(const uint8_t *p) {
    return (uint16_t)(p[0] | (p[1] << 8));
}
static inline uint32_t cyrinx_diag_get_u32(const uint8_t *p) {
    uint32_t v = 0;
    for (int i = 3; i >= 0; --i) {
        v = (v << 8) | p[i];
    }
    return v;
}
static inline uint64_t cyrinx_diag_get_u64(const uint8_t *p) {
    uint64_t v = 0;
    for (int i = 7; i >= 0; --i) {
        v = (v << 8) | p[i];
    }
    return v;
}

#endif /* CYRINX_DIAG_INTERNAL_H */
