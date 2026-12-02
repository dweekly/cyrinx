/* Cyrinx 3.0 diagnostic bundle JSON export (C3-26). See cyrinx/cyrinx_diag_bundle.h.
 *
 * A small deterministic writer: fixed key order, no whitespace except a final
 * newline, integers in decimal, doubles with 17 significant digits (and the
 * strings "NaN", "Infinity" and "-Infinity" for values JSON cannot hold),
 * byte arrays as lowercase hex. Field names come from the same tables that
 * encode and decode the records. Every byte it reads has been through the
 * bundle parser first, and the output's length is computed whether or not it
 * fits, so a size query costs one pass.
 */
#include "cyrinx/cyrinx_diag_bundle.h"

#include <math.h>
#include <stdio.h>
#include <string.h>

#include "cyrinx_diag_internal.h"

typedef struct {
    uint8_t *out;
    size_t cap;
    uint64_t pos; /* the output's length so far, counted even past cap */
} json_writer;

static void put(json_writer *w, const char *text, size_t length) {
    if (w->out != NULL && w->pos <= w->cap && w->cap - w->pos >= length) {
        memcpy(w->out + w->pos, text, length);
    }
    w->pos += length; /* bounded: a bundle is at most CYRINX_DIAG_BUNDLE_MAX_BYTES */
}

static void put_text(json_writer *w, const char *text) {
    put(w, text, strlen(text));
}

static void put_u64(json_writer *w, uint64_t value) {
    char digits[20];
    size_t n = 0;
    do {
        digits[n++] = (char)('0' + value % 10u);
        value /= 10u;
    } while (value != 0u);
    char text[20];
    for (size_t i = 0; i < n; ++i) {
        text[i] = digits[n - 1 - i];
    }
    put(w, text, n);
}

static void put_i64(json_writer *w, int64_t value) {
    if (value < 0) {
        put(w, "-", 1);
        put_u64(w, (uint64_t)0 - (uint64_t)value);
    } else {
        put_u64(w, (uint64_t)value);
    }
}

static void put_hex(json_writer *w, const uint8_t *bytes, size_t length) {
    static const char kHex[] = "0123456789abcdef";
    put(w, "\"", 1);
    for (size_t i = 0; i < length; ++i) {
        char pair[2] = {kHex[bytes[i] >> 4], kHex[bytes[i] & 15u]};
        put(w, pair, 2);
    }
    put(w, "\"", 1);
}

/* The text was validated as UTF-8 without control characters by the decoder;
 * quotes and backslashes are escaped, anything below 0x20 defensively too. */
static void put_string(json_writer *w, const uint8_t *text, size_t length) {
    put(w, "\"", 1);
    for (size_t i = 0; i < length; ++i) {
        uint8_t c = text[i];
        if (c == '"' || c == '\\') {
            char escaped[2] = {'\\', (char)c};
            put(w, escaped, 2);
        } else if (c < 0x20u) {
            char escaped[7];
            (void)snprintf(escaped, sizeof(escaped), "\\u%04x", c);
            put(w, escaped, 6);
        } else {
            put(w, (const char *)&text[i], 1);
        }
    }
    put(w, "\"", 1);
}

static void put_double(json_writer *w, double value) {
    if (isnan(value)) {
        put_text(w, "\"NaN\"");
        return;
    }
    if (isinf(value)) {
        put_text(w, value > 0 ? "\"Infinity\"" : "\"-Infinity\"");
        return;
    }
    char text[64];
    int n = snprintf(text, sizeof(text), "%.17g", value);
    if (n <= 0 || (size_t)n >= sizeof(text)) {
        put_text(w, "null");
        return;
    }
    /* snprintf writes the decimal point of the calling thread's locale, which
     * can be several bytes (U+066B in Arabic locales). "%.17g" otherwise
     * writes only ASCII digits, signs and 'e', so the one run of any other
     * bytes, before the exponent, is the decimal point: it becomes '.'. No
     * locale state is read, so concurrent exports in other locales cannot
     * change the result. */
    char number[64];
    size_t out = 0;
    bool seen_point = false;
    bool seen_exponent = false;
    for (size_t i = 0; i < (size_t)n;) {
        char c = text[i];
        if ((c >= '0' && c <= '9') || c == '-' || c == '+' || c == 'e') {
            seen_exponent = seen_exponent || c == 'e';
            number[out++] = c;
            i += 1u;
            continue;
        }
        if (seen_point || seen_exponent) {
            put_text(w, "null");
            return;
        }
        while (i < (size_t)n &&
               !((text[i] >= '0' && text[i] <= '9') || text[i] == '-' || text[i] == '+' || text[i] == 'e')) {
            i += 1u;
        }
        number[out++] = '.';
        seen_point = true;
    }
    put(w, number, out);
}

