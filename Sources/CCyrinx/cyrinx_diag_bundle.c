/* Cyrinx 3.0 diagnostic support bundles (C3-26). See cyrinx/cyrinx_diag_bundle.h.
 *
 * Every length read from a bundle is a 64-bit value compared against the bytes
 * that remain before it is used, so no length can carry a read past the
 * buffer, and no sum of lengths is formed that could wrap: positions only
 * advance by a length already proved to fit.
 */
#include "cyrinx/cyrinx_diag_bundle.h"

#include <string.h>

#include "cyrinx_diag_internal.h"
#include "cyrinx_version_internal.h"

_Static_assert(sizeof(cyrinx_diag_bundle_source_t) == CYRINX_DIAG_BUNDLE_SOURCE_SIZE, "source size");
_Static_assert(offsetof(cyrinx_diag_bundle_source_t, counters) == 16, "source layout");
_Static_assert(sizeof(cyrinx_diag_raw_section_t) == CYRINX_DIAG_RAW_SECTION_SIZE, "raw section size");
_Static_assert(offsetof(cyrinx_diag_raw_section_t, start) == 24, "raw section layout");
_Static_assert(sizeof(cyrinx_diag_bundle_info_t) == CYRINX_DIAG_BUNDLE_INFO_V1_SIZE, "info size");
_Static_assert(offsetof(cyrinx_diag_bundle_info_t, content_sha256) == 64, "info layout");
_Static_assert(sizeof(cyrinx_diag_bundle_source_summary_t) == 104, "source summary size");
_Static_assert(sizeof(cyrinx_diag_bundle_manifest_t) == CYRINX_DIAG_BUNDLE_MANIFEST_V1_SIZE, "manifest size");
_Static_assert(offsetof(cyrinx_diag_bundle_manifest_t, sources) == 248, "manifest layout");
_Static_assert(sizeof(cyrinx_diag_raw_info_t) == CYRINX_DIAG_RAW_INFO_V1_SIZE, "raw info size");
_Static_assert(offsetof(cyrinx_diag_raw_info_t, sha256) == 48, "raw info layout");
_Static_assert(CYRINX_DIAG_BUNDLE_MAX_BYTES <= SIZE_MAX, "a bundle fits in size_t");

#define RAW_BODY_PREFIX 24u
#define RECORDS_BODY_PREFIX 8u
#define MANIFEST_MAX_BYTES 2048u

/* ---------------- Manifest codec ---------------- */

#define SM cyrinx_diag_bundle_source_summary_t
static const diag_field kSourceFields[] = {
    DIAG_U32(SM, source_id),
    DIAG_U32(SM, ring_bytes),
    DIAG_U64(SM, records_in_bundle),
    DIAG_U64(SM, first_sequence),
    DIAG_U64(SM, last_sequence),
    DIAG_U64(SM, next_sequence),
    DIAG_U64(SM, records_written),
    DIAG_U64(SM, records_dropped),
    DIAG_U64(SM, bytes_dropped),
    DIAG_U64(SM, records_drained),
    DIAG_U64(SM, records_discarded),
    DIAG_U64(SM, first_dropped_sequence),
    DIAG_U64(SM, last_dropped_sequence),
    DIAG_U64(SM, ring_high_water_bytes),
};

#define MF cyrinx_diag_bundle_manifest_t
static const diag_field kManifestFields[] = {
    DIAG_U32(MF, record_format_version),
    DIAG_U32(MF, source_count),
    DIAG_U32(MF, raw_count),
    DIAG_U64(MF, record_count),
    DIAG_U64(MF, records_dropped),
    DIAG_BYTES(MF, content_sha256, 32),
    DIAG_TEXT(MF, library_version, library_version_length, CYRINX_DIAG_LIBRARY_VERSION_MAX_BYTES,
              DIAG_TEXT_UTF8),
    DIAG_TEXT(MF, source_revision, source_revision_length, CYRINX_DIAG_SOURCE_REVISION_MAX_BYTES,
              DIAG_TEXT_UTF8),
    DIAG_GROUP(MF, sources, source_count, CYRINX_DIAG_BUNDLE_MAX_SOURCES, cyrinx_diag_bundle_source_summary_t,
               kSourceFields),
};

static bool finish_manifest(void *decoded) {
    const cyrinx_diag_bundle_manifest_t *m = decoded;
    return m->source_count >= 1u && m->raw_count <= CYRINX_DIAG_BUNDLE_MAX_RAW_SECTIONS;
}

