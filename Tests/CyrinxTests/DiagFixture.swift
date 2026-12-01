import CCyrinx
import Foundation
import Testing

/// One record of every kind with distinctive values, and the structures each should decode to.
struct DiagFixture {
    let kinds = [CYRINX_DIAG_KIND_VERSIONS, CYRINX_DIAG_KIND_GAP, CYRINX_DIAG_KIND_NOTE]
    let note = "selected receiver: MRC"

    /// Record one of each kind at times 1000, 1001, ... on the sample clock.
    func recordAll(_ recorder: OpaquePointer) throws {
        let domain = CYRINX_DIAG_TIME_SAMPLE_CLOCK
        var statuses: [cyrinx_abi_status_t] = []
        statuses.append(cyrinx_diag_record_versions(recorder, domain, 1_000))
        statuses.append(
            cyrinx_diag_record_gap(
                recorder, domain, 1_001, CYRINX_DIAG_GAP_CAPTURE_OVERFLOW | CYRINX_DIAG_GAP_ROUTE_CHANGE,
                77_000,
                480))
        let noteBytes = Array(note.utf8)
        statuses.append(
            noteBytes.withUnsafeBufferPointer { buffer in
                buffer.withMemoryRebound(to: CChar.self) {
                    cyrinx_diag_record_note(recorder, domain, 1_002, 42, $0.baseAddress, $0.count)
                }
            })
        for (index, status) in statuses.enumerated() where status != CYRINX_STATUS_OK {
            throw Diag.Failure(description: "record \(index) returned \(status)")
        }
    }
}

/// The structures each fixture record should decode to.
extension DiagFixture {
    static func expectedVersions() -> cyrinx_diag_versions_t {
        var v = Diag.prefixed(
            cyrinx_diag_versions_t(), size: CYRINX_DIAG_VERSIONS_V1_SIZE,
            version: CYRINX_DIAG_VERSIONS_ABI_VERSION)
        v.record_format_version = CYRINX_DIAG_RECORD_FORMAT_VERSION
        v.profile_abi_version = CYRINX_PROFILE_V2_ABI_VERSION
        v.batch_result_abi_version = CYRINX_BATCH_RESULT_ABI_VERSION
        v.stream_tx_abi_version = CYRINX_STREAM_TX_EVENT_ABI_VERSION
        v.session_abi_version = CYRINX_SESSION_ABI_VERSION
        v.control_wire_version = CYRINX_CONTROL_WIRE_VERSION
        v.control_geometry_abi_version = CYRINX_CONTROL_GEOMETRY_ABI_VERSION
        v.bulk_policy_version = UInt32(CYRINX_BULK_AUTO_V1_POLICY_VERSION)
        v.registered_profiles = UInt32(cyrinx_profile_v2_get_count_all())
        let library = Array(String(cString: cyrinx_version()).utf8)
        v.library_version_length = UInt32(library.count)
        Diag.setBytes(&v.library_version, library.map { UInt8($0) } + [0])
        // h0 = 32 zero bytes; h(i+1) = SHA-256(h(i) || identity(i)).
        var chain = [UInt8](repeating: 0, count: 32)
        var index = 0
        while index < cyrinx_profile_v2_get_count_all() {
            var profile = C3V2.emptyProfile()
            _ = cyrinx_profile_v2_get_by_index_all(index, &profile)
            chain = Diag.sha256(chain + Diag.bytes(profile.identity_sha256))
            index += 1
        }
        Diag.setBytes(&v.registry_sha256, chain)
        return v
    }

    static func expectedGap() -> cyrinx_diag_gap_record_t {
        var gap = Diag.prefixed(
            cyrinx_diag_gap_record_t(), size: CYRINX_DIAG_GAP_RECORD_V1_SIZE,
            version: CYRINX_DIAG_GAP_RECORD_ABI_VERSION)
        gap.causes = CYRINX_DIAG_GAP_CAPTURE_OVERFLOW | CYRINX_DIAG_GAP_ROUTE_CHANGE
        gap.start = 77_000
        gap.length = 480
        return gap
    }

    func expectedNote() -> cyrinx_diag_note_record_t {
        var record = Diag.prefixed(
            cyrinx_diag_note_record_t(), size: CYRINX_DIAG_NOTE_RECORD_V1_SIZE,
            version: CYRINX_DIAG_NOTE_RECORD_ABI_VERSION)
        record.code = 42
        record.text_length = UInt32(note.utf8.count)
        Diag.setBytes(&record.text, Array(note.utf8))
        return record
    }

    /// Decode one record into a structure first filled with 0xEE (prefix kept) and compare it, byte
    /// for byte, with the structure it should decode to.
    static func same<T>(_ bytes: [UInt8], _ record: Diag.Record, _ expected: T, _ label: String) {
        var decoded = expected
        withUnsafeMutableBytes(of: &decoded) { raw in
            let prefix = Array(raw[0..<8])
            raw.copyBytes(from: prefix + [UInt8](repeating: 0xEE, count: raw.count - 8))
        }
        #expect(Diag.decode(bytes, record, into: &decoded) == CYRINX_STATUS_OK, "\(label)")
        #expect(Diag.bytes(decoded) == Diag.bytes(expected), "\(label)")
    }

    /// Decode every record and compare it with the structure it should decode to.
    func checkDecoded(_ bytes: [UInt8], _ records: [Diag.Record]) throws {
        Self.same(bytes, records[0], Self.expectedVersions(), "versions")
        Self.same(bytes, records[1], Self.expectedGap(), "gap")
        Self.same(bytes, records[2], expectedNote(), "note")
    }
}
