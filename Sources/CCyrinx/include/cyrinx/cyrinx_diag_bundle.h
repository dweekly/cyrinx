/* Cyrinx 3.0 diagnostic support bundles (C3-26, C core part). Experimental.
 *
 * A support bundle packs records drained from one or more recorders
 * (cyrinx_diag.h), with a manifest, into one portable byte stream that can be
 * attached to an issue and read on any machine. docs/DIAGNOSTICS.md describes
 * the layout, what a bundle never contains, and how to read one.
 *
 * Layout (version CYRINX_DIAG_BUNDLE_FORMAT_MAJOR.CYRINX_DIAG_BUNDLE_FORMAT_MINOR),
 * little-endian throughout:
 *   header (32 bytes):
 *     offset  0  bytes[8] magic "CYRXDIAG"
 *     offset  8  u16 format_major       a reader rejects a major it does not know
 *     offset 10  u16 format_minor       a later minor only appends
 *     offset 12  u32 header_bytes       32 in 1.0; a reader skips any bytes past those it knows
 *     offset 16  u64 total_bytes        the whole bundle, trailer included
 *     offset 24  u32 section_count
 *     offset 28  u32 flags              CYRINX_DIAG_BUNDLE_FLAG_*
 *   sections, each:
 *     offset  0  u32 type               CYRINX_DIAG_SECTION_*
 *     offset  4  u32 flags              CYRINX_DIAG_SECTION_FLAG_REQUIRED: a reader that does
 *                                       not know the type must reject the bundle
 *     offset  8  u64 length             of the body
 *     offset 16  bytes[32] sha256       of the body
 *     offset 48  body
 *   trailer (32 bytes): SHA-256 of every byte before it.
 * The first section is the manifest. Then one records section per source, in
 * manifest order: u32 source_index, u32 record_count, then that many whole
 * records. Raw sections, if any, follow.
 *
 * What a bundle never contains unless asked. cyrinx_diag_bundle_write takes
 * no raw data at all, and it re-encodes every record it is given and refuses
 * one whose bytes differ from that encoding, a kind it does not know, or a
 * version it does not write; so its bundles hold only the record fields
 * documented, in which payloads appear as a length and SHA-256. Raw PCM or
 * payload bytes can only be added by the separately named
 * cyrinx_diag_bundle_write_with_raw, and such a bundle carries
 * CYRINX_DIAG_BUNDLE_FLAG_CONTAINS_RAW in its header.
 *
 * Writing and reading touch only the memory given, allocate nothing, and are
 * callable from any thread. They are not real-time safe: they hash
 * everything they write or read.
 */
#ifndef CYRINX_DIAG_BUNDLE_H
#define CYRINX_DIAG_BUNDLE_H

#include "cyrinx_diag.h"