const diag_kind cyrinx_diag_internal_manifest = {
    0u,
    1u,
    "manifest",
    kManifestFields,
    (uint32_t)(sizeof(kManifestFields) / sizeof(kManifestFields[0])),
    (uint32_t)sizeof(cyrinx_diag_bundle_manifest_t),
    CYRINX_DIAG_BUNDLE_MANIFEST_ABI_VERSION,
    finish_manifest,
};

/* Raw metadata a reader and the writer both accept. A content kind this
 * library does not know is accepted by a reader (a later writer may add one)
 * but never written. */
static bool raw_meta_ok(uint32_t content, uint32_t channels, uint32_t sample_rate, uint64_t length,
                        bool reading) {
    if (length > CYRINX_DIAG_BUNDLE_MAX_RAW_BYTES) {
        return false;
    }
    if (content == CYRINX_DIAG_RAW_PCM_F32LE) {
        return (channels == 1u || channels == 2u) && sample_rate != 0u && length % (4u * channels) == 0u;
    }
    if (content == CYRINX_DIAG_RAW_PAYLOAD) {
        return channels == 0u && sample_rate == 0u;
    }
    return reading;
}

static bool has_source(const cyrinx_diag_bundle_manifest_t *m, uint32_t source_id) {
    for (uint32_t i = 0; i < m->source_count; ++i) {
        if (m->sources[i].source_id == source_id) {
            return true;
        }
    }
    return false;
}

/* ---------------- Parsing ---------------- */

/* Walk whole records in data[offset, offset + length): count them, check each
 * belongs to `source_id`, and record the first and last sequence numbers,
 * which must increase. */
/* Whether a source's counters can have been read after the drain that gave its `count` records, numbered
 * `first` to `last`: every sequence number up to the last had by then been drained, discarded or dropped.
 * Only a number from the first dropped one on, and not among these records, can have been dropped. */
static bool counters_cover(const cyrinx_diag_bundle_source_summary_t *source, uint64_t count, uint64_t first,
                           uint64_t last) {
    uint64_t gone = source->records_drained;
    uint64_t dropped = 0;
    if (source->records_dropped > 0 && source->first_dropped_sequence <= last) {
        const uint64_t from = source->first_dropped_sequence;
        /* At least so many of the records are numbered from there on, the last one among them. */
        const uint64_t before = from > first ? from - first : 0u;
        const uint64_t held = count > before ? count - before : 1u;
        const uint64_t room = last - from + 1u - held;
        dropped = source->records_dropped > room ? room : source->records_dropped;
    }
    const uint64_t others[2] = {source->records_discarded, dropped};
    for (int i = 0; i < 2; ++i) {
        gone = others[i] > UINT64_MAX - gone ? UINT64_MAX : gone + others[i];
    }
    return count <= source->records_drained && last <= gone && (count == 0u || last < source->next_sequence);
}

static bool walk_records(const uint8_t *data, uint64_t length, uint32_t source_id, uint64_t *out_count,
                         uint64_t *out_first, uint64_t *out_last) {
    size_t offset = 0;
    uint64_t count = 0;
    uint64_t previous = 0;
    *out_first = 0;
    for (;;) {
        cyrinx_diag_record_view_t view;
        memset(&view, 0, sizeof(view));
        view.struct_size = CYRINX_DIAG_RECORD_VIEW_V1_SIZE;
        view.abi_version = CYRINX_DIAG_RECORD_VIEW_ABI_VERSION;
        cyrinx_abi_status_t status = cyrinx_diag_next_record(data, (size_t)length, &offset, &view);
        if (status == CYRINX_STATUS_ERR_NOT_FOUND) {
            break;
        }
        if (status != CYRINX_STATUS_OK || view.source_id != source_id || view.sequence <= previous) {
            return false;
        }
        if (count == 0u) {
            *out_first = view.sequence;
        }
        previous = view.sequence;
        count += 1u;
    }
    *out_count = count;
    *out_last = previous;
    return true;
}

/* Validate the structure of a bundle and, when verify_hashes is set, every
 * hash. Fills `out`. Returns OK, UNSUPPORTED or ERR_DECODE. */
