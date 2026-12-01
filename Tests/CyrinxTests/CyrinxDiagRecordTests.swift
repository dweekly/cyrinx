import CCyrinx
import Foundation
import Testing

/// Diagnostic records (C3-26): layouts, a round trip of every kind, forward compatibility,
/// argument checks and text rules.
@Suite struct CyrinxDiagRecordTests {
    @Test func structuresHaveTheirNamedSizes() {
        #expect(MemoryLayout<cyrinx_diag_recorder_config_t>.size == Int(CYRINX_DIAG_RECORDER_CONFIG_V1_SIZE))
        #expect(
            MemoryLayout<cyrinx_diag_recorder_snapshot_t>.size == Int(CYRINX_DIAG_RECORDER_SNAPSHOT_V1_SIZE))
        #expect(MemoryLayout<cyrinx_diag_record_view_t>.size == Int(CYRINX_DIAG_RECORD_VIEW_V1_SIZE))
        #expect(MemoryLayout<cyrinx_diag_versions_t>.size == Int(CYRINX_DIAG_VERSIONS_V1_SIZE))
        #expect(MemoryLayout<cyrinx_diag_profile_record_t>.size == Int(CYRINX_DIAG_PROFILE_RECORD_V1_SIZE))
        #expect(MemoryLayout<cyrinx_diag_batch_record_t>.size == Int(CYRINX_DIAG_BATCH_RECORD_V1_SIZE))
        #expect(
            MemoryLayout<cyrinx_diag_session_step_record_t>.size
                == Int(CYRINX_DIAG_SESSION_STEP_RECORD_V1_SIZE))
        #expect(
            MemoryLayout<cyrinx_diag_session_commit_record_t>.size
                == Int(CYRINX_DIAG_SESSION_COMMIT_RECORD_V1_SIZE))
        #expect(MemoryLayout<cyrinx_diag_control_record_t>.size == Int(CYRINX_DIAG_CONTROL_RECORD_V1_SIZE))
        #expect(MemoryLayout<cyrinx_diag_route_record_t>.size == Int(CYRINX_DIAG_ROUTE_RECORD_V1_SIZE))
        #expect(MemoryLayout<cyrinx_diag_gap_record_t>.size == Int(CYRINX_DIAG_GAP_RECORD_V1_SIZE))
        #expect(MemoryLayout<cyrinx_diag_note_record_t>.size == Int(CYRINX_DIAG_NOTE_RECORD_V1_SIZE))
        #expect(MemoryLayout<cyrinx_diag_batch_record_t>.offset(of: \.block_mask) == 208)
        #expect(MemoryLayout<cyrinx_diag_record_view_t>.offset(of: \.payload_offset) == 48)
        #expect(CYRINX_DIAG_STATUS_DROPPED == CYRINX_STATUS_ERR_BUSY)
    }

    @Test func kindNamesAndVersions() {
        let names =
            ["versions", "profile", "batch", "tx_event", "tx_snapshot", "session_step"]
            + ["session_commit", "control", "route", "gap", "note"]
        for (index, name) in names.enumerated() {
            let kind = UInt32(index + 1)
            #expect(cyrinx_diag_kind_name(kind).map { String(cString: $0) } == name)
            #expect(cyrinx_diag_kind_schema_version(kind) == 1)
        }
        let reserved = [CYRINX_DIAG_KIND_RESERVED_RX_EVENT, CYRINX_DIAG_KIND_RESERVED_RX_SNAPSHOT]
        for kind in reserved + [0, 999] {
            #expect(cyrinx_diag_kind_name(kind) == nil)
            #expect(cyrinx_diag_kind_schema_version(kind) == 0)
        }
    }

    // MARK: - Round trip

    @Test func everyKindRoundTrips() throws {
        let recorder = try Diag.Recorder()
        let fixture = DiagFixture()
        try fixture.recordAll(recorder.pointer)
        let bytes = try recorder.drainAll()
        let records = try Diag.records(bytes)
        try #require(records.count == fixture.kinds.count)
        for (index, record) in records.enumerated() {
            #expect(record.kind == fixture.kinds[index])
            #expect(record.view.schema_version == 1)
            #expect(record.view.sequence == UInt64(index + 1))
            #expect(record.view.source_id == 7)
            #expect(record.view.time_domain == CYRINX_DIAG_TIME_SAMPLE_CLOCK)
            #expect(record.view.time == 1_000 + UInt64(index))
            #expect(record.view.flags == 0)
            #expect(record.view.record_bytes <= UInt64(CYRINX_DIAG_MAX_RECORD_BYTES))
        }
        try fixture.checkDecoded(bytes, records)
    }

    /// The header and a payload, byte for byte as docs/DIAGNOSTICS.md lays them out. Encoding and
    /// decoding share one field table, so a round trip alone cannot catch a layout change.
    @Test func wireLayoutIsPinned() throws {
        let recorder = try Diag.Recorder()
        #expect(
            cyrinx_diag_record_gap(recorder.pointer, CYRINX_DIAG_TIME_SAMPLE_CLOCK, 0x1122, 3, 40, 12)
                == CYRINX_STATUS_OK)
        #expect(
            cyrinx_diag_record_note(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, 0x0102, "\u{E9}!", 3) == 0)
        let bytes = try recorder.drainAll()
        let u64 = { (value: UInt64) in (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
        let gap: [UInt8] =
            [10, 0, 1, 0, 20, 0, 0, 0] + u64(1) + u64(0x1122) + [7, 0, 0, 0, 1, 0, 0, 0]
            + [3, 0, 0, 0] + u64(40) + u64(12)
        let note: [UInt8] =
            [11, 0, 1, 0, 9, 0, 0, 0] + u64(2) + u64(0) + [7, 0, 0, 0, 0, 0, 0, 0]
            + [2, 1, 0, 0, 3, 0, 0xC3, 0xA9, 0x21]
        #expect(bytes == gap + note)
    }

    @Test func batchMaskBeyondItsBoundIsMarkedTruncated() throws {
        let recorder = try Diag.Recorder()
        var result = DiagFixture.batchResult()
        let mask = (0..<600).map { UInt8($0 % 3 == 0 ? 1 : 0) }
        #expect(
            cyrinx_diag_record_batch(
                recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, CYRINX_DIAG_BATCH_DECODE, CYRINX_STATUS_OK,
                &result,
                mask, mask.count, nil, 0) == CYRINX_STATUS_OK)
        let bytes = try recorder.drainAll()
        let records = try Diag.records(bytes)
        var decoded = Diag.prefixed(
            cyrinx_diag_batch_record_t(), size: CYRINX_DIAG_BATCH_RECORD_V1_SIZE,
            version: CYRINX_DIAG_BATCH_RECORD_ABI_VERSION)
        try #require(Diag.decode(bytes, records[0], into: &decoded) == CYRINX_STATUS_OK)
        #expect(decoded.mask_bits == CYRINX_DIAG_MAX_MASK_BITS)
        #expect(decoded.mask_truncated == 1)
        #expect(decoded.mask_length == 64)
        #expect(decoded.payload_hashed == 0)
        #expect(decoded.payload_bytes == 0)
        let packed = Diag.bytes(decoded.block_mask)
        var index = 0
        while index < Int(CYRINX_DIAG_MAX_MASK_BITS) {
            let bit = (packed[index / 8] >> UInt8(index % 8)) & 1
            #expect(bit == mask[index], "bit \(index)")
            index += 1
        }
    }

    // MARK: - Forward compatibility

    /// A record of a kind this library does not know is returned for skipping; a known kind with a
    /// newer schema version and extra trailing bytes decodes the fields this library knows.
    @Test func readerSkipsUnknownKindsAndToleratesLongerRecords() throws {
        let recorder = try Diag.Recorder()
        #expect(
            cyrinx_diag_record_gap(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, 3, 40, 12) == CYRINX_STATUS_OK)
        #expect(
            cyrinx_diag_record_note(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, 5, "end", 3)
                == CYRINX_STATUS_OK)
        let written = try recorder.drainAll()
        let original = try Diag.records(written)
        let gapEnd = Int(original[0].view.record_bytes)

        var gap = Array(written[0..<gapEnd])
        gap[2] = 7  // schema version 7
        let extra: [UInt8] = [0xAA, 0xBB, 0xCC, 0xDD, 0xEE]
        Self.setPayloadLength(&gap, UInt32(gap.count - 32 + extra.count))
        gap += extra

        var unknown = [UInt8](repeating: 0, count: 32)
        unknown[0] = 0xE7
        unknown[1] = 0x03  // kind 999
        unknown[2] = 1
        let unknownPayload = [UInt8](repeating: 0x5A, count: 21)
        Self.setPayloadLength(&unknown, UInt32(unknownPayload.count))
        unknown += unknownPayload

        let stream = unknown + gap + Array(written[gapEnd...])
        let records = try Diag.records(stream)
        try #require(records.count == 3)
        #expect(records[0].kind == 999)
        #expect(records[0].view.payload_bytes == 21)
        var note = Diag.prefixed(
            cyrinx_diag_note_record_t(), size: CYRINX_DIAG_NOTE_RECORD_V1_SIZE,
            version: CYRINX_DIAG_NOTE_RECORD_ABI_VERSION)
        #expect(Diag.decode(stream, records[0], into: &note) == CYRINX_STATUS_ERR_UNSUPPORTED)

        #expect(records[1].view.schema_version == 7)
        var decodedGap = Diag.prefixed(
            cyrinx_diag_gap_record_t(), size: CYRINX_DIAG_GAP_RECORD_V1_SIZE,
            version: CYRINX_DIAG_GAP_RECORD_ABI_VERSION)
        try #require(Diag.decode(stream, records[1], into: &decodedGap) == CYRINX_STATUS_OK)
        #expect(decodedGap.causes == 3 && decodedGap.start == 40 && decodedGap.length == 12)

        try #require(Diag.decode(stream, records[2], into: &note) == CYRINX_STATUS_OK)
        #expect(note.code == 5 && Diag.string(note.text, length: note.text_length) == "end")
    }

    @Test func aRecordShorterThanItsFieldsIsRejectedWithoutOutput() throws {
        let recorder = try Diag.Recorder()
        #expect(
            cyrinx_diag_record_gap(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, 1, 2, 3) == CYRINX_STATUS_OK)
        var bytes = try recorder.drainAll()
        bytes.removeLast(1)
        Self.setPayloadLength(&bytes, UInt32(bytes.count - 32))
        let records = try Diag.records(bytes)
        var gap = Diag.prefixed(
            cyrinx_diag_gap_record_t(), size: CYRINX_DIAG_GAP_RECORD_V1_SIZE,
            version: CYRINX_DIAG_GAP_RECORD_ABI_VERSION)
        gap.causes = 0xFEED
        #expect(Diag.decode(bytes, records[0], into: &gap) == CYRINX_STATUS_ERR_DECODE)
        #expect(gap.causes == 0xFEED)
    }

    @Test func malformedHeadersStopReading() throws {
        let recorder = try Diag.Recorder()
        #expect(
            cyrinx_diag_record_gap(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, 1, 2, 3) == CYRINX_STATUS_OK)
        let bytes = try recorder.drainAll()
        func status(_ data: [UInt8]) -> cyrinx_abi_status_t {
            var offset = 0
            var view = Diag.emptyView()
            return data.withUnsafeBufferPointer {
                cyrinx_diag_next_record($0.baseAddress, $0.count, &offset, &view)
            }
        }
        #expect(status(bytes) == CYRINX_STATUS_OK)
        #expect(status(Array(bytes[0..<31])) == CYRINX_STATUS_ERR_DECODE)
        #expect(status(Array(bytes.dropLast())) == CYRINX_STATUS_ERR_DECODE)
        var zeroKind = bytes
        zeroKind[0] = 0
        #expect(status(zeroKind) == CYRINX_STATUS_ERR_DECODE)
        var zeroVersion = bytes
        zeroVersion[2] = 0
        #expect(status(zeroVersion) == CYRINX_STATUS_ERR_DECODE)
        var huge = bytes
        Self.setPayloadLength(&huge, CYRINX_DIAG_MAX_READ_PAYLOAD_BYTES + 1)
        #expect(status(huge) == CYRINX_STATUS_ERR_DECODE)
        var wrapping = bytes
        Self.setPayloadLength(&wrapping, UInt32.max)
        #expect(status(wrapping) == CYRINX_STATUS_ERR_DECODE)

        var offset = bytes.count + 1
        var view = Diag.emptyView()
        #expect(
            bytes.withUnsafeBufferPointer {
                cyrinx_diag_next_record($0.baseAddress, $0.count, &offset, &view)
            }
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

    /// A view that does not describe a record inside the buffer cannot make decode read outside it.
    @Test func decodeRechecksTheViewAgainstTheBuffer() throws {
        let recorder = try Diag.Recorder()
        #expect(
            cyrinx_diag_record_gap(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, 1, 2, 3) == CYRINX_STATUS_OK)
        let bytes = try recorder.drainAll()
        let record = try Diag.records(bytes)[0]
        var gap = Diag.prefixed(
            cyrinx_diag_gap_record_t(), size: CYRINX_DIAG_GAP_RECORD_V1_SIZE,
            version: CYRINX_DIAG_GAP_RECORD_ABI_VERSION)
        var forged = record
        forged.view.payload_bytes = 60_000
        #expect(Diag.decode(bytes, forged, into: &gap) == CYRINX_STATUS_ERR_DECODE)
        forged = record
        forged.view.payload_offset = UInt64.max
        #expect(Diag.decode(bytes, forged, into: &gap) == CYRINX_STATUS_ERR_DECODE)
        forged = record
        forged.view.payload_offset = 8
        #expect(Diag.decode(bytes, forged, into: &gap) == CYRINX_STATUS_ERR_DECODE)
        var note = Diag.prefixed(
            cyrinx_diag_note_record_t(), size: CYRINX_DIAG_NOTE_RECORD_V1_SIZE,
            version: CYRINX_DIAG_NOTE_RECORD_ABI_VERSION)
        var view = record.view
        #expect(
            bytes.withUnsafeBufferPointer {
                cyrinx_diag_decode($0.baseAddress, $0.count, &view, CYRINX_DIAG_KIND_NOTE, &note)
            } == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        var small = Diag.prefixed(
            cyrinx_diag_gap_record_t(), size: CYRINX_DIAG_GAP_RECORD_V1_SIZE - 1,
            version: CYRINX_DIAG_GAP_RECORD_ABI_VERSION)
        #expect(Diag.decode(bytes, record, into: &small) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

    static func setPayloadLength(_ record: inout [UInt8], _ length: UInt32) {
        record[4] = UInt8(truncatingIfNeeded: length)
        record[5] = UInt8(truncatingIfNeeded: length >> 8)
        record[6] = UInt8(truncatingIfNeeded: length >> 16)
        record[7] = UInt8(truncatingIfNeeded: length >> 24)
    }
}
