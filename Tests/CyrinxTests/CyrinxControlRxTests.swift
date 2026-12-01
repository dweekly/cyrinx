import CCyrinx
import CRealtimeProbe
import Foundation
import Testing

/// The control bearer's streaming receiver (C3-12): layout and configuration, delivery of every
/// class at every geometry, decisions that do not depend on chunking or threads, the producer's
/// real-time path, and reset.
@Suite struct CyrinxControlRxTests {
    @Test func structuresHaveTheirNamedSizes() {
        #expect(MemoryLayout<cyrinx_control_rx_config_t>.size == Int(CYRINX_CONTROL_RX_CONFIG_V1_SIZE))
        #expect(MemoryLayout<cyrinx_control_rx_event_t>.size == Int(CYRINX_CONTROL_RX_EVENT_V1_SIZE))
        #expect(MemoryLayout<cyrinx_control_rx_snapshot_t>.size == Int(CYRINX_CONTROL_RX_SNAPSHOT_V1_SIZE))
        #expect(MemoryLayout<cyrinx_control_rx_config_t>.offset(of: \.detection_threshold) == 32)
        #expect(MemoryLayout<cyrinx_control_rx_event_t>.offset(of: \.payload) == 120)
        #expect(MemoryLayout<cyrinx_control_rx_snapshot_t>.offset(of: \.detection_threshold) == 176)
    }

    @Test func createValidatesItsConfiguration() throws {
        var bad: [cyrinx_control_rx_config_t] = []
        func variant(_ change: (inout cyrinx_control_rx_config_t) -> Void) {
            var config = ControlReceiver.config()
            change(&config)
            bad.append(config)
        }
        variant { $0.abi_version = 2 }
        variant { $0.struct_size = CYRINX_CONTROL_RX_CONFIG_V1_SIZE - 1 }
        variant { $0.channel_count = 0 }
        variant { $0.channel_count = 3 }
        variant { $0.class_mask = 1 }
        variant { $0.class_mask = 0x10 }
        variant { $0.max_queued_events = CYRINX_CONTROL_RX_MAX_QUEUED_EVENTS + 1 }
        variant { $0.ingress_capacity_frames = UInt64(CYRINX_CONTROL_RX_MAX_INGRESS_FRAMES) + 1 }
        variant { $0.detection_threshold = -0.1 }
        variant { $0.detection_threshold = 1.5 }
        variant { $0.detection_threshold = .nan }
        variant { $0.reserved0 = 1 }
        variant { $0.reserved1 = 1 }
        for var config in bad {
            var handle: OpaquePointer?
            #expect(cyrinx_control_rx_create(&config, &handle) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
            #expect(handle == nil)
        }
        var unknown = ControlReceiver.config(geometry: 9)
        var handle: OpaquePointer?
        #expect(cyrinx_control_rx_create(&unknown, &handle) == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(cyrinx_control_rx_create(nil, &handle) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        var good = ControlReceiver.config()
        #expect(cyrinx_control_rx_create(&good, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)

        let receiver = try ControlReceiver(ControlReceiver.config())
        let snapshot = receiver.snapshot()
        var geometry = Control.emptyGeometry()
        _ = cyrinx_control_geometry_get(1, &geometry)
        #expect(snapshot.detection_threshold == geometry.detection_threshold)
        #expect(snapshot.ingress_capacity_frames == UInt64(CYRINX_CONTROL_RX_DEFAULT_INGRESS_FRAMES))
        #expect(snapshot.max_queued_events == CYRINX_CONTROL_RX_DEFAULT_QUEUED_EVENTS)
        #expect(snapshot.history_capacity_frames > 152_160)
        #expect(snapshot.context_bytes > snapshot.history_capacity_frames * 4)
    }