static void put_key(json_writer *w, const char *key, bool *first) {
    if (!*first) {
        put(w, ",", 1);
    }
    *first = false;
    put(w, "\"", 1);
    put_text(w, key);
    put(w, "\":", 2);
}

static void put_fields(json_writer *w, const diag_field *fields, uint32_t count, const uint8_t *src) {
    bool first = true;
    put(w, "{", 1);
    for (uint32_t f = 0; f < count; ++f) {
        const diag_field *field = &fields[f];
        const uint8_t *value = src + field->offset;
        put_key(w, field->name, &first);
        uint32_t length;
        switch (field->type) {
        case DIAG_F_U32: {
            uint32_t v;
            memcpy(&v, value, 4);
            put_u64(w, v);
            break;
        }
        case DIAG_F_I32: {
            int32_t v;
            memcpy(&v, value, 4);
            put_i64(w, v);
            break;
        }
        case DIAG_F_U64: {
            uint64_t v;
            memcpy(&v, value, 8);
            put_u64(w, v);
            break;
        }
        case DIAG_F_F64: {
            double v;
            memcpy(&v, value, 8);
            put_double(w, v);
            break;
        }
        case DIAG_F_BYTES:
            put_hex(w, value, field->capacity);
            break;
        case DIAG_F_TEXT:
            memcpy(&length, src + field->length_offset, 4);
            put_string(w, value, length <= field->capacity ? length : 0u);
            break;
        case DIAG_F_BLOB:
            memcpy(&length, src + field->length_offset, 4);
            put_hex(w, value, length <= field->capacity ? length : 0u);
            break;
        case DIAG_F_GROUP:
            memcpy(&length, src + field->length_offset, 4);
            put(w, "[", 1);
            for (uint32_t i = 0; i < length && i < field->capacity; ++i) {
                if (i != 0u) {
                    put(w, ",", 1);
                }
                put_fields(w, field->fields, field->field_count, value + (size_t)i * field->stride);
            }
            put(w, "]", 1);
            break;
        default:
            put_text(w, "null");
            break;
        }
    }
    put(w, "}", 1);
}

static const char *time_domain_name(uint32_t domain) {
    switch (domain) {
    case CYRINX_DIAG_TIME_NONE:
        return "none";
    case CYRINX_DIAG_TIME_SAMPLE_CLOCK:
        return "sample_clock";
    case CYRINX_DIAG_TIME_SESSION_TICK:
        return "session_tick";
    default:
        return NULL;
    }
}

