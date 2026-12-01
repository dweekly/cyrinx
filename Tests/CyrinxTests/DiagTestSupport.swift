import CCyrinx
import CRealtimeProbe
import Foundation

/// Helpers for the diagnostics suites: a recorder wrapper, record iteration and decoding, and byte
/// views of C tuples.
enum Diag {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func config(ring: UInt32 = 65_536, source: UInt32 = 7) -> cyrinx_diag_recorder_config_t {
        var config = cyrinx_diag_recorder_config_t()
        config.struct_size = CYRINX_DIAG_RECORDER_CONFIG_V1_SIZE
        config.abi_version = CYRINX_DIAG_RECORDER_CONFIG_ABI_VERSION
        config.source_id = source
        config.ring_bytes = ring
        return config
    }

    static func emptyView() -> cyrinx_diag_record_view_t {
        var view = cyrinx_diag_record_view_t()
        view.struct_size = CYRINX_DIAG_RECORD_VIEW_V1_SIZE
        view.abi_version = CYRINX_DIAG_RECORD_VIEW_ABI_VERSION
        return view
    }

    /// Owns one recorder. Sendable so a test can hand it to a second thread; the recorder's own
    /// threading contract (one producer, one consumer) is what the tests exercise.
    final class Recorder: @unchecked Sendable {
        let pointer: OpaquePointer

        init(_ config: cyrinx_diag_recorder_config_t = Diag.config()) throws {
            var config = config
            var created: OpaquePointer?
            let status = cyrinx_diag_recorder_create(&config, nil, &created)
            guard status == CYRINX_STATUS_OK, let created else {
                throw Failure(description: "create returned \(status)")
            }
            pointer = created
        }

        deinit { cyrinx_diag_recorder_destroy(pointer) }

        func snapshot() -> cyrinx_diag_recorder_snapshot_t {
            var snapshot = cyrinx_diag_recorder_snapshot_t()
            snapshot.struct_size = CYRINX_DIAG_RECORDER_SNAPSHOT_V1_SIZE
            snapshot.abi_version = CYRINX_DIAG_RECORDER_SNAPSHOT_ABI_VERSION
            _ = cyrinx_diag_recorder_snapshot(pointer, &snapshot)
            return snapshot
        }

        /// Drain everything buffered, in calls of `chunk` bytes.
        func drainAll(chunk: Int = Int(CYRINX_DIAG_MAX_RECORD_BYTES)) throws -> [UInt8] {
            var all: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: chunk)
            while true {
                var bytes = 0
                var records: UInt32 = 0
                let status = cyrinx_diag_recorder_drain(pointer, &buffer, buffer.count, &bytes, &records)
                guard status == CYRINX_STATUS_OK else {
                    throw Failure(description: "drain returned \(status)")
                }
                if records == 0 { return all }
                all += buffer[0..<bytes]
            }
        }
    }

    struct Record {
        var view: cyrinx_diag_record_view_t
        var kind: UInt32 { view.kind }
    }

    /// Every record in `bytes`, or a failure naming the offset where reading stopped.
    static func records(_ bytes: [UInt8]) throws -> [Record] {
        var out: [Record] = []
        var offset = 0
        while true {
            var view = emptyView()
            let status = bytes.withUnsafeBufferPointer {
                cyrinx_diag_next_record($0.baseAddress, $0.count, &offset, &view)
            }
            if status == CYRINX_STATUS_ERR_NOT_FOUND { return out }
            guard status == CYRINX_STATUS_OK else {
                throw Failure(description: "next_record returned \(status) at \(offset)")
            }
            out.append(Record(view: view))
        }
    }

    /// Decode one record into a structure whose prefix the caller set.
    static func decode<T>(_ bytes: [UInt8], _ record: Record, into value: inout T) -> cyrinx_abi_status_t {
        var view = record.view
        return bytes.withUnsafeBufferPointer { buffer in
            withUnsafeMutablePointer(to: &value) {
                cyrinx_diag_decode(buffer.baseAddress, buffer.count, &view, record.kind, $0)
            }
        }
    }

    static func prefixed<T>(_ value: T, size: UInt32, version: UInt32) -> T {
        var value = value
        withUnsafeMutableBytes(of: &value) { raw in
            raw.storeBytes(of: size, toByteOffset: 0, as: UInt32.self)
            raw.storeBytes(of: version, toByteOffset: 4, as: UInt32.self)
        }
        return value
    }

    /// The bytes of a fixed C array imported as a tuple.
    static func bytes<T>(_ tuple: T) -> [UInt8] {
        withUnsafeBytes(of: tuple) { Array($0) }
    }

    static func string<T>(_ tuple: T, length: UInt32) -> String {
        String(bytes: bytes(tuple)[0..<Int(length)], encoding: .utf8) ?? ""
    }

    static func setBytes<T>(_ tuple: inout T, _ values: [UInt8]) {
        withUnsafeMutableBytes(of: &tuple) { $0.copyBytes(from: values) }
    }

    static func sha256(_ data: [UInt8]) -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: 32)
        data.withUnsafeBufferPointer { cyrinx_sha256($0.baseAddress, $0.count, &digest) }
        return digest
    }

    /// The chained registry digest: h0 = 32 zero bytes, h(i+1) = SHA-256(h(i) || identity(i)).
    static func registryChain() -> [UInt8] {
        var chain = [UInt8](repeating: 0, count: 32)
        var index = 0
        while index < cyrinx_profile_v2_get_count_all() {
            var profile = C3V2.emptyProfile()
            _ = cyrinx_profile_v2_get_by_index_all(index, &profile)
            chain = sha256(chain + bytes(profile.identity_sha256))
            index += 1
        }
        return chain
    }

    /// SplitMix64.
    struct Random {
        var state: UInt64
        init(_ seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(max(bound, 1))) }
        mutating func bytes(_ count: Int) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: count)
            var index = 0
            while index < count {
                out[index] = UInt8(truncatingIfNeeded: next())
                index += 1
            }
            return out
        }
    }

    /// Whether any `window`-byte run of `needle` appears in `haystack`.
    static func containsAnyWindow(_ haystack: [UInt8], of needle: [UInt8], window: Int = 8) -> Bool {
        guard needle.count >= window, haystack.count >= window else { return false }
        var windows = Set<[UInt8]>()
        var start = 0
        while start + window <= needle.count {
            windows.insert(Array(needle[start..<(start + window)]))
            start += 1
        }
        var at = 0
        while at + window <= haystack.count {
            if windows.contains(Array(haystack[at..<(at + window)])) { return true }
            at += 1
        }
        return false
    }

    /// Run `body` inside an allocator probe window on this thread; returns allocations plus
    /// deallocations counted, or nil when the probe could not open a window.
    static func allocatorCalls(_ body: () -> Void) -> UInt64? {
        guard cyrinx_rt_probe_begin() == 0 else { return nil }
        body()
        var allocations: UInt64 = 0
        var deallocations: UInt64 = 0
        guard cyrinx_rt_probe_end(&allocations, &deallocations) == 0 else { return nil }
        return allocations + deallocations
    }
}