static cyrinx_abi_status_t parse(const uint8_t *data, size_t length, bool verify_hashes,
                                 diag_parsed_bundle *out) {
    memset(out, 0, sizeof(*out));
    const uint64_t total = length;
    if (total < (uint64_t)CYRINX_DIAG_BUNDLE_HEADER_BYTES + CYRINX_DIAG_BUNDLE_TRAILER_BYTES ||
        total > CYRINX_DIAG_BUNDLE_MAX_BYTES || memcmp(data, CYRINX_DIAG_BUNDLE_MAGIC, 8) != 0) {
        return CYRINX_STATUS_ERR_DECODE;
    }
    uint32_t major = cyrinx_diag_get_u16(data + 8);
    uint32_t minor = cyrinx_diag_get_u16(data + 10);
    if (major != CYRINX_DIAG_BUNDLE_FORMAT_MAJOR) {
        return major > CYRINX_DIAG_BUNDLE_FORMAT_MAJOR ? CYRINX_STATUS_ERR_UNSUPPORTED
                                                       : CYRINX_STATUS_ERR_DECODE;
    }
    uint64_t header_bytes = cyrinx_diag_get_u32(data + 12);
    uint64_t total_bytes = cyrinx_diag_get_u64(data + 16);
    uint32_t section_count = cyrinx_diag_get_u32(data + 24);
    uint32_t flags = cyrinx_diag_get_u32(data + 28);
    const uint64_t end = total - CYRINX_DIAG_BUNDLE_TRAILER_BYTES; /* sections end here */
    if (total_bytes != total || header_bytes < CYRINX_DIAG_BUNDLE_HEADER_BYTES || header_bytes > end ||
        section_count == 0u || section_count > CYRINX_DIAG_BUNDLE_MAX_SECTIONS) {
        return CYRINX_STATUS_ERR_DECODE;
    }
    if (verify_hashes) {
        uint8_t digest[32];
        cyrinx_sha256(data, (size_t)end, digest);
        if (memcmp(digest, data + end, 32) != 0) {
            return CYRINX_STATUS_ERR_DECODE;
        }
    }

    uint8_t digests[CYRINX_DIAG_BUNDLE_MAX_SOURCES][32];
    uint32_t records_seen = 0;
    uint32_t raw_seen = 0;
    uint64_t record_total = 0;
    uint64_t position = header_bytes;
    for (uint32_t index = 0; index < section_count; ++index) {
        if (end - position < CYRINX_DIAG_BUNDLE_SECTION_HEADER_BYTES) {
            return CYRINX_STATUS_ERR_DECODE;
        }
        const uint8_t *h = data + position;
        uint32_t type = cyrinx_diag_get_u32(h);
        uint32_t section_flags = cyrinx_diag_get_u32(h + 4);
        uint64_t body_length = cyrinx_diag_get_u64(h + 8);
        uint64_t body_at = position + CYRINX_DIAG_BUNDLE_SECTION_HEADER_BYTES;
        if (body_length > end - body_at) {
            return CYRINX_STATUS_ERR_DECODE;
        }
        const uint8_t *body = data + body_at;
        if (verify_hashes) {
            uint8_t digest[32];
            cyrinx_sha256(body, (size_t)body_length, digest);
            if (memcmp(digest, h + 16, 32) != 0) {
                return CYRINX_STATUS_ERR_DECODE;
            }
        }
        if ((index == 0u) != (type == CYRINX_DIAG_SECTION_MANIFEST)) {
            return CYRINX_STATUS_ERR_DECODE; /* the manifest is first, and only first */
        }
        const cyrinx_diag_bundle_manifest_t *m = &out->manifest;
        if (type == CYRINX_DIAG_SECTION_MANIFEST) {
            out->manifest.struct_size = CYRINX_DIAG_BUNDLE_MANIFEST_V1_SIZE;
            out->manifest.abi_version = CYRINX_DIAG_BUNDLE_MANIFEST_ABI_VERSION;
            if (!cyrinx_diag_internal_decode(&cyrinx_diag_internal_manifest, body, (size_t)body_length,
                                             &out->manifest) ||
                out->manifest.record_format_version == 0u) {
                return CYRINX_STATUS_ERR_DECODE;
            }
            if (out->manifest.record_format_version > CYRINX_DIAG_RECORD_FORMAT_VERSION) {
                return CYRINX_STATUS_ERR_UNSUPPORTED; /* records framed in a way this reader does not know */
            }
            for (uint32_t i = 0; i < out->manifest.source_count; ++i) {
                for (uint32_t j = 0; j < i; ++j) {
                    if (out->manifest.sources[i].source_id == out->manifest.sources[j].source_id) {
                        return CYRINX_STATUS_ERR_DECODE;
                    }
                }
            }
        } else if (type == CYRINX_DIAG_SECTION_RECORDS) {
            if (body_length < RECORDS_BODY_PREFIX || records_seen >= m->source_count ||
                cyrinx_diag_get_u32(body) != records_seen) {
                return CYRINX_STATUS_ERR_DECODE;
            }
            const cyrinx_diag_bundle_source_summary_t *source = &m->sources[records_seen];
            uint64_t count = 0;
            uint64_t first = 0;
            uint64_t last = 0;
            if (!walk_records(body + RECORDS_BODY_PREFIX, body_length - RECORDS_BODY_PREFIX,
                              source->source_id, &count, &first, &last) ||
                count != cyrinx_diag_get_u32(body + 4) || count != source->records_in_bundle ||
                first != source->first_sequence || last != source->last_sequence ||
                !counters_cover(source, count, first, last)) {
                return CYRINX_STATUS_ERR_DECODE;
            }
            out->records_offset[records_seen] = body_at + RECORDS_BODY_PREFIX;
            out->records_length[records_seen] = body_length - RECORDS_BODY_PREFIX;
            memcpy(digests[records_seen], h + 16, 32);
            record_total += count;
            records_seen += 1u;
        } else if (type == CYRINX_DIAG_SECTION_RAW) {
            if (body_length < RAW_BODY_PREFIX || raw_seen >= m->raw_count ||
                records_seen != m->source_count) {
                return CYRINX_STATUS_ERR_DECODE; /* raw sections follow every records section */
            }
            cyrinx_diag_raw_info_t *raw = &out->raw[raw_seen];
            raw->struct_size = CYRINX_DIAG_RAW_INFO_V1_SIZE;
            raw->abi_version = CYRINX_DIAG_RAW_INFO_ABI_VERSION;
            raw->content = cyrinx_diag_get_u32(body);
            raw->source_id = cyrinx_diag_get_u32(body + 4);
            raw->start = cyrinx_diag_get_u64(body + 8);
            raw->channels = cyrinx_diag_get_u32(body + 16);
            raw->sample_rate = cyrinx_diag_get_u32(body + 20);
            raw->offset = body_at + RAW_BODY_PREFIX;
            raw->length = body_length - RAW_BODY_PREFIX;
            if (!raw_meta_ok(raw->content, raw->channels, raw->sample_rate, raw->length, true) ||
                !has_source(m, raw->source_id)) {
                return CYRINX_STATUS_ERR_DECODE;
            }
            raw_seen += 1u; /* its digest is computed only by cyrinx_diag_bundle_raw */
        } else if ((section_flags & CYRINX_DIAG_SECTION_FLAG_REQUIRED) != 0u) {
            return CYRINX_STATUS_ERR_UNSUPPORTED;
        } else {
            out->info.skipped_sections += 1u;
        }
        position = body_at + body_length;
    }
    if (position != end) {
        return CYRINX_STATUS_ERR_DECODE;
    }
    const cyrinx_diag_bundle_manifest_t *m = &out->manifest;
    bool has_raw = (flags & CYRINX_DIAG_BUNDLE_FLAG_CONTAINS_RAW) != 0u;
    if (records_seen != m->source_count || raw_seen != m->raw_count || has_raw != (raw_seen != 0u) ||
        record_total != m->record_count) {
        return CYRINX_STATUS_ERR_DECODE;
    }
    uint64_t dropped = 0;
    for (uint32_t i = 0; i < m->source_count; ++i) {
        if (m->sources[i].records_dropped > UINT64_MAX - dropped) {
            return CYRINX_STATUS_ERR_DECODE;
        }
        dropped += m->sources[i].records_dropped;
    }
    if (dropped != m->records_dropped) {
        return CYRINX_STATUS_ERR_DECODE;
    }
    uint8_t content[32];
    cyrinx_sha256(&digests[0][0], (size_t)records_seen * 32u, content);
    if (memcmp(content, m->content_sha256, 32) != 0) {
        return CYRINX_STATUS_ERR_DECODE;
    }

    cyrinx_diag_bundle_info_t *info = &out->info;
    info->format_major = major;
    info->format_minor = minor;
    info->flags = flags;
    info->section_count = section_count;
    info->source_count = records_seen;
    info->raw_count = raw_seen;
    info->total_bytes = total;
    info->record_count = record_total;
    memcpy(info->content_sha256, m->content_sha256, 32);
    memcpy(info->bundle_sha256, data + end, 32);
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_diag_internal_bundle_parse(const uint8_t *data, size_t length, bool verify_hashes,
                                                      diag_parsed_bundle *out) {
    if (data == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    return parse(data, length, verify_hashes, out);
}

cyrinx_abi_status_t cyrinx_diag_bundle_open(const uint8_t *data, size_t length,
                                            cyrinx_diag_bundle_info_t *out_info) {
    if (!cyrinx_abi_accepts(out_info, CYRINX_DIAG_BUNDLE_INFO_V1_SIZE, CYRINX_DIAG_BUNDLE_INFO_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    diag_parsed_bundle parsed;
    cyrinx_abi_status_t status = cyrinx_diag_internal_bundle_parse(data, length, true, &parsed);
    if (status == CYRINX_STATUS_OK) {
        memcpy((uint8_t *)out_info + CYRINX_ABI_HEADER_SIZE,
               (const uint8_t *)&parsed.info + CYRINX_ABI_HEADER_SIZE,
               CYRINX_DIAG_BUNDLE_INFO_V1_SIZE - CYRINX_ABI_HEADER_SIZE);
    }
    return status;
}

cyrinx_abi_status_t cyrinx_diag_bundle_manifest(const uint8_t *data, size_t length,
                                                cyrinx_diag_bundle_manifest_t *out_manifest) {
    if (!cyrinx_abi_accepts(out_manifest, CYRINX_DIAG_BUNDLE_MANIFEST_V1_SIZE,
                            CYRINX_DIAG_BUNDLE_MANIFEST_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    diag_parsed_bundle parsed;
    cyrinx_abi_status_t status = cyrinx_diag_internal_bundle_parse(data, length, false, &parsed);
    if (status == CYRINX_STATUS_OK) {
        memcpy((uint8_t *)out_manifest + CYRINX_ABI_HEADER_SIZE,
               (const uint8_t *)&parsed.manifest + CYRINX_ABI_HEADER_SIZE,
               CYRINX_DIAG_BUNDLE_MANIFEST_V1_SIZE - CYRINX_ABI_HEADER_SIZE);
    }
    return status;
}

cyrinx_abi_status_t cyrinx_diag_bundle_records(const uint8_t *data, size_t length, uint32_t source_index,
                                               size_t *out_offset, size_t *out_length) {
    if (out_offset == NULL || out_length == NULL) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    diag_parsed_bundle parsed;
    cyrinx_abi_status_t status = cyrinx_diag_internal_bundle_parse(data, length, false, &parsed);
    if (status != CYRINX_STATUS_OK) {
        return status;
    }
    if (source_index >= parsed.manifest.source_count) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    *out_offset = (size_t)parsed.records_offset[source_index];
    *out_length = (size_t)parsed.records_length[source_index];
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_diag_bundle_raw(const uint8_t *data, size_t length, uint32_t raw_index,
                                           cyrinx_diag_raw_info_t *out_info) {
    if (!cyrinx_abi_accepts(out_info, CYRINX_DIAG_RAW_INFO_V1_SIZE, CYRINX_DIAG_RAW_INFO_ABI_VERSION)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    diag_parsed_bundle parsed;
    cyrinx_abi_status_t status = cyrinx_diag_internal_bundle_parse(data, length, false, &parsed);
    if (status != CYRINX_STATUS_OK) {
        return status;
    }
    if (raw_index >= parsed.manifest.raw_count) {
        return CYRINX_STATUS_ERR_NOT_FOUND;
    }
    cyrinx_diag_raw_info_t *raw = &parsed.raw[raw_index];
    cyrinx_sha256(data + raw->offset, (size_t)raw->length, raw->sha256);
    memcpy((uint8_t *)out_info + CYRINX_ABI_HEADER_SIZE, (const uint8_t *)raw + CYRINX_ABI_HEADER_SIZE,
           CYRINX_DIAG_RAW_INFO_V1_SIZE - CYRINX_ABI_HEADER_SIZE);
    return CYRINX_STATUS_OK;
}

/* ---------------- Writing ---------------- */

/* Check that every record of a source is canonical (see the header) and
 * summarize it. */
static bool check_source(const cyrinx_diag_bundle_source_t *source,
                         cyrinx_diag_bundle_source_summary_t *out) {
    const cyrinx_diag_recorder_snapshot_t *c = &source->counters;
    if (!cyrinx_abi_accepts(c, CYRINX_DIAG_RECORDER_SNAPSHOT_V1_SIZE,
                            CYRINX_DIAG_RECORDER_SNAPSHOT_ABI_VERSION) ||
        (source->records == NULL && source->records_bytes != 0u) ||
        source->records_bytes > CYRINX_DIAG_BUNDLE_MAX_BYTES) {
        return false;
    }
    memset(out, 0, sizeof(*out));
    size_t length = (size_t)source->records_bytes;
    size_t offset = 0;
    uint64_t previous = 0;
    for (;;) {
        cyrinx_diag_record_view_t view;
        memset(&view, 0, sizeof(view));
        view.struct_size = CYRINX_DIAG_RECORD_VIEW_V1_SIZE;
        view.abi_version = CYRINX_DIAG_RECORD_VIEW_ABI_VERSION;
        cyrinx_abi_status_t status = cyrinx_diag_next_record(source->records, length, &offset, &view);
        if (status == CYRINX_STATUS_ERR_NOT_FOUND) {
            break;
        }
        const diag_kind *kind = status == CYRINX_STATUS_OK ? cyrinx_diag_internal_kind(view.kind) : NULL;
        bool time_ok = view.time_domain == CYRINX_DIAG_TIME_SAMPLE_CLOCK ||
                       view.time_domain == CYRINX_DIAG_TIME_SESSION_TICK ||
                       (view.time_domain == CYRINX_DIAG_TIME_NONE && view.time == 0u);
        if (kind == NULL || view.schema_version != kind->schema_version || view.source_id != c->source_id ||
            view.flags != 0u || !time_ok || view.sequence <= previous || view.sequence >= c->next_sequence ||
            view.record_bytes > CYRINX_DIAG_MAX_RECORD_BYTES) {
            return false;
        }
        diag_any_record decoded;
        uint8_t encoded[CYRINX_DIAG_MAX_RECORD_BYTES];
        bool ok = false;
        const uint8_t *payload = source->records + view.payload_offset;
        if (!cyrinx_diag_internal_decode(kind, payload, view.payload_bytes, &decoded)) {
            return false;
        }
        if (view.kind == CYRINX_DIAG_KIND_SESSION_COMMIT &&
            !cyrinx_diag_internal_commit_redacted(&decoded.commit)) {
            return false; /* carries an identity the recorder removes */
        }
        size_t again = cyrinx_diag_internal_encode(kind, &decoded, encoded, sizeof(encoded), &ok);
        if (!ok || again != view.payload_bytes || memcmp(encoded, payload, again) != 0) {
            return false;
        }
        if (out->records_in_bundle == 0u) {
            out->first_sequence = view.sequence;
        }
        out->records_in_bundle += 1u;
        previous = view.sequence;
    }
    out->last_sequence = previous;
    out->source_id = c->source_id;
    out->ring_bytes = c->ring_bytes;
    out->next_sequence = c->next_sequence;
    out->records_written = c->records_written;
    out->records_dropped = c->records_dropped;
    out->bytes_dropped = c->bytes_dropped;
    out->records_drained = c->records_drained;
    out->records_discarded = c->records_discarded;
    out->first_dropped_sequence = c->first_dropped_sequence;
    out->last_dropped_sequence = c->last_dropped_sequence;
    out->ring_high_water_bytes = c->ring_high_water_bytes;
    return counters_cover(out, out->records_in_bundle, out->first_sequence, previous);
}

static bool raw_ok(const cyrinx_diag_raw_section_t *raw, const cyrinx_diag_bundle_manifest_t *manifest) {
    return (raw->bytes != NULL || raw->length == 0u) &&
           raw_meta_ok(raw->content, raw->channels, raw->sample_rate, raw->length, false) &&
           has_source(manifest, raw->source_id);
}

static void put_section_header(uint8_t *at, uint32_t type, uint32_t flags, uint64_t body_length) {
    cyrinx_diag_put_u32(at, type);
    cyrinx_diag_put_u32(at + 4, flags);
    cyrinx_diag_put_u64(at + 8, body_length);
    cyrinx_sha256(at + CYRINX_DIAG_BUNDLE_SECTION_HEADER_BYTES, (size_t)body_length, at + 16);
}

/* True when [a, a + a_len) and [b, b + b_len) share a byte; ends saturate
 * instead of wrapping. */
static bool overlaps(const void *a, uint64_t a_len, const void *b, uint64_t b_len) {
    if (a == NULL || b == NULL || a_len == 0u || b_len == 0u) {
        return false;
    }
    const uintptr_t a0 = (uintptr_t)a;
    const uintptr_t b0 = (uintptr_t)b;
    const uintptr_t a1 = a_len > UINTPTR_MAX - a0 ? UINTPTR_MAX : a0 + (uintptr_t)a_len;
    const uintptr_t b1 = b_len > UINTPTR_MAX - b0 ? UINTPTR_MAX : b0 + (uintptr_t)b_len;
    return a0 < b1 && b0 < a1;
}

static cyrinx_abi_status_t write_bundle(const char *source_revision,
                                        const cyrinx_diag_bundle_source_t *sources, uint32_t source_count,
                                        const cyrinx_diag_raw_section_t *raw_sections, uint32_t raw_count,
                                        uint8_t *out, size_t out_capacity, size_t *out_bytes) {
    if (source_revision == NULL || sources == NULL || out_bytes == NULL || source_count == 0u ||
        source_count > CYRINX_DIAG_BUNDLE_MAX_SOURCES || raw_count > CYRINX_DIAG_BUNDLE_MAX_RAW_SECTIONS ||
        (raw_count != 0u && raw_sections == NULL) || (out == NULL && out_capacity != 0u)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    size_t revision = 0;
    while (revision <= CYRINX_DIAG_SOURCE_REVISION_MAX_BYTES && source_revision[revision] != '\0') {
        revision += 1u;
    }
    if (revision > CYRINX_DIAG_SOURCE_REVISION_MAX_BYTES ||
        !cyrinx_diag_internal_text_ok((const uint8_t *)source_revision, revision, DIAG_TEXT_UTF8)) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }

    cyrinx_diag_bundle_manifest_t manifest;
    memset(&manifest, 0, sizeof(manifest));
    manifest.record_format_version = CYRINX_DIAG_RECORD_FORMAT_VERSION;
    manifest.source_count = source_count;
    manifest.raw_count = raw_count;
    manifest.library_version_length = (uint32_t)(sizeof(CYRINX_VERSION_STR) - 1u);
    memcpy(manifest.library_version, CYRINX_VERSION_STR, sizeof(CYRINX_VERSION_STR));
    manifest.source_revision_length = (uint32_t)revision;
    memcpy(manifest.source_revision, source_revision, revision);

    uint64_t total = CYRINX_DIAG_BUNDLE_HEADER_BYTES + CYRINX_DIAG_BUNDLE_TRAILER_BYTES;
    for (uint32_t i = 0; i < source_count; ++i) {
        for (uint32_t j = 0; j < i; ++j) {
            if (sources[j].counters.source_id == sources[i].counters.source_id) {
                return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
            }
        }
        if (sources[i].records_bytes > CYRINX_DIAG_BUNDLE_MAX_BYTES) {
            return CYRINX_STATUS_ERR_UNSUPPORTED;
        }
        if (!check_source(&sources[i], &manifest.sources[i])) {
            return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
        }
        manifest.record_count += manifest.sources[i].records_in_bundle;
        if (manifest.sources[i].records_dropped > UINT64_MAX - manifest.records_dropped) {
            return CYRINX_STATUS_ERR_INVALID_ARGUMENT; /* a total the reader could not check */
        }
        manifest.records_dropped += manifest.sources[i].records_dropped;
        total += CYRINX_DIAG_BUNDLE_SECTION_HEADER_BYTES + RECORDS_BODY_PREFIX + sources[i].records_bytes;
    }
    for (uint32_t i = 0; i < raw_count; ++i) {
        if (!raw_ok(&raw_sections[i], &manifest)) {
            return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
        }
        total += CYRINX_DIAG_BUNDLE_SECTION_HEADER_BYTES + RAW_BODY_PREFIX + raw_sections[i].length;
    }
    uint8_t manifest_body[MANIFEST_MAX_BYTES];
    bool ok = false;
    size_t manifest_length = cyrinx_diag_internal_encode(&cyrinx_diag_internal_manifest, &manifest,
                                                         manifest_body, sizeof(manifest_body), &ok);
    if (!ok) {
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    total += CYRINX_DIAG_BUNDLE_SECTION_HEADER_BYTES + manifest_length;
    if (total > CYRINX_DIAG_BUNDLE_MAX_BYTES) {
        return CYRINX_STATUS_ERR_UNSUPPORTED;
    }
    if (out == NULL || out_capacity < total) {
        *out_bytes = (size_t)total;
        return CYRINX_STATUS_ERR_BUFFER_TOO_SMALL;
    }
    /* The inputs are read while the bundle is written, so the bytes written
     * may not share any byte with them. */
    if (overlaps(out, total, source_revision, (uint64_t)revision + 1u) || /* with its NUL */
        overlaps(out, total, sources, (uint64_t)source_count * sizeof(*sources)) ||
        overlaps(out, total, raw_sections, (uint64_t)raw_count * sizeof(*raw_sections))) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    for (uint32_t i = 0; i < source_count; ++i) {
        if (overlaps(out, total, sources[i].records, sources[i].records_bytes)) {
            return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
        }
    }
    for (uint32_t i = 0; i < raw_count; ++i) {
        if (overlaps(out, total, raw_sections[i].bytes, raw_sections[i].length)) {
            return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
        }
    }

    /* Records and raw sections first, so the manifest can carry their digest. */
    uint8_t digests[CYRINX_DIAG_BUNDLE_MAX_SOURCES][32];
    size_t position =
        CYRINX_DIAG_BUNDLE_HEADER_BYTES + CYRINX_DIAG_BUNDLE_SECTION_HEADER_BYTES + manifest_length;
    for (uint32_t i = 0; i < source_count; ++i) {
        uint8_t *section = out + position;
        uint8_t *body = section + CYRINX_DIAG_BUNDLE_SECTION_HEADER_BYTES;
        size_t records_bytes = (size_t)sources[i].records_bytes;
        cyrinx_diag_put_u32(body, i);
        cyrinx_diag_put_u32(body + 4, (uint32_t)manifest.sources[i].records_in_bundle);
        if (records_bytes != 0u) {
            memcpy(body + RECORDS_BODY_PREFIX, sources[i].records, records_bytes);
        }
        put_section_header(section, CYRINX_DIAG_SECTION_RECORDS, CYRINX_DIAG_SECTION_FLAG_REQUIRED,
                           RECORDS_BODY_PREFIX + (uint64_t)records_bytes);
        memcpy(digests[i], section + 16, 32);
        position += CYRINX_DIAG_BUNDLE_SECTION_HEADER_BYTES + RECORDS_BODY_PREFIX + records_bytes;
    }
    for (uint32_t i = 0; i < raw_count; ++i) {
        const cyrinx_diag_raw_section_t *raw = &raw_sections[i];
        uint8_t *section = out + position;
        uint8_t *body = section + CYRINX_DIAG_BUNDLE_SECTION_HEADER_BYTES;
        cyrinx_diag_put_u32(body, raw->content);
        cyrinx_diag_put_u32(body + 4, raw->source_id);
        cyrinx_diag_put_u64(body + 8, raw->start);
        cyrinx_diag_put_u32(body + 16, raw->channels);
        cyrinx_diag_put_u32(body + 20, raw->sample_rate);
        if (raw->length != 0u) {
            memcpy(body + RAW_BODY_PREFIX, raw->bytes, (size_t)raw->length);
        }
        put_section_header(section, CYRINX_DIAG_SECTION_RAW, 0u, RAW_BODY_PREFIX + raw->length);
        position += CYRINX_DIAG_BUNDLE_SECTION_HEADER_BYTES + RAW_BODY_PREFIX + (size_t)raw->length;
    }
    cyrinx_sha256(&digests[0][0], (size_t)source_count * 32u, manifest.content_sha256);
    size_t again = cyrinx_diag_internal_encode(&cyrinx_diag_internal_manifest, &manifest, manifest_body,
                                               sizeof(manifest_body), &ok);
    if (!ok || again != manifest_length) {
        return CYRINX_STATUS_ERR_INTERNAL;
    }
    uint8_t *section = out + CYRINX_DIAG_BUNDLE_HEADER_BYTES;
    memcpy(section + CYRINX_DIAG_BUNDLE_SECTION_HEADER_BYTES, manifest_body, manifest_length);
    put_section_header(section, CYRINX_DIAG_SECTION_MANIFEST, CYRINX_DIAG_SECTION_FLAG_REQUIRED,
                       manifest_length);

    memcpy(out, CYRINX_DIAG_BUNDLE_MAGIC, 8);
    cyrinx_diag_put_u16(out + 8, (uint16_t)CYRINX_DIAG_BUNDLE_FORMAT_MAJOR);
    cyrinx_diag_put_u16(out + 10, (uint16_t)CYRINX_DIAG_BUNDLE_FORMAT_MINOR);
    cyrinx_diag_put_u32(out + 12, CYRINX_DIAG_BUNDLE_HEADER_BYTES);
    cyrinx_diag_put_u64(out + 16, total);
    cyrinx_diag_put_u32(out + 24, 1u + source_count + raw_count);
    cyrinx_diag_put_u32(out + 28, raw_count != 0u ? CYRINX_DIAG_BUNDLE_FLAG_CONTAINS_RAW : 0u);
    size_t end = (size_t)total - CYRINX_DIAG_BUNDLE_TRAILER_BYTES;
    cyrinx_sha256(out, end, out + end);
    *out_bytes = (size_t)total;
    return CYRINX_STATUS_OK;
}

cyrinx_abi_status_t cyrinx_diag_bundle_write(const char *source_revision,
                                             const cyrinx_diag_bundle_source_t *sources,
                                             uint32_t source_count, uint8_t *out, size_t out_capacity,
                                             size_t *out_bytes) {
    return write_bundle(source_revision, sources, source_count, NULL, 0u, out, out_capacity, out_bytes);
}

cyrinx_abi_status_t
cyrinx_diag_bundle_write_with_raw(const char *source_revision, const cyrinx_diag_bundle_source_t *sources,
                                  uint32_t source_count, const cyrinx_diag_raw_section_t *raw_sections,
                                  uint32_t raw_count, uint8_t *out, size_t out_capacity, size_t *out_bytes) {
    if (raw_count == 0u) {
        return CYRINX_STATUS_ERR_INVALID_ARGUMENT;
    }
    return write_bundle(source_revision, sources, source_count, raw_sections, raw_count, out, out_capacity,
                        out_bytes);
}
