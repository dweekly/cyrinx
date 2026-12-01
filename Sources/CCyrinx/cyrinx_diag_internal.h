/* Internal record codec shared by the diagnostic recorder, bundle and export
 * code. Not installed.
 *
 * Each record kind is described by a table of fields. The same table drives
 * encoding (struct -> little-endian payload), decoding (payload -> struct)
 * and the field names other writers use, so the three cannot disagree.
 */
#ifndef CYRINX_DIAG_INTERNAL_H
#define CYRINX_DIAG_INTERNAL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "cyrinx/cyrinx_diag.h"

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
