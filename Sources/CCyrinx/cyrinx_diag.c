/* Cyrinx 3.0 structured diagnostics: record codec and recorder (C3-26).
 * See cyrinx/cyrinx_diag.h.
 *
 * Ring design: one byte ring shared by one producer (the record calls) and one
 * consumer (drain, snapshot). `tail` counts bytes ever written and is stored
 * only by the producer; `head` counts bytes ever drained and is stored only by
 * the consumer (and by reset, which is exclusive). The producer publishes a
 * whole record with one release store of `tail`; the consumer frees space with
 * one release store of `head`. A record is never split across publication, so
 * the consumer only ever sees whole records. The producer never writes past
 * `head + ring_bytes`, which is the drop-newest overflow policy.
 */
#include "cyrinx/cyrinx_diag.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include "cyrinx/cyrinx_batch.h"
#include "cyrinx/cyrinx_bulk.h"
#include "cyrinx/cyrinx_control.h"
#include "cyrinx/cyrinx_profiles.h"
#include "cyrinx/cyrinx_session.h"
#include "cyrinx/cyrinx_stream_tx.h"
#include "cyrinx_diag_internal.h"
#include "cyrinx_version_internal.h"

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "64-bit atomics must be lock-free");

_Static_assert(sizeof(cyrinx_diag_recorder_config_t) == CYRINX_DIAG_RECORDER_CONFIG_V1_SIZE, "config size");
_Static_assert(sizeof(cyrinx_diag_recorder_snapshot_t) == CYRINX_DIAG_RECORDER_SNAPSHOT_V1_SIZE, "snapshot");
_Static_assert(offsetof(cyrinx_diag_recorder_snapshot_t, next_sequence) == 16, "snapshot layout");
_Static_assert(offsetof(cyrinx_diag_recorder_snapshot_t, context_bytes) == 96, "snapshot layout");
_Static_assert(sizeof(cyrinx_diag_record_view_t) == CYRINX_DIAG_RECORD_VIEW_V1_SIZE, "view size");
_Static_assert(offsetof(cyrinx_diag_record_view_t, payload_offset) == 48, "view layout");
_Static_assert(sizeof(cyrinx_diag_versions_t) == CYRINX_DIAG_VERSIONS_V1_SIZE, "versions size");
_Static_assert(offsetof(cyrinx_diag_versions_t, library_version) == 48, "versions layout");
_Static_assert(sizeof(cyrinx_diag_gap_record_t) == CYRINX_DIAG_GAP_RECORD_V1_SIZE, "gap size");
_Static_assert(offsetof(cyrinx_diag_gap_record_t, start) == 16, "gap layout");
_Static_assert(sizeof(cyrinx_diag_note_record_t) == CYRINX_DIAG_NOTE_RECORD_V1_SIZE, "note size");
_Static_assert(CYRINX_DIAG_MIN_RING_BYTES >= CYRINX_DIAG_MAX_RECORD_BYTES, "a ring holds the largest record");

/* ---------------- Field tables ---------------- */

#define VS cyrinx_diag_versions_t
static const diag_field kVersionsFields[] = {
    DIAG_U32(VS, record_format_version),
    DIAG_U32(VS, profile_abi_version),
    DIAG_U32(VS, batch_result_abi_version),
    DIAG_U32(VS, stream_tx_abi_version),
    DIAG_U32(VS, session_abi_version),
    DIAG_U32(VS, control_wire_version),
    DIAG_U32(VS, control_geometry_abi_version),
    DIAG_U32(VS, bulk_policy_version),
    DIAG_U32(VS, registered_profiles),
    DIAG_TEXT(VS, library_version, library_version_length, CYRINX_DIAG_LIBRARY_VERSION_MAX_BYTES,
              DIAG_TEXT_UTF8),
    DIAG_BYTES(VS, registry_sha256, 32),
};

#define GR cyrinx_diag_gap_record_t
static const diag_field kGapFields[] = {DIAG_U32(GR, causes), DIAG_U64(GR, start), DIAG_U64(GR, length)};

#define NR cyrinx_diag_note_record_t
static const diag_field kNoteFields[] = {
    DIAG_U32(NR, code),
    DIAG_TEXT(NR, text, text_length, CYRINX_DIAG_NOTE_MAX_BYTES, DIAG_TEXT_UTF8),
};

static bool finish_none(void *decoded) {
    (void)decoded;
    return true;
}

