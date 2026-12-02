import CCyrinx
import Foundation
import Testing

/// Support bundles (C3-26): round trip, determinism, the no-payload property, the opt-in raw
/// section, and what the writer refuses.
@Suite struct CyrinxDiagBundleTests {
    /// Two recorders: the fixture (one record of every kind, source 7) and a second with gaps and
    /// a drop (source 9).
    static func twoSources() throws -> [Diag.Source] {
        let first = try Diag.Recorder()
        try DiagFixture().recordAll(first.pointer)
        let second = try Diag.Recorder(Diag.config(ring: CYRINX_DIAG_MIN_RING_BYTES, source: 9))
        var index: UInt64 = 0
        while index < 200 {
            _ = cyrinx_diag_record_gap(second.pointer, CYRINX_DIAG_TIME_SAMPLE_CLOCK, index, 1, index * 10, 5)
            index += 1
        }
        return [try Diag.source(first), try Diag.source(second)]
    }

    @Test func structuresHaveTheirNamedSizes() {
        #expect(MemoryLayout<cyrinx_diag_bundle_source_t>.size == Int(CYRINX_DIAG_BUNDLE_SOURCE_SIZE))
        #expect(MemoryLayout<cyrinx_diag_raw_section_t>.size == Int(CYRINX_DIAG_RAW_SECTION_SIZE))
        #expect(MemoryLayout<cyrinx_diag_bundle_info_t>.size == Int(CYRINX_DIAG_BUNDLE_INFO_V1_SIZE))
        #expect(MemoryLayout<cyrinx_diag_bundle_manifest_t>.size == Int(CYRINX_DIAG_BUNDLE_MANIFEST_V1_SIZE))
        #expect(MemoryLayout<cyrinx_diag_raw_info_t>.size == Int(CYRINX_DIAG_RAW_INFO_V1_SIZE))
        #expect(MemoryLayout<cyrinx_diag_bundle_manifest_t>.offset(of: \.sources) == 248)
    }