#ifdef __cplusplus
extern "C" {
#endif

#define CYRINX_DIAG_BUNDLE_MAGIC "CYRXDIAG"
#define CYRINX_DIAG_BUNDLE_FORMAT_MAJOR 1u
#define CYRINX_DIAG_BUNDLE_FORMAT_MINOR 0u
#define CYRINX_DIAG_BUNDLE_HEADER_BYTES 32u
#define CYRINX_DIAG_BUNDLE_SECTION_HEADER_BYTES 48u
#define CYRINX_DIAG_BUNDLE_TRAILER_BYTES 32u

/* Limits for writing and reading. */
#define CYRINX_DIAG_BUNDLE_MAX_BYTES 268435456u /* 256 MiB */
#define CYRINX_DIAG_BUNDLE_MAX_SOURCES 16u
#define CYRINX_DIAG_BUNDLE_MAX_SECTIONS 64u
#define CYRINX_DIAG_BUNDLE_MAX_RAW_SECTIONS 8u
#define CYRINX_DIAG_BUNDLE_MAX_RAW_BYTES 67108864u /* 64 MiB per raw section */
#define CYRINX_DIAG_SOURCE_REVISION_MAX_BYTES 128u

/* Header flags. */
#define CYRINX_DIAG_BUNDLE_FLAG_CONTAINS_RAW 1u

/* Section types and flags. */
#define CYRINX_DIAG_SECTION_MANIFEST 1u
#define CYRINX_DIAG_SECTION_RECORDS 2u
#define CYRINX_DIAG_SECTION_RAW 3u
#define CYRINX_DIAG_SECTION_FLAG_REQUIRED 1u

/* ---------------- Writing ---------------- */

/* The records drained from one recorder and that recorder's counters, read
 * after the drain: counters that report fewer records drained than are given
 * here are refused. No ABI prefix: it is an element of the array given to the
 * writer, like cyrinx_diag_route_pair_t. */
typedef struct cyrinx_diag_bundle_source {
    const uint8_t *records; /* whole records, as cyrinx_diag_recorder_drain wrote them; NULL only with 0 */
    /* Eight-byte aligned so the pointer above occupies eight bytes on 32-bit ABIs too. */
    CYRINX_ALIGN8 uint64_t records_bytes;
    cyrinx_diag_recorder_snapshot_t counters; /* prefix accepted per its V1 size and version */
} cyrinx_diag_bundle_source_t;

#define CYRINX_DIAG_BUNDLE_SOURCE_SIZE 120u

/* Write a bundle of 1..CYRINX_DIAG_BUNDLE_MAX_SOURCES sources. source_revision
 * is a NUL-terminated UTF-8 string of at most
 * CYRINX_DIAG_SOURCE_REVISION_MAX_BYTES bytes with no control characters (a
 * build or commit identifier chosen by the caller; it may be empty).
 *
 * Every record of a source must: be whole; carry the source's source_id; be
 * of a kind and schema version this library writes; re-encode to exactly its
 * bytes; have a known time domain, a zero time in domain 0 and zero flags;
 * have a sequence number above the previous record's, below the counters'
 * next_sequence and within the numbers they count as drained, discarded or
 * dropped (which refuses counters read before the drain, unless their
 * totals could also have come after it); and, for a session commit, carry no identity the
 * recorder removes. Anything else is INVALID_ARGUMENT, as are repeated
 * source ids. A source over CYRINX_DIAG_BUNDLE_MAX_BYTES is UNSUPPORTED.
 *
 * Size query: with out NULL and out_capacity 0, or any capacity below the
 * bundle's size, returns CYRINX_STATUS_ERR_BUFFER_TOO_SMALL and writes the
 * size needed to *out_bytes and nothing else. A bundle over
 * CYRINX_DIAG_BUNDLE_MAX_BYTES is UNSUPPORTED. The bundle's bytes may not
 * overlap any input (the revision, the source and raw-section arrays, records
 * or raw bytes): that is INVALID_ARGUMENT. On success writes the bundle
 * and its size. On any other failure nothing is written. The same inputs
 * always give the same bytes. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_bundle_write(const char *source_revision,
                                                        const cyrinx_diag_bundle_source_t *sources,
                                                        uint32_t source_count, uint8_t *out,
                                                        size_t out_capacity, size_t *out_bytes);

/* Raw content kinds. */
#define CYRINX_DIAG_RAW_PCM_F32LE 1u /* interleaved little-endian float samples */
#define CYRINX_DIAG_RAW_PAYLOAD 2u   /* message payload bytes */

/* One opt-in raw section. No ABI prefix, like cyrinx_diag_bundle_source_t. */
typedef struct cyrinx_diag_raw_section {
    const uint8_t *bytes;          /* NULL only with 0 */
    CYRINX_ALIGN8 uint64_t length; /* at most CYRINX_DIAG_BUNDLE_MAX_RAW_BYTES */
    uint32_t content;              /* CYRINX_DIAG_RAW_* */
    uint32_t source_id;            /* the source the content belongs to */
    uint64_t start;                /* PCM: position of the first sample frame on that source's clock */
    uint32_t channels;             /* PCM: 1 or 2; PAYLOAD: 0 */
    uint32_t sample_rate;          /* PCM: samples per second; PAYLOAD: 0 */
} cyrinx_diag_raw_section_t;

#define CYRINX_DIAG_RAW_SECTION_SIZE 40u

/* As cyrinx_diag_bundle_write, adding 1..CYRINX_DIAG_BUNDLE_MAX_RAW_SECTIONS
 * raw sections after the records and setting
 * CYRINX_DIAG_BUNDLE_FLAG_CONTAINS_RAW. Separately named so that no default
 * path can include raw audio or payload bytes. PCM length must be a whole
 * number of sample frames, and source_id must be one of the sources'. */
CYRINX_API cyrinx_abi_status_t
cyrinx_diag_bundle_write_with_raw(const char *source_revision, const cyrinx_diag_bundle_source_t *sources,
                                  uint32_t source_count, const cyrinx_diag_raw_section_t *raw_sections,
                                  uint32_t raw_count, uint8_t *out, size_t out_capacity, size_t *out_bytes);

/* ---------------- Reading ---------------- */

#define CYRINX_DIAG_BUNDLE_INFO_ABI_VERSION 1u
#define CYRINX_DIAG_BUNDLE_INFO_V1_SIZE 128u

typedef struct cyrinx_diag_bundle_info {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t format_major;
    uint32_t format_minor;
    uint32_t flags;            /* CYRINX_DIAG_BUNDLE_FLAG_* */
    uint32_t section_count;    /* every section, skipped ones included */
    uint32_t source_count;     /* records sections */
    uint32_t raw_count;        /* raw sections */
    uint32_t skipped_sections; /* optional sections of types this library does not know */
    uint32_t reserved0;
    uint64_t total_bytes;
    uint64_t record_count; /* every record in every records section */
    uint64_t reserved1;
    uint8_t content_sha256[32]; /* the manifest's digest of the records sections */
    uint8_t bundle_sha256[32];  /* the trailer */
} cyrinx_diag_bundle_info_t;

/* Validate a whole bundle: size at most CYRINX_DIAG_BUNDLE_MAX_BYTES and equal
 * to total_bytes; magic; major version; the trailer and every section hash;
 * every section inside the bundle; the manifest first and decodable, with a
 * record format this library reads (a later one is UNSUPPORTED), distinct
 * source ids and a dropped total equal to the sources' sum; one records
 * section per manifest source, in order, holding whole records of that source
 * in increasing sequence below its next_sequence and the count the manifest
 * states; raw sections only after every records section, each with valid
 * metadata, at most CYRINX_DIAG_BUNDLE_MAX_RAW_BYTES and a manifest source;
 * the raw count and flag; and the manifest's content digest. Records of unknown kinds or later schema
 * versions are accepted (decode each with cyrinx_diag_decode). Returns OK and the info; UNSUPPORTED for a
 * later major version or an unknown required section; CYRINX_STATUS_ERR_DECODE for anything truncated,
 * corrupted, inconsistent or over a limit; INVALID_ARGUMENT for NULL arguments or a bad info prefix. On
 * failure nothing is written. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_bundle_open(const uint8_t *data, size_t length,
                                                       cyrinx_diag_bundle_info_t *out_info);

typedef struct cyrinx_diag_bundle_source_summary {
    uint32_t source_id;
    uint32_t ring_bytes;
    uint64_t records_in_bundle;
    uint64_t first_sequence; /* of the records in the bundle; 0 when none */
    uint64_t last_sequence;
    /* The recorder's counters as given to the writer. */
    uint64_t next_sequence;
    uint64_t records_written;
    uint64_t records_dropped;
    uint64_t bytes_dropped;
    uint64_t records_drained;
    uint64_t records_discarded;
    uint64_t first_dropped_sequence;
    uint64_t last_dropped_sequence;
    uint64_t ring_high_water_bytes;
} cyrinx_diag_bundle_source_summary_t;

