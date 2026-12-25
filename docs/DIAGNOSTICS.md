# Structured diagnostics (C3-26, C core part)

## In plain English

When a transfer fails on a phone, the people investigating need facts, not a description: which settings were in use, which blocks of each frame were received, which microphone combination the receiver chose and why, whether audio was clipped or samples were lost, what the audio route looked like, and what the session engine decided and when. The diagnostics module (`cyrinx_diag.h`, `cyrinx_diag_kinds.h`) gives the C core one place to keep those facts: a bounded memory buffer of small, versioned, self-describing records. The audio thread can add a record without allocating memory, taking a lock or logging; a worker thread copies the records out. When the buffer is full the newest record is refused, and exactly how many were refused, and which, is counted.

Records have no field for message contents. Some decode, control and session records can keep the length and SHA-256 hash of the bytes instead, enough to tell whether two devices saw the same ones. That is not the same as private: a short or guessable message can be confirmed from its hash, and notes and audio route descriptions are free text that the app writes. A bundle can also carry raw messages or sound, but only when the app asks for that by calling a separate function. Read a bundle before you share it. The details are under [What is never recorded](#what-is-never-recorded).

What exists is the record format, the recorder, the decoder, eleven record kinds, the support-bundle file that packs drained records for an issue report, and a JSON export of a bundle for people and tools, with deterministic tests on this Mac. Nothing in the library calls the recorder yet: the session engine, the link layers and the platform audio adapters still have to be connected to it (see [Feeding the recorder](#feeding-the-recorder)). No measurement on hardware is part of this work.

## Records

Every record is a 32-byte header followed by a payload. All integers are little-endian.

| Offset | Field | Meaning |
|---:|---|---|
| 0 | `u16 kind` | which kind of record, below |
| 2 | `u16 schema_version` | version of this kind's payload, from 1 |
| 4 | `u32 payload_bytes` | payload length; no reader accepts more than 65535 |
| 8 | `u64 sequence` | per recorder, from 1, one per record attempt, never reused |
| 16 | `u64 time` | position on the clock named by `time_domain` |
| 24 | `u32 source_id` | the recorder's configured source number |
| 28 | `u16 time_domain` | 0 none (time is 0), 1 the source's audio sample clock, 2 the session engine's tick |
| 30 | `u16 flags` | zero; readers ignore bits they do not know |

Payload fields follow in the order listed per kind, which is the order of the decoded structure's fields without its `struct_size`/`abi_version` prefix, its reserved fields and the `u32` holding a string's length. `u32`, `i32` and `u64` are little-endian integers; `f64` is the IEEE-754 bit pattern as a little-endian `u64`; `bytes[n]` is exactly n bytes with no length; `text` and `blob` are a `u16` length followed by that many bytes (`text` is UTF-8 with no control characters); a group is the number of entries named by an earlier count field, each entry its fields in order.

### Compatibility

- A kind's schema version only ever grows by appending fields. A reader decodes the fields it knows and ignores any bytes after them, so a record from a newer library still decodes.
- A change that is not an append gets a new kind number.
- A reader skips a kind it does not know: `payload_bytes` tells it where the next record starts. Records are never split.
- A record shorter than the fields its reader knows, a count or length over its bound, or text that is not valid UTF-8 is rejected for that record only.

### Kinds

Kind numbers are stable and never reused. Each decodes, with `cyrinx_diag_decode`, into the structure named.

| Kind | Name | Decodes into | Payload fields, in order |
|---:|---|---|---|
| 1 | `versions` | `cyrinx_diag_versions_t` | `u32` record_format_version, profile_abi_version, batch_result_abi_version, stream_tx_abi_version, session_abi_version, control_wire_version, control_geometry_abi_version, bulk_policy_version, registered_profiles; `text` library_version (at most 31 bytes); `bytes[32]` registry_sha256 |
| 2 | `profile` | `cyrinx_diag_profile_record_t` | `u32` usage, id, classification, modulation, code_rate; `f64` low_frequency_hz, high_frequency_hz; `u32` fft_size, cyclic_prefix, sample_rate, pilot_every, symbol_count, block_count; `f64` amplitude, clip_sigma, chirp_f0, chirp_f1; `bytes[32]` identity_sha256; `u32` payload_scrambler, receiver |
| 3 | `batch` | `cyrinx_diag_batch_record_t` | `u32` operation; `i32` status; `u32` profile_id, selected_receiver, selection_reason, blocks_total, blocks_ok, block_validity_required; `u64` payload_bytes_required, logical_frame_samples, logical_samples_decoded, payload_bytes_produced, samples_produced; `u32` clipping_evidence, nonfinite_evidence; `f64` evm_rms, primary_holdout_pilot_rms, mrc_holdout_pilot_rms; `bytes[32]` profile_identity_sha256; `u64` payload_bytes; `bytes[32]` payload_sha256; `u32` payload_hashed, mask_bits, mask_truncated; `blob` block_mask (at most 64 bytes) |
| 4 | `tx_event` | `cyrinx_stream_tx_event_t` | `u32` event_kind, profile_id; `u64` message, event_sequence, sample_index, rendered_first, rendered_count, frame_samples; `u32` pre_kind, pre_samples, preamble_samples, tail_samples |
| 5 | `tx_snapshot` | `cyrinx_stream_tx_snapshot_t` | `u32` render_state, queued_messages; `u64` samples_rendered, active_message, queued_bytes, messages_accepted, messages_completed, messages_cancelled, underrun_samples, underrun_episodes, idle_samples, context_bytes; `u32` prepared_in_use, events_pending, event_capacity, max_frame_samples, max_payload_bytes |
| 6 | `session_step` | `cyrinx_diag_session_step_record_t` | `u32` input_kind; `i32` input_status; `u64` input_now, input_epoch, input_token, input_handle, input_value; `u32` input_arg0, input_arg1; `u64` input_data_bytes; `bytes[32]` input_data_sha256; `u32` input_data_hashed; `i32` status; `u32` reason, disposition, effect_count, commit_count; `u64` first_generation, last_generation, result_handle, result_value; group effects (effect_count entries, at most 16): `u32` kind, flags; `u64` epoch, token, deadline; `u32` length, control_class; `bytes[32]` control_sha256 |
| 7 | `session_commit` | `cyrinx_diag_session_commit_record_t` | `u64` epoch, generation, tick; `u32` change_count, changes_recorded; group changes (changes_recorded entries, at most 16, equal to min(change_count, 16)): `u32` kind, state, reason, detail; `u64` handle, value |
| 8 | `control` | `cyrinx_diag_control_record_t` | `u32` direction, geometry_id, message_class, wire_version; `i32` status; `u32` payload_hashed; `u64` payload_bytes, frame_samples; `bytes[32]` payload_sha256 |
| 9 | `route` | `cyrinx_diag_route_record_t` | `u32` pair_count; group pairs (pair_count entries, at most 16): `text` key (1 to 31 bytes of `a-z 0-9 _ . -`), `text` value (at most 63 bytes) |
| 10 | `gap` | `cyrinx_diag_gap_record_t` | `u32` causes; `u64` start, length |
| 11 | `note` | `cyrinx_diag_note_record_t` | `u32` code; `text` text (at most 255 bytes) |
| 12, 13 | reserved | | for the streaming receiver's event and snapshot (below) |

Notes on particular fields:

- `versions` records the independent version axes of [ADR 0001](adr/0001-canonical-ownership-and-versioning.md) that exist in this library today. `registry_sha256` is a chained digest of every registered profile's identity in whole-registry order: start with 32 zero bytes; for each profile, hash the previous 32 bytes followed by its identity digest. One value changes whenever any registered profile does.
- `batch` keeps the ordered block-validity mask the batch call wrote, one bit per block (block i is bit i % 8 of byte i / 8), for up to 512 blocks; the largest registered profile has 169. A longer mask sets `mask_truncated`. The payload is represented by `payload_bytes` and `payload_sha256` only; `payload_hashed` is 0 when no payload was given.
- `session_step` records the session engine's input and result. What the input carried (a received control message or bulk frame, or a message to send) and each transmitted control message (a `TX_CONTROL` effect's `control` bytes) appear as their length and SHA-256 only; a `TX_BULK` effect shows the frame's length and an all-zero digest, since its bytes are not in the effect. Any other payload or message that was not hashed has length 0 and an all-zero digest; decoding refuses a record that says otherwise, so a bundle cannot carry a digest the producer chose not to record.
- `session_commit` leaves out the identities that travel in beacons, since an ephemeral wire id and role nonce are enough to rebuild a beacon: each change keeps its kind, state, reason and handle; lifecycle changes are kept whole; a peer found or updated change keeps its advertised flags (`detail`) and update bits (`value` bits 48 and up) but not the peer's wire id or nonce; the local identity, a lost peer and any change kind added later keep `value` and `detail` zero. Decoding refuses a `change_count` above 64 and, in `session_step`, a length above 65,536 for a `SEND` or `BULK_RECEIVED` input or a `TX_BULK` effect, or above 64 for any other. (Libraries before this rule refuse to decode every length above 64.) A short `TX_BULK` effect from such a library, which carries the digest of empty bytes, is still read.
- `gap` causes are a bit set: 1 capture overflow, 2 declared by the adapter, 4 render underrun, 8 route change, 16 interruption, 32 events not observed. A length of 0 marks a break in continuity with nothing missing.
- `route` values describe the local audio route, supplied by the platform adapter; see [Route facts](#route-facts).

### Receiver records

The streaming receiver (`cyrinx_stream_rx.h`) merged after this module and has no record kinds yet. Kinds 12 and 13 are reserved for its event and snapshot. The plan is to add them as `rx_event` and `rx_snapshot` with their own record functions, decoding into `cyrinx_stream_rx_event_t` and `cyrinx_stream_rx_snapshot_t` the way the transmitter kinds decode into the transmitter's structures; the event's payload is replaced by its length and SHA-256 and its validity mask packed as in `batch`. Its snapshot already carries the counters the 2026-11-30 desk investigation needed (overflow and declared-gap counts, suppressed echo and duplicate candidates, high-water marks). Readers built before then skip those kinds.

## The recorder

`cyrinx_diag_recorder_create` takes a configuration (source number and ring size, 4096 bytes to 64 MiB) and an optional allocator, and obtains one block of at most 8192 bytes plus the ring size. Nothing else allocates.

| Role | Calls | Threads |
|---|---|---|
| Producer | `cyrinx_diag_record_*` | one thread at a time; real-time safe |
| Consumer | `cyrinx_diag_recorder_drain`, `cyrinx_diag_recorder_snapshot` | one thread at a time, concurrently with the producer |
| Exclusive | `create`, `reset`, `destroy` | no other call in progress |
| Readers | `cyrinx_diag_next_record`, `cyrinx_diag_decode`, `cyrinx_diag_kind_name`, `cyrinx_diag_kind_schema_version` | any thread; they touch only the bytes given |

A producer call does not allocate, lock, wait, log or call back into the application. Its work is bounded by the record's size and, for `batch`, `control` and `session_step`, SHA-256 of the payload or messages given (per session message, at most 65,536 bytes sent by the application or received in a bulk frame, otherwise 64). Tests count every allocator call made inside a window around the record functions, including when the ring is full, and require zero, with a negative control that must be counted. Give each producing thread its own recorder; the source number in every record tells them apart.

**Overflow policy: drop the newest.** A record that does not fit in the free space is not stored, but its sequence number is used, so the sequence numbers missing from a drained stream are exactly the dropped records. The snapshot counts them (`records_dropped`, `bytes_dropped`, `first_dropped_sequence`, `last_dropped_sequence`). The producer never overwrites a record the consumer has not drained. `reset` discards buffered records into `records_discarded` and keeps the sequence numbering, so `records_written = records_drained + records_discarded + ring contents` always holds. `ring_high_water_bytes` is an occupancy that occurred, read just after a store: at most the true peak, and equal to it when nothing is drained during a producer call.

This differs from [ADR 0002](adr/0002-executor-and-thread-ownership.md), whose table asks for a full diagnostic ring to overwrite its oldest record. Nobody has yet changed the code or the decision to match the other. In practice, a recorder that is not drained keeps the start of an incident and loses the end, so drain it often enough.

A call with a bad argument (a NULL pointer, an unaccepted structure prefix, a time with domain 0 that is not 0, text that is too long or not valid UTF-8, a key outside its alphabet) records nothing and uses no sequence number.

## What is never recorded

No record kind has a field for payload bytes, message contents, session identities or keys. `batch`, `control` and `session_step` keep a payload's or message's length and SHA-256 only. `route` and `note` carry text written by the adapter or application; they must not carry anything a peer sent, which the C core cannot check, so connecting a layer to the recorder includes reviewing what it puts there.

A SHA-256 of a payload is not secret: anyone who can guess a short or predictable payload can confirm the guess against the hash. The hash is kept unsalted on purpose, so that the transmitting and the receiving device's records can be compared. A layer handling payloads that must not be confirmable should record them with no payload (`NULL`, 0), which records neither length nor hash.

## Support bundles

`cyrinx_diag_bundle.h` packs the records drained from one or more recorders, with a manifest, into one portable byte stream: the file to attach to an issue. Everything is little-endian and every section carries its own SHA-256.

| Part | Layout |
|---|---|
| Header, 32 bytes | `bytes[8]` magic `CYRXDIAG`; `u16` format major (1), `u16` format minor (0); `u32` header bytes (32); `u64` total bytes; `u32` section count; `u32` flags (1: contains raw content) |
| Each section | `u32` type; `u32` flags (1: required); `u64` body length; `bytes[32]` SHA-256 of the body; the body |
| Trailer, 32 bytes | SHA-256 of every byte before it |

Sections, in order: one manifest (type 1, required); one records section per source (type 2, required: `u32` source index, `u32` record count, then whole records); then any raw sections (type 3). The manifest holds the record format version, the library version, a caller-supplied source revision (up to 128 bytes of UTF-8, such as a commit identifier), the record and dropped-record totals, a content digest (SHA-256 over the records sections' body digests, in order), and for each source its id and the recorder's counters: written, dropped, bytes dropped, drained, discarded, first and last dropped sequence, high-water mark, and the first and last sequence in the bundle. The sequence range shows which records are present, and the cumulative counters report drops and discards; they do not identify the cause of every gap.

Limits: a bundle is at most 256 MiB, 16 sources, 64 sections, 8 raw sections of at most 64 MiB each.

**What a default bundle never contains.** `cyrinx_diag_bundle_write` takes no raw data at all. It decodes and re-encodes every record it is given and refuses one whose bytes differ from that encoding, a kind or schema version it does not write, a record of another source, out-of-order sequence numbers, unknown flags, or a session commit still carrying an identity the recorder removes. So its bundles hold only the documented record fields, in which payloads and messages appear as a length and SHA-256. Raw PCM or payload bytes can only be added through the separately named `cyrinx_diag_bundle_write_with_raw`, and such a bundle carries the contains-raw flag in its header, which the reader checks against the sections present. A test builds a default bundle from records that were given payloads and session messages and finds no 8-byte run of any of them in it, while each one's digest is there; the same search finds the payload in a bundle written with a raw section.

**Reading.** `cyrinx_diag_bundle_open` validates the whole bundle before anything is used: size against the limit and the header, magic, major version (a later major is `UNSUPPORTED`), the trailer and every section hash, every section inside the bundle, the manifest first and decodable with a record format it reads (a later one is `UNSUPPORTED`), distinct source ids and a dropped total equal to the sources' sum, one records section per manifest source holding whole records of that source in increasing sequence below its next sequence and the stated count, raw sections only after every records section with valid metadata, size and a manifest source, the raw count and flag, and the content digest. An optional section of a type it does not know is skipped and counted; an unknown required section is `UNSUPPORTED`. Records of kinds or schema versions it does not know are accepted, to be skipped or decoded with `cyrinx_diag_decode`. Then `cyrinx_diag_bundle_manifest`, `cyrinx_diag_bundle_records` (the offset and length of a source's records, to walk with `cyrinx_diag_next_record`) and `cyrinx_diag_bundle_raw` give access, re-checking the structure but not the hashes. The same records always give the same bytes.

## Reading a bundle as JSON

```sh
swift run cyrinx-diag-json path/to/bundle.cxdiag > bundle.json
python3 -m json.tool bundle.json   # indented, for reading
```

`cyrinx-diag-json` (in `Examples/DiagJSON`) calls `cyrinx_diag_bundle_to_json`, which validates the bundle exactly as `cyrinx_diag_bundle_open` does and then writes one line of JSON. A bundle that does not validate prints the reason and exits 1. [`docs/schemas/diagnostic-bundle-v1.schema.json`](schemas/diagnostic-bundle-v1.schema.json) describes the output; every record field has the name in the kinds table above (fields of an embedded structure are prefixed, as `profile.id` or `result.evm_rms`).

The export is in C rather than a Python script so that it is the same code on every platform, an app can produce it on a phone without Python, and it can only show what the validating reader accepted. It is deterministic: fixed key order, integers in decimal, doubles with 17 significant digits and a `.` whatever the calling thread's locale (no shared locale state is read, so concurrent exports in other locales cannot change it), `"NaN"`, `"Infinity"` and `"-Infinity"` for values JSON cannot hold, byte arrays as lowercase hex. A record of a kind the library does not know, one that does not decode, or a session commit still carrying an identity the recorder removes, has `"fields": null` and its payload's SHA-256, not its bytes. A raw section appears as its metadata, length and SHA-256, never its bytes, so even a bundle with opt-in raw content exports none of it. The output buffer may not overlap the bundle, since the bundle is reread while the export is written; an overlapping buffer is refused with `INVALID_ARGUMENT` before anything is written. The command-line reader opens the file once and takes its size from that handle, so a symlink to an oversized file is refused before it is read.

`Tests/Fixtures/diag/bundle-v1.cxdiag` and `bundle-v1.json` are a committed bundle and its export. `CyrinxDiagJSONTests` checks that the library still writes exactly those bytes and still reads the committed bundle; `Tests/ContractTools/test_diag_json_schema.py` validates the JSON against the schema (with a small validator for the schema's keywords, which refuses a schema using any other keyword) and requires thirteen broken variants and a bare `Infinity` token to fail. After a deliberate format or writer change, regenerate both files with `CYRINX_DIAG_WRITE_FIXTURES=1 swift test --filter CyrinxDiagJSONTests`; the fixture also changes if the library version or registered profile 8's classification does.

## Route facts

A platform adapter describes its route with `cyrinx_diag_record_route`: up to 16 key-value pairs, keys of 1 to 31 bytes from `a-z 0-9 _ . -`, values of up to 63 bytes of UTF-8 with no control characters. Record a route when the stream starts and again whenever it changes (with a `gap` record carrying the route-change cause). Keys suggested by the desk investigation of 2026-11-30, as a starting vocabulary (a convention, not checked by the library):

| Key | Example value |
|---|---|
| `input.device`, `output.device` | `Pixel 7a bottom mic`, `MacBook Pro speakers` |
| `input.channels`, `output.channels` | `2` |
| `input.layout` | `interleaved`, `planar`, `mono duplicated` |
| `input.sample_rate`, `output.sample_rate` | `48000` |
| `input.processing` | `unprocessed`, `voice communication` |
| `output.speaker` | `left`, `right`, `both` |
| `resampled` | `no`, `44100 to 48000` |

## Feeding the recorder

The record functions exist; nothing calls them yet. What each layer is expected to call:

| Layer | Calls | When |
|---|---|---|
| Any owner of a recorder | `record_versions` | once after create |
| Platform audio adapter (Apple C3-14, Android C3-15) | `record_route`; `record_gap` with capture overflow, declared, route change or interruption | at stream start and every route change; at every discontinuity it reports to the streaming contexts |
| Transmitter owner (control thread) | `record_profile` (transmit); `record_tx_event` for each polled event; `record_tx_snapshot` periodically and at stop | as events are polled |
| Receiver owner | `record_profile` (receive); `record_batch` for each decode; the reserved receiver kinds once C3-09 lands | per frame |
| Session engine owner (C3-17) | `record_session_step` for every step; `record_session_commit` for every commit read from a cursor; `record_gap` with events-not-observed when a cursor overflows | per step |
| Control bearer (C3-12) | `record_control` per encoded or decoded message | per message |

## Reading records

`cyrinx_diag_recorder_drain` copies whole records, oldest first, into a caller buffer of at least 2048 bytes (the largest record). `cyrinx_diag_next_record` walks a buffer of records and returns each header with the payload's offset; it stops with `CYRINX_STATUS_ERR_DECODE` at bytes that are not a whole record. `cyrinx_diag_decode` decodes a record of a known kind into its structure, after checking that every header field of the view matches the record in the buffer; it returns `CYRINX_STATUS_ERR_UNSUPPORTED` for a kind it does not know (skip it), and writes nothing on any failure.

## Evidence

All digital, on macOS arm64:

- `CyrinxDiagRecordTests`: every kind round-trips byte for byte against independently built structures; the header, a gap, a note and the versions payload are pinned byte for byte; unknown kinds and longer, newer records are skipped or decoded; short records, bad headers, forged and stale views are rejected without output.
- `CyrinxDiagKindsTests`: names; the batch mask bound; argument and route text rules; no allocator call on any producer path of these kinds; and no 8-byte run of any payload or message given to the batch, control or session records appears in the drained records, while each digest does.
- `CyrinxDiagRecordInputTests`: argument and text rules of the general kinds.
- `CyrinxDiagRecorderTests`, `CyrinxDiagRecorderThreadTests`: configuration limits; memory from the injected allocator within its bound; overflow accounting checked against the missing sequence numbers; reset; no allocator call on the producer path, with a negative control; a producer thread and a consumer thread accounting for 20000 attempts.
- `CyrinxDiagBundleTests`: round trip of records and manifest; determinism; the no-payload property with its positive control; the writer's refusals, each leaving the output untouched; raw-section checks.
- `CyrinxDiagBundleReaderTests`: a later major version is refused, later minor additions are skipped, an unknown required section is refused; every truncation of a bundle is refused, also with its hashes recomputed; limits; 2000 seeded corruptions refused when unsigned, and with hashes recomputed (so the structural checks behind them are what runs) opened or refused and then read record by record.
- `CyrinxDiagJSONTests`: the committed fixture; determinism and the size query (a refused call writes only the size); values JSON cannot hold; unknown kinds exported without their payload; no 8-byte run of any payload or message given to the recorder appears in the JSON as bytes or hex, and a bundle with an opt-in raw section exports only its length and digest; 600 seeded corruptions with recomputed hashes export JSON that Foundation parses, or nothing; an output buffer that overlaps the bundle is refused with nothing written.
- `test_diag_json_schema.py`: the committed export against the schema, thirteen broken variants and a bare `Infinity` refused.
- `CyrinxDiagFuzzTests`: 3000 seeded mutations of a record stream holding every kind, read and decoded into structures of exactly their size, reaching every outcome.
- `scripts/check-abi-layout.py` compiles the layout assertions for the four Android ABIs.
