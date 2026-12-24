/* Cyrinx 3.0 structured diagnostics: modem, transmitter, session, control and
 * route record kinds (C3-26). See cyrinx/cyrinx_diag_kinds.h. Their field
 * tables drive the shared codec in cyrinx_diag.c.
 */
#include "cyrinx/cyrinx_diag_kinds.h"

#include <string.h>

#include "cyrinx_diag_internal.h"

_Static_assert(sizeof(cyrinx_diag_profile_record_t) == CYRINX_DIAG_PROFILE_RECORD_V1_SIZE, "profile size");
_Static_assert(offsetof(cyrinx_diag_profile_record_t, profile) == 16, "profile layout");
_Static_assert(sizeof(cyrinx_diag_batch_record_t) == CYRINX_DIAG_BATCH_RECORD_V1_SIZE, "batch size");
_Static_assert(offsetof(cyrinx_diag_batch_record_t, result) == 16, "batch layout");
_Static_assert(offsetof(cyrinx_diag_batch_record_t, payload_bytes) == 152, "batch layout");
_Static_assert(offsetof(cyrinx_diag_batch_record_t, block_mask) == 208, "batch layout");
_Static_assert(sizeof(cyrinx_diag_session_step_record_t) == CYRINX_DIAG_SESSION_STEP_RECORD_V1_SIZE, "step");
_Static_assert(offsetof(cyrinx_diag_session_step_record_t, first_generation) == 128, "step layout");
_Static_assert(sizeof(cyrinx_diag_session_effect_t) == 72, "session effect size");
_Static_assert(offsetof(cyrinx_diag_session_step_record_t, effects) == 160, "step layout");
_Static_assert(sizeof(cyrinx_diag_session_commit_record_t) == CYRINX_DIAG_SESSION_COMMIT_RECORD_V1_SIZE,
               "commit");
_Static_assert(offsetof(cyrinx_diag_session_commit_record_t, changes) == 40, "commit layout");
_Static_assert(sizeof(cyrinx_diag_control_record_t) == CYRINX_DIAG_CONTROL_RECORD_V1_SIZE, "control size");
_Static_assert(offsetof(cyrinx_diag_control_record_t, payload_bytes) == 32, "control layout");
_Static_assert(sizeof(cyrinx_diag_route_entry_t) == 104, "route entry size");
_Static_assert(sizeof(cyrinx_diag_route_record_t) == CYRINX_DIAG_ROUTE_RECORD_V1_SIZE, "route size");

#define PR cyrinx_diag_profile_record_t
static const diag_field kProfileFields[] = {
    DIAG_U32(PR, usage),
    DIAG_U32(PR, profile.id),
    DIAG_U32(PR, profile.classification),
    DIAG_U32(PR, profile.modulation),
    DIAG_U32(PR, profile.code_rate),
    DIAG_F64(PR, profile.low_frequency_hz),
    DIAG_F64(PR, profile.high_frequency_hz),
    DIAG_U32(PR, profile.fft_size),
    DIAG_U32(PR, profile.cyclic_prefix),
    DIAG_U32(PR, profile.sample_rate),
    DIAG_U32(PR, profile.pilot_every),
    DIAG_U32(PR, profile.symbol_count),
    DIAG_U32(PR, profile.block_count),
    DIAG_F64(PR, profile.amplitude),
    DIAG_F64(PR, profile.clip_sigma),
    DIAG_F64(PR, profile.chirp_f0),
    DIAG_F64(PR, profile.chirp_f1),
    DIAG_BYTES(PR, profile.identity_sha256, 32),
    DIAG_U32(PR, profile.payload_scrambler),
    DIAG_U32(PR, profile.receiver),
};

#define BR cyrinx_diag_batch_record_t
static const diag_field kBatchFields[] = {
    DIAG_U32(BR, operation),
    DIAG_I32(BR, status),
    DIAG_U32(BR, result.profile_id),
    DIAG_U32(BR, result.selected_receiver),
    DIAG_U32(BR, result.selection_reason),
    DIAG_U32(BR, result.blocks_total),
    DIAG_U32(BR, result.blocks_ok),
    DIAG_U32(BR, result.block_validity_required),
    DIAG_U64(BR, result.payload_bytes_required),
    DIAG_U64(BR, result.logical_frame_samples),
    DIAG_U64(BR, result.logical_samples_decoded),
    DIAG_U64(BR, result.payload_bytes_produced),
    DIAG_U64(BR, result.samples_produced),
    DIAG_U32(BR, result.clipping_evidence),
    DIAG_U32(BR, result.nonfinite_evidence),
    DIAG_F64(BR, result.evm_rms),
    DIAG_F64(BR, result.primary_holdout_pilot_rms),
    DIAG_F64(BR, result.mrc_holdout_pilot_rms),
    DIAG_BYTES(BR, result.profile_identity_sha256, 32),
    DIAG_U64(BR, payload_bytes),
    DIAG_BYTES(BR, payload_sha256, 32),
    DIAG_U32(BR, payload_hashed),
    DIAG_U32(BR, mask_bits),
    DIAG_U32(BR, mask_truncated),
    DIAG_BLOB(BR, block_mask, mask_length, 64),
};

