import CCyrinx
import Foundation
import Testing

/// The control receiver's contract edges (C3-12): configuration, NULL and class-mask checks, reset,
/// ingress overflow, exhausted gap records,
/// declared gaps, a full event queue, and non-finite input.
@Suite struct CyrinxControlRxGapTests {
    static func frame(_ messageClass: UInt32, seed: UInt8) throws -> [Float] {
        let payload = (0..<Control.slot(messageClass)).map {
            UInt8(truncatingIfNeeded: Int($0) * 31 + Int(seed))
        }
        return try #require(Control.encode(CYRINX_CONTROL_GEOMETRY_S120_K45, messageClass, payload))
    }

    static func gaps(_ events: [cyrinx_control_rx_event_t]) -> [cyrinx_control_rx_event_t] {
        events.filter { $0.kind == CYRINX_CONTROL_RX_EVENT_GAP }
    }

    static func messages(_ events: [cyrinx_control_rx_event_t]) -> [cyrinx_control_rx_event_t] {
        events.filter { $0.kind == CYRINX_CONTROL_RX_EVENT_MESSAGE }
    }

    /// A push the ring cannot hold keeps its prefix and records the rest as one gap with its exact
    /// range; a frame cut by it is not delivered, a frame after it is, at its true index.
    @Test func overflowDropsTheTailOfAPushAsAnExactGap() throws {
        let receiver = try ControlReceiver(ControlReceiver.config(ingress: 50_000))
        let ack = try Self.frame(CYRINX_CONTROL_CLASS_ACK, seed: 1)
        let beacon = try Self.frame(CYRINX_CONTROL_CLASS_BEACON, seed: 2)
        let lead = [Float](repeating: 0, count: 20_000)
        // 20,000 + 42,720 frames into a 50,000-frame ring: 12,720 are dropped.
        let first = lead + ack
        #expect(receiver.push(first[...]) == CYRINX_STATUS_ERR_BUSY)
        var snapshot = receiver.snapshot()
        #expect(snapshot.overflow_events == 1 && snapshot.overflow_dropped_samples == 12_720)
        #expect(snapshot.producer_position == UInt64(first.count))
        #expect(snapshot.ingress_high_water_frames == 50_000)
        var events = receiver.processAndDrain()
        let tail = [Float](repeating: 0, count: 3_000) + beacon + [Float](repeating: 0, count: 1_000)
        var at = 0
        while at < tail.count {
            #expect(receiver.push(tail[at..<min(at + 4_800, tail.count)]) == CYRINX_STATUS_OK)
            at += 4_800
            events += receiver.processAndDrain()
        }
        let gaps = Self.gaps(events)
        #expect(gaps.count == 1)
        #expect(gaps.first?.gap_start_sample == 50_000 && gaps.first?.gap_end_sample == UInt64(first.count))
        #expect(gaps.first?.gap_causes == CYRINX_CONTROL_RX_GAP_OVERFLOW)
        let messages = Self.messages(events)
        #expect(messages.count == 1)
        #expect(messages.first?.message_class == CYRINX_CONTROL_CLASS_BEACON)
        #expect(messages.first?.frame_start_sample == UInt64(first.count + 3_000))
        snapshot = receiver.snapshot()
        #expect(snapshot.candidates_abandoned == 1)  // the ACK, detected before the gap
        #expect(snapshot.consumer_position == snapshot.producer_position)
    }

    /// With every gap record in use, further input joins one waiting gap; the gap events still
    /// cover exactly the dropped samples, in order and without overlap.
    @Test func exhaustedGapRecordsMergeWithoutLosingTheRange() throws {
        let receiver = try ControlReceiver(ControlReceiver.config(events: 64, ingress: 1_000))
        let chunk = [Float](repeating: 0.01, count: 1_500)
        let statuses = (0..<(Int(CYRINX_CONTROL_RX_GAP_RECORDS) + 10)).map { _ in receiver.push(chunk[...]) }
        let busy = statuses.filter { $0 == CYRINX_STATUS_ERR_BUSY }.count
        #expect(busy == Int(CYRINX_CONTROL_RX_GAP_RECORDS) + 10)
        var snapshot = receiver.snapshot()
        let produced = snapshot.producer_position
        #expect(produced == UInt64(1_500 * (Int(CYRINX_CONTROL_RX_GAP_RECORDS) + 10)))
        // Drain, then let a zero-frame push publish the waiting gap.
        var events = receiver.processAndDrain()
        #expect(cyrinx_control_rx_push(receiver.rx, nil, 0) == CYRINX_STATUS_OK)
        events += receiver.processAndDrain()
        let gaps = Self.gaps(events)
        #expect(gaps.count == Int(CYRINX_CONTROL_RX_GAP_RECORDS) + 1)
        snapshot = receiver.snapshot()
        let covered = gaps.reduce(UInt64(0)) { $0 + ($1.gap_end_sample - $1.gap_start_sample) }
        #expect(covered == snapshot.overflow_dropped_samples)
        #expect(covered + 1_000 == produced)  // only the first ring-full was stored
        for (earlier, later) in zip(gaps, gaps.dropFirst()) {
            #expect(earlier.gap_end_sample <= later.gap_start_sample)
        }
        #expect(snapshot.consumer_position == produced)
    }

