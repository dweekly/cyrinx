import CCyrinx
import Foundation
import Testing

/// Seeded mutations of diagnostic record streams through the reader and decoder (C3-26). The
/// bundle reader suite reuses the mutator and the decoding walk.
@Suite struct CyrinxDiagFuzzTests {
    struct Outcomes {
        var decoded = 0
        var decodeFailed = 0
        var readFailed = 0
    }

    /// Reading and decoding never fail other than by status (the AddressSanitizer and
    /// UndefinedBehaviorSanitizer runs check the memory side), and the mutations reach every
    /// outcome, so the loop is not vacuous.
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
            let one = Self.decodeAll(bytes)
            outcomes.decoded += one.decoded
            outcomes.decodeFailed += one.decodeFailed
            outcomes.readFailed += one.readFailed
            round += 1
        }
        #expect(outcomes.decoded > 10_000 && outcomes.decodeFailed > 100 && outcomes.readFailed > 100)
    }

    static func mutate(_ bytes: inout [UInt8], _ random: inout Diag.Random) {
        var edits = 1 + random.below(4)
        while edits > 0 && !bytes.isEmpty {
            switch random.below(4) {
            case 0: bytes[random.below(bytes.count)] ^= UInt8(1 << random.below(8))
            case 1: bytes[random.below(bytes.count)] = UInt8(truncatingIfNeeded: random.next())
            case 2: bytes.removeLast(random.below(min(64, bytes.count)))
            default:
                // A large little-endian 16-bit value: a payload, text or group length.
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
        sizes[CYRINX_DIAG_KIND_PROFILE] = CYRINX_DIAG_PROFILE_RECORD_V1_SIZE
        sizes[CYRINX_DIAG_KIND_BATCH] = CYRINX_DIAG_BATCH_RECORD_V1_SIZE
        sizes[CYRINX_DIAG_KIND_TX_EVENT] = CYRINX_STREAM_TX_EVENT_V1_SIZE
        sizes[CYRINX_DIAG_KIND_TX_SNAPSHOT] = CYRINX_STREAM_TX_SNAPSHOT_V1_SIZE
        sizes[CYRINX_DIAG_KIND_SESSION_STEP] = CYRINX_DIAG_SESSION_STEP_RECORD_V1_SIZE
        sizes[CYRINX_DIAG_KIND_SESSION_COMMIT] = CYRINX_DIAG_SESSION_COMMIT_RECORD_V1_SIZE
        sizes[CYRINX_DIAG_KIND_CONTROL] = CYRINX_DIAG_CONTROL_RECORD_V1_SIZE
        sizes[CYRINX_DIAG_KIND_ROUTE] = CYRINX_DIAG_ROUTE_RECORD_V1_SIZE
        sizes[CYRINX_DIAG_KIND_GAP] = CYRINX_DIAG_GAP_RECORD_V1_SIZE
        sizes[CYRINX_DIAG_KIND_NOTE] = CYRINX_DIAG_NOTE_RECORD_V1_SIZE
        return sizes
    }()

    /// Walk every record, decoding each into a buffer exactly the size of its kind's structure
    /// (every decoded structure has ABI version 1), so an overrun is an AddressSanitizer report.
    static func decodeAll(_ bytes: [UInt8]) -> Outcomes {
        var outcomes = Outcomes()
        var offset = 0
        var steps = 0
        while steps < 256 {
            var view = Diag.emptyView()
            let status = bytes.withUnsafeBufferPointer {
                cyrinx_diag_next_record($0.baseAddress, $0.count, &offset, &view)
            }
            if status == CYRINX_STATUS_ERR_NOT_FOUND { break }
            if status != CYRINX_STATUS_OK {
                outcomes.readFailed += 1
                break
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
        return outcomes
    }
}