static void put_record(json_writer *w, const uint8_t *records, size_t length,
                       const cyrinx_diag_record_view_t *view) {
    bool first = true;
    put(w, "{", 1);
    put_key(w, "sequence", &first);
    put_u64(w, view->sequence);
    put_key(w, "kind", &first);
    put_u64(w, view->kind);
    put_key(w, "kind_name", &first);
    const char *name = cyrinx_diag_kind_name(view->kind);
    if (name != NULL) {
        put_string(w, (const uint8_t *)name, strlen(name));
    } else {
        put_text(w, "null");
    }
    put_key(w, "schema_version", &first);
    put_u64(w, view->schema_version);
    put_key(w, "time_domain", &first);
    const char *domain = time_domain_name(view->time_domain);
    if (domain != NULL) {
        put_string(w, (const uint8_t *)domain, strlen(domain));
    } else {
        put_u64(w, view->time_domain);
    }
    put_key(w, "time", &first);
    put_u64(w, view->time);
    put_key(w, "source_id", &first);
    put_u64(w, view->source_id);
    put_key(w, "flags", &first);
    put_u64(w, view->flags);
    put_key(w, "payload_bytes", &first);
    put_u64(w, view->payload_bytes);
    put_key(w, "fields", &first);
    const diag_kind *kind = cyrinx_diag_internal_kind(view->kind);
    diag_any_record decoded;
    if (kind != NULL) {
        memset(&decoded, 0, sizeof(decoded));
        memcpy(&decoded, &kind->struct_size, 4);
        memcpy((uint8_t *)&decoded + 4, &kind->struct_abi, 4);
    }
    bool shown =
        kind != NULL && cyrinx_diag_decode(records, length, view, view->kind, &decoded) == CYRINX_STATUS_OK;
    if (shown && view->kind == CYRINX_DIAG_KIND_SESSION_COMMIT &&
        !cyrinx_diag_internal_commit_redacted(&decoded.commit)) {
        shown = false; /* carries an identity the recorder removes: show only the digest */
    }
    if (shown) {
        put_fields(w, kind->fields, kind->field_count, (const uint8_t *)&decoded);
    } else {
        /* An unknown kind, a record that does not decode, or a session commit
         * still carrying an identity: its payload is not
         * shown, only its digest. */
        put_text(w, "null");
        put_key(w, "payload_sha256", &first);
        uint8_t digest[32];
        cyrinx_sha256(records + view->payload_offset, view->payload_bytes, digest);
        put_hex(w, digest, 32);
    }
    put(w, "}", 1);
}

static void put_bool(json_writer *w, bool value) {
    put_text(w, value ? "true" : "false");
}

/* One pass over a bundle that cyrinx_diag_bundle_open accepted. */
static void write_bundle_json(json_writer *w, const uint8_t *data, size_t length,
                              const cyrinx_diag_bundle_info_t *info,
                              const cyrinx_diag_bundle_manifest_t *manifest) {
    bool first = true;
    put(w, "{", 1);
    put_key(w, "format", &first);
    put_text(w, "\"cyrinx-diagnostic-bundle\"");
    put_key(w, "format_major", &first);
    put_u64(w, info->format_major);
    put_key(w, "format_minor", &first);
    put_u64(w, info->format_minor);
    put_key(w, "contains_raw", &first);
    put_bool(w, (info->flags & CYRINX_DIAG_BUNDLE_FLAG_CONTAINS_RAW) != 0u);
    put_key(w, "total_bytes", &first);
    put_u64(w, info->total_bytes);
    put_key(w, "bundle_sha256", &first);
    put_hex(w, info->bundle_sha256, 32);
    put_key(w, "skipped_sections", &first);
    put_u64(w, info->skipped_sections);
    put_key(w, "manifest", &first);
    put_fields(w, cyrinx_diag_internal_manifest.fields, cyrinx_diag_internal_manifest.field_count,
               (const uint8_t *)manifest);
    put_key(w, "sources", &first);
    put(w, "[", 1);
    for (uint32_t s = 0; s < info->source_count; ++s) {
        size_t offset = 0;
        size_t records_length = 0;
        if (cyrinx_diag_bundle_records(data, length, s, &offset, &records_length) != CYRINX_STATUS_OK) {
            continue; /* not reached for an opened bundle */
        }
        const uint8_t *records = data + offset;
        bool source_first = true;
        put(w, s == 0u ? "{" : ",{", s == 0u ? 1u : 2u);
        put_key(w, "source_index", &source_first);
        put_u64(w, s);
        put_key(w, "source_id", &source_first);
        put_u64(w, manifest->sources[s].source_id);
        put_key(w, "records", &source_first);
        put(w, "[", 1);
        size_t at = 0;
        bool record_first = true;
        for (;;) {
            cyrinx_diag_record_view_t view;
            memset(&view, 0, sizeof(view));
            view.struct_size = CYRINX_DIAG_RECORD_VIEW_V1_SIZE;
            view.abi_version = CYRINX_DIAG_RECORD_VIEW_ABI_VERSION;
            if (cyrinx_diag_next_record(records, records_length, &at, &view) != CYRINX_STATUS_OK) {
                break; /* the end: open proved the records whole */
            }
            if (!record_first) {
                put(w, ",", 1);
            }
            record_first = false;
            put_record(w, records, records_length, &view);
        }
        put(w, "]}", 2);
    }
    put(w, "]", 1);
    put_key(w, "raw_sections", &first);
    put(w, "[", 1);
    for (uint32_t r = 0; r < info->raw_count; ++r) {
        cyrinx_diag_raw_info_t raw;
        memset(&raw, 0, sizeof(raw));
        raw.struct_size = CYRINX_DIAG_RAW_INFO_V1_SIZE;
        raw.abi_version = CYRINX_DIAG_RAW_INFO_ABI_VERSION;
        if (cyrinx_diag_bundle_raw(data, length, r, &raw) != CYRINX_STATUS_OK) {
            continue;
        }
        bool raw_first = true;
        put(w, r == 0u ? "{" : ",{", r == 0u ? 1u : 2u);
        put_key(w, "content", &raw_first);
        put_u64(w, raw.content);
        put_key(w, "source_id", &raw_first);
        put_u64(w, raw.source_id);
        put_key(w, "start", &raw_first);
        put_u64(w, raw.start);
        put_key(w, "channels", &raw_first);
        put_u64(w, raw.channels);
        put_key(w, "sample_rate", &raw_first);
        put_u64(w, raw.sample_rate);
        put_key(w, "bytes", &raw_first);
        put_u64(w, raw.length);
        put_key(w, "sha256", &raw_first);
        put_hex(w, raw.sha256, 32);
        put(w, "}", 1);
    }
    put(w, "]}\n", 3);
}

