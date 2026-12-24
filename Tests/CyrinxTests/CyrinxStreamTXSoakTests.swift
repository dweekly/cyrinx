import CCyrinx
import CRealtimeProbe
import Foundation
import Testing

/// A 1,000-message soak of the streaming transmitter (C3-10, gate spec "Boundedness and callback
/// safety"): exact output, no allocation on the render path, no retained allocation on the
/// control path, and a context that never grows.
@Suite struct CyrinxStreamTXSoakTests {
    static let pads = StreamTX.Pads()

    /// 1,000 messages drawn from three payloads on each profile of the full registry.
    static func soakMessages() throws -> [StreamTX.Message] {
        var variants: [StreamTX.Message] = []
        for id in StreamTX.registryIDs {
            let profile = try StreamTX.profile(id)
            let full = try StreamTX.capacity(profile)
            let lengths = id <= 5 ? [full, full, full] : [1, 256, full]
            for (index, length) in lengths.enumerated() {
                variants.append(
                    .init(profile: profile, payload: C3V2.varied(length, seed: id * 31 + UInt32(index))))
            }
        }
        var random = StreamTX.Random(state: 0x50AC)
        return (0..<1_000).map { _ in variants[random.below(variants.count)] }
    }

    /// 1,000 messages over every profile through an eight-message queue with three prepared
    /// slots. Every rendered sample matches the batch reference; render never allocates; the
    /// control calls return every allocation they make; the context never grows.
    @Test func thousandMessageSoakStaysBoundedAndExact() throws {
        let cache = StreamTX.FrameCache()
        let messages = try Self.soakMessages()
        let config = StreamTX.config(messages: 8, prepared: 3, bytes: 1 << 20)
        let context = try StreamTX.Context(config)
        var control = ControlAllocations()
        let baseline = control.measure { context.snapshot() }
        var checker = StreamChecker(messages: messages, pads: Self.pads, cache: cache)
        var pending = messages[...]
        let sizes = StreamTX.randomSizes(seed: 0x50AC, maximum: 4_096)
        var buffer = [Float](repeating: 0, count: 4_096)
        var completed: UInt64 = 0
        var withinBounds = true
        // The whole uninterrupted stream plus one buffer: a missing completion event ends the
        // loop here and fails below rather than spinning on trailing silence.
        var streamLength = 0
        for (message, pre) in zip(messages, StreamTX.preSilence(messages, pads: Self.pads)) {
            streamLength += pre + (try cache.frame(message).count) + Self.pads.tail
        }
        while completed < 1_000, checker.position <= streamLength + buffer.count {
            while let next = pending.first,
                control.measure({ context.enqueue(next).status }) == CYRINX_STATUS_OK
            {
                pending = pending.dropFirst()
            }
            _ = try control.measure { try context.prepareAvailable() }
            let size = sizes()
            buffer.withUnsafeMutableBufferPointer { _ = context.render(into: $0.baseAddress!, count: size) }
            try checker.consume(buffer[0..<size])
            var event = StreamTX.emptyEvent()
            while control.measure({ cyrinx_stream_tx_poll_event(context.tx, &event) }) == CYRINX_STATUS_OK {
                if event.kind == CYRINX_STREAM_TX_EVENT_COMPLETED { completed += 1 }
            }
            let snapshot = control.measure { context.snapshot() }
            withinBounds =
                withinBounds && snapshot.context_bytes == baseline.context_bytes
                && snapshot.queued_messages <= 8 && snapshot.prepared_in_use <= 3
                && snapshot.events_pending <= snapshot.event_capacity
        }
        #expect(withinBounds)
        #expect(completed == UInt64(messages.count), "completion events read")
        let snapshot = control.measure { context.snapshot() }
        #expect(control.probeFailures == 0)
        #expect(snapshot.messages_completed == 1_000 && snapshot.messages_cancelled == 0)
        #expect(snapshot.underrun_samples == 0)
        #expect(snapshot.queued_messages == 0 && snapshot.prepared_in_use == 0 && snapshot.queued_bytes == 0)
        #expect(checker.framesChecked == 1_000)
        #expect(
            context.renderAllocations == 0 && context.renderDeallocations == 0 && context.probeFailures == 0)
        #expect(context.renderCalls > 50_000)
        #expect(control.allocations == control.deallocations, "control calls kept memory")
        #expect(control.allocations > 0)
    }

    /// Counts allocator calls made inside control-thread C calls.
    struct ControlAllocations {
        var allocations: UInt64 = 0
        var deallocations: UInt64 = 0
        var probeFailures = 0

        mutating func measure<T>(_ body: () throws -> T) rethrows -> T {
            guard cyrinx_rt_probe_begin() == 0 else {
                probeFailures += 1
                return try body()
            }
            // Close the window however body exits, so a throw cannot leave this thread armed.
            defer {
                var allocated: UInt64 = 0
                var freed: UInt64 = 0
                if cyrinx_rt_probe_end(&allocated, &freed) == 0 {
                    allocations += allocated
                    deallocations += freed
                } else {
                    probeFailures += 1
                }
            }
            return try body()
        }
    }

    /// Compares a rendered stream with the reference of an uninterrupted run, one chunk at a
    /// time, without holding the whole stream.
    struct StreamChecker {
        let messages: [StreamTX.Message]
        let pads: StreamTX.Pads
        let cache: StreamTX.FrameCache
        private var segments: [(silence: Int, frame: [Float]?)] = []
        private var nextMessage = 0
        private var offset = 0
        private(set) var framesChecked = 0
        private(set) var position = 0
        static let zeros = [Float](repeating: 0, count: 8_192)

        init(messages: [StreamTX.Message], pads: StreamTX.Pads, cache: StreamTX.FrameCache) {
            self.messages = messages
            self.pads = pads
            self.cache = cache
        }

        private mutating func refill() throws {
            guard segments.isEmpty else { return }
            guard nextMessage < messages.count else {
                segments.append((silence: Int.max, frame: nil))
                return
            }
            let message = messages[nextMessage]
            let pre =
                nextMessage == 0
                ? pads.lead : (messages[nextMessage - 1].id == message.id ? pads.gap : pads.transition)
            segments = [(pre, nil), (0, try cache.frame(message)), (pads.tail, nil)]
            nextMessage += 1
        }

        mutating func consume(_ chunk: ArraySlice<Float>) throws {
            var index = chunk.startIndex
            while index < chunk.endIndex {
                try refill()
                let segment = segments[0]
                let length = segment.frame?.count ?? segment.silence
                let take = min(length - offset, chunk.endIndex - index)
                let same = chunk[index..<(index + take)].withUnsafeBytes { got in
                    if let frame = segment.frame {
                        return frame[offset..<(offset + take)].withUnsafeBytes { want in
                            memcmp(got.baseAddress!, want.baseAddress!, got.count) == 0
                        }
                    }
                    return Self.zeros[0..<take].withUnsafeBytes {
                        memcmp(got.baseAddress!, $0.baseAddress!, got.count) == 0
                    }
                }
                if !same {
                    throw StreamTX.Failure(
                        description: "samples \(position)..<\(position + take) differ from the reference")
                }
                index += take
                offset += take
                position += take
                if offset == length {
                    if segment.frame != nil { framesChecked += 1 }
                    segments.removeFirst()
                    offset = 0
                }
            }
        }
    }
}