    @Test func nullAndOverflowingArgumentsChangeNothing() throws {
        let receiver = try ControlReceiver(ControlReceiver.config())
        #expect(cyrinx_control_rx_push(nil, nil, 0) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_control_rx_push(receiver.rx, nil, 1) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_control_rx_push(receiver.rx, nil, 0) == CYRINX_STATUS_OK)
        #expect(cyrinx_control_rx_declare_gap(nil, 1) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_control_rx_process(nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        var event = ControlReceiver.emptyEvent()
        #expect(cyrinx_control_rx_drain(nil, &event) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_control_rx_drain(receiver.rx, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        event.abi_version = 9
        #expect(cyrinx_control_rx_drain(receiver.rx, &event) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        event = ControlReceiver.emptyEvent()
        #expect(cyrinx_control_rx_drain(receiver.rx, &event) == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(cyrinx_control_rx_snapshot(receiver.rx, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_control_rx_reset(nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_control_rx_declare_gap(receiver.rx, UInt64.max) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(receiver.snapshot().producer_position == 0)
    }

    /// Every class at every geometry, after silence and in light noise, is delivered once, with
    /// its class, payload and exact start.
    @Test func everyClassAtEveryGeometryIsDelivered() throws {
        var random = Control.Random(state: 0xD311)
        for geometry in Control.geometries {
            for messageClass in Control.classes {
                for length in [Control.slot(messageClass), messageClass == 3 ? 23 : 0] {
                    let payload = random.bytes(length)
                    let frame = try #require(Control.encode(geometry, messageClass, payload))
                    let lead = 10_000 + random.below(5_000)
                    let clean =
                        [Float](repeating: 0, count: lead) + frame + [Float](repeating: 0, count: 4_800)
                    let samples = Control.add(
                        clean, Control.noise(clean.count, rms: 0.01, seed: random.next()))
                    let receiver = try ControlReceiver(ControlReceiver.config(geometry: geometry))
                    let events = Control.run(
                        receiver, [Control.Piece(samples: samples)], chunk: { _, _ in 4_096 })
                    #expect(events.count == 1)
                    let event = try #require(events.first)
                    #expect(
                        event.kind == CYRINX_CONTROL_RX_EVENT_MESSAGE && event.message_class == messageClass)
                    #expect(Control.payload(event) == payload)
                    #expect(event.frame_start_sample == UInt64(lead))
                    #expect(event.frame_end_sample == UInt64(lead + frame.count))
                    #expect(event.decode_path == CYRINX_CONTROL_RX_PATH_CHANNEL0)
                    #expect(event.detection_peak > 0.5 && event.detection_peak <= 1.0)
                }
            }
        }
    }

    /// Restricting the classes tried changes what can be delivered: a beacon is not delivered by
    /// a receiver that only tries ACKs.
    @Test func classMaskLimitsTheClassesTried() throws {
        let frame = try #require(
            Control.encode(1, CYRINX_CONTROL_CLASS_BEACON, [UInt8](repeating: 3, count: 16)))
        let samples = [Float](repeating: 0, count: 5_000) + frame + [Float](repeating: 0, count: 60_000)
        let ackOnly = try ControlReceiver(ControlReceiver.config(classMask: 1 << CYRINX_CONTROL_CLASS_ACK))
        #expect(Control.run(ackOnly, [Control.Piece(samples: samples)], chunk: { _, _ in 4_096 }).isEmpty)
        #expect(ackOnly.snapshot().candidates_rejected == 1)
        let beacons = try ControlReceiver(ControlReceiver.config(classMask: 1 << CYRINX_CONTROL_CLASS_BEACON))
        #expect(Control.run(beacons, [Control.Piece(samples: samples)], chunk: { _, _ in 4_096 }).count == 1)
        #expect(beacons.snapshot().decode_attempts == 1)
    }

    /// One push per sample, random chunk sizes with random process cadence, and splits at every
    /// frame boundary give exactly the events of a single push, byte for byte.
    @Test(arguments: [UInt32(1), 2])
    func decisionsDoNotDependOnChunking(channels: UInt32) throws {
        let pieces = try Self.chunkingStream(channels: Int(channels))
        let reference = try Self.referenceEvents(pieces, channels: channels)
        let messages = reference.filter { $0[8] == UInt8(CYRINX_CONTROL_RX_EVENT_MESSAGE) }
        let gaps = reference.filter { $0[8] == UInt8(CYRINX_CONTROL_RX_EVENT_GAP) }
        #expect(messages.count == 4)  // ACK, beacon, capability, ACK; the cut capability is not
        // The first ACK needed the RS decoder: rs_corrected (offset 32) is nonzero.
        #expect(messages.first.map { $0[32] | $0[33] | $0[34] | $0[35] } ?? 0 != 0)
        #expect(gaps.count == 1)
        var chunkings = [Chunking(name: "one sample", chunk: { _, _ in 1 }, processNow: { true })]
        for seed in 0..<4 {
            var local = Control.Random(state: UInt64(seed))
            let sizes = [1, 7, 128, 480, 4_096, 16_384, 50_000]
            chunkings.append(
                Chunking(
                    name: "random \(seed)", chunk: { _, _ in sizes[local.below(sizes.count)] },
                    processNow: { local.below(3) == 0 }))
        }
        // Pushes that end one before, at, and one after every chirp start, chirp end and frame end.
        var cuts: [Int] = []
        for edge in Self.frameEdges { cuts += [edge - 1, edge, edge + 1] }
        chunkings.append(
            Chunking(
                name: "frame boundaries",
                chunk: { at, remaining in (cuts.first { $0 > at } ?? at + remaining) - at },
                processNow: { true }))
        for chunking in chunkings {
            let receiver = try ControlReceiver(ControlReceiver.config(channels: channels, ingress: 1_440_000))
            let events = Control.run(receiver, pieces, chunk: chunking.chunk, processNow: chunking.processNow)
            #expect(events.map(Control.bytes) == reference, "\(chunking.name)")
        }
    }

    /// A producer thread pushing random chunks while a worker thread processes and drains gives
    /// the single-threaded events (run under ThreadSanitizer by scripts/test-sanitizers.sh).
    @Test func concurrentProducerAndWorkerGiveTheSameEvents() async throws {
        let pieces = try Self.chunkingStream(channels: 1)
        let reference = try Self.referenceEvents(pieces, channels: 1)
        let receiver = try ControlReceiver(ControlReceiver.config(ingress: 1_440_000))
        let done = ManagedAtomicFlag()
        let producer = Thread {
            var random = Control.Random(state: 5)
            for piece in pieces {
                var at = 0
                while at < piece.samples.count {
                    let take = min(1 + random.below(3_000), piece.samples.count - at)
                    _ = receiver.push(piece.samples[at..<(at + take)])  // never overflows: 30 s ring
                    at += take
                }
                if let gap = piece.gapAfter {
                    _ = cyrinx_control_rx_declare_gap(receiver.rx, gap)
                }
            }
            done.set()
        }
        producer.start()
        var events: [[UInt8]] = []
        var ahead = 0
        while !done.isSet {
            events += receiver.processAndDrain().map(Control.bytes)
            let snapshot = receiver.snapshot()
            if snapshot.consumer_position > snapshot.producer_position { ahead += 1 }
        }
        #expect(ahead == 0, "the worker consumed past the published producer position")
        events += receiver.processAndDrain().map(Control.bytes)
        #expect(events == reference)
    }

    /// push and declare_gap make no allocator call; the probe counts one in a negative control.
    @Test func producerCallsDoNotAllocate() throws {
        let receiver = try ControlReceiver(ControlReceiver.config(channels: 2))
        let samples = Control.noise(2 * 48_000, rms: 0.1, seed: 3)
        var allocations: UInt64 = 0
        var deallocations: UInt64 = 0
        /// Run one call inside a probe window and add what it counted.
        func probed(_ call: () -> Void) {
            var calls: (UInt64, UInt64) = (0, 0)
            guard cyrinx_rt_probe_begin() == 0 else {
                allocations += 1_000
                return
            }
            call()
            _ = cyrinx_rt_probe_end(&calls.0, &calls.1)
            allocations += calls.0
            deallocations += calls.1
        }
        probed { cyrinx_rt_probe_allocate_once() }
        #expect(
            allocations >= 1 && deallocations >= 1, "probe \(String(cString: cyrinx_rt_probe_mechanism()))")
        allocations = 0
        deallocations = 0
        var calls = 0
        samples.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress!
            for chunk in [1, 64, 480, 4_096] {
                var at = 0
                while at + 2 * chunk <= buffer.count {
                    probed { _ = cyrinx_control_rx_push(receiver.rx, base + at, chunk) }
                    at += 2 * chunk
                    calls += 1
                }
                probed { _ = cyrinx_control_rx_declare_gap(receiver.rx, 100) }
                probed { _ = cyrinx_control_rx_push(receiver.rx, nil, 0) }
                _ = receiver.processAndDrain()
            }
        }
        #expect(calls > 48_000)
        #expect(allocations == 0 && deallocations == 0)
        // The worker does not allocate either (not required by the contract, but measured).
        _ = receiver.push(samples[...])
        probed { _ = cyrinx_control_rx_process(receiver.rx) }
        #expect(allocations == 0 && deallocations == 0)
    }

    @Test func resetReturnsToTheStateAfterCreate() throws {
        let pieces = try Self.chunkingStream(channels: 1)
        let receiver = try ControlReceiver(ControlReceiver.config(ingress: 1_440_000))
        let first = Control.run(receiver, pieces, chunk: { _, _ in 10_000 })
        #expect(receiver.push([Float](repeating: 0.1, count: 1_000)[...]) == CYRINX_STATUS_OK)
        #expect(cyrinx_control_rx_reset(receiver.rx) == CYRINX_STATUS_OK)
        let snapshot = receiver.snapshot()
        #expect(
            snapshot.generation == 1 && snapshot.producer_position == 0 && snapshot.consumer_position == 0)
        #expect(snapshot.queued_events == 0 && snapshot.messages_delivered == 0 && snapshot.detections == 0)
        let second = Control.run(receiver, pieces, chunk: { _, _ in 10_000 })
        #expect(second.count == first.count)
        for (a, b) in zip(first, second) {
            #expect(b.generation == 1 && a.generation == 0)
            #expect(a.sequence == b.sequence && a.frame_start_sample == b.frame_start_sample)
            #expect(Control.payload(a) == Control.payload(b))
        }
    }
}

