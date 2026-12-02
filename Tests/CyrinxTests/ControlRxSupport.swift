import CCyrinx
import Foundation

/// A control receiver context for the tests (C3-12), with helpers to build streams and to run
/// them through the receiver in a chosen chunking.
final class ControlReceiver: @unchecked Sendable {
    let rx: OpaquePointer
    let channels: Int

    static func config(
        geometry: UInt32 = CYRINX_CONTROL_GEOMETRY_S120_K45, channels: UInt32 = 1, events: UInt32 = 0,
        ingress: UInt64 = 0, threshold: Double = 0, classMask: UInt32 = 0
    ) -> cyrinx_control_rx_config_t {
        var config = cyrinx_control_rx_config_t()
        config.struct_size = CYRINX_CONTROL_RX_CONFIG_V1_SIZE
        config.abi_version = CYRINX_CONTROL_RX_CONFIG_ABI_VERSION
        config.geometry_id = geometry
        config.channel_count = channels
        config.class_mask = classMask
        config.max_queued_events = events
        config.ingress_capacity_frames = ingress
        config.detection_threshold = threshold
        return config
    }

    init(_ config: cyrinx_control_rx_config_t) throws {
        var config = config
        var handle: OpaquePointer?
        let status = cyrinx_control_rx_create(&config, &handle)
        guard status == CYRINX_STATUS_OK, let handle else {
            throw Control.Failure(description: "create failed: \(status)")
        }
        rx = handle
        channels = Int(config.channel_count)
    }

    deinit { cyrinx_control_rx_destroy(rx) }

    /// Push interleaved samples (count a multiple of the channel count).
    @discardableResult
    func push(_ samples: ArraySlice<Float>) -> Int32 {
        samples.withUnsafeBufferPointer { cyrinx_control_rx_push(rx, $0.baseAddress, $0.count / channels) }
    }

    func process() -> Int32 { cyrinx_control_rx_process(rx) }

    func drain() -> [cyrinx_control_rx_event_t] {
        var events: [cyrinx_control_rx_event_t] = []
        var event = Self.emptyEvent()
        while cyrinx_control_rx_drain(rx, &event) == CYRINX_STATUS_OK {
            events.append(event)
        }
        return events
    }

    /// Process until nothing is blocked, draining as it goes.
    func processAndDrain() -> [cyrinx_control_rx_event_t] {
        var events: [cyrinx_control_rx_event_t] = []
        while process() == CYRINX_STATUS_ERR_BUSY {
            events += drain()
        }
        return events + drain()
    }

    func snapshot() -> cyrinx_control_rx_snapshot_t {
        var snapshot = cyrinx_control_rx_snapshot_t()
        snapshot.struct_size = CYRINX_CONTROL_RX_SNAPSHOT_V1_SIZE
        snapshot.abi_version = CYRINX_CONTROL_RX_SNAPSHOT_ABI_VERSION
        _ = cyrinx_control_rx_snapshot(rx, &snapshot)
        return snapshot
    }

    static func emptyEvent() -> cyrinx_control_rx_event_t {
        var event = cyrinx_control_rx_event_t()
        event.struct_size = CYRINX_CONTROL_RX_EVENT_V1_SIZE
        event.abi_version = CYRINX_CONTROL_RX_EVENT_ABI_VERSION
        return event
    }
}

extension Control {
    /// Every byte of an event, for exact comparison.
    static func bytes(_ event: cyrinx_control_rx_event_t) -> [UInt8] {
        withUnsafeBytes(of: event) { Array($0) }
    }

    static func payload(_ event: cyrinx_control_rx_event_t) -> [UInt8] {
        withUnsafeBytes(of: event.payload) { Array($0.prefix(Int(event.payload_len))) }
    }

    /// A stream piece: samples (mono), then a declared gap of `gapAfter` frames (nil: none).
    struct Piece {
        var samples: [Float]
        var gapAfter: UInt64?
    }

    /// Interleave mono channels into frames.
    static func interleave(_ channels: [[Float]]) -> [Float] {
        let count = channels.map(\.count).min() ?? 0
        var out = [Float](repeating: 0, count: count * channels.count)
        for (c, channel) in channels.enumerated() {
            for i in 0..<count { out[i * channels.count + c] = channel[i] }
        }
        return out
    }

    /// Run pieces (interleaved samples) through a receiver: each piece split into chunks whose
    /// frame counts come from `chunk(position in piece, frames remaining)`, `process` called after
    /// a push when `processNow` says so, declared gaps between pieces. Returns every event.
    static func run(
        _ receiver: ControlReceiver, _ pieces: [Piece], chunk: (Int, Int) -> Int,
        processNow: () -> Bool = { true }
    ) -> [cyrinx_control_rx_event_t] {
        var events: [cyrinx_control_rx_event_t] = []
        let channels = receiver.channels
        for piece in pieces {
            var at = 0
            let frames = piece.samples.count / channels
            while at < frames {
                let take = min(max(chunk(at, frames - at), 1), frames - at)
                let status = receiver.push(piece.samples[(at * channels)..<((at + take) * channels)])
                precondition(status == CYRINX_STATUS_OK, "push overflowed in a chunking test")
                at += take
                if processNow() { events += receiver.processAndDrain() }
            }
            if let gap = piece.gapAfter {
                _ = cyrinx_control_rx_declare_gap(receiver.rx, gap)
                if processNow() { events += receiver.processAndDrain() }
            }
        }
        return events + receiver.processAndDrain()
    }

    /// Seeded Gaussian noise at the given RMS.
    static func noise(_ count: Int, rms: Double, seed: UInt64) -> [Float] {
        var random = Random(state: seed)
        return (0..<count).map { _ in Float(random.gaussian() * rms) }
    }

    static func add(_ a: [Float], _ b: [Float]) -> [Float] {
        zip(a, b).map { $0 + $1 }
    }
}
