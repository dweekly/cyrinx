import CCyrinx
import Foundation

/// Helpers for the support-bundle suites: writing through the size query, opening, and
/// re-signing a modified bundle so that a mutation reaches the structural checks behind the
/// hashes.
extension Diag {
    struct Source {
        var records: [UInt8]
        var counters: cyrinx_diag_recorder_snapshot_t
    }

    static func source(_ recorder: Recorder) throws -> Source {
        let records = try recorder.drainAll()
        return Source(records: records, counters: recorder.snapshot())
    }

    /// Call `body` with C source descriptors whose pointers stay valid for the call.
    static func withSources<R>(_ sources: [Source], _ body: ([cyrinx_diag_bundle_source_t]) -> R) -> R {
        let buffers = sources.map { source -> UnsafeMutableBufferPointer<UInt8> in
            let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: max(source.records.count, 1))
            _ = buffer.initialize(from: source.records)
            return buffer
        }
        defer { buffers.forEach { $0.deallocate() } }
        let described = zip(sources, buffers).map { source, buffer in
            var described = cyrinx_diag_bundle_source_t()
            described.records = source.records.isEmpty ? nil : UnsafePointer(buffer.baseAddress)
            described.records_bytes = UInt64(source.records.count)
            described.counters = source.counters
            return described
        }
        return body(described)
    }

    /// Write a bundle, or return the failing status.
    static func bundle(
        _ sources: [Source], revision: String = "test-revision", raw: [cyrinx_diag_raw_section_t]? = nil
    ) -> Result<[UInt8], Failure> {
        withSources(sources) { described in
            var needed = 0
            let query = write(revision, described, raw, nil, 0, &needed)
            guard query == CYRINX_STATUS_ERR_BUFFER_TOO_SMALL else {
                return .failure(Failure(description: "size query returned \(query)"))
            }
            var out = [UInt8](repeating: 0, count: needed)
            var written = 0
            let status = write(revision, described, raw, &out, out.count, &written)
            guard status == CYRINX_STATUS_OK, written == needed else {
                return .failure(Failure(description: "write returned \(status), \(written) of \(needed)"))
            }
            return .success(out)
        }
    }

    // swiftlint:disable:next function_parameter_count
    static func write(
        _ revision: String, _ sources: [cyrinx_diag_bundle_source_t], _ raw: [cyrinx_diag_raw_section_t]?,
        _ out: UnsafeMutablePointer<UInt8>?, _ capacity: Int, _ written: inout Int
    ) -> cyrinx_abi_status_t {
        if let raw {
            return cyrinx_diag_bundle_write_with_raw(
                revision, sources, UInt32(sources.count), raw, UInt32(raw.count), out, capacity, &written)
        }
        return cyrinx_diag_bundle_write(revision, sources, UInt32(sources.count), out, capacity, &written)
    }

    static func emptyInfo() -> cyrinx_diag_bundle_info_t {
        var info = cyrinx_diag_bundle_info_t()
        info.struct_size = CYRINX_DIAG_BUNDLE_INFO_V1_SIZE
        info.abi_version = CYRINX_DIAG_BUNDLE_INFO_ABI_VERSION
        return info
    }

    static func open(_ bytes: [UInt8]) -> (cyrinx_abi_status_t, cyrinx_diag_bundle_info_t) {
        var info = emptyInfo()
        let status = bytes.withUnsafeBufferPointer {
            cyrinx_diag_bundle_open($0.baseAddress, $0.count, &info)
        }
        return (status, info)
    }

    static func manifest(_ bytes: [UInt8]) -> (cyrinx_abi_status_t, cyrinx_diag_bundle_manifest_t) {
        var manifest = cyrinx_diag_bundle_manifest_t()
        manifest.struct_size = CYRINX_DIAG_BUNDLE_MANIFEST_V1_SIZE
        manifest.abi_version = CYRINX_DIAG_BUNDLE_MANIFEST_ABI_VERSION
        let status = bytes.withUnsafeBufferPointer {
            cyrinx_diag_bundle_manifest($0.baseAddress, $0.count, &manifest)
        }
        return (status, manifest)
    }

    static func get32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[at + $1]) << (8 * $1) }
    }

    static func get64(_ bytes: [UInt8], _ at: Int) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[at + $1]) << (8 * $1) }
    }

    static func put32(_ bytes: inout [UInt8], _ at: Int, _ value: UInt32) {
        for index in 0..<4 { bytes[at + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
    }

    static func put64(_ bytes: inout [UInt8], _ at: Int, _ value: UInt64) {
        for index in 0..<8 { bytes[at + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
    }

    /// Recompute what the writer would: the total size, every section hash that fits, the
    /// manifest's content digest (at manifest body offset 28) and the trailer. Leaves anything
    /// out of range alone, so a broken structure stays broken.
    static func resign(_ bytes: inout [UInt8]) {
        guard bytes.count >= 64 else { return }
        put64(&bytes, 16, UInt64(bytes.count))
        let end = bytes.count - 32
        let count = Int(min(get32(bytes, 24), 64))
        var position = Int(min(get32(bytes, 12), UInt32(end)))
        var manifestAt: Int?
        var recordDigests: [UInt8] = []
        var index = 0
        while index < count && end - position >= 48 {
            let length = get64(bytes, position + 8)
            guard length <= UInt64(end - position - 48) else { break }
            let body = position + 48
            let digest = sha256(Array(bytes[body..<(body + Int(length))]))
            bytes.replaceSubrange((position + 16)..<(position + 48), with: digest)
            let type = get32(bytes, position)
            if type == CYRINX_DIAG_SECTION_MANIFEST && manifestAt == nil { manifestAt = position }
            if type == CYRINX_DIAG_SECTION_RECORDS { recordDigests += digest }
            position = body + Int(length)
            index += 1
        }
        if let at = manifestAt, get64(bytes, at + 8) >= 60 {
            bytes.replaceSubrange((at + 48 + 28)..<(at + 48 + 60), with: sha256(recordDigests))
            let length = Int(get64(bytes, at + 8))
            bytes.replaceSubrange(
                (at + 16)..<(at + 48), with: sha256(Array(bytes[(at + 48)..<(at + 48 + length)])))
        }
        bytes.replaceSubrange(end..<bytes.count, with: sha256(Array(bytes[0..<end])))
    }
}
