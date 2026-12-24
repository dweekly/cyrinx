import CCyrinx
import CRealtimeProbe
import Foundation

/// Helpers for the streaming transmitter suites: a context wrapper whose every render call runs
/// inside the allocator probe, the batch reference stream, and seeded render-size sequences.
enum StreamTX {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Silence lengths. The defaults are all different, so a stream that used the wrong one
    /// cannot match the reference.
    struct Pads {
        var lead: Int = 480
        var gap: Int = 960
        var transition: Int = 1_440
        var tail: Int = 2_400
    }

    static func config(
        messages: UInt32 = 8, prepared: UInt32 = 2, bytes: UInt64 = 1 << 20, pads: Pads = Pads()
    ) -> cyrinx_stream_tx_config_t {
        var config = cyrinx_stream_tx_config_t()
        config.struct_size = CYRINX_STREAM_TX_CONFIG_V1_SIZE
        config.abi_version = CYRINX_STREAM_TX_CONFIG_ABI_VERSION
        config.max_queue_messages = messages
        config.prepared_slots = prepared
        config.max_queue_bytes = bytes
        config.lead_in_samples = UInt32(pads.lead)
        config.gap_samples = UInt32(pads.gap)
        config.transition_gap_samples = UInt32(pads.transition)
        config.tail_samples = UInt32(pads.tail)
        return config
    }

    static func emptyEvent() -> cyrinx_stream_tx_event_t {
        var event = cyrinx_stream_tx_event_t()
        event.struct_size = CYRINX_STREAM_TX_EVENT_V1_SIZE
        event.abi_version = CYRINX_STREAM_TX_EVENT_ABI_VERSION
        return event
    }

    /// A profile from the full registry the transmitter accepts, desk profiles included.
    static func profile(_ id: UInt32) throws -> cyrinx_profile_v2_t {
        var profile = C3V2.emptyProfile()
        guard cyrinx_profile_v2_get_by_id_all(id, &profile) == CYRINX_STATUS_OK else {
            throw Failure(description: "no profile \(id)")
        }
        return profile
    }

    /// The IDs of every profile in the full registry, in registry order.
    static let registryIDs: [UInt32] = (0..<cyrinx_profile_v2_get_count_all()).compactMap { index in
        var profile = C3V2.emptyProfile()
        guard cyrinx_profile_v2_get_by_index_all(index, &profile) == CYRINX_STATUS_OK else { return nil }
        return profile.id
    }

    /// One message: a registered profile and the payload given to enqueue.
    struct Message {
        let profile: cyrinx_profile_v2_t
        let payload: [UInt8]
        var id: UInt32 { profile.id }
    }

    /// Batch reference frames, encoded once per distinct message.
    final class FrameCache {
        private var frames: [String: [Float]] = [:]

        func frame(_ message: Message) throws -> [Float] {
            let key = "\(message.id):\(message.payload.count):\(message.payload.hashValue)"
            if let frame = frames[key] { return frame }
            guard let frame = C3V2.encode(message.profile, payload: message.payload) else {
                throw Failure(description: "batch encode failed for profile \(message.id)")
            }
            frames[key] = frame
            return frame
        }
    }

    /// The pre-frame silence the header specifies for each message of an uninterrupted run.
    static func preSilence(_ messages: [Message], pads: Pads) -> [Int] {
        messages.indices.map { index in
            if index == 0 { return pads.lead }
            return messages[index - 1].id == messages[index].id ? pads.gap : pads.transition
        }
    }

    /// The batch reference of an uninterrupted run, built from batch frames and silence only.
    static func reference(_ messages: [Message], pads: Pads, cache: FrameCache) throws -> [Float] {
        var samples: [Float] = []
        for (message, pre) in zip(messages, preSilence(messages, pads: pads)) {
            samples += [Float](repeating: 0, count: pre)
            samples += try cache.frame(message)
            samples += [Float](repeating: 0, count: pads.tail)
        }
        return samples
    }

    /// Bitwise comparison; returns the first differing index, or nil when identical.
    static func firstDifference(_ lhs: [Float], _ rhs: [Float]) -> Int? {
        if lhs.count == rhs.count {
            let same = lhs.withUnsafeBytes { left in
                rhs.withUnsafeBytes { right in
                    memcmp(left.baseAddress!, right.baseAddress!, left.count) == 0
                }
            }
            if same { return nil }
        }
        let shared = min(lhs.count, rhs.count)
        for index in 0..<shared where lhs[index].bitPattern != rhs[index].bitPattern {
            return index
        }
        return shared
    }

    /// SplitMix64.
    struct Random {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
    }

    /// A render-size sequence mixing zero-length calls, single samples, small, typical and large
    /// buffers, so that cuts land at irregular positions. Never more than `maximum`.
    static func randomSizes(seed: UInt64, maximum: Int = 8_192) -> () -> Int {
        var random = Random(state: seed)
        return {
            let size: Int
            switch random.below(10) {
            case 0: size = 0
            case 1, 2: size = 1 + random.below(4)
            case 3, 4, 5: size = 1 + random.below(256)
            case 6, 7, 8: size = 1 + random.below(2_048)
            default: size = 1 + random.below(maximum)
            }
            return min(size, maximum)
        }
    }