/* True when [a, a + a_len) and [b, b + b_len) share a byte; ends saturate
 * instead of wrapping. */
static bool ranges_overlap(const void *a, size_t a_len, const void *b, size_t b_len) {
    const uintptr_t a0 = (uintptr_t)a;
    const uintptr_t b0 = (uintptr_t)b;
    const uintptr_t a1 = a_len > UINTPTR_MAX - a0 ? UINTPTR_MAX : a0 + a_len;
    const uintptr_t b1 = b_len > UINTPTR_MAX - b0 ? UINTPTR_MAX : b0 + b_len;
    return a_len != 0u && b_len != 0u && a0 < b1 && b0 < a1;
}

cyrinx_abi_status_t cyrinx_diag_bundle_to_json(const uint8_t *data, size_t length, uint8_t *out,
                                               size_t out_capacity, size_t *out_bytes) {
    if (data == NULL || out_bytes == NULL || (out == NULL && out_capacity != 0u)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    /* The bundle is reread while the export is written, so the output may not
     * share a byte with it. */
    if (out != NULL && ranges_overlap(data, length, out, out_capacity)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    cyrinx_diag_bundle_info_t info;
    memset(&info, 0, sizeof(info));
    info.struct_size = CYRINX_DIAG_BUNDLE_INFO_V1_SIZE;
    info.abi_version = CYRINX_DIAG_BUNDLE_INFO_ABI_VERSION;
    cyrinx_abi_status_t status = cyrinx_diag_bundle_open(data, length, &info);
    if (status != CYRINX_STATUS_OK) {
        return status;
    }
    cyrinx_diag_bundle_manifest_t manifest;
    memset(&manifest, 0, sizeof(manifest));
    manifest.struct_size = CYRINX_DIAG_BUNDLE_MANIFEST_V1_SIZE;
    manifest.abi_version = CYRINX_DIAG_BUNDLE_MANIFEST_ABI_VERSION;
    status = cyrinx_diag_bundle_manifest(data, length, &manifest);
    if (status != CYRINX_STATUS_OK) {
        return status;
    }
    /* Measure first, so a refused call writes nothing but the size. */
    json_writer measure = {NULL, 0u, 0u};
    write_bundle_json(&measure, data, length, &info, &manifest);
    if (measure.pos > CYRINX_DIAG_JSON_MAX_BYTES) {
        return CYRINX_STATUS_ERR_UNSUPPORTED;
    }
    if (out == NULL || out_capacity < measure.pos) {
        *out_bytes = (size_t)measure.pos;
        return CYRINX_STATUS_ERR_BUFFER_TOO_SMALL;
    }
    json_writer w = {out, out_capacity, 0u};
    write_bundle_json(&w, data, length, &info, &manifest);
    *out_bytes = (size_t)w.pos;
    return CYRINX_STATUS_OK;
}