extension CyrinxControlRxTests {
    /// A stereo frame whose channel 0 lost its chirp is timed by channel 1's chirp, never by an
    /// arbitrary position on the channel that has none.
    @Test func aChannelWithoutAChirpNeverTimesAMessage() throws {
        let ack = try #require(Control.encode(1, CYRINX_CONTROL_CLASS_ACK, [1, 2, 3, 4, 5, 6, 7, 8]))
        var muted = ack
        for n in 0..<5_760 { muted[n] = 0 }
        let tail = [Float](repeating: 0, count: 4_800)
        let receiver = try ControlReceiver(ControlReceiver.config(channels: 2))
        let samples = Control.interleave([muted + tail, ack + tail])
        let events = Control.run(receiver, [Control.Piece(samples: samples)], chunk: { _, _ in 4_096 })
        #expect(events.count == 1)
        #expect(events.first?.frame_start_sample == 0 && events.first?.frame_end_sample == UInt64(ack.count))
        #expect(events.first?.decode_path == CYRINX_CONTROL_RX_PATH_CHANNEL1)
    }

    /// Inverting the signal's polarity changes no decision: the detector uses |correlation|.
    @Test func polarityDoesNotChangeDecisions() throws {
        let ack = try #require(Control.encode(1, CYRINX_CONTROL_CLASS_ACK, [1, 2, 3, 4, 5, 6, 7, 8]))
        let hum = (0..<(ack.count + 9_000)).map {
            Float(0.4 * sin(2 * Double.pi * 1_000 * Double($0) / 48_000))
        }
        let weak =
            [Float](repeating: 0, count: 3_000) + ack.map { $0 * 0.15 } + [Float](repeating: 0, count: 6_000)
        let samples = Control.add(weak, hum)
        var results: [[cyrinx_control_rx_event_t]] = []
        for sign in [Float(1), -1] {
            let receiver = try ControlReceiver(ControlReceiver.config())
            let piece = Control.Piece(samples: samples.map { $0 * sign })
            results.append(Control.run(receiver, [piece], chunk: { _, _ in 4_096 }))
        }
        #expect(results[0].count == 1 && results[1].count == 1)
        #expect(results[0].map(Control.bytes) == results[1].map(Control.bytes))
        #expect(results[0].first?.frame_start_sample == 3_000)
    }

