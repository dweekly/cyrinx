# Structured diagnostics (C3-26, C core part)

## In plain English

When a transfer fails on a phone, the people investigating need facts, not a description: which settings were in use, which blocks of each frame were received, which microphone combination the receiver chose and why, whether audio was clipped or samples were lost, what the audio route looked like, and what the session engine decided and when. The diagnostics module in `cyrinx_diag.h` gives the C core one place to keep such facts: a bounded memory buffer of small, versioned, self-describing records. The audio thread can add a record without allocating memory, taking a lock or logging; a worker thread copies the records out. When the buffer is full the newest record is refused, and exactly how many were refused, and which, is counted.

What exists so far is the record format, the recorder, the decoder, and three general record kinds: the versions in use, gaps and overflows, and notes. The kinds that record decode results, transmitter and session state, control messages and audio routes are numbered and follow in the next change, then a support-bundle file and a JSON export. Nothing in the library calls the recorder yet. All evidence is digital, from deterministic tests on this Mac.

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

Payload fields follow in the order listed per kind. `u32` and `u64` are little-endian integers; `bytes[n]` is exactly n bytes; `text` is a `u16` length followed by that many bytes of UTF-8 with no control characters.

### Compatibility

- A kind's schema version only ever grows by appending fields. A reader decodes the fields it knows and ignores any bytes after them, so a record from a newer library still decodes.
- A change that is not an append gets a new kind number.
- A reader skips a kind it does not know: `payload_bytes` tells it where the next record starts. Records are never split.
- A record shorter than the fields its reader knows, a length over its bound, or text that is not valid UTF-8 is rejected for that record only.

### Kinds

Kind numbers are stable and never reused. Each decodes, with `cyrinx_diag_decode`, into the structure named.

| Kind | Name | Decodes into | Payload fields, in order |
|---:|---|---|---|
| 1 | `versions` | `cyrinx_diag_versions_t` | `u32` record_format_version, profile_abi_version, batch_result_abi_version, stream_tx_abi_version, session_abi_version, control_wire_version, control_geometry_abi_version, bulk_policy_version, registered_profiles; `text` library_version (at most 31 bytes); `bytes[32]` registry_sha256 |
| 2 to 9 | reserved | | profile, batch result, transmitter event, transmitter snapshot, session step, session commit, control message, route; added in the next change |
| 10 | `gap` | `cyrinx_diag_gap_record_t` | `u32` causes; `u64` start, length |
| 11 | `note` | `cyrinx_diag_note_record_t` | `u32` code; `text` text (at most 255 bytes) |
| 12, 13 | reserved | | the streaming receiver's event and snapshot |

- `versions` records the independent version axes of [ADR 0001](adr/0001-canonical-ownership-and-versioning.md) that exist in this library today. `registry_sha256` is a chained digest of every registered profile's identity in whole-registry order (start with 32 zero bytes; for each profile, hash the previous 32 bytes followed by its identity digest), so one value changes whenever any registered profile does.
- `gap` causes are a bit set: 1 capture overflow, 2 declared by the adapter, 4 render underrun, 8 route change, 16 interruption, 32 events not observed. A length of 0 marks a break in continuity with nothing missing.
- `note` text is written by the application or library; it must never be copied from a peer.

`cyrinx_stream_rx.h` (the streaming receiver, C3-09) is not on `main` yet, so kinds 12 and 13 are only reserved. When it lands they are added with their own record functions, decoding into `cyrinx_stream_rx_event_t` and `cyrinx_stream_rx_snapshot_t`, with the event's payload replaced by its length and SHA-256. Readers built before then skip them.

## The recorder

`cyrinx_diag_recorder_create` takes a configuration (source number and ring size, 4096 bytes to 64 MiB) and an optional allocator, and obtains one block of at most 8192 bytes plus the ring size. Nothing else allocates.

| Role | Calls | Threads |
|---|---|---|
| Producer | `cyrinx_diag_record_*` | one thread at a time; real-time safe |
| Consumer | `cyrinx_diag_recorder_drain`, `cyrinx_diag_recorder_snapshot` | one thread at a time, concurrently with the producer |
| Exclusive | `create`, `reset`, `destroy` | no other call in progress |
| Readers | `cyrinx_diag_next_record`, `cyrinx_diag_decode`, `cyrinx_diag_kind_name`, `cyrinx_diag_kind_schema_version` | any thread; they touch only the bytes given |

A producer call does not allocate, lock, wait, log or call back into the application; its work is bounded by the record's size. A test counts every allocator call made inside a window around the producer calls, including when the ring is full, and requires zero, with a negative control that must be counted. Give each producing thread its own recorder; the source number in every record tells them apart.

**Overflow policy: drop the newest.** A record that does not fit in the free space is not stored, but its sequence number is used, so the sequence numbers missing from a drained stream are exactly the dropped records. The snapshot counts them (`records_dropped`, `bytes_dropped`, `first_dropped_sequence`, `last_dropped_sequence`). The producer never overwrites a record the consumer has not drained. `reset` discards buffered records into `records_discarded` and keeps the sequence numbering, so `records_written = records_drained + records_discarded + ring contents` always holds.

A call with a bad argument (a NULL pointer, a time with domain 0 that is not 0, text that is too long or not valid UTF-8) records nothing and uses no sequence number.

## Reading records

`cyrinx_diag_recorder_drain` copies whole records, oldest first, into a caller buffer of at least 2048 bytes (the largest record). `cyrinx_diag_next_record` walks a buffer of records and returns each header with the payload's offset; it stops with `CYRINX_STATUS_ERR_DECODE` at bytes that are not a whole record. `cyrinx_diag_decode` decodes a record of a known kind into its structure, returns `CYRINX_STATUS_ERR_UNSUPPORTED` for a kind it does not know (skip it), and writes nothing on any failure.

## Evidence

All digital, on macOS arm64:

- `CyrinxDiagRecordTests`: layouts; every kind round-trips byte for byte; the header and two payloads are pinned byte for byte; unknown kinds and longer, newer records are skipped or decoded; short records, bad headers and forged views are rejected without output.
- `CyrinxDiagRecordInputTests`: argument and text rules; 3000 seeded mutations of a record stream are read and decoded, reaching every outcome.
- `CyrinxDiagRecorderTests`, `CyrinxDiagRecorderThreadTests`: configuration limits; memory from the injected allocator within its bound; overflow accounting checked against the missing sequence numbers; reset; no allocator call on the producer path, with a negative control; a producer thread and a consumer thread accounting for 20000 attempts.
- `scripts/check-abi-layout.py` compiles the layout assertions for the four Android ABIs.