#define KIND(number, name, table, type, abi, finish)                                                         \
    {number, 1u, name, table, DIAG_COUNT(table), (uint32_t)sizeof(type), abi, finish}

static const diag_kind kKinds[] = {
    KIND(CYRINX_DIAG_KIND_VERSIONS, "versions", kVersionsFields, cyrinx_diag_versions_t,
         CYRINX_DIAG_VERSIONS_ABI_VERSION, finish_none),
    KIND(CYRINX_DIAG_KIND_GAP, "gap", kGapFields, cyrinx_diag_gap_record_t,
         CYRINX_DIAG_GAP_RECORD_ABI_VERSION, finish_none),
    KIND(CYRINX_DIAG_KIND_NOTE, "note", kNoteFields, cyrinx_diag_note_record_t,
         CYRINX_DIAG_NOTE_RECORD_ABI_VERSION, finish_none),
};

const diag_kind *cyrinx_diag_internal_kind(uint32_t kind) {
    for (size_t i = 0; i < sizeof(kKinds) / sizeof(kKinds[0]); ++i) {
        if (kKinds[i].kind == kind) {
            return &kKinds[i];
        }
    }
    for (size_t i = 0; i < cyrinx_diag_internal_subsystem_kind_count; ++i) {
        if (cyrinx_diag_internal_subsystem_kinds[i].kind == kind) {
            return &cyrinx_diag_internal_subsystem_kinds[i];
        }
    }
    return NULL;
}

uint32_t cyrinx_diag_kind_schema_version(uint32_t kind) {
    const diag_kind *entry = cyrinx_diag_internal_kind(kind);
    return entry != NULL ? entry->schema_version : 0u;
}

const char *cyrinx_diag_kind_name(uint32_t kind) {
    const diag_kind *entry = cyrinx_diag_internal_kind(kind);
    return entry != NULL ? entry->name : NULL;
}

/* ---------------- Text ---------------- */

bool cyrinx_diag_internal_text_ok(const uint8_t *bytes, size_t length, int text_class) {
    if (text_class == DIAG_TEXT_KEY) {
        for (size_t i = 0; i < length; ++i) {
            uint8_t c = bytes[i];
            bool ok = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '.' || c == '-';
            if (!ok) {
                return false;
            }
        }
        return true;
    }
    size_t i = 0;
    while (i < length) {
        uint8_t c = bytes[i];
        if (c < 0x80u) {
            if (c < 0x20u || c == 0x7Fu) {
                return false;
            }
            i += 1;
            continue;
        }
        size_t need;
        uint32_t code;
        uint32_t min;
        if (c >= 0xC2u && c <= 0xDFu) {
            need = 1;
            code = c & 0x1Fu;
            min = 0x80u;
        } else if (c >= 0xE0u && c <= 0xEFu) {
            need = 2;
            code = c & 0x0Fu;
            min = 0x800u;
        } else if (c >= 0xF0u && c <= 0xF4u) {
            need = 3;
            code = c & 0x07u;
            min = 0x10000u;
        } else {
            return false;
        }
        if (length - i <= need) {
            return false;
        }
        for (size_t k = 1; k <= need; ++k) {
            uint8_t next = bytes[i + k];
            if ((next & 0xC0u) != 0x80u) {
                return false;
            }
            code = (code << 6) | (next & 0x3Fu);
        }
        if (code < min || code > 0x10FFFFu || (code >= 0xD800u && code <= 0xDFFFu) ||
            (code >= 0x80u && code <= 0x9Fu)) {
            return false;
        }
        i += need + 1;
    }
    return true;
}

/* ---------------- Codec ---------------- */

typedef struct {
    uint8_t *out;
    size_t cap;
    size_t pos;
    bool ok;
} encoder;

static uint8_t *reserve(encoder *e, size_t n) {
    if (!e->ok || e->cap - e->pos < n) {
        e->ok = false;
        return NULL;
    }
    uint8_t *p = e->out + e->pos;
    e->pos += n;
    return p;
}