    /// A declared gap consumes indices and closes the segment; zero declares a bare break.
    @Test func declaredGapsAreReportedWithTheirRanges() throws {
        let receiver = try ControlReceiver(ControlReceiver.config())
        let beacon = try Self.frame(CYRINX_CONTROL_CLASS_BEACON, seed: 9)
        #expect(receiver.push([Float](repeating: 0, count: 1_000)[...]) == CYRINX_STATUS_OK)
        #expect(cyrinx_control_rx_declare_gap(receiver.rx, 0) == CYRINX_STATUS_OK)
        #expect(cyrinx_control_rx_declare_gap(receiver.rx, 4_321) == CYRINX_STATUS_OK)
        var events = receiver.processAndDrain()
        var at = 0
        let tail = [Float](repeating: 0, count: 2_000) + beacon + [Float](repeating: 0, count: 500)
        while at < tail.count {
            _ = receiver.push(tail[at..<min(at + 9_000, tail.count)])
            at += 9_000
            events += receiver.processAndDrain()
        }
        let gaps = Self.gaps(events)
        let starts = gaps.map { $0.gap_start_sample }
        let ends = gaps.map { $0.gap_end_sample }
        #expect(starts == [1_000, 1_000])
        #expect(ends == [1_000, 5_321])
        let causes = gaps.map { $0.gap_causes }
        #expect(causes == [CYRINX_CONTROL_RX_GAP_DECLARED, CYRINX_CONTROL_RX_GAP_DECLARED])
        // Unwrapped first: under AddressSanitizer, `#expect(optionalUInt64 == 5_321 + 2_000)` reported
        // a 9-byte stack read in the test's own frame while the C calls were clean in a standalone
        // ASan build of the same sequence (cause not established).
        let start = try #require(Self.messages(events).first).frame_start_sample
        #expect(start == 7_321)
        let sequences = events.map { $0.sequence }
        #expect(sequences == Array(0..<UInt64(events.count)))
        let snapshot = receiver.snapshot()
        #expect(snapshot.declared_gaps == 2 && snapshot.declared_gap_samples == 4_321)
    }

    /// A full event queue stops process before a decision is lost; draining lets it continue.
    @Test func aFullEventQueueBlocksWithoutLosingMessages() throws {
        let receiver = try ControlReceiver(ControlReceiver.config(events: 1, ingress: 1_000_000))
        let samples =
            try Self.frame(CYRINX_CONTROL_CLASS_ACK, seed: 3) + Self.frame(CYRINX_CONTROL_CLASS_ACK, seed: 4)
            + [Float](repeating: 0, count: 1_000)
        #expect(receiver.push(samples[...]) == CYRINX_STATUS_OK)
        #expect(receiver.process() == CYRINX_STATUS_ERR_BUSY)
        #expect(receiver.snapshot().queued_events == 1)
        #expect(receiver.snapshot().process_blocked == 1)
        var events = receiver.drain()
        #expect(receiver.process() == CYRINX_STATUS_OK)
        events += receiver.drain()
        #expect(events.count == 2)
        #expect(events.map(\.frame_start_sample) == [0, 42_720])
    }

    /// NaN and infinite samples are replaced by zero and counted; decoding continues.
    @Test func nonFiniteInputIsZeroedAndCounted() throws {
        let receiver = try ControlReceiver(ControlReceiver.config())
        var lead = [Float](repeating: 0, count: 3_000)
        lead[10] = .nan
        lead[11] = .infinity
        lead[12] = -.infinity
        lead[2_999] = .signalingNaN
        let samples =
            lead + (try Self.frame(CYRINX_CONTROL_CLASS_ACK, seed: 5)) + [Float](repeating: 0, count: 100)
        var events: [cyrinx_control_rx_event_t] = []
        var at = 0
        while at < samples.count {
            _ = receiver.push(samples[at..<min(at + 4_096, samples.count)])
            at += 4_096
            events += receiver.processAndDrain()
        }
        #expect(receiver.snapshot().nonfinite_samples == 4)
        #expect(Self.messages(events).count == 1)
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

    @Test func resetReturnsToTheStateAfterCreate() throws {
        let pieces = try CyrinxControlRxTests.chunkingStream(channels: 1)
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
