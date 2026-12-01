import CCyrinx
import Foundation
import Testing

/// Diagnostic records (C3-26): what the producer calls refuse, text rules, and seeded mutations
/// of a record stream through the reader and decoder.
@Suite struct CyrinxDiagRecordInputTests {
    @Test func rejectedArgumentsRecordNothingAndConsumeNoSequence() throws {
        let recorder = try Diag.Recorder()
        let r = recorder.pointer
        var rejected: [cyrinx_abi_status_t] = []
        rejected.append(cyrinx_diag_record_versions(nil, CYRINX_DIAG_TIME_NONE, 0))
        rejected.append(cyrinx_diag_record_versions(r, CYRINX_DIAG_TIME_NONE, 5))
        rejected.append(cyrinx_diag_record_versions(r, 3, 5))
        rejected.append(cyrinx_diag_record_gap(r, CYRINX_DIAG_TIME_NONE, 0, 0, 0, 0))
        rejected.append(cyrinx_diag_record_gap(r, CYRINX_DIAG_TIME_NONE, 0, 64, 0, 0))
        rejected.append(cyrinx_diag_record_gap(nil, CYRINX_DIAG_TIME_NONE, 0, 1, 0, 0))
        rejected.append(cyrinx_diag_record_note(r, CYRINX_DIAG_TIME_NONE, 0, 0, nil, 1))
        rejected.append(cyrinx_diag_record_note(nil, CYRINX_DIAG_TIME_NONE, 0, 0, nil, 0))
        for (index, status) in rejected.enumerated() {
            #expect(status == CYRINX_STATUS_ERR_INVALID_ARGUMENT, "case \(index)")
        }
        let snapshot = recorder.snapshot()
        #expect(snapshot.next_sequence == 1)
        #expect(snapshot.records_written == 0 && snapshot.records_dropped == 0)
    }

    @Test func textOutsideTheRulesIsRefused() throws {
        let recorder = try Diag.Recorder()
        let r = recorder.pointer
        let tooLongNote = [UInt8](repeating: 0x41, count: Int(CYRINX_DIAG_NOTE_MAX_BYTES) + 1)
        let badUTF8: [[UInt8]] =
            [[0xC3, 0x28], [0xE2, 0x82], [0xED, 0xA0, 0x80]] + [[0xC0, 0xAF], [0xC2, 0x85]]
        let badNotes = [Array("a\nb".utf8), [0x7F], tooLongNote, [0xF5, 0x80, 0x80, 0x80]] + badUTF8
        for (index, note) in badNotes.enumerated() {
            #expect(Self.recordNote(r, note) == CYRINX_STATUS_ERR_INVALID_ARGUMENT, "case \(index)")
        }
        #expect(recorder.snapshot().next_sequence == 1)

        // The longest accepted text, multi-byte UTF-8 included, is recorded.
        let longest =
            Array(String(repeating: "\u{E9}", count: Int(CYRINX_DIAG_NOTE_MAX_BYTES) / 2).utf8) + [0x21]
        #expect(Self.recordNote(r, longest) == CYRINX_STATUS_OK)
        #expect(Self.recordNote(r, Array("\u{1F50A} ok".utf8)) == CYRINX_STATUS_OK)
        #expect(Self.recordNote(r, []) == CYRINX_STATUS_OK)
        #expect(recorder.snapshot().next_sequence == 4)
    }

    static func recordNote(_ recorder: OpaquePointer, _ bytes: [UInt8]) -> cyrinx_abi_status_t {
        bytes.withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) {
                cyrinx_diag_record_note(recorder, CYRINX_DIAG_TIME_NONE, 0, 0, $0.baseAddress, $0.count)
            }
        }
    }

    // MARK: - Mutations

    struct Outcomes {
        var decoded = 0
        var decodeFailed = 0
        var readFailed = 0
    }

    /// Seeded mutations of a stream holding every kind: reading and decoding never fail other
    /// than by status (the AddressSanitizer and UndefinedBehaviorSanitizer runs check the memory
    /// side), and the mutations reach every outcome, so the loop is not vacuous.
    @Test func mutatedRecordStreamsAreReadSafely() throws {
        let recorder = try Diag.Recorder()
        try DiagFixture().recordAll(recorder.pointer)
        let original = try recorder.drainAll()
        var random = Diag.Random(0xD1A6)
        var outcomes = Outcomes()
        var round = 0
        while round < 3_000 {
            var bytes = original
            Self.mutate(&bytes, &random)
            Self.readAll(bytes, &outcomes)
            round += 1
        }
        #expect(outcomes.decoded > 1_000 && outcomes.decodeFailed > 100 && outcomes.readFailed > 100)
    }

    static func mutate(_ bytes: inout [UInt8], _ random: inout Diag.Random) {
        var edits = 1 + random.below(4)
        while edits > 0 && !bytes.isEmpty {
            switch random.below(4) {
            case 0: bytes[random.below(bytes.count)] ^= UInt8(1 << random.below(8))
            case 1: bytes[random.below(bytes.count)] = UInt8(truncatingIfNeeded: random.next())
            case 2: bytes.removeLast(random.below(min(64, bytes.count)))
            default:
                // A large little-endian 16-bit value: a payload length or a text length.
                let at = random.below(max(bytes.count - 2, 1))
                bytes[at] = 0xFF
                bytes[min(at + 1, bytes.count - 1)] = UInt8(random.below(3))
            }
            edits -= 1
        }
    }

    static let decodedSizes: [UInt32: UInt32] = {
        var sizes: [UInt32: UInt32] = [:]
        sizes[CYRINX_DIAG_KIND_VERSIONS] = CYRINX_DIAG_VERSIONS_V1_SIZE
        sizes[CYRINX_DIAG_KIND_GAP] = CYRINX_DIAG_GAP_RECORD_V1_SIZE
        sizes[CYRINX_DIAG_KIND_NOTE] = CYRINX_DIAG_NOTE_RECORD_V1_SIZE
        return sizes
    }()

    /// Walk every record, decoding each into a buffer sized for its kind (every decoded structure
    /// has ABI version 1).
    static func readAll(_ bytes: [UInt8], _ outcomes: inout Outcomes) {
        var offset = 0
        var steps = 0
        while steps < 64 {
            var view = Diag.emptyView()
            let status = bytes.withUnsafeBufferPointer {
                cyrinx_diag_next_record($0.baseAddress, $0.count, &offset, &view)
            }
            if status == CYRINX_STATUS_ERR_NOT_FOUND { return }
            if status != CYRINX_STATUS_OK {
                outcomes.readFailed += 1
                return
            }
            let size = decodedSizes[view.kind] ?? 2_048
            var any = [UInt8](repeating: 0, count: Int(size))
            any.withUnsafeMutableBytes { raw in
                raw.storeBytes(of: size, toByteOffset: 0, as: UInt32.self)
                raw.storeBytes(of: UInt32(1), toByteOffset: 4, as: UInt32.self)
            }
            let decoded = bytes.withUnsafeBufferPointer { buffer in
                any.withUnsafeMutableBytes {
                    cyrinx_diag_decode(buffer.baseAddress, buffer.count, &view, view.kind, $0.baseAddress)
                }
            }
            if decoded == CYRINX_STATUS_OK { outcomes.decoded += 1 } else { outcomes.decodeFailed += 1 }
            steps += 1
        }
    }
}
