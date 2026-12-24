import CCyrinx
import Foundation
import Testing

/// Consistency checks a support bundle must pass beyond its hashes (C3-26). Each case changes one
/// field of a valid bundle and re-signs it, so only the check under test can refuse it.
@Suite struct CyrinxDiagBundleCheckTests {
    /// Manifest body offsets: record_format_version 0, records_dropped 20, then from 60 the library
    /// version and the source revision, each a u16 length and its bytes, then the source entries, each
    /// 104 bytes with records_in_bundle at entry + 8, next_sequence + 32 and records_drained + 64.
    static let manifestBody = 32 + 48

    static func firstSource(_ bundle: [UInt8]) -> Int {
        var at = manifestBody + 60
        for _ in 0..<2 { at += 2 + Int(bundle[at]) + Int(bundle[at + 1]) << 8 }
        return at
    }

    static func changed(_ bundle: [UInt8], _ change: (inout [UInt8]) -> Void) -> cyrinx_abi_status_t {
        var bytes = bundle
        change(&bytes)
        Diag.resign(&bytes)
        return Diag.open(bytes).0
    }

    static func oneSource() throws -> (bundle: [UInt8], source: Diag.Source) {
        let recorder = try Diag.Recorder()
        _ = cyrinx_diag_record_gap(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, 1, 2, 3)
        let source = try Diag.source(recorder)
        return (try Diag.bundle([source]).get(), source)
    }