static void encode_fields(encoder *e, const diag_field *fields, uint32_t count, const uint8_t *src) {
    for (uint32_t f = 0; f < count && e->ok; ++f) {
        const diag_field *field = &fields[f];
        const uint8_t *value = src + field->offset;
        uint8_t *p;
        switch (field->type) {
        case DIAG_F_U32:
        case DIAG_F_I32: {
            uint32_t v;
            memcpy(&v, value, 4);
            if ((p = reserve(e, 4)) != NULL) {
                cyrinx_diag_put_u32(p, v);
            }
            break;
        }
        case DIAG_F_U64:
        case DIAG_F_F64: {
            uint64_t v;
            memcpy(&v, value, 8);
            if ((p = reserve(e, 8)) != NULL) {
                cyrinx_diag_put_u64(p, v);
            }
            break;
        }
        case DIAG_F_BYTES:
            if ((p = reserve(e, field->capacity)) != NULL) {
                memcpy(p, value, field->capacity);
            }
            break;
        case DIAG_F_TEXT:
        case DIAG_F_BLOB: {
            uint32_t length;
            memcpy(&length, src + field->length_offset, 4);
            if (length > field->capacity ||
                (field->type == DIAG_F_TEXT &&
                 !cyrinx_diag_internal_text_ok(value, length, field->text_class))) {
                e->ok = false;
                break;
            }
            if ((p = reserve(e, 2u + length)) != NULL) {
                cyrinx_diag_put_u16(p, (uint16_t)length);
                memcpy(p + 2, value, length);
            }
            break;
        }
        case DIAG_F_GROUP: {
            uint32_t entries;
            memcpy(&entries, src + field->length_offset, 4);
            if (entries > field->capacity) {
                e->ok = false;
                break;
            }
            for (uint32_t i = 0; i < entries && e->ok; ++i) {
                encode_fields(e, field->fields, field->field_count, value + (size_t)i * field->stride);
            }
            break;
        }
        default:
            e->ok = false;
            break;
        }
    }
}

size_t cyrinx_diag_internal_encode(const diag_kind *kind, const void *src, uint8_t *out, size_t cap,
                                   bool *ok) {
    encoder e = {out, cap, 0, true};
    encode_fields(&e, kind->fields, kind->field_count, src);
    *ok = e.ok;
    return e.ok ? e.pos : 0u;
}

typedef struct {
    const uint8_t *in;
    size_t length;
    size_t pos;
    bool ok;
} decoder;

static const uint8_t *take(decoder *d, size_t n) {
    if (!d->ok || d->length - d->pos < n) {
        d->ok = false;
        return NULL;
    }
    const uint8_t *p = d->in + d->pos;
    d->pos += n;
    return p;
}

static void decode_fields(decoder *d, const diag_field *fields, uint32_t count, uint8_t *dst) {
    for (uint32_t f = 0; f < count && d->ok; ++f) {
        const diag_field *field = &fields[f];
        uint8_t *value = dst + field->offset;
        const uint8_t *p;
        switch (field->type) {
        case DIAG_F_U32:
        case DIAG_F_I32:
            if ((p = take(d, 4)) != NULL) {
                uint32_t v = cyrinx_diag_get_u32(p);
                memcpy(value, &v, 4);
            }
            break;
        case DIAG_F_U64:
        case DIAG_F_F64:
            if ((p = take(d, 8)) != NULL) {
                uint64_t v = cyrinx_diag_get_u64(p);
                memcpy(value, &v, 8);
            }
            break;
        case DIAG_F_BYTES:
            if ((p = take(d, field->capacity)) != NULL) {
                memcpy(value, p, field->capacity);
            }
            break;
        case DIAG_F_TEXT:
        case DIAG_F_BLOB: {
            if ((p = take(d, 2)) == NULL) {
                break;
            }
            uint32_t length = cyrinx_diag_get_u16(p);
            if (length > field->capacity || (p = take(d, length)) == NULL ||
                (field->type == DIAG_F_TEXT && !cyrinx_diag_internal_text_ok(p, length, field->text_class))) {
                d->ok = false;
                break;
            }
            memcpy(value, p, length);
            if (field->type == DIAG_F_TEXT) {
                value[length] = 0;
            }
            memcpy(dst + field->length_offset, &length, 4);
            break;
        }
        case DIAG_F_GROUP: {
            uint32_t entries;
            memcpy(&entries, dst + field->length_offset, 4);
            if (entries > field->capacity) {
                d->ok = false;
                break;
            }
            for (uint32_t i = 0; i < entries && d->ok; ++i) {
                decode_fields(d, field->fields, field->field_count, value + (size_t)i * field->stride);
            }
            break;
        }
        default:
            d->ok = false;
            break;
        }
    }
}