    /// A threshold crossing counts as a detection even when its candidate is abandoned.
    @Test func detectionsCountCrossingsEvenWhenAbandoned() throws {
        let ack = try #require(Control.encode(1, CYRINX_CONTROL_CLASS_ACK, [1, 2, 3, 4, 5, 6, 7, 8]))
        let receiver = try ControlReceiver(ControlReceiver.config())
        _ = receiver.push(ack[0..<5_760])
        #expect(cyrinx_control_rx_declare_gap(receiver.rx, 1) == CYRINX_STATUS_OK)
        _ = receiver.processAndDrain()
        let snapshot = receiver.snapshot()
        #expect(snapshot.detections == 1 && snapshot.candidates_abandoned == 1)
    }

    /// The absolute index stops at CYRINX_CONTROL_RX_MAX_POSITION: a gap to just below it is
    /// reported, the worker reads nothing it does not hold (run under AddressSanitizer by
    /// scripts/test-sanitizers.sh), a frame there is still delivered, and pushes past it are refused.
    @Test func indicesStopAtTheDeclaredCeiling() throws {
        let receiver = try ControlReceiver(ControlReceiver.config())
        let ceiling = CYRINX_CONTROL_RX_MAX_POSITION
        let ack = try #require(Control.encode(1, CYRINX_CONTROL_CLASS_ACK, [9, 8, 7, 6, 5, 4, 3, 2]))
        let tail = [Float](repeating: 0, count: 1_000) + ack + [Float](repeating: 0, count: 1_000)
        let start = ceiling - UInt64(tail.count) - 10
        #expect(cyrinx_control_rx_declare_gap(receiver.rx, start) == CYRINX_STATUS_OK)
        var events = receiver.processAndDrain()
        #expect(events.count == 1 && events.first?.kind == CYRINX_CONTROL_RX_EVENT_GAP)
        #expect(events.first?.gap_end_sample == start)
        #expect(receiver.snapshot().state == CYRINX_CONTROL_RX_STATE_SEARCHING)
        events = Control.run(receiver, [Control.Piece(samples: tail)], chunk: { _, _ in 4_096 })
        #expect(events.count == 1 && events.first?.frame_start_sample == start + 1_000)
        let eleven = [Float](repeating: 0, count: 11)
        #expect(receiver.push(eleven[...]) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_control_rx_declare_gap(receiver.rx, 11) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(receiver.push(eleven[0..<10]) == CYRINX_STATUS_OK)
        #expect(receiver.snapshot().producer_position == ceiling)
        #expect(cyrinx_control_rx_declare_gap(receiver.rx, 0) == CYRINX_STATUS_OK)
        #expect(receiver.push(eleven[0..<1]) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        events = receiver.processAndDrain()
        #expect(events.count == 1 && events.first?.gap_start_sample == ceiling)
        #expect(receiver.snapshot().consumer_position == ceiling)
    }