#define TE cyrinx_stream_tx_event_t
static const diag_field kTxEventFields[] = {
    DIAG_NAMED_U32("event_kind", TE, kind),
    DIAG_U32(TE, profile_id),
    DIAG_U64(TE, message),
    DIAG_NAMED_U64("event_sequence", TE, sequence),
    DIAG_U64(TE, sample_index),
    DIAG_U64(TE, rendered_first),
    DIAG_U64(TE, rendered_count),
    DIAG_U64(TE, frame_samples),
    DIAG_U32(TE, pre_kind),
    DIAG_U32(TE, pre_samples),
    DIAG_U32(TE, preamble_samples),
    DIAG_U32(TE, tail_samples),
};

#define TS cyrinx_stream_tx_snapshot_t
static const diag_field kTxSnapshotFields[] = {
    DIAG_U32(TS, render_state),       DIAG_U32(TS, queued_messages),    DIAG_U64(TS, samples_rendered),
    DIAG_U64(TS, active_message),     DIAG_U64(TS, queued_bytes),       DIAG_U64(TS, messages_accepted),
    DIAG_U64(TS, messages_completed), DIAG_U64(TS, messages_cancelled), DIAG_U64(TS, underrun_samples),
    DIAG_U64(TS, underrun_episodes),  DIAG_U64(TS, idle_samples),       DIAG_U64(TS, context_bytes),
    DIAG_U32(TS, prepared_in_use),    DIAG_U32(TS, events_pending),     DIAG_U32(TS, event_capacity),
    DIAG_U32(TS, max_frame_samples),  DIAG_U32(TS, max_payload_bytes),
};

#define EF cyrinx_diag_session_effect_t
static const diag_field kEffectFields[] = {
    DIAG_U32(EF, kind),          DIAG_U32(EF, flags),
    DIAG_U64(EF, epoch),         DIAG_U64(EF, token),
    DIAG_U64(EF, deadline),      DIAG_U32(EF, length),
    DIAG_U32(EF, control_class), DIAG_BYTES(EF, control_sha256, 32),
};

#define SS cyrinx_diag_session_step_record_t
static const diag_field kStepFields[] = {
    DIAG_U32(SS, input_kind),
    DIAG_I32(SS, input_status),
    DIAG_U64(SS, input_now),
    DIAG_U64(SS, input_epoch),
    DIAG_U64(SS, input_token),
    DIAG_U64(SS, input_handle),
    DIAG_U64(SS, input_value),
    DIAG_U32(SS, input_arg0),
    DIAG_U32(SS, input_arg1),
    DIAG_U64(SS, input_data_bytes),
    DIAG_BYTES(SS, input_data_sha256, 32),
    DIAG_U32(SS, input_data_hashed),
    DIAG_I32(SS, status),
    DIAG_U32(SS, reason),
    DIAG_U32(SS, disposition),
    DIAG_U32(SS, effect_count),
    DIAG_U32(SS, commit_count),
    DIAG_U64(SS, first_generation),
    DIAG_U64(SS, last_generation),
    DIAG_U64(SS, result_handle),
    DIAG_U64(SS, result_value),
    DIAG_GROUP(SS, effects, effect_count, CYRINX_SESSION_MAX_EFFECTS, cyrinx_diag_session_effect_t,
               kEffectFields),
};

#define CH cyrinx_session_change_t
static const diag_field kChangeFields[] = {
    DIAG_U32(CH, kind),   DIAG_U32(CH, state),  DIAG_U32(CH, reason),
    DIAG_U32(CH, detail), DIAG_U64(CH, handle), DIAG_U64(CH, value),
};