#define CYRINX_DIAG_BUNDLE_MANIFEST_ABI_VERSION 1u
#define CYRINX_DIAG_BUNDLE_MANIFEST_V1_SIZE 1912u

typedef struct cyrinx_diag_bundle_manifest {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t record_format_version; /* CYRINX_DIAG_RECORD_FORMAT_VERSION of the writer */
    uint32_t source_count;
    uint32_t raw_count;
    uint32_t source_revision_length;
    uint64_t record_count;
    uint64_t records_dropped; /* sum over the sources */
    /* SHA-256 over the 32-byte body digests of the records sections, in order. */
    uint8_t content_sha256[32];
    uint32_t library_version_length;
    uint32_t reserved0;
    char library_version[32];  /* of the writer, NUL-terminated */
    char source_revision[136]; /* as given to the writer, NUL-terminated */
    cyrinx_diag_bundle_source_summary_t sources[CYRINX_DIAG_BUNDLE_MAX_SOURCES];
} cyrinx_diag_bundle_manifest_t;

/* Decode the manifest of a bundle that cyrinx_diag_bundle_open accepted. The
 * section structure is checked again, but not the hashes. Errors as for open. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_bundle_manifest(const uint8_t *data, size_t length,
                                                           cyrinx_diag_bundle_manifest_t *out_manifest);

/* Locate the records of source `source_index` (0-based, manifest order) in a
 * bundle that cyrinx_diag_bundle_open accepted: writes the offset and length
 * of the whole records, to walk with cyrinx_diag_next_record over
 * data + *out_offset and *out_length. NOT_FOUND for an index past the last
 * source; other errors as for cyrinx_diag_bundle_manifest. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_bundle_records(const uint8_t *data, size_t length,
                                                          uint32_t source_index, size_t *out_offset,
                                                          size_t *out_length);

#define CYRINX_DIAG_RAW_INFO_ABI_VERSION 1u
#define CYRINX_DIAG_RAW_INFO_V1_SIZE 80u

typedef struct cyrinx_diag_raw_info {
    uint32_t struct_size;
    uint32_t abi_version;
    uint32_t content; /* CYRINX_DIAG_RAW_* */
    uint32_t source_id;
    uint64_t start;
    uint32_t channels;
    uint32_t sample_rate;
    uint64_t offset; /* of the raw bytes in the bundle */
    uint64_t length;
    uint8_t sha256[32]; /* of the raw bytes */
} cyrinx_diag_raw_info_t;