    @Test func manifestFieldsAreCrossChecked() throws {
        let (bundle, _) = try Self.oneSource()
        let source = Self.firstSource(bundle)
        #expect(
            Diag.get32(bundle, source) == 7 && Diag.get64(bundle, source + 8) == 1, "the first source entry")
        #expect(Self.changed(bundle) { _ in } == CYRINX_STATUS_OK)
        #expect(Self.changed(bundle) { $0[Self.manifestBody] = 0 } == CYRINX_STATUS_ERR_DECODE)
        #expect(Self.changed(bundle) { $0[Self.manifestBody] = 2 } == CYRINX_STATUS_ERR_UNSUPPORTED)
        #expect(Self.changed(bundle) { $0[Self.manifestBody + 20] = 1 } == CYRINX_STATUS_ERR_DECODE)
        // next_sequence equal to the last recorded sequence (1).
        #expect(
            Self.changed(bundle) { Diag.put64(&$0, source + 32, 1) } == CYRINX_STATUS_ERR_DECODE)
        // Fewer records drained than the bundle holds.
        #expect(Diag.get64(bundle, source + 64) == 1)
        #expect(
            Self.changed(bundle) { Diag.put64(&$0, source + 64, 0) } == CYRINX_STATUS_ERR_DECODE)
    }

    @Test func manifestSourceIdsAreDistinct() throws {
        let first = try Diag.Recorder(Diag.config(source: 1))
        let second = try Diag.Recorder(Diag.config(source: 2))
        let bundle = try Diag.bundle([try Diag.source(first), try Diag.source(second)]).get()
        #expect(Self.changed(bundle) { _ in } == CYRINX_STATUS_OK)
        #expect(Self.changed(bundle) { $0[Self.firstSource(bundle) + 104] = 1 } == CYRINX_STATUS_ERR_DECODE)
    }

    /// Counters read before the drain do not describe the records drained after it.
    @Test func countersReadBeforeTheDrainAreRefused() throws {
        let recorder = try Diag.Recorder()
        for _ in 0..<20 { _ = cyrinx_diag_record_gap(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, 1, 2, 3) }
        let before = recorder.snapshot()
        let source = try Diag.source(recorder)
        #expect(before.records_drained == 0 && source.counters.records_drained == 20)
        #expect(throws: Diag.Failure.self) {
            try Diag.bundle([Diag.Source(records: source.records, counters: before)]).get()
        }
        #expect(Diag.open(try Diag.bundle([source]).get()).0 == CYRINX_STATUS_OK)
        // Nor do counters read after an earlier drain, though they count more records than these.
        for _ in 0..<10 { _ = cyrinx_diag_record_gap(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, 1, 2, 3) }
        let between = recorder.snapshot()
        let later = try Diag.source(recorder)
        #expect(between.records_drained == 20 && between.next_sequence == 31)
        #expect(throws: Diag.Failure.self) {
            try Diag.bundle([Diag.Source(records: later.records, counters: between)]).get()
        }
        #expect(Diag.open(try Diag.bundle([later]).get()).0 == CYRINX_STATUS_OK)
        // Nor when records dropped since would make up the numbers, though one was dropped before.
        for first in [UInt64(31), 21] {
            var dropping = between
            (dropping.records_dropped, dropping.first_dropped_sequence, dropping.next_sequence) = (
                10, first, 41
            )
            #expect(throws: Diag.Failure.self) {
                try Diag.bundle([Diag.Source(records: later.records, counters: dropping)]).get()
            }
        }
    }

    static func withRaw(_ source: Diag.Source, sourceId: UInt32, channels: UInt32 = 2) throws -> [UInt8]? {
        let samples = [UInt8](repeating: 3, count: 4 * 2 * 8)
        return samples.withUnsafeBufferPointer { pointer in
            let raw = cyrinx_diag_raw_section_t(
                bytes: pointer.baseAddress, length: UInt64(pointer.count), content: CYRINX_DIAG_RAW_PCM_F32LE,
                source_id: sourceId, start: 0, channels: channels, sample_rate: 48_000)
            return try? Diag.bundle([source], raw: [raw]).get()
        }
    }

    @Test func rawSectionsAreCheckedWhenRead() throws {
        let (_, source) = try Self.oneSource()
        #expect(
            try Self.withRaw(source, sourceId: 9) == nil, "the writer accepted a raw section of no source")
        let bundle = try #require(try Self.withRaw(source, sourceId: 7))
        #expect(Diag.open(bundle).0 == CYRINX_STATUS_OK)
        let rawSection = bundle.count - 32 - 48 - 24 - 64
        #expect(Diag.get32(bundle, rawSection) == CYRINX_DIAG_SECTION_RAW)
        let body = rawSection + 48
        #expect(Self.changed(bundle) { Diag.put32(&$0, body + 16, 0) } == CYRINX_STATUS_ERR_DECODE)
        #expect(Self.changed(bundle) { Diag.put32(&$0, body + 20, 0) } == CYRINX_STATUS_ERR_DECODE)
        #expect(Self.changed(bundle) { Diag.put32(&$0, body + 4, 9) } == CYRINX_STATUS_ERR_DECODE)
        #expect(
            Self.changed(bundle) { Diag.put32(&$0, body, 77) } == CYRINX_STATUS_OK, "an unknown content kind")
        // The raw section moved ahead of the records section.
        let records = Self.manifestBody + Int(Diag.get64(bundle, 32 + 8))
        let swapped =
            Array(bundle[0..<records]) + Array(bundle[rawSection..<(bundle.count - 32)])
            + Array(bundle[records..<rawSection]) + Array(bundle[(bundle.count - 32)...])
        #expect(Self.changed(swapped) { _ in } == CYRINX_STATUS_ERR_DECODE)
    }

    /// A session commit whose change still carries an identity the recorder removes is refused by
    /// the default writer, though it decodes and re-encodes to the same bytes.
    @Test func writerRefusesUnredactedCommits() throws {
        let recorder = try Diag.Recorder()
        #expect(DiagFixture.recordSession(recorder.pointer, CYRINX_DIAG_TIME_SAMPLE_CLOCK) == [0, 0])
        var source = try Diag.source(recorder)
        let commit = try Diag.records(source.records)[1]
        #expect(commit.kind == CYRINX_DIAG_KIND_SESSION_COMMIT)
        #expect((try? Diag.bundle([source]).get()) != nil)
        // The second change has value 10; make it a local-identity change.
        source.records[Int(commit.view.payload_offset) + 32 + 32] = UInt8(
            CYRINX_SESSION_CHANGE_LOCAL_IDENTITY.rawValue)
        #expect((try? Diag.bundle([source]).get()) == nil)
    }

    @Test func anOversizedSourceIsUnsupported() {
        var counters = cyrinx_diag_recorder_snapshot_t()
        counters.struct_size = CYRINX_DIAG_RECORDER_SNAPSHOT_V1_SIZE
        counters.abi_version = CYRINX_DIAG_RECORDER_SNAPSHOT_ABI_VERSION
        counters.source_id = 1
        counters.next_sequence = 1
        let byte: [UInt8] = [0]
        let status = byte.withUnsafeBufferPointer { pointer -> cyrinx_abi_status_t in
            var source = cyrinx_diag_bundle_source_t()
            source.records = pointer.baseAddress
            source.records_bytes = UInt64(CYRINX_DIAG_BUNDLE_MAX_BYTES) + 1
            source.counters = counters
            var written = 0
            return cyrinx_diag_bundle_write("r", &source, 1, nil, 0, &written)
        }
        #expect(status == CYRINX_STATUS_ERR_UNSUPPORTED)
    }

    /// A record that says no payload was hashed must carry no length and no digest, as the
    /// recorder writes it: otherwise it keeps a digest the producer never chose to record.
    @Test func absentPayloadsCarryNoDigest() throws {
        let recorder = try Diag.Recorder()
        let payload: [UInt8] = Array("predictable".utf8)
        let status = cyrinx_diag_record_control(
            recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, CYRINX_DIAG_DIRECTION_TRANSMIT, 1, 1, 1, 0, 0,
            payload,
            payload.count)
        #expect(status == CYRINX_STATUS_OK)
        var source = try Diag.source(recorder)
        #expect((try? Diag.bundle([source]).get()) != nil)
        // Control payload: payload_hashed at 20, payload_bytes at 24 (the digest stays).
        let payloadAt = 32
        Diag.put32(&source.records, payloadAt + 20, 0)
        Diag.put64(&source.records, payloadAt + 24, 0)
        #expect((try? Diag.bundle([source]).get()) == nil)
        var decoded = Diag.prefixed(
            cyrinx_diag_control_record_t(), size: CYRINX_DIAG_CONTROL_RECORD_V1_SIZE,
            version: CYRINX_DIAG_CONTROL_RECORD_ABI_VERSION)
        #expect(Diag.decode(source.records, try Diag.records(source.records)[0], into: &decoded) == -10)
    }

    /// Drop counts whose sum does not fit in 64 bits are refused before anything is written.
    @Test func anOverflowingDropTotalIsRefused() throws {
        var first = try Diag.source(try Diag.Recorder(Diag.config(source: 1)))
        var second = try Diag.source(try Diag.Recorder(Diag.config(source: 2)))
        first.counters.records_dropped = UInt64.max
        second.counters.records_dropped = 1
        var written = 0
        let status = Diag.withSources([first, second]) { Diag.write("r", $0, nil, nil, 0, &written) }
        #expect(status == CYRINX_STATUS_ERR_INVALID_ARGUMENT && written == 0)
    }

    /// Review finding (round 3): records drained into a buffer that is then also the bundle's
    /// output were overwritten before being copied. An output overlapping any input is refused
    /// with nothing written; an output after the records in the same allocation is accepted.
    @Test func anOutputOverlappingTheRecordsIsRefused() throws {
        let recorder = try Diag.Recorder()
        for i in 0..<20 {
            _ = cyrinx_diag_record_gap(recorder.pointer, CYRINX_DIAG_TIME_NONE, 0, UInt32(i), 2, 3)
        }
        let source = try Diag.source(recorder)
        let expected = try Diag.bundle([source], revision: "01234567890").get()
        let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(
            capacity: source.records.count + expected.count)
        defer { buffer.deallocate() }
        _ = buffer.initialize(from: source.records + [UInt8](repeating: 0x5A, count: expected.count))
        let before = Array(buffer)
        var described = cyrinx_diag_bundle_source_t()
        described.records = UnsafePointer(buffer.baseAddress)
        described.records_bytes = UInt64(source.records.count)
        described.counters = source.counters
        for shift in [0, 1, source.records.count - 1] {
            var written = 0
            let status = cyrinx_diag_bundle_write(
                "01234567890", &described, 1, buffer.baseAddress! + shift, buffer.count - shift, &written)
            #expect(status == CYRINX_STATUS_ERR_INVALID_ARGUMENT && written == 0, "shift \(shift)")
            #expect(Array(buffer) == before)
        }
        var written = 0
        let after = buffer.baseAddress! + source.records.count
        let status = cyrinx_diag_bundle_write("01234567890", &described, 1, after, expected.count, &written)
        #expect(
            status == CYRINX_STATUS_OK && Array(UnsafeBufferPointer(start: after, count: written)) == expected
        )
    }

    /// Review finding (round 4): an output starting on the revision's NUL terminator would
    /// overwrite it; it is refused, and an output starting just after the terminator is accepted.
    @Test func anOutputOverTheRevisionsTerminatorIsRefused() throws {
        let source = try Diag.source(try Diag.Recorder())
        let buffer = UnsafeMutableBufferPointer<CChar>.allocate(capacity: 1024)
        defer { buffer.deallocate() }
        buffer.initialize(repeating: 0)
        buffer[0] = CChar(UInt8(ascii: "r"))
        let base = UnsafeMutableRawPointer(buffer.baseAddress!).assumingMemoryBound(to: UInt8.self)
        var described = cyrinx_diag_bundle_source_t()
        described.counters = source.counters
        var written = 0
        var status = cyrinx_diag_bundle_write(buffer.baseAddress, &described, 1, base + 1, 1023, &written)
        #expect(status == CYRINX_STATUS_ERR_INVALID_ARGUMENT && written == 0)
        #expect(buffer[0] == CChar(UInt8(ascii: "r")) && buffer[1] == 0)
        status = cyrinx_diag_bundle_write(buffer.baseAddress, &described, 1, base + 2, 1022, &written)
        #expect(status == CYRINX_STATUS_OK && written > 0)
    }
}