#define SC cyrinx_diag_session_commit_record_t
static const diag_field kCommitFields[] = {
    DIAG_U64(SC, epoch),
    DIAG_U64(SC, generation),
    DIAG_U64(SC, tick),
    DIAG_U32(SC, change_count),
    DIAG_U32(SC, changes_recorded),
    DIAG_GROUP(SC, changes, changes_recorded, CYRINX_DIAG_MAX_SESSION_CHANGES, cyrinx_session_change_t,
               kChangeFields),
};

#define CR cyrinx_diag_control_record_t
static const diag_field kControlFields[] = {
    DIAG_U32(CR, direction),     DIAG_U32(CR, geometry_id),   DIAG_U32(CR, message_class),
    DIAG_U32(CR, wire_version),  DIAG_I32(CR, status),        DIAG_U32(CR, payload_hashed),
    DIAG_U64(CR, payload_bytes), DIAG_U64(CR, frame_samples), DIAG_BYTES(CR, payload_sha256, 32),
};

#define RE cyrinx_diag_route_entry_t
static const diag_field kRouteEntryFields[] = {
    DIAG_TEXT(RE, key, key_length, CYRINX_DIAG_ROUTE_MAX_KEY_BYTES, DIAG_TEXT_KEY),
    DIAG_TEXT(RE, value, value_length, CYRINX_DIAG_ROUTE_MAX_VALUE_BYTES, DIAG_TEXT_UTF8),
};

#define RR cyrinx_diag_route_record_t
static const diag_field kRouteFields[] = {
    DIAG_U32(RR, pair_count),
    DIAG_GROUP(RR, pairs, pair_count, CYRINX_DIAG_ROUTE_MAX_PAIRS, cyrinx_diag_route_entry_t,
               kRouteEntryFields),
};

static bool finish_profile(void *decoded) {
    cyrinx_diag_profile_record_t *record = decoded;
    record->profile.struct_size = CYRINX_PROFILE_V2_SIZE;
    record->profile.abi_version = CYRINX_PROFILE_V2_ABI_VERSION;
    return true;
}

static bool all_zero(const uint8_t *bytes, size_t length) {
    uint8_t any = 0;
    for (size_t i = 0; i < length; ++i) {
        any |= bytes[i];
    }
    return any == 0u;
}

/* A payload that was not hashed has no length and no digest, as the recorder
 * writes it; anything else would carry a digest the producer never chose to
 * record. */
static bool absent_payload_ok(uint32_t hashed, uint64_t bytes, const uint8_t digest[32]) {
    return hashed == 1u || (hashed == 0u && bytes == 0u && all_zero(digest, 32));
}

