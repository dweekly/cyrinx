import CCyrinx
import Foundation
import Testing

/// Diagnostic records (C3-26): what the producer calls refuse, and the text rules.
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
}