    @Test func bundleRoundTripsRecordsAndManifest() throws {
        let sources = try Self.twoSources()
        let bundle = try Diag.bundle(sources, revision: "abc123 \u{2013} dirty").get()
        let (status, info) = Diag.open(bundle)
        try #require(status == CYRINX_STATUS_OK)
        #expect(info.format_major == 1 && info.format_minor == 0)
        #expect(info.flags == 0 && info.raw_count == 0 && info.skipped_sections == 0)
        #expect(info.section_count == 3 && info.source_count == 2)
        #expect(info.total_bytes == UInt64(bundle.count))
        #expect(Diag.bytes(info.bundle_sha256) == Diag.sha256(Array(bundle.dropLast(32))))
        let drained = sources.map { try? Diag.records($0.records).count }
        #expect(info.record_count == UInt64(drained.compactMap { $0 }.reduce(0, +)))

        let (manifestStatus, manifest) = Diag.manifest(bundle)
        try #require(manifestStatus == CYRINX_STATUS_OK)
        #expect(
            Diag.string(manifest.source_revision, length: manifest.source_revision_length)
                == "abc123 \u{2013} dirty")
        #expect(
            Diag.string(manifest.library_version, length: manifest.library_version_length)
                == String(cString: cyrinx_version()))
        #expect(manifest.record_format_version == CYRINX_DIAG_RECORD_FORMAT_VERSION)
        #expect(manifest.source_count == 2 && manifest.raw_count == 0)
        #expect(Diag.bytes(manifest.content_sha256) == Diag.bytes(info.content_sha256))
        let summaries = withUnsafeBytes(of: manifest.sources) {
            Array($0.bindMemory(to: cyrinx_diag_bundle_source_summary_t.self))
        }
        #expect(summaries[0].source_id == 7 && summaries[1].source_id == 9)
        #expect(summaries[1].records_dropped == sources[1].counters.records_dropped)
        #expect(summaries[1].records_dropped > 0)
        #expect(manifest.records_dropped == sources[1].counters.records_dropped)
        #expect(summaries[1].first_sequence == 1)

        for (index, source) in sources.enumerated() {
            var offset = 0
            var length = 0
            let located = bundle.withUnsafeBufferPointer {
                cyrinx_diag_bundle_records($0.baseAddress, $0.count, UInt32(index), &offset, &length)
            }
            try #require(located == CYRINX_STATUS_OK)
            #expect(Array(bundle[offset..<(offset + length)]) == source.records)
            #expect(summaries[index].records_in_bundle == UInt64(try Diag.records(source.records).count))
        }
        var offset = 0
        var length = 0
        #expect(
            bundle.withUnsafeBufferPointer {
                cyrinx_diag_bundle_records($0.baseAddress, $0.count, 2, &offset, &length)
            }
                == CYRINX_STATUS_ERR_NOT_FOUND)
        let region = try Diag.records(Array(bundle[0..<0]))
        #expect(region.isEmpty)
    }

    @Test func sameRecordsGiveTheSameBytes() throws {
        let first = try Diag.bundle(try Self.twoSources()).get()
        let second = try Diag.bundle(try Self.twoSources()).get()
        #expect(first == second)
        let other = try Diag.bundle(try Self.twoSources(), revision: "other").get()
        #expect(other != first)
    }

    /// The batch, control and session records were given payloads and messages. No 8-byte run
    /// of any appears in a default bundle. The positive control puts one payload in a raw section, which
    /// the search must then find, and which sets the header flag.
    @Test func defaultBundleHoldsNoPayloadBytes() throws {
        let fixture = DiagFixture()
        let recorder = try Diag.Recorder()
        try fixture.recordAll(recorder.pointer)
        let sources = [try Diag.source(recorder)]
        let bundle = try Diag.bundle(sources).get()
        var secrets = [fixture.batchPayload, fixture.controlPayload, DiagFixture.receivedMessage]
        secrets += (0..<3).map { DiagFixture.effectMessage($0) }
        for (index, secret) in secrets.enumerated() {
            #expect(!Diag.containsAnyWindow(bundle, of: secret), "secret \(index)")
            #expect(Diag.containsAnyWindow(bundle, of: Diag.sha256(secret), window: 32), "digest \(index)")
        }

        let raw = fixture.batchPayload.withUnsafeBufferPointer { payload in
            [
                cyrinx_diag_raw_section_t(
                    bytes: payload.baseAddress, length: UInt64(payload.count),
                    content: CYRINX_DIAG_RAW_PAYLOAD,
                    source_id: 7, start: 0, channels: 0, sample_rate: 0)
            ]
        }
        // The pointer above is only used inside this scope through `withSources`.
        let withRaw = fixture.batchPayload.withUnsafeBufferPointer { payload -> [UInt8]? in
            var section = raw[0]
            section.bytes = payload.baseAddress
            return try? Diag.bundle(sources, raw: [section]).get()
        }
        let opted = try #require(withRaw)
        #expect(Diag.containsAnyWindow(opted, of: fixture.batchPayload))
        let (status, info) = Diag.open(opted)
        try #require(status == CYRINX_STATUS_OK)
        #expect(info.flags == CYRINX_DIAG_BUNDLE_FLAG_CONTAINS_RAW && info.raw_count == 1)
        var rawInfo = cyrinx_diag_raw_info_t()
        rawInfo.struct_size = CYRINX_DIAG_RAW_INFO_V1_SIZE
        rawInfo.abi_version = CYRINX_DIAG_RAW_INFO_ABI_VERSION
        try #require(
            opted.withUnsafeBufferPointer { cyrinx_diag_bundle_raw($0.baseAddress, $0.count, 0, &rawInfo) }
                == 0)
        #expect(rawInfo.content == CYRINX_DIAG_RAW_PAYLOAD && rawInfo.length == 300)
        #expect(
            Array(opted[Int(rawInfo.offset)..<Int(rawInfo.offset + rawInfo.length)]) == fixture.batchPayload)
        #expect(Diag.bytes(rawInfo.sha256) == Diag.sha256(fixture.batchPayload))
        #expect(
            opted.withUnsafeBufferPointer { cyrinx_diag_bundle_raw($0.baseAddress, $0.count, 1, &rawInfo) }
                == CYRINX_STATUS_ERR_NOT_FOUND)
        // The default writer has no way to take raw content, and the raw writer needs some.
        var written = 0
        #expect(
            cyrinx_diag_bundle_write_with_raw("r", nil, 0, nil, 0, nil, 0, &written)
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

    // MARK: - Writer refusals

    /// A record stream with one hand-made change, given to the writer as the only source.
    static func refused(_ change: (inout [UInt8], inout cyrinx_diag_recorder_snapshot_t) -> Void) throws
        -> Bool
    {
        let recorder = try Diag.Recorder()
        _ = cyrinx_diag_record_gap(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, 1, 2, 3)
        _ = cyrinx_diag_record_note(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, 1, "n", 1)
        var source = try Diag.source(recorder)
        change(&source.records, &source.counters)
        var sentinel = [UInt8](repeating: 0xA5, count: 4_096)
        var written = 77
        let status = Diag.withSources([source]) { described in
            Diag.write("r", described, nil, &sentinel, sentinel.count, &written)
        }
        return status == CYRINX_STATUS_ERR_INVALID_ARGUMENT && written == 77
            && sentinel.allSatisfy { $0 == 0xA5 }
    }

    @Test func writerRefusesRecordsItDidNotWrite() throws {
        #expect(try !Self.refused { _, _ in })  // the unchanged stream is accepted
        #expect(try Self.refused { records, _ in records[0] = 99 })  // unknown kind
        #expect(try Self.refused { records, _ in records[2] = 2 })  // a schema version it does not write
        #expect(try Self.refused { records, _ in records[24] = 8 })  // another source
        #expect(try Self.refused { records, _ in records[30] = 1 })  // a flag
        #expect(
            try Self.refused { records, _ in
                records[28] = 0
                records[16] = 1
            })  // time in domain 0
        #expect(try Self.refused { records, _ in records[8] = 2 })  // sequence not increasing
        #expect(try Self.refused { _, counters in counters.next_sequence = 2 })  // past the counters
        #expect(try Self.refused { records, _ in records.removeLast() })  // a partial record
        #expect(try Self.refused { _, counters in counters.abi_version = 9 })
        // Trailing bytes after the gap's fields: decodable, but not what this library writes.
        #expect(
            try Self.refused { records, _ in
                records.insert(0xAB, at: 52)
                Diag.put32(&records, 4, 21)
            })
        // A note whose text is not valid UTF-8.
        #expect(try Self.refused { records, _ in records[records.count - 1] = 0xFF })
    }

    @Test func writerChecksItsArguments() throws {
        let sources = try Self.twoSources()
        var written = 0
        let status: (String, [Diag.Source]) -> cyrinx_abi_status_t = { revision, list in
            Diag.withSources(list) { Diag.write(revision, $0, nil, nil, 0, &written) }
        }
        #expect(status("ok", sources) == CYRINX_STATUS_ERR_BUFFER_TOO_SMALL)
        #expect(status("", sources) == CYRINX_STATUS_ERR_BUFFER_TOO_SMALL)
        #expect(status("line\nbreak", sources) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(status(String(repeating: "r", count: 129), sources) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(status(String(repeating: "r", count: 128), sources) == CYRINX_STATUS_ERR_BUFFER_TOO_SMALL)
        #expect(status("ok", []) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(status("ok", [sources[0], sources[0]]) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(status("ok", Array(repeating: sources[1], count: 17)) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(
            cyrinx_diag_bundle_write("ok", nil, 1, nil, 0, &written) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        // A capacity one byte short is a size query; nothing but the size is written.
        let needed = try Diag.bundle(sources).get().count
        var out = [UInt8](repeating: 0x5A, count: needed - 1)
        written = 0
        let short = Diag.withSources(sources) {
            Diag.write("test-revision", $0, nil, &out, out.count, &written)
        }
        #expect(short == CYRINX_STATUS_ERR_BUFFER_TOO_SMALL && written == needed)
        #expect(out.allSatisfy { $0 == 0x5A })
        // An empty source is a valid source with no records.
        let empty = try Diag.Recorder(Diag.config(source: 3))
        let bundle = try Diag.bundle([try Diag.source(empty)]).get()
        #expect(Diag.open(bundle).0 == CYRINX_STATUS_OK && Diag.open(bundle).1.record_count == 0)
    }

    @Test func rawSectionsAreChecked() throws {
        let sources = try Self.twoSources()
        let samples = [UInt8](repeating: 1, count: 4 * 2 * 10)
        func status(_ change: (inout cyrinx_diag_raw_section_t) -> Void) -> cyrinx_abi_status_t {
            samples.withUnsafeBufferPointer { pointer in
                var raw = cyrinx_diag_raw_section_t(
                    bytes: pointer.baseAddress, length: UInt64(pointer.count),
                    content: CYRINX_DIAG_RAW_PCM_F32LE,
                    source_id: 7, start: 100, channels: 2, sample_rate: 48_000)
                change(&raw)
                var written = 0
                return Diag.withSources(sources) { Diag.write("r", $0, [raw], nil, 0, &written) }
            }
        }
        #expect(status { _ in } == CYRINX_STATUS_ERR_BUFFER_TOO_SMALL)
        #expect(status { $0.length -= 4 } == CYRINX_STATUS_ERR_INVALID_ARGUMENT)  // not whole frames
        #expect(status { $0.channels = 3 } == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(status { $0.sample_rate = 0 } == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(status { $0.content = 9 } == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(status { $0.bytes = nil } == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(
            status { $0.length = UInt64(CYRINX_DIAG_BUNDLE_MAX_RAW_BYTES) + 1 }
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }
}