static bool finish_batch(void *decoded) {
    cyrinx_diag_batch_record_t *record = decoded;
    record->result.struct_size = CYRINX_BATCH_RESULT_V1_SIZE;
    record->result.abi_version = CYRINX_BATCH_RESULT_ABI_VERSION;
    if (record->mask_bits > CYRINX_DIAG_MAX_MASK_BITS ||
        record->mask_length != (record->mask_bits + 7u) / 8u || record->mask_truncated > 1u ||
        !absent_payload_ok(record->payload_hashed, record->payload_bytes, record->payload_sha256)) {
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
    return record->change_count <= CYRINX_SESSION_MAX_CHANGES && record->changes_recorded == expected;
}

/* The most input data one session step takes: a message or a received bulk
 * frame, else one control message. */
static uint64_t step_data_max(uint32_t input_kind) {
    return input_kind == CYRINX_SESSION_INPUT_SEND || input_kind == CYRINX_SESSION_INPUT_BULK_RECEIVED
               ? CYRINX_SESSION_MAX_MESSAGE
               : CYRINX_SESSION_CONTROL_MAX;
}

/* A TX_BULK effect's length counts bytes the host reads from the engine; no
 * other effect carries more than its control bytes. */
static uint32_t effect_length_max(uint32_t effect_kind) {
    return effect_kind == CYRINX_SESSION_EFFECT_TX_BULK ? CYRINX_SESSION_MAX_MESSAGE
                                                        : CYRINX_SESSION_CONTROL_MAX;
}

static bool effect_hashed(uint32_t effect_kind, uint32_t length) {
    return effect_kind != CYRINX_SESSION_EFFECT_TX_BULK && length != 0u;
}

/* A bulk effect's bytes are not in the effect, so it has no digest. Versions before #182 was fixed hashed
 * the effect's empty control bytes instead when the length allowed; such records are still read. */
static bool bulk_digest_ok(const cyrinx_diag_session_effect_t *effect) {
    if (all_zero(effect->control_sha256, 32)) {
        return true;
    }
    uint8_t empty[CYRINX_SESSION_CONTROL_MAX] = {0};
    uint8_t digest[32];
    if (effect->length == 0u || effect->length > sizeof(empty)) {
        return false;
    }
    cyrinx_sha256(empty, effect->length, digest);
    return memcmp(digest, effect->control_sha256, sizeof(digest)) == 0;
}

static bool finish_step(void *decoded) {
    const cyrinx_diag_session_step_record_t *record = decoded;
    if (record->input_data_bytes > step_data_max(record->input_kind) ||
        !absent_payload_ok(record->input_data_hashed, record->input_data_bytes, record->input_data_sha256)) {
        return false;
    }
    for (uint32_t i = 0; i < record->effect_count; ++i) {
        const cyrinx_diag_session_effect_t *effect = &record->effects[i];
        if (effect->length > effect_length_max(effect->kind) ||
            (!effect_hashed(effect->kind, effect->length) && !bulk_digest_ok(effect))) {
            return false;
        }
    }
    return true;
}

static bool finish_control(void *decoded) {
    const cyrinx_diag_control_record_t *record = decoded;
    return absent_payload_ok(record->payload_hashed, record->payload_bytes, record->payload_sha256);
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
    {number, 1u, name, table, DIAG_COUNT(table), (uint32_t)sizeof(type), abi, finish}

static bool finish_none(void *decoded) {
    (void)decoded;
    return true;
}

const diag_kind cyrinx_diag_internal_subsystem_kinds[] = {
    KIND(CYRINX_DIAG_KIND_PROFILE, "profile", kProfileFields, cyrinx_diag_profile_record_t,
         CYRINX_DIAG_PROFILE_RECORD_ABI_VERSION, finish_profile),
    KIND(CYRINX_DIAG_KIND_BATCH, "batch", kBatchFields, cyrinx_diag_batch_record_t,
         CYRINX_DIAG_BATCH_RECORD_ABI_VERSION, finish_batch),
    KIND(CYRINX_DIAG_KIND_TX_EVENT, "tx_event", kTxEventFields, cyrinx_stream_tx_event_t,
         CYRINX_STREAM_TX_EVENT_ABI_VERSION, finish_none),
    KIND(CYRINX_DIAG_KIND_TX_SNAPSHOT, "tx_snapshot", kTxSnapshotFields, cyrinx_stream_tx_snapshot_t,
         CYRINX_STREAM_TX_SNAPSHOT_ABI_VERSION, finish_none),
    KIND(CYRINX_DIAG_KIND_SESSION_STEP, "session_step", kStepFields, cyrinx_diag_session_step_record_t,
         CYRINX_DIAG_SESSION_STEP_RECORD_ABI_VERSION, finish_step),
    KIND(CYRINX_DIAG_KIND_SESSION_COMMIT, "session_commit", kCommitFields,
         cyrinx_diag_session_commit_record_t, CYRINX_DIAG_SESSION_COMMIT_RECORD_ABI_VERSION, finish_commit),
    KIND(CYRINX_DIAG_KIND_CONTROL, "control", kControlFields, cyrinx_diag_control_record_t,
         CYRINX_DIAG_CONTROL_RECORD_ABI_VERSION, finish_control),
    KIND(CYRINX_DIAG_KIND_ROUTE, "route", kRouteFields, cyrinx_diag_route_record_t,
         CYRINX_DIAG_ROUTE_RECORD_ABI_VERSION, finish_route),
};

const size_t cyrinx_diag_internal_subsystem_kind_count =
    sizeof(cyrinx_diag_internal_subsystem_kinds) / sizeof(cyrinx_diag_internal_subsystem_kinds[0]);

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

cyrinx_abi_status_t cyrinx_diag_record_profile(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                               uint64_t time, uint32_t usage,
                                               const cyrinx_profile_v2_t *profile) {
    if (recorder == NULL || !cyrinx_diag_internal_time_ok(time_domain, time) ||
        usage > CYRINX_DIAG_PROFILE_USAGE_SESSION_ACTIVE ||
        !cyrinx_abi_accepts(profile, CYRINX_PROFILE_V2_SIZE, CYRINX_PROFILE_V2_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_profile_record_t *p = &cyrinx_diag_internal_staging(recorder)->profile;
    memset(p, 0, sizeof(*p));
    p->usage = usage;
    memcpy(&p->profile, profile, CYRINX_PROFILE_V2_SIZE);
    return cyrinx_diag_internal_emit(recorder, CYRINX_DIAG_KIND_PROFILE, time_domain, time, p);
}

cyrinx_abi_status_t cyrinx_diag_record_batch(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                             uint64_t time, uint32_t operation, cyrinx_abi_status_t status,
                                             const cyrinx_batch_result_t *result,
                                             const uint8_t *block_validity, size_t block_validity_len,
                                             const uint8_t *payload, size_t payload_len) {
    if (recorder == NULL || !cyrinx_diag_internal_time_ok(time_domain, time) ||
        (operation != CYRINX_DIAG_BATCH_DECODE && operation != CYRINX_DIAG_BATCH_ENCODE) ||
        !cyrinx_abi_accepts(result, CYRINX_BATCH_RESULT_V1_SIZE, CYRINX_BATCH_RESULT_ABI_VERSION) ||
        (block_validity == NULL && block_validity_len != 0u) || (payload == NULL && payload_len != 0u)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_batch_record_t *b = &cyrinx_diag_internal_staging(recorder)->batch;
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
    return cyrinx_diag_internal_emit(recorder, CYRINX_DIAG_KIND_BATCH, time_domain, time, b);
}

cyrinx_abi_status_t cyrinx_diag_record_tx_event(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                                uint64_t time, const cyrinx_stream_tx_event_t *event) {
    if (recorder == NULL || !cyrinx_diag_internal_time_ok(time_domain, time) ||
        !cyrinx_abi_accepts(event, CYRINX_STREAM_TX_EVENT_V1_SIZE, CYRINX_STREAM_TX_EVENT_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    return cyrinx_diag_internal_emit(recorder, CYRINX_DIAG_KIND_TX_EVENT, time_domain, time, event);
}

cyrinx_abi_status_t cyrinx_diag_record_tx_snapshot(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                                   uint64_t time,
                                                   const cyrinx_stream_tx_snapshot_t *snapshot) {
    if (recorder == NULL || !cyrinx_diag_internal_time_ok(time_domain, time) ||
        !cyrinx_abi_accepts(snapshot, CYRINX_STREAM_TX_SNAPSHOT_V1_SIZE,
                            CYRINX_STREAM_TX_SNAPSHOT_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    return cyrinx_diag_internal_emit(recorder, CYRINX_DIAG_KIND_TX_SNAPSHOT, time_domain, time, snapshot);
}

cyrinx_abi_status_t cyrinx_diag_record_session_step(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                                    uint64_t time, const cyrinx_session_input_t *input,
                                                    const cyrinx_session_step_result_t *result) {
    if (recorder == NULL || !cyrinx_diag_internal_time_ok(time_domain, time) ||
        !cyrinx_abi_accepts(input, CYRINX_SESSION_INPUT_V3_SIZE, CYRINX_SESSION_ABI_VERSION) ||
        !cyrinx_abi_accepts(result, CYRINX_SESSION_STEP_RESULT_V3_SIZE, CYRINX_SESSION_ABI_VERSION) ||
        result->effect_count > CYRINX_SESSION_MAX_EFFECTS || input->data_len > step_data_max(input->kind) ||
        (input->data == NULL && input->data_len != 0u)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    for (uint32_t i = 0; i < result->effect_count; ++i) {
        if (result->effects[i].length > effect_length_max(result->effects[i].kind)) {
            return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
        }
    }
    cyrinx_diag_session_step_record_t *s = &cyrinx_diag_internal_staging(recorder)->step;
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
    hash_payload(input->data, (size_t)input->data_len, &s->input_data_bytes, s->input_data_sha256,
                 &s->input_data_hashed);
    s->status = result->status;
    s->reason = result->reason;
    s->disposition = result->disposition;
    s->effect_count = result->effect_count;
    s->first_generation = result->first_generation;
    s->last_generation = result->last_generation;
    s->result_handle = result->handle;
    s->result_value = result->value;
    s->commit_count = result->commit_count;
    for (uint32_t i = 0; i < result->effect_count; ++i) {
        const cyrinx_session_effect_t *from = &result->effects[i];
        cyrinx_diag_session_effect_t *to = &s->effects[i];
        to->kind = from->kind;
        to->flags = from->flags;
        to->epoch = from->epoch;
        to->token = from->token;
        to->deadline = from->deadline;
        to->length = from->length;
        to->control_class = from->control_class;
        if (effect_hashed(from->kind, from->length)) {
            cyrinx_sha256(from->control, from->length, to->control_sha256);
        }
    }
    return cyrinx_diag_internal_emit(recorder, CYRINX_DIAG_KIND_SESSION_STEP, time_domain, time, s);
}

/* Identities travel in beacons: an ephemeral wire id and role nonce would let
 * a reader rebuild a transmitted or received beacon. Keep a change's kind,
 * state, reason and handle; keep a lifecycle change whole and a peer
 * observation's update bits and advertised flags (detail); zero every other
 * value and detail, including those of change kinds this file does not know. */
static void redact_change(cyrinx_session_change_t *change) {
    switch (change->kind) {
    case CYRINX_SESSION_CHANGE_LIFECYCLE:
        return;
    case CYRINX_SESSION_CHANGE_PEER_FOUND:
    case CYRINX_SESSION_CHANGE_PEER_UPDATED:
        change->value &= ~UINT64_C(0xFFFFFFFFFFFF); /* wire id and nonce */
        return;
    default:
        change->value = 0;
        change->detail = 0;
        return;
    }
}

bool cyrinx_diag_internal_commit_redacted(const cyrinx_diag_session_commit_record_t *commit) {
    for (uint32_t i = 0; i < commit->changes_recorded && i < CYRINX_DIAG_MAX_SESSION_CHANGES; ++i) {
        cyrinx_session_change_t copy = commit->changes[i];
        redact_change(&copy);
        if (memcmp(&copy, &commit->changes[i], sizeof(copy)) != 0) {
            return false;
        }
    }
    return true;
}

cyrinx_abi_status_t cyrinx_diag_record_session_commit(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                                      uint64_t time, const cyrinx_session_event_t *event) {
    if (recorder == NULL || !cyrinx_diag_internal_time_ok(time_domain, time) ||
        !cyrinx_abi_accepts(event, CYRINX_SESSION_EVENT_V2_SIZE, CYRINX_SESSION_ABI_VERSION) ||
        event->change_count > CYRINX_SESSION_MAX_CHANGES) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_session_commit_record_t *c = &cyrinx_diag_internal_staging(recorder)->commit;
    memset(c, 0, sizeof(*c));
    c->epoch = event->epoch;
    c->generation = event->generation;
    c->tick = event->tick;
    c->change_count = event->change_count;
    c->changes_recorded = event->change_count < CYRINX_DIAG_MAX_SESSION_CHANGES
                              ? event->change_count
                              : CYRINX_DIAG_MAX_SESSION_CHANGES;
    for (uint32_t i = 0; i < c->changes_recorded; ++i) {
        c->changes[i] = event->changes[i];
        redact_change(&c->changes[i]);
    }
    return cyrinx_diag_internal_emit(recorder, CYRINX_DIAG_KIND_SESSION_COMMIT, time_domain, time, c);
}

cyrinx_abi_status_t cyrinx_diag_record_control(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                               uint64_t time, uint32_t direction, uint32_t geometry_id,
                                               uint32_t message_class, uint32_t wire_version,
                                               cyrinx_abi_status_t status, uint64_t frame_samples,
                                               const uint8_t *payload, size_t payload_len) {
    if (recorder == NULL || !cyrinx_diag_internal_time_ok(time_domain, time) ||
        (direction != CYRINX_DIAG_DIRECTION_TRANSMIT && direction != CYRINX_DIAG_DIRECTION_RECEIVE) ||
        (payload == NULL && payload_len != 0u)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_control_record_t *c = &cyrinx_diag_internal_staging(recorder)->control;
    memset(c, 0, sizeof(*c));
    c->direction = direction;
    c->geometry_id = geometry_id;
    c->message_class = message_class;
    c->wire_version = wire_version;
    c->status = status;
    c->frame_samples = frame_samples;
    hash_payload(payload, payload_len, &c->payload_bytes, c->payload_sha256, &c->payload_hashed);
    return cyrinx_diag_internal_emit(recorder, CYRINX_DIAG_KIND_CONTROL, time_domain, time, c);
}

cyrinx_abi_status_t cyrinx_diag_record_route(cyrinx_diag_recorder_t *recorder, uint32_t time_domain,
                                             uint64_t time, const cyrinx_diag_route_pair_t *pairs,
                                             uint32_t pair_count) {
    if (recorder == NULL || !cyrinx_diag_internal_time_ok(time_domain, time) ||
        pair_count > CYRINX_DIAG_ROUTE_MAX_PAIRS || (pairs == NULL && pair_count != 0u)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_route_record_t *route = &cyrinx_diag_internal_staging(recorder)->route;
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
    return cyrinx_diag_internal_emit(recorder, CYRINX_DIAG_KIND_ROUTE, time_domain, time, route);
}