/* Describe raw section `raw_index` (0-based) of a bundle that
 * cyrinx_diag_bundle_open accepted, hashing its bytes. NOT_FOUND past the
 * last; other errors as for cyrinx_diag_bundle_manifest. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_bundle_raw(const uint8_t *data, size_t length, uint32_t raw_index,
                                                      cyrinx_diag_raw_info_t *out_info);

/* ---------------- JSON export ---------------- */

/* The largest JSON export written; a bundle whose export would be longer is
 * UNSUPPORTED. */
#define CYRINX_DIAG_JSON_MAX_BYTES 1073741824u /* 1 GiB */

/* Write a bundle as JSON (UTF-8, no byte order mark, one line ending in a
 * newline) for people and tools; docs/schemas/diagnostic-bundle-v1.schema.json
 * describes it. The bundle is validated first exactly as by
 * cyrinx_diag_bundle_open, and its errors are returned unchanged. The output
 * is deterministic: fixed key order, integers in decimal, doubles with 17
 * significant digits and a '.' whatever the calling thread's locale, the strings "NaN",
 * "Infinity" and "-Infinity" for values JSON cannot hold, byte arrays as
 * lowercase hex. Record fields carry the names docs/DIAGNOSTICS.md lists. A
 * record of a kind this library does not know, or one that does not decode,
 * has "fields": null and its payload's SHA-256, never its bytes, as does a
 * session commit still carrying an identity the recorder removes; a raw section
 * appears as its metadata, length and SHA-256, never its bytes.
 *
 * Size query: out NULL with out_capacity 0, or a capacity below the export's
 * length, returns CYRINX_STATUS_ERR_BUFFER_TOO_SMALL and writes only the length
 * to *out_bytes. INVALID_ARGUMENT for NULL data or out_bytes, NULL out with
 * a nonzero capacity, or an output buffer that overlaps the bundle (the
 * bundle is reread while the export is written), before anything is written.
 * The export is written only into the caller's buffer;
 * the C library's number formatting may allocate internally (on macOS it does
 * on first use). Not real-time safe. */
CYRINX_API cyrinx_abi_status_t cyrinx_diag_bundle_to_json(const uint8_t *data, size_t length, uint8_t *out,
                                                          size_t out_capacity, size_t *out_bytes);

#ifdef __cplusplus
}
#endif

#endif /* CYRINX_DIAG_BUNDLE_H */