bool cyrinx_diag_internal_decode(const diag_kind *kind, const uint8_t *payload, size_t length, void *dst) {
    uint8_t *bytes = dst;
    memset(bytes + CYRINX_ABI_HEADER_SIZE, 0, kind->struct_size - CYRINX_ABI_HEADER_SIZE);
    decoder d = {payload, length, 0, true};
    decode_fields(&d, kind->fields, kind->field_count, bytes);
    return d.ok && kind->finish(dst);
}

/* ---------------- Reading ---------------- */

cyrinx_abi_status_t cyrinx_diag_next_record(const uint8_t *data, size_t length, size_t *offset,
                                            cyrinx_diag_record_view_t *out_view) {
    if ((data == NULL && length != 0u) || offset == NULL ||
        !cyrinx_abi_accepts(out_view, CYRINX_DIAG_RECORD_VIEW_V1_SIZE, CYRINX_DIAG_RECORD_VIEW_ABI_VERSION) ||
        *offset > length) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    size_t at = *offset;
    if (at == length) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    if (length - at < CYRINX_DIAG_RECORD_HEADER_BYTES) {
        return CYRINX_STATUS_ERR_DECODE;
    }
    const uint8_t *h = data + at;
    uint32_t kind = cyrinx_diag_get_u16(h);
    uint32_t version = cyrinx_diag_get_u16(h + 2);
    uint32_t payload = cyrinx_diag_get_u32(h + 4);
    if (kind == 0u || version == 0u || payload > CYRINX_DIAG_MAX_READ_PAYLOAD_BYTES ||
        length - at - CYRINX_DIAG_RECORD_HEADER_BYTES < payload) {
        return CYRINX_STATUS_ERR_DECODE;
    }
    out_view->kind = kind;
    out_view->schema_version = version;
    out_view->payload_bytes = payload;
    out_view->sequence = cyrinx_diag_get_u64(h + 8);
    out_view->time = cyrinx_diag_get_u64(h + 16);
    out_view->source_id = cyrinx_diag_get_u32(h + 24);
    out_view->time_domain = cyrinx_diag_get_u16(h + 28);
    out_view->flags = cyrinx_diag_get_u16(h + 30);
    out_view->payload_offset = (uint64_t)at + CYRINX_DIAG_RECORD_HEADER_BYTES;
    out_view->record_bytes = (uint64_t)CYRINX_DIAG_RECORD_HEADER_BYTES + payload;
    *offset = at + CYRINX_DIAG_RECORD_HEADER_BYTES + payload;
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_diag_decode(const uint8_t *data, size_t length,
                                       const cyrinx_diag_record_view_t *view, uint32_t expected_kind,
                                       void *out_record) {
    if (data == NULL || out_record == NULL ||
        !cyrinx_abi_accepts(view, CYRINX_DIAG_RECORD_VIEW_V1_SIZE, CYRINX_DIAG_RECORD_VIEW_ABI_VERSION) ||
        view->kind != expected_kind) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    const diag_kind *kind = cyrinx_diag_internal_kind(view->kind);
    if (kind == NULL) {
        return CYRINX_STATUS_ERR_UNSUPPORTED;
    }
    if (!cyrinx_abi_accepts(out_record, kind->struct_size, kind->struct_abi)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    /* The view must describe a record inside data: re-read the header there. */
    if (view->payload_offset < CYRINX_DIAG_RECORD_HEADER_BYTES || view->payload_offset > length) {
        return CYRINX_STATUS_ERR_DECODE;
    }
    size_t at = (size_t)view->payload_offset - CYRINX_DIAG_RECORD_HEADER_BYTES;
    cyrinx_diag_record_view_t check;
    memset(&check, 0, sizeof(check));
    check.struct_size = CYRINX_DIAG_RECORD_VIEW_V1_SIZE;
    check.abi_version = CYRINX_DIAG_RECORD_VIEW_ABI_VERSION;
    /* Every header field must match, so a view saved from an earlier use of the
     * same buffer cannot be paired with a different record's payload. */
    if (cyrinx_diag_next_record(data, length, &at, &check) != CYRINX_STATUS_OK ||
        memcmp((const uint8_t *)&check + CYRINX_ABI_HEADER_SIZE,
               (const uint8_t *)view + CYRINX_ABI_HEADER_SIZE,
               CYRINX_DIAG_RECORD_VIEW_V1_SIZE - CYRINX_ABI_HEADER_SIZE) != 0) {
        return CYRINX_STATUS_ERR_DECODE;
    }
    diag_any_record scratch;
    if (!cyrinx_diag_internal_decode(kind, data + view->payload_offset, view->payload_bytes, &scratch)) {
        return CYRINX_STATUS_ERR_DECODE;
    }
    memcpy((uint8_t *)out_record + CYRINX_ABI_HEADER_SIZE, (const uint8_t *)&scratch + CYRINX_ABI_HEADER_SIZE,
           kind->struct_size - CYRINX_ABI_HEADER_SIZE);
    return CYRINX_STATUS_OK;
}

/* ---------------- Recorder ---------------- */

struct cyrinx_diag_recorder {
    cyrinx_diag_allocator_t allocator;
    size_t allocation_bytes;
    uint32_t source_id;
    uint32_t ring_bytes;
    uint32_t registered_profiles;
    uint8_t registry_sha256[32];
    uint8_t *ring;

    /* Producer-private. */
    uint8_t scratch[CYRINX_DIAG_MAX_RECORD_BYTES];
    diag_any_record staging;

    _Atomic uint64_t tail; /* producer */
    _Atomic uint64_t head; /* consumer, and reset */
    _Atomic uint64_t next_sequence;
    _Atomic uint64_t records_written;
    _Atomic uint64_t records_dropped;
    _Atomic uint64_t bytes_dropped;
    _Atomic uint64_t first_dropped;
    _Atomic uint64_t last_dropped;
    _Atomic uint64_t high_water;
    _Atomic uint64_t records_drained;   /* consumer */
    _Atomic uint64_t records_discarded; /* reset */
};

_Static_assert(sizeof(struct cyrinx_diag_recorder) <= CYRINX_DIAG_RECORDER_FIXED_BYTES, "fixed bytes bound");

static void *default_allocate(void *user, size_t bytes) {
    (void)user;
    return malloc(bytes);
}

static void default_deallocate(void *user, void *pointer, size_t bytes) {
    (void)user;
    (void)bytes;
    free(pointer);
}

/* Chained digest of the registry: h0 = 32 zero bytes, h(i+1) = SHA-256(h(i) || identity(i)). */
static void registry_digest(uint8_t out[32], uint32_t *out_count) {
    uint8_t chain[64];
    memset(chain, 0, sizeof(chain));
    size_t count = cyrinx_profile_v2_get_count_all();
    for (size_t i = 0; i < count; ++i) {
        cyrinx_profile_v2_t profile;
        memset(&profile, 0, sizeof(profile));
        profile.struct_size = CYRINX_PROFILE_V2_SIZE;
        profile.abi_version = CYRINX_PROFILE_V2_ABI_VERSION;
        if (cyrinx_profile_v2_get_by_index_all(i, &profile) != CYRINX_STATUS_OK) {
            memset(profile.identity_sha256, 0, 32);
        }
        memcpy(chain + 32, profile.identity_sha256, 32);
        cyrinx_sha256(chain, sizeof(chain), chain);
    }
    memcpy(out, chain, 32);
    *out_count = (uint32_t)count;
}

cyrinx_abi_status_t cyrinx_diag_recorder_create(const cyrinx_diag_recorder_config_t *config,
                                                const cyrinx_diag_allocator_t *allocator,
                                                cyrinx_diag_recorder_t **out_recorder) {
    if (out_recorder == NULL ||
        !cyrinx_abi_accepts(config, CYRINX_DIAG_RECORDER_CONFIG_V1_SIZE,
                            CYRINX_DIAG_RECORDER_CONFIG_ABI_VERSION) ||
        config->ring_bytes < CYRINX_DIAG_MIN_RING_BYTES || config->ring_bytes > CYRINX_DIAG_MAX_RING_BYTES ||
        config->reserved0 != 0u || config->reserved1 != 0u ||
        (allocator != NULL && (allocator->allocate == NULL || allocator->deallocate == NULL))) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_allocator_t chosen = {default_allocate, default_deallocate, NULL};
    if (allocator != NULL) {
        chosen = *allocator;
    }
    size_t fixed = (sizeof(struct cyrinx_diag_recorder) + 7u) & ~(size_t)7u;
    size_t bytes = fixed + config->ring_bytes;
    uint8_t *block = chosen.allocate(chosen.user, bytes);
    if (block == NULL) {
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    memset(block, 0, fixed);
    cyrinx_diag_recorder_t *recorder = (cyrinx_diag_recorder_t *)block;
    recorder->allocator = chosen;
    recorder->allocation_bytes = bytes;
    recorder->source_id = config->source_id;
    recorder->ring_bytes = config->ring_bytes;
    recorder->ring = block + fixed;
    registry_digest(recorder->registry_sha256, &recorder->registered_profiles);
    atomic_init(&recorder->tail, 0);
    atomic_init(&recorder->head, 0);
    atomic_init(&recorder->next_sequence, 1);
    atomic_init(&recorder->records_written, 0);
    atomic_init(&recorder->records_dropped, 0);
    atomic_init(&recorder->bytes_dropped, 0);
    atomic_init(&recorder->first_dropped, 0);
    atomic_init(&recorder->last_dropped, 0);
    atomic_init(&recorder->high_water, 0);
    atomic_init(&recorder->records_drained, 0);
    atomic_init(&recorder->records_discarded, 0);
    *out_recorder = recorder;
    return CYRINX_STATUS_OK;
}

void cyrinx_diag_recorder_destroy(cyrinx_diag_recorder_t *recorder) {
    if (recorder == NULL) {
        return;
    }
    cyrinx_diag_allocator_t allocator = recorder->allocator;
    allocator.deallocate(allocator.user, recorder, recorder->allocation_bytes);
}

cyrinx_abi_status_t cyrinx_diag_recorder_reset(cyrinx_diag_recorder_t *recorder) {
    if (recorder == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    uint64_t written = atomic_load(&recorder->records_written);
    uint64_t drained = atomic_load(&recorder->records_drained);
    uint64_t discarded = atomic_load(&recorder->records_discarded);
    atomic_store(&recorder->records_discarded, discarded + (written - drained - discarded));
    atomic_store(&recorder->head, atomic_load(&recorder->tail));
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_diag_recorder_snapshot(const cyrinx_diag_recorder_t *recorder,
                                                  cyrinx_diag_recorder_snapshot_t *out_snapshot) {
    if (recorder == NULL || !cyrinx_abi_accepts(out_snapshot, CYRINX_DIAG_RECORDER_SNAPSHOT_V1_SIZE,
                                                CYRINX_DIAG_RECORDER_SNAPSHOT_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_recorder_t *r = (cyrinx_diag_recorder_t *)recorder;
    uint64_t head = atomic_load_explicit(&r->head, memory_order_acquire);
    uint64_t tail = atomic_load_explicit(&r->tail, memory_order_acquire);
    out_snapshot->source_id = r->source_id;
    out_snapshot->ring_bytes = r->ring_bytes;
    out_snapshot->next_sequence = atomic_load_explicit(&r->next_sequence, memory_order_acquire);
    out_snapshot->records_written = atomic_load_explicit(&r->records_written, memory_order_acquire);
    out_snapshot->records_dropped = atomic_load_explicit(&r->records_dropped, memory_order_acquire);
    out_snapshot->bytes_dropped = atomic_load_explicit(&r->bytes_dropped, memory_order_acquire);
    out_snapshot->records_drained = atomic_load_explicit(&r->records_drained, memory_order_acquire);
    out_snapshot->records_discarded = atomic_load_explicit(&r->records_discarded, memory_order_acquire);
    out_snapshot->first_dropped_sequence = atomic_load_explicit(&r->first_dropped, memory_order_acquire);
    out_snapshot->last_dropped_sequence = atomic_load_explicit(&r->last_dropped, memory_order_acquire);
    out_snapshot->ring_used_bytes = tail >= head ? tail - head : 0u;
    out_snapshot->ring_high_water_bytes = atomic_load_explicit(&r->high_water, memory_order_acquire);
    out_snapshot->context_bytes = r->allocation_bytes;
    return CYRINX_STATUS_OK;
}

static void ring_read(const cyrinx_diag_recorder_t *r, uint64_t position, uint8_t *out, size_t n) {
    size_t at = (size_t)(position % r->ring_bytes);
    size_t first = r->ring_bytes - at < n ? r->ring_bytes - at : n;
    memcpy(out, r->ring + at, first);
    memcpy(out + first, r->ring, n - first);
}

static void ring_write(cyrinx_diag_recorder_t *r, uint64_t position, const uint8_t *in, size_t n) {
    size_t at = (size_t)(position % r->ring_bytes);
    size_t first = r->ring_bytes - at < n ? r->ring_bytes - at : n;
    memcpy(r->ring + at, in, first);
    memcpy(r->ring, in + first, n - first);
}

cyrinx_abi_status_t cyrinx_diag_recorder_drain(cyrinx_diag_recorder_t *recorder, uint8_t *out,
                                               size_t out_capacity, size_t *out_bytes,
                                               uint32_t *out_records) {
    if (recorder == NULL || out == NULL || out_bytes == NULL || out_records == NULL ||
        out_capacity < CYRINX_DIAG_MAX_RECORD_BYTES) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    uint64_t tail = atomic_load_explicit(&recorder->tail, memory_order_acquire);
    uint64_t head = atomic_load_explicit(&recorder->head, memory_order_relaxed);
    size_t written = 0;
    uint32_t records = 0;
    cyrinx_abi_status_t status = CYRINX_STATUS_OK;
    while (head < tail) {
        uint8_t header[CYRINX_DIAG_RECORD_HEADER_BYTES];
        ring_read(recorder, head, header, sizeof(header));
        uint64_t size = (uint64_t)CYRINX_DIAG_RECORD_HEADER_BYTES + cyrinx_diag_get_u32(header + 4);
        if (size > CYRINX_DIAG_MAX_RECORD_BYTES || size > tail - head) {
            status = CYRINX_STATUS_ERR_INTERNAL; /* the ring holds only records this file wrote */
            break;
        }
        if (out_capacity - written < size) {
            break;
        }
        ring_read(recorder, head, out + written, (size_t)size);
        written += (size_t)size;
        head += size;
        records += 1;
    }
    atomic_store_explicit(&recorder->head, head, memory_order_release);
    atomic_fetch_add_explicit(&recorder->records_drained, records, memory_order_release);
    *out_bytes = written;
    *out_records = records;
    return status;
}

/* Producer: encode the staged structure into a record and store it. */
cyrinx_abi_status_t cyrinx_diag_internal_emit(cyrinx_diag_recorder_t *r, uint32_t kind_number,
                                              uint32_t time_domain, uint64_t time, const void *source) {
    const diag_kind *kind = cyrinx_diag_internal_kind(kind_number);
    bool ok = false;
    size_t payload = cyrinx_diag_internal_encode(kind, source, r->scratch + CYRINX_DIAG_RECORD_HEADER_BYTES,
                                                 sizeof(r->scratch) - CYRINX_DIAG_RECORD_HEADER_BYTES, &ok);
    if (!ok) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    size_t size = CYRINX_DIAG_RECORD_HEADER_BYTES + payload;
    uint64_t sequence = atomic_load_explicit(&r->next_sequence, memory_order_relaxed);
    atomic_store_explicit(&r->next_sequence, sequence + 1u, memory_order_release);

    uint8_t *h = r->scratch;
    cyrinx_diag_put_u16(h, (uint16_t)kind->kind);
    cyrinx_diag_put_u16(h + 2, (uint16_t)kind->schema_version);
    cyrinx_diag_put_u32(h + 4, (uint32_t)payload);
    cyrinx_diag_put_u64(h + 8, sequence);
    cyrinx_diag_put_u64(h + 16, time);
    cyrinx_diag_put_u32(h + 24, r->source_id);
    cyrinx_diag_put_u16(h + 28, (uint16_t)time_domain);
    cyrinx_diag_put_u16(h + 30, 0);

    uint64_t head = atomic_load_explicit(&r->head, memory_order_acquire);
    uint64_t tail = atomic_load_explicit(&r->tail, memory_order_relaxed);
    uint64_t used = tail - head;
    if (size > r->ring_bytes - used) {
        uint64_t dropped = atomic_load_explicit(&r->records_dropped, memory_order_relaxed);
        if (dropped == 0u) {
            atomic_store_explicit(&r->first_dropped, sequence, memory_order_release);
        }
        atomic_store_explicit(&r->last_dropped, sequence, memory_order_release);
        atomic_fetch_add_explicit(&r->bytes_dropped, size, memory_order_release);
        atomic_store_explicit(&r->records_dropped, dropped + 1u, memory_order_release);
        return CYRINX_DIAG_STATUS_DROPPED;
    }
    ring_write(r, tail, r->scratch, size);
    atomic_store_explicit(&r->tail, tail + size, memory_order_release);
    atomic_fetch_add_explicit(&r->records_written, 1u, memory_order_release);
    /* Occupancy just after the store, from a fresh read of head: a value that
     * actually occurred, never more than the true peak (the consumer may have
     * drained between the two reads of head, so it can be less). */
    uint64_t occupied = tail + size - atomic_load_explicit(&r->head, memory_order_acquire);
    if (occupied > atomic_load_explicit(&r->high_water, memory_order_relaxed)) {
        atomic_store_explicit(&r->high_water, occupied, memory_order_release);
    }
    return CYRINX_STATUS_OK;
}

diag_any_record *cyrinx_diag_internal_staging(cyrinx_diag_recorder_t *recorder) {
    return &recorder->staging;
}

bool cyrinx_diag_internal_time_ok(uint32_t time_domain, uint64_t time) {
    if (time_domain == CYRINX_DIAG_TIME_NONE) {
        return time == 0u;
    }
    return time_domain == CYRINX_DIAG_TIME_SAMPLE_CLOCK || time_domain == CYRINX_DIAG_TIME_SESSION_TICK;
}

cyrinx_abi_status_t cyrinx_diag_record_versions(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                                uint64_t time) {
    if (recorder == NULL || !cyrinx_diag_internal_time_ok(time_domain, time)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_versions_t *v = &recorder->staging.versions;
    memset(v, 0, sizeof(*v));
    v->record_format_version = CYRINX_DIAG_RECORD_FORMAT_VERSION;
    v->profile_abi_version = CYRINX_PROFILE_V2_ABI_VERSION;
    v->batch_result_abi_version = CYRINX_BATCH_RESULT_ABI_VERSION;
    v->stream_tx_abi_version = CYRINX_STREAM_TX_EVENT_ABI_VERSION;
    v->session_abi_version = CYRINX_SESSION_ABI_VERSION;
    v->control_wire_version = CYRINX_CONTROL_WIRE_VERSION;
    v->control_geometry_abi_version = CYRINX_CONTROL_GEOMETRY_ABI_VERSION;
    v->bulk_policy_version = CYRINX_BULK_AUTO_V1_POLICY_VERSION;
    v->registered_profiles = recorder->registered_profiles;
    _Static_assert(sizeof(CYRINX_VERSION_STR) <= sizeof(v->library_version), "version fits");
    memcpy(v->library_version, CYRINX_VERSION_STR, sizeof(CYRINX_VERSION_STR));
    v->library_version_length = (uint32_t)(sizeof(CYRINX_VERSION_STR) - 1u);
    memcpy(v->registry_sha256, recorder->registry_sha256, 32);
    return cyrinx_diag_internal_emit(recorder, CYRINX_DIAG_KIND_VERSIONS, time_domain, time, v);
}

cyrinx_abi_status_t cyrinx_diag_record_gap(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                           uint64_t time, uint32_t causes, uint64_t start, uint64_t length) {
    if (recorder == NULL || !cyrinx_diag_internal_time_ok(time_domain, time) || causes == 0u ||
        (causes & ~CYRINX_DIAG_GAP_ALL_CAUSES) != 0u) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_gap_record_t *gap = &recorder->staging.gap;
    memset(gap, 0, sizeof(*gap));
    gap->causes = causes;
    gap->start = start;
    gap->length = length;
    return cyrinx_diag_internal_emit(recorder, CYRINX_DIAG_KIND_GAP, time_domain, time, gap);
}

cyrinx_abi_status_t cyrinx_diag_record_note(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                            uint64_t time, uint32_t code, const char *text, size_t text_len) {
    if (recorder == NULL || !cyrinx_diag_internal_time_ok(time_domain, time) ||
        (text == NULL && text_len != 0u) || text_len > CYRINX_DIAG_NOTE_MAX_BYTES ||
        (text_len != 0u && !cyrinx_diag_internal_text_ok((const uint8_t *)text, text_len, DIAG_TEXT_UTF8))) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_note_record_t *note = &recorder->staging.note;
    memset(note, 0, sizeof(*note));
    note->code = code;
    note->text_length = (uint32_t)text_len;
    if (text_len != 0u) {
        memcpy(note->text, text, text_len);
    }
    return cyrinx_diag_internal_emit(recorder, CYRINX_DIAG_KIND_NOTE, time_domain, time, note);
}