    /// A gap that cuts only the later channel's copy of a frame still delivers it from the earlier
    /// channel, alone; the combined path needs both copies.
    @Test func aGapCuttingOneChannelStillDecodesTheOther() throws {
        let ack = try #require(Control.encode(1, CYRINX_CONTROL_CLASS_ACK, [1, 2, 3, 4, 5, 6, 7, 8]))
        let early = ack + [Float](repeating: 0, count: 64)
        let late = [Float](repeating: 0, count: 64) + ack
        for (gapAt, delivered) in [(ack.count, true), (ack.count + 64, true), (ack.count - 1, false)] {
            let receiver = try ControlReceiver(ControlReceiver.config(channels: 2))
            let samples = Control.interleave([early, late])
            _ = receiver.push(samples[0..<(2 * gapAt)])
            #expect(cyrinx_control_rx_declare_gap(receiver.rx, 0) == CYRINX_STATUS_OK)
            let events = receiver.processAndDrain()
            let messages = events.filter { $0.kind == CYRINX_CONTROL_RX_EVENT_MESSAGE }
            #expect(messages.count == (delivered ? 1 : 0), "gap at \(gapAt)")
            #expect(events.last?.kind == CYRINX_CONTROL_RX_EVENT_GAP)
            if delivered, let message = messages.first {
                #expect(Control.payload(message) == [1, 2, 3, 4, 5, 6, 7, 8])
                #expect(gapAt > ack.count || message.decode_path == CYRINX_CONTROL_RX_PATH_CHANNEL0)
            }
        }
    }