    /// Owns one C context. Every render call is made inside an allocator probe window; the
    /// counts are accumulated for the caller to check.
    final class Context {
        let tx: OpaquePointer
        private(set) var renderAllocations: UInt64 = 0
        private(set) var renderDeallocations: UInt64 = 0
        private(set) var probeFailures = 0
        private(set) var renderCalls = 0

        init(_ config: cyrinx_stream_tx_config_t) throws {
            var config = config
            var created: OpaquePointer?
            let status = cyrinx_stream_tx_create(&config, &created)
            guard status == CYRINX_STATUS_OK, let created else {
                throw Failure(description: "create returned \(status)")
            }
            tx = created
        }

        deinit { cyrinx_stream_tx_destroy(tx) }

        func enqueue(_ message: Message) -> (status: cyrinx_abi_status_t, handle: UInt64) {
            var profile = message.profile
            var handle: UInt64 = 0
            let status = message.payload.withUnsafeBufferPointer { payload in
                cyrinx_stream_tx_enqueue(tx, &profile, payload.baseAddress, payload.count, &handle)
            }
            return (status, handle)
        }

        func enqueueOrThrow(_ message: Message) throws -> UInt64 {
            let result = enqueue(message)
            guard result.status == CYRINX_STATUS_OK else {
                throw Failure(description: "enqueue returned \(result.status)")
            }
            return result.handle
        }

        /// Prepare until nothing is waiting or every prepared slot is full; returns how many.
        @discardableResult
        func prepareAvailable() throws -> Int {
            var prepared = 0
            while true {
                var handle: UInt64 = 0
                let status = cyrinx_stream_tx_prepare(tx, &handle)
                if status == CYRINX_STATUS_ERR_NOT_FOUND || status == CYRINX_STATUS_ERR_BUSY {
                    return prepared
                }
                guard status == CYRINX_STATUS_OK else {
                    throw Failure(description: "prepare returned \(status)")
                }
                prepared += 1
            }
        }

        /// Render `count` samples into `buffer` at `offset`, inside a probe window.
        func render(into buffer: UnsafeMutablePointer<Float>, count: Int) -> cyrinx_abi_status_t {
            guard cyrinx_rt_probe_begin() == 0 else {
                probeFailures += 1
                return cyrinx_stream_tx_render(tx, buffer, count)
            }
            let status = cyrinx_stream_tx_render(tx, buffer, count)
            var allocations: UInt64 = 0
            var deallocations: UInt64 = 0
            if cyrinx_rt_probe_end(&allocations, &deallocations) != 0 { probeFailures += 1 }
            renderAllocations += allocations
            renderDeallocations += deallocations
            renderCalls += 1
            return status
        }

        /// Render `count` samples as calls of the sizes `nextSize` gives, preparing before each
        /// call so that a single thread keeps the queue ahead of render.
        func render(_ count: Int, sizes nextSize: () -> Int) throws -> [Float] {
            var output = [Float](repeating: .nan, count: count)
            var done = 0
            try output.withUnsafeMutableBufferPointer { buffer in
                while done < count {
                    try prepareAvailable()
                    let size = min(nextSize(), count - done)
                    let status = render(into: buffer.baseAddress! + done, count: size)
                    guard status == CYRINX_STATUS_OK else {
                        throw Failure(description: "render returned \(status)")
                    }
                    done += size
                }
            }
            return output
        }

        /// Render with calls ending exactly at each cut position.
        func render(_ count: Int, cuts: [Int]) throws -> [Float] {
            var ends = cuts.filter { $0 > 0 && $0 < count }.sorted() + [count]
            ends = ends.reduce(into: []) { if $0.last != $1 { $0.append($1) } }
            var position = 0
            var index = 0
            return try render(count) {
                let size = ends[index] - position
                position = ends[index]
                index = min(index + 1, ends.count - 1)
                return size
            }
        }

        func events() -> [cyrinx_stream_tx_event_t] {
            var events: [cyrinx_stream_tx_event_t] = []
            var event = StreamTX.emptyEvent()
            while cyrinx_stream_tx_poll_event(tx, &event) == CYRINX_STATUS_OK {
                events.append(event)
            }
            return events
        }

        func snapshot() -> cyrinx_stream_tx_snapshot_t {
            var snapshot = cyrinx_stream_tx_snapshot_t()
            snapshot.struct_size = CYRINX_STREAM_TX_SNAPSHOT_V1_SIZE
            snapshot.abi_version = CYRINX_STREAM_TX_SNAPSHOT_ABI_VERSION
            _ = cyrinx_stream_tx_snapshot(tx, &snapshot)
            return snapshot
        }
    }

    /// Events of one message, keyed by kind.
    static func byKind(_ events: [cyrinx_stream_tx_event_t], message: UInt64) -> [UInt32:
        cyrinx_stream_tx_event_t]
    {
        var result: [UInt32: cyrinx_stream_tx_event_t] = [:]
        for event in events where event.message == message {
            result[event.kind] = event
        }
        return result
    }

    /// The registered payload capacity of a profile, from the encoder's capacity query.
    static func capacity(_ profile: cyrinx_profile_v2_t) throws -> Int {
        guard let sizes = C3V2.sizes(profile) else {
            throw Failure(description: "no sizes for \(profile.id)")
        }
        return sizes.payloadBytes
    }
}
