/* Cyrinx 3.0 structured diagnostics: record codec and recorder (C3-26).
 * See cyrinx/cyrinx_diag.h and docs/DIAGNOSTICS.md.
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

#include "cyrinx/cyrinx_bulk.h"
#include "cyrinx/cyrinx_control.h"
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
_Static_assert(sizeof(cyrinx_diag_profile_record_t) == CYRINX_DIAG_PROFILE_RECORD_V1_SIZE, "profile size");
_Static_assert(offsetof(cyrinx_diag_profile_record_t, profile) == 16, "profile layout");
_Static_assert(sizeof(cyrinx_diag_batch_record_t) == CYRINX_DIAG_BATCH_RECORD_V1_SIZE, "batch size");
_Static_assert(offsetof(cyrinx_diag_batch_record_t, result) == 16, "batch layout");
_Static_assert(offsetof(cyrinx_diag_batch_record_t, payload_bytes) == 152, "batch layout");
_Static_assert(offsetof(cyrinx_diag_batch_record_t, block_mask) == 208, "batch layout");
_Static_assert(sizeof(cyrinx_diag_session_step_record_t) == CYRINX_DIAG_SESSION_STEP_RECORD_V1_SIZE, "step");
_Static_assert(offsetof(cyrinx_diag_session_step_record_t, first_generation) == 80, "step layout");
_Static_assert(offsetof(cyrinx_diag_session_step_record_t, effects) == 120, "step layout");
_Static_assert(sizeof(cyrinx_diag_session_commit_record_t) == CYRINX_DIAG_SESSION_COMMIT_RECORD_V1_SIZE,
               "commit");
_Static_assert(offsetof(cyrinx_diag_session_commit_record_t, changes) == 32, "commit layout");
_Static_assert(sizeof(cyrinx_diag_control_record_t) == CYRINX_DIAG_CONTROL_RECORD_V1_SIZE, "control size");
_Static_assert(offsetof(cyrinx_diag_control_record_t, payload_bytes) == 32, "control layout");
_Static_assert(sizeof(cyrinx_diag_route_entry_t) == 104, "route entry size");
_Static_assert(sizeof(cyrinx_diag_route_record_t) == CYRINX_DIAG_ROUTE_RECORD_V1_SIZE, "route size");
_Static_assert(sizeof(cyrinx_diag_gap_record_t) == CYRINX_DIAG_GAP_RECORD_V1_SIZE, "gap size");
_Static_assert(offsetof(cyrinx_diag_gap_record_t, start) == 16, "gap layout");
_Static_assert(sizeof(cyrinx_diag_note_record_t) == CYRINX_DIAG_NOTE_RECORD_V1_SIZE, "note size");
_Static_assert(CYRINX_DIAG_MIN_RING_BYTES >= CYRINX_DIAG_MAX_RECORD_BYTES, "a ring holds the largest record");

/* ---------------- Field tables ---------------- */