    /// The stream used by the chunking tests: three frames of different classes, two of them back
    /// to back, light noise with RS corrections, a declared gap, and one frame cut by the gap.
    static func chunkingStream(channels: Int) throws -> [Control.Piece] {
        var random = Control.Random(state: 0xC4C4 + UInt64(channels))
        func noisy(_ clean: [Float]) -> [Float] {
            Control.add(clean, Control.noise(clean.count, rms: 0.12, seed: random.next()))
        }
        let ack = try #require(Control.encode(1, CYRINX_CONTROL_CLASS_ACK, random.bytes(8)))
        let beacon = try #require(Control.encode(1, CYRINX_CONTROL_CLASS_BEACON, random.bytes(16)))
        let capability = try #require(Control.encode(1, CYRINX_CONTROL_CLASS_CAPABILITY, random.bytes(40)))
        let silence = [Float](repeating: 0, count: 7_777)
        // A 2 kHz tone at 0.3 over the first ACK's first symbol forces at least one wrong tone
        // decision, so the reference needs an RS correction (asserted in the chunking test).
        var damaged = ack
        for n in 8_160..<(8_160 + 5_760) {
            damaged[n] += Float(0.3 * sin(2 * Double.pi * 2_000 * Double(n) / 48_000))
        }
        let first = silence + damaged + beacon + silence + capability.prefix(60_000)
        let second = silence + capability + silence + ack + silence
        func piece(_ mono: [Float], gap: UInt64?) -> Control.Piece {
            let lanes = (0..<channels).map { _ in noisy(mono) }
            return Control.Piece(samples: Control.interleave(lanes), gapAfter: gap)
        }
        return [piece(first, gap: 12_345), piece(second, gap: nil)]
    }

    /// Chirp starts, chirp ends and frame ends in the chunking stream, from each piece's start.
    static let frameEdges: [Int] = {
        let (ack, beacon, capability) = (42_720, 54_240, 152_160)
        var edges = [7_777, 7_777 + 5_760, 7_777 + ack, 7_777 + ack + 5_760, 7_777 + ack + beacon]
        edges += [2 * 7_777 + ack + beacon, 2 * 7_777 + ack + beacon + 5_760]
        edges += [7_777 + 5_760, 7_777 + capability, 2 * 7_777 + capability, 2 * 7_777 + capability + 5_760]
        edges.append(2 * 7_777 + capability + ack)
        return edges.sorted()
    }()

    static func referenceEvents(_ pieces: [Control.Piece], channels: UInt32) throws -> [[UInt8]] {
        let receiver = try ControlReceiver(ControlReceiver.config(channels: channels, ingress: 1_440_000))
        return Control.run(receiver, pieces, chunk: { $1 }).map(Control.bytes)
    }
}

/// One way of dividing a stream into pushes.
struct Chunking {
    let name: String
    let chunk: (Int, Int) -> Int
    let processNow: () -> Bool
}

/// A flag one thread sets and another polls.
final class ManagedAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}