#define FIELD(name, type, s, m) {name, type, 0, (uint32_t)offsetof(s, m), 0, 0, 0, NULL, 0}
#define U32(s, m) FIELD(#m, DIAG_F_U32, s, m)
#define I32(s, m) FIELD(#m, DIAG_F_I32, s, m)
#define U64(s, m) FIELD(#m, DIAG_F_U64, s, m)
#define F64(s, m) FIELD(#m, DIAG_F_F64, s, m)
#define NAMED_U32(name, s, m) FIELD(name, DIAG_F_U32, s, m)
#define NAMED_U64(name, s, m) FIELD(name, DIAG_F_U64, s, m)
#define BYTES(s, m, n) {#m, DIAG_F_BYTES, 0, (uint32_t)offsetof(s, m), 0, n, 0, NULL, 0}
#define TEXT(s, m, len, cap, cls)                                                                            \
    {#m, DIAG_F_TEXT, cls, (uint32_t)offsetof(s, m), (uint32_t)offsetof(s, len), cap, 0, NULL, 0}
#define BLOB(s, m, len, cap)                                                                                 \
    {#m, DIAG_F_BLOB, 0, (uint32_t)offsetof(s, m), (uint32_t)offsetof(s, len), cap, 0, NULL, 0}
#define GROUP(s, m, count, cap, entry, sub)                                                                  \
    {#m,                                                                                                     \
     DIAG_F_GROUP,                                                                                           \
     0,                                                                                                      \
     (uint32_t)offsetof(s, m),                                                                               \
     (uint32_t)offsetof(s, count),                                                                           \
     cap,                                                                                                    \
     (uint32_t)sizeof(entry),                                                                                \
     sub,                                                                                                    \
     (uint32_t)(sizeof(sub) / sizeof(sub[0]))}
#define COUNT(table) ((uint32_t)(sizeof(table) / sizeof(table[0])))

#define VS cyrinx_diag_versions_t
static const diag_field kVersionsFields[] = {
    U32(VS, record_format_version),
    U32(VS, profile_abi_version),
    U32(VS, batch_result_abi_version),
    U32(VS, stream_tx_abi_version),
    U32(VS, session_abi_version),
    U32(VS, control_wire_version),
    U32(VS, control_geometry_abi_version),
    U32(VS, bulk_policy_version),
    U32(VS, registered_profiles),
    TEXT(VS, library_version, library_version_length, CYRINX_DIAG_LIBRARY_VERSION_MAX_BYTES, DIAG_TEXT_UTF8),
    BYTES(VS, registry_sha256, 32),
};

#define PR cyrinx_diag_profile_record_t
static const diag_field kProfileFields[] = {
    U32(PR, usage),
    U32(PR, profile.id),
    U32(PR, profile.classification),
    U32(PR, profile.modulation),
    U32(PR, profile.code_rate),
    F64(PR, profile.low_frequency_hz),
    F64(PR, profile.high_frequency_hz),
    U32(PR, profile.fft_size),
    U32(PR, profile.cyclic_prefix),
    U32(PR, profile.sample_rate),
    U32(PR, profile.pilot_every),
    U32(PR, profile.symbol_count),
    U32(PR, profile.block_count),
    F64(PR, profile.amplitude),
    F64(PR, profile.clip_sigma),
    F64(PR, profile.chirp_f0),
    F64(PR, profile.chirp_f1),
    BYTES(PR, profile.identity_sha256, 32),
    U32(PR, profile.payload_scrambler),
    U32(PR, profile.receiver),
};

#define BR cyrinx_diag_batch_record_t
static const diag_field kBatchFields[] = {
    U32(BR, operation),
    I32(BR, status),
    U32(BR, result.profile_id),
    U32(BR, result.selected_receiver),
    U32(BR, result.selection_reason),
    U32(BR, result.blocks_total),
    U32(BR, result.blocks_ok),
    U32(BR, result.block_validity_required),
    U64(BR, result.payload_bytes_required),
    U64(BR, result.logical_frame_samples),
    U64(BR, result.logical_samples_decoded),
    U64(BR, result.payload_bytes_produced),
    U64(BR, result.samples_produced),
    U32(BR, result.clipping_evidence),
    U32(BR, result.nonfinite_evidence),
    F64(BR, result.evm_rms),
    F64(BR, result.primary_holdout_pilot_rms),
    F64(BR, result.mrc_holdout_pilot_rms),
    BYTES(BR, result.profile_identity_sha256, 32),
    U64(BR, payload_bytes),
    BYTES(BR, payload_sha256, 32),
    U32(BR, payload_hashed),
    U32(BR, mask_bits),
    U32(BR, mask_truncated),
    BLOB(BR, block_mask, mask_length, 64),
};

#define TE cyrinx_stream_tx_event_t
static const diag_field kTxEventFields[] = {
    NAMED_U32("event_kind", TE, kind),
    U32(TE, profile_id),
    U64(TE, message),
    NAMED_U64("event_sequence", TE, sequence),
    U64(TE, sample_index),
    U64(TE, rendered_first),
    U64(TE, rendered_count),
    U64(TE, frame_samples),
    U32(TE, pre_kind),
    U32(TE, pre_samples),
    U32(TE, preamble_samples),
    U32(TE, tail_samples),
};

#define TS cyrinx_stream_tx_snapshot_t
static const diag_field kTxSnapshotFields[] = {
    U32(TS, render_state),       U32(TS, queued_messages),    U64(TS, samples_rendered),
    U64(TS, active_message),     U64(TS, queued_bytes),       U64(TS, messages_accepted),
    U64(TS, messages_completed), U64(TS, messages_cancelled), U64(TS, underrun_samples),
    U64(TS, underrun_episodes),  U64(TS, idle_samples),       U64(TS, context_bytes),
    U32(TS, prepared_in_use),    U32(TS, events_pending),     U32(TS, event_capacity),
    U32(TS, max_frame_samples),  U32(TS, max_payload_bytes),
};

#define EF cyrinx_session_effect_t
static const diag_field kEffectFields[] = {
    U32(EF, kind), U32(EF, flags), U64(EF, epoch), U64(EF, token), U64(EF, deadline),
};

#define SS cyrinx_diag_session_step_record_t
static const diag_field kStepFields[] = {
    U32(SS, input_kind),
    I32(SS, input_status),
    U64(SS, input_now),
    U64(SS, input_epoch),
    U64(SS, input_token),
    U64(SS, input_handle),
    U64(SS, input_value),
    U32(SS, input_arg0),
    U32(SS, input_arg1),
    I32(SS, status),
    U32(SS, reason),
    U32(SS, disposition),
    U32(SS, effect_count),
    U64(SS, first_generation),
    U64(SS, last_generation),
    U64(SS, result_handle),
    U64(SS, result_value),
    U32(SS, commit_count),
    GROUP(SS, effects, effect_count, CYRINX_SESSION_MAX_EFFECTS, cyrinx_session_effect_t, kEffectFields),
};

#define CH cyrinx_session_change_t
static const diag_field kChangeFields[] = {
    U32(CH, kind), U32(CH, state), U32(CH, reason), U32(CH, detail), U64(CH, handle), U64(CH, value),
};

#define SC cyrinx_diag_session_commit_record_t
static const diag_field kCommitFields[] = {
    U64(SC, epoch),
    U64(SC, generation),
    U32(SC, change_count),
    U32(SC, changes_recorded),
    GROUP(SC, changes, changes_recorded, CYRINX_DIAG_MAX_SESSION_CHANGES, cyrinx_session_change_t,
          kChangeFields),
};

#define CR cyrinx_diag_control_record_t
static const diag_field kControlFields[] = {
    U32(CR, direction),     U32(CR, geometry_id),   U32(CR, message_class),
    U32(CR, wire_version),  I32(CR, status),        U32(CR, payload_hashed),
    U64(CR, payload_bytes), U64(CR, frame_samples), BYTES(CR, payload_sha256, 32),
};

#define RE cyrinx_diag_route_entry_t
static const diag_field kRouteEntryFields[] = {
    TEXT(RE, key, key_length, CYRINX_DIAG_ROUTE_MAX_KEY_BYTES, DIAG_TEXT_KEY),
    TEXT(RE, value, value_length, CYRINX_DIAG_ROUTE_MAX_VALUE_BYTES, DIAG_TEXT_UTF8),
};

#define RR cyrinx_diag_route_record_t
static const diag_field kRouteFields[] = {
    U32(RR, pair_count),
    GROUP(RR, pairs, pair_count, CYRINX_DIAG_ROUTE_MAX_PAIRS, cyrinx_diag_route_entry_t, kRouteEntryFields),
};

#define GR cyrinx_diag_gap_record_t
static const diag_field kGapFields[] = {U32(GR, causes), U64(GR, start), U64(GR, length)};

#define NR cyrinx_diag_note_record_t
static const diag_field kNoteFields[] = {
    U32(NR, code),
    TEXT(NR, text, text_length, CYRINX_DIAG_NOTE_MAX_BYTES, DIAG_TEXT_UTF8),
};

static bool finish_none(void *decoded) {
    (void)decoded;
    return true;
}

static bool finish_profile(void *decoded) {
    cyrinx_diag_profile_record_t *record = decoded;
    record->profile.struct_size = CYRINX_PROFILE_V2_SIZE;
    record->profile.abi_version = CYRINX_PROFILE_V2_ABI_VERSION;
    return true;
}

static bool finish_batch(void *decoded) {
    cyrinx_diag_batch_record_t *record = decoded;
    record->result.struct_size = CYRINX_BATCH_RESULT_V1_SIZE;
    record->result.abi_version = CYRINX_BATCH_RESULT_ABI_VERSION;
    if (record->mask_bits > CYRINX_DIAG_MAX_MASK_BITS ||
        record->mask_length != (record->mask_bits + 7u) / 8u || record->payload_hashed > 1u ||
        record->mask_truncated > 1u) {
        return false;
    }
    if (record->mask_bits % 8u != 0u) {
        uint8_t unused = (uint8_t)(0xFFu << (record->mask_bits % 8u));
        if ((record->block_mask[record->mask_length - 1u] & unused) != 0u) {
            return false;
        }
    }
    return true;
}

static bool finish_commit(void *decoded) {
    const cyrinx_diag_session_commit_record_t *record = decoded;
    uint32_t expected = record->change_count < CYRINX_DIAG_MAX_SESSION_CHANGES
                            ? record->change_count
                            : CYRINX_DIAG_MAX_SESSION_CHANGES;
    return record->changes_recorded == expected;
}

static bool finish_route(void *decoded) {
    const cyrinx_diag_route_record_t *record = decoded;
    for (uint32_t i = 0; i < record->pair_count; ++i) {
        if (record->pairs[i].key_length == 0u) {
            return false;
        }
    }
    return true;
}

#define KIND(number, name, table, type, abi, finish)                                                         \
    {number, 1u, name, table, COUNT(table), (uint32_t)sizeof(type), abi, finish}

static const diag_kind kKinds[] = {
    KIND(CYRINX_DIAG_KIND_VERSIONS, "versions", kVersionsFields, cyrinx_diag_versions_t,
         CYRINX_DIAG_VERSIONS_ABI_VERSION, finish_none),
    KIND(CYRINX_DIAG_KIND_PROFILE, "profile", kProfileFields, cyrinx_diag_profile_record_t,
         CYRINX_DIAG_PROFILE_RECORD_ABI_VERSION, finish_profile),
    KIND(CYRINX_DIAG_KIND_BATCH, "batch", kBatchFields, cyrinx_diag_batch_record_t,
         CYRINX_DIAG_BATCH_RECORD_ABI_VERSION, finish_batch),
    KIND(CYRINX_DIAG_KIND_TX_EVENT, "tx_event", kTxEventFields, cyrinx_stream_tx_event_t,
         CYRINX_STREAM_TX_EVENT_ABI_VERSION, finish_none),
    KIND(CYRINX_DIAG_KIND_TX_SNAPSHOT, "tx_snapshot", kTxSnapshotFields, cyrinx_stream_tx_snapshot_t,
         CYRINX_STREAM_TX_SNAPSHOT_ABI_VERSION, finish_none),
    KIND(CYRINX_DIAG_KIND_SESSION_STEP, "session_step", kStepFields, cyrinx_diag_session_step_record_t,
         CYRINX_DIAG_SESSION_STEP_RECORD_ABI_VERSION, finish_none),
    KIND(CYRINX_DIAG_KIND_SESSION_COMMIT, "session_commit", kCommitFields,
         cyrinx_diag_session_commit_record_t, CYRINX_DIAG_SESSION_COMMIT_RECORD_ABI_VERSION, finish_commit),
    KIND(CYRINX_DIAG_KIND_CONTROL, "control", kControlFields, cyrinx_diag_control_record_t,
         CYRINX_DIAG_CONTROL_RECORD_ABI_VERSION, finish_none),
    KIND(CYRINX_DIAG_KIND_ROUTE, "route", kRouteFields, cyrinx_diag_route_record_t,
         CYRINX_DIAG_ROUTE_RECORD_ABI_VERSION, finish_route),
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

/* Union of every decoded structure, for decoding into scratch first so a
 * failed decode writes nothing to the caller. */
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
    if (cyrinx_diag_next_record(data, length, &at, &check) != CYRINX_STATUS_OK || check.kind != view->kind ||
        check.payload_bytes != view->payload_bytes || check.schema_version != view->schema_version) {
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
static cyrinx_abi_status_t emit(cyrinx_diag_recorder_t *r, uint32_t kind_number, uint32_t time_domain,
                                uint64_t time, const void *source) {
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
    if (used + size > atomic_load_explicit(&r->high_water, memory_order_relaxed)) {
        atomic_store_explicit(&r->high_water, used + size, memory_order_release);
    }
    return CYRINX_STATUS_OK;
}

static bool time_ok(uint32_t time_domain, uint64_t time) {
    if (time_domain == CYRINX_DIAG_TIME_NONE) {
        return time == 0u;
    }
    return time_domain == CYRINX_DIAG_TIME_SAMPLE_CLOCK || time_domain == CYRINX_DIAG_TIME_SESSION_TICK;
}

/* Length of a NUL-terminated string, scanning at most max + 1 bytes; returns
 * max + 1 when no NUL was found within max bytes. */
static size_t bounded_length(const char *text, size_t max) {
    size_t n = 0;
    while (n <= max && text[n] != '\0') {
        n += 1;
    }
    return n;
}

static void hash_payload(const uint8_t *payload, size_t payload_len, uint64_t *out_bytes, uint8_t *out_sha,
                         uint32_t *out_hashed) {
    if (payload == NULL) {
        *out_bytes = 0;
        memset(out_sha, 0, 32);
        *out_hashed = 0;
        return;
    }
    *out_bytes = payload_len;
    cyrinx_sha256(payload, payload_len, out_sha);
    *out_hashed = 1;
}

cyrinx_abi_status_t cyrinx_diag_record_versions(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                                uint64_t time) {
    if (recorder == NULL || !time_ok(time_domain, time)) {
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
    return emit(recorder, CYRINX_DIAG_KIND_VERSIONS, time_domain, time, v);
}

cyrinx_abi_status_t cyrinx_diag_record_profile(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                               uint64_t time, uint32_t usage,
                                               const cyrinx_profile_v2_t *profile) {
    if (recorder == NULL || !time_ok(time_domain, time) || usage > CYRINX_DIAG_PROFILE_USAGE_SESSION_ACTIVE ||
        !cyrinx_abi_accepts(profile, CYRINX_PROFILE_V2_SIZE, CYRINX_PROFILE_V2_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_profile_record_t *p = &recorder->staging.profile;
    memset(p, 0, sizeof(*p));
    p->usage = usage;
    memcpy(&p->profile, profile, CYRINX_PROFILE_V2_SIZE);
    return emit(recorder, CYRINX_DIAG_KIND_PROFILE, time_domain, time, p);
}

cyrinx_abi_status_t cyrinx_diag_record_batch(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                             uint64_t time, uint32_t operation, cyrinx_abi_status_t status,
                                             const cyrinx_batch_result_t *result,
                                             const uint8_t *block_validity, size_t block_validity_len,
                                             const uint8_t *payload, size_t payload_len) {
    if (recorder == NULL || !time_ok(time_domain, time) ||
        (operation != CYRINX_DIAG_BATCH_DECODE && operation != CYRINX_DIAG_BATCH_ENCODE) ||
        !cyrinx_abi_accepts(result, CYRINX_BATCH_RESULT_V1_SIZE, CYRINX_BATCH_RESULT_ABI_VERSION) ||
        (block_validity == NULL && block_validity_len != 0u) || (payload == NULL && payload_len != 0u)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_batch_record_t *b = &recorder->staging.batch;
    memset(b, 0, sizeof(*b));
    b->operation = operation;
    b->status = status;
    memcpy(&b->result, result, CYRINX_BATCH_RESULT_V1_SIZE);
    hash_payload(payload, payload_len, &b->payload_bytes, b->payload_sha256, &b->payload_hashed);
    size_t bits = block_validity_len;
    if (bits > CYRINX_DIAG_MAX_MASK_BITS) {
        bits = CYRINX_DIAG_MAX_MASK_BITS;
        b->mask_truncated = 1;
    }
    b->mask_bits = (uint32_t)bits;
    b->mask_length = (uint32_t)((bits + 7u) / 8u);
    for (size_t i = 0; i < bits; ++i) {
        if (block_validity[i] != 0u) {
            b->block_mask[i / 8u] |= (uint8_t)(1u << (i % 8u));
        }
    }
    return emit(recorder, CYRINX_DIAG_KIND_BATCH, time_domain, time, b);
}

cyrinx_abi_status_t cyrinx_diag_record_tx_event(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                                uint64_t time, const cyrinx_stream_tx_event_t *event) {
    if (recorder == NULL || !time_ok(time_domain, time) ||
        !cyrinx_abi_accepts(event, CYRINX_STREAM_TX_EVENT_V1_SIZE, CYRINX_STREAM_TX_EVENT_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    return emit(recorder, CYRINX_DIAG_KIND_TX_EVENT, time_domain, time, event);
}

cyrinx_abi_status_t cyrinx_diag_record_tx_snapshot(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                                   uint64_t time,
                                                   const cyrinx_stream_tx_snapshot_t *snapshot) {
    if (recorder == NULL || !time_ok(time_domain, time) ||
        !cyrinx_abi_accepts(snapshot, CYRINX_STREAM_TX_SNAPSHOT_V1_SIZE,
                            CYRINX_STREAM_TX_SNAPSHOT_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    return emit(recorder, CYRINX_DIAG_KIND_TX_SNAPSHOT, time_domain, time, snapshot);
}

cyrinx_abi_status_t cyrinx_diag_record_session_step(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                                    uint64_t time, const cyrinx_session_input_t *input,
                                                    const cyrinx_session_step_result_t *result) {
    if (recorder == NULL || !time_ok(time_domain, time) ||
        !cyrinx_abi_accepts(input, CYRINX_SESSION_INPUT_V1_SIZE, CYRINX_SESSION_ABI_VERSION) ||
        !cyrinx_abi_accepts(result, CYRINX_SESSION_STEP_RESULT_V1_SIZE, CYRINX_SESSION_ABI_VERSION) ||
        result->effect_count > CYRINX_SESSION_MAX_EFFECTS) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_session_step_record_t *s = &recorder->staging.step;
    memset(s, 0, sizeof(*s));
    s->input_kind = input->kind;
    s->input_status = input->status;
    s->input_now = input->now;
    s->input_epoch = input->epoch;
    s->input_token = input->token;
    s->input_handle = input->handle;
    s->input_value = input->value;
    s->input_arg0 = input->arg0;
    s->input_arg1 = input->arg1;
    s->status = result->status;
    s->reason = result->reason;
    s->disposition = result->disposition;
    s->effect_count = result->effect_count;
    s->first_generation = result->first_generation;
    s->last_generation = result->last_generation;
    s->result_handle = result->handle;
    s->result_value = result->value;
    s->commit_count = result->commit_count;
    memcpy(s->effects, result->effects, sizeof(cyrinx_session_effect_t) * result->effect_count);
    return emit(recorder, CYRINX_DIAG_KIND_SESSION_STEP, time_domain, time, s);
}

cyrinx_abi_status_t cyrinx_diag_record_session_commit(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                                      uint64_t time, const cyrinx_session_event_t *event) {
    if (recorder == NULL || !time_ok(time_domain, time) ||
        !cyrinx_abi_accepts(event, CYRINX_SESSION_EVENT_V1_SIZE, CYRINX_SESSION_ABI_VERSION) ||
        event->change_count > CYRINX_SESSION_MAX_CHANGES) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_session_commit_record_t *c = &recorder->staging.commit;
    memset(c, 0, sizeof(*c));
    c->epoch = event->epoch;
    c->generation = event->generation;
    c->change_count = event->change_count;
    c->changes_recorded = event->change_count < CYRINX_DIAG_MAX_SESSION_CHANGES
                              ? event->change_count
                              : CYRINX_DIAG_MAX_SESSION_CHANGES;
    memcpy(c->changes, event->changes, sizeof(cyrinx_session_change_t) * c->changes_recorded);
    return emit(recorder, CYRINX_DIAG_KIND_SESSION_COMMIT, time_domain, time, c);
}

cyrinx_abi_status_t cyrinx_diag_record_control(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                               uint64_t time, uint32_t direction, uint32_t geometry_id,
                                               uint32_t message_class, uint32_t wire_version,
                                               cyrinx_abi_status_t status, uint64_t frame_samples,
                                               const uint8_t *payload, size_t payload_len) {
    if (recorder == NULL || !time_ok(time_domain, time) ||
        (direction != CYRINX_DIAG_DIRECTION_TRANSMIT && direction != CYRINX_DIAG_DIRECTION_RECEIVE) ||
        (payload == NULL && payload_len != 0u)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_control_record_t *c = &recorder->staging.control;
    memset(c, 0, sizeof(*c));
    c->direction = direction;
    c->geometry_id = geometry_id;
    c->message_class = message_class;
    c->wire_version = wire_version;
    c->status = status;
    c->frame_samples = frame_samples;
    hash_payload(payload, payload_len, &c->payload_bytes, c->payload_sha256, &c->payload_hashed);
    return emit(recorder, CYRINX_DIAG_KIND_CONTROL, time_domain, time, c);
}

cyrinx_abi_status_t cyrinx_diag_record_route(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                             uint64_t time, const cyrinx_diag_route_pair_t *pairs,
                                             uint32_t pair_count) {
    if (recorder == NULL || !time_ok(time_domain, time) || pair_count > CYRINX_DIAG_ROUTE_MAX_PAIRS ||
        (pairs == NULL && pair_count != 0u)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_route_record_t *route = &recorder->staging.route;
    memset(route, 0, sizeof(*route));
    route->pair_count = pair_count;
    for (uint32_t i = 0; i < pair_count; ++i) {
        if (pairs[i].key == NULL || pairs[i].value == NULL) {
            return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
        }
        size_t key = bounded_length(pairs[i].key, CYRINX_DIAG_ROUTE_MAX_KEY_BYTES);
        size_t value = bounded_length(pairs[i].value, CYRINX_DIAG_ROUTE_MAX_VALUE_BYTES);
        if (key == 0u || key > CYRINX_DIAG_ROUTE_MAX_KEY_BYTES || value > CYRINX_DIAG_ROUTE_MAX_VALUE_BYTES ||
            !cyrinx_diag_internal_text_ok((const uint8_t *)pairs[i].key, key, DIAG_TEXT_KEY) ||
            !cyrinx_diag_internal_text_ok((const uint8_t *)pairs[i].value, value, DIAG_TEXT_UTF8)) {
            return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
        }
        memcpy(route->pairs[i].key, pairs[i].key, key);
        memcpy(route->pairs[i].value, pairs[i].value, value);
        route->pairs[i].key_length = (uint32_t)key;
        route->pairs[i].value_length = (uint32_t)value;
    }
    return emit(recorder, CYRINX_DIAG_KIND_ROUTE, time_domain, time, route);
}

cyrinx_abi_status_t cyrinx_diag_record_gap(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                           uint64_t time, uint32_t causes, uint64_t start, uint64_t length) {
    if (recorder == NULL || !time_ok(time_domain, time) || causes == 0u ||
        (causes & ~CYRINX_DIAG_GAP_ALL_CAUSES) != 0u) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_gap_record_t *gap = &recorder->staging.gap;
    memset(gap, 0, sizeof(*gap));
    gap->causes = causes;
    gap->start = start;
    gap->length = length;
    return emit(recorder, CYRINX_DIAG_KIND_GAP, time_domain, time, gap);
}

cyrinx_abi_status_t cyrinx_diag_record_note(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                            uint64_t time, uint32_t code, const char *text, size_t text_len) {
    if (recorder == NULL || !time_ok(time_domain, time) || (text == NULL && text_len != 0u) ||
        text_len > CYRINX_DIAG_NOTE_MAX_BYTES ||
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
    return emit(recorder, CYRINX_DIAG_KIND_NOTE, time_domain, time, note);
}
