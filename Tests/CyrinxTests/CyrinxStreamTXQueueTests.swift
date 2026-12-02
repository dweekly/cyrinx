import CCyrinx
import Testing

/// Layout, configuration, queue limits and argument checks of the streaming transmitter (C3-10,
/// gate spec "Queue, cancellation, and underrun semantics"). Cancellation, flush, reset, underrun
/// and destruction are in CyrinxStreamTXCancellationTests.
@Suite struct CyrinxStreamTXQueueTests {
    static let pads = StreamTX.Pads()

    /// Profile 8 with a 257-byte payload: a short scrambled frame.
    static func message(seed: UInt32 = 1, length: Int = 257, id: UInt32 = 8) throws -> StreamTX.Message {
        StreamTX.Message(profile: try StreamTX.profile(id), payload: C3V2.varied(length, seed: seed))
    }

    @Test func structuresHaveTheirNamedSizes() {
        #expect(MemoryLayout<cyrinx_stream_tx_config_t>.size == Int(CYRINX_STREAM_TX_CONFIG_V1_SIZE))
        #expect(MemoryLayout<cyrinx_stream_tx_event_t>.size == Int(CYRINX_STREAM_TX_EVENT_V1_SIZE))
        #expect(MemoryLayout<cyrinx_stream_tx_snapshot_t>.size == Int(CYRINX_STREAM_TX_SNAPSHOT_V1_SIZE))
        #expect(MemoryLayout<cyrinx_stream_tx_config_t>.offset(of: \.max_queue_bytes) == 16)
        #expect(MemoryLayout<cyrinx_stream_tx_event_t>.offset(of: \.message) == 16)
        #expect(MemoryLayout<cyrinx_stream_tx_snapshot_t>.offset(of: \.context_bytes) == 88)
        #expect(CYRINX_STREAM_TX_STATUS_QUEUE_FULL == CYRINX_STATUS_ERR_BUSY)
    }

    @Test func createRejectsEveryOutOfRangeLimit() {
        let good = StreamTX.config()
        var bad: [cyrinx_stream_tx_config_t] = []
        func variant(_ change: (inout cyrinx_stream_tx_config_t) -> Void) {
            var config = good
            change(&config)
            bad.append(config)
        }
        variant { $0.abi_version = 2 }
        variant { $0.struct_size = CYRINX_STREAM_TX_CONFIG_V1_SIZE - 1 }
        variant { $0.max_queue_messages = 0 }
        variant { $0.max_queue_messages = CYRINX_STREAM_TX_MAX_QUEUE_MESSAGES + 1 }
        variant { $0.prepared_slots = 0 }
        variant { $0.prepared_slots = $0.max_queue_messages + 1 }
        variant {
            $0.max_queue_messages = 64
            $0.prepared_slots = CYRINX_STREAM_TX_MAX_PREPARED_SLOTS + 1
        }
        variant { $0.max_queue_bytes = 0 }
        variant { $0.max_queue_bytes = UInt64(CYRINX_STREAM_TX_MAX_QUEUE_BYTES) + 1 }
        variant { $0.lead_in_samples = CYRINX_STREAM_TX_MAX_PAD_SAMPLES + 1 }
        variant { $0.tail_samples = CYRINX_STREAM_TX_MAX_PAD_SAMPLES + 1 }
        variant { $0.transition_gap_samples = $0.gap_samples - 1 }
        variant { $0.reserved0 = 1 }
        variant { $0.reserved1 = 1 }
        for (index, var config) in bad.enumerated() {
            var created: OpaquePointer? = OpaquePointer(bitPattern: 0x10)
            #expect(
                cyrinx_stream_tx_create(&config, &created) == CYRINX_STATUS_ERR_INVALID_ARGUMENT,
                "variant \(index)")
            #expect(created == nil, "variant \(index)")
        }
        var largest = StreamTX.config(
            messages: CYRINX_STREAM_TX_MAX_QUEUE_MESSAGES, prepared: CYRINX_STREAM_TX_MAX_PREPARED_SLOTS,
            bytes: UInt64(CYRINX_STREAM_TX_MAX_QUEUE_BYTES))
        var created: OpaquePointer?
        #expect(cyrinx_stream_tx_create(&largest, &created) == CYRINX_STATUS_OK)
        cyrinx_stream_tx_destroy(created)
        cyrinx_stream_tx_destroy(nil)
    }

    @Test func contextBytesAreConstantAndWithinTheDeclaredBound() throws {
        let limits: [[UInt64]] = [[1, 1, 1], [8, 2, 1 << 20], [64, 16, 4_194_304]]
        for limit in limits {
            let (messages, prepared, bytes) = (UInt32(limit[0]), UInt32(limit[1]), limit[2])
            let context = try StreamTX.Context(
                StreamTX.config(messages: messages, prepared: prepared, bytes: bytes))
            let snapshot = context.snapshot()
            let payload = min(UInt64(snapshot.max_payload_bytes), bytes)
            let bound =
                UInt64(CYRINX_STREAM_TX_FIXED_BYTES)
                + UInt64(messages) * (UInt64(CYRINX_STREAM_TX_PER_MESSAGE_BYTES) + payload)
                + UInt64(prepared) * 4 * UInt64(snapshot.max_frame_samples)
            #expect(snapshot.context_bytes <= bound)
            #expect(snapshot.max_frame_samples == 216_256)
            #expect(snapshot.event_capacity == messages * CYRINX_STREAM_TX_EVENTS_PER_MESSAGE)
        }
    }

    @Test func enqueueChecksProfileAndPayload() throws {
        let context = try StreamTX.Context(StreamTX.config(bytes: 1_000))
        var handle: UInt64 = 0
        var profile = try StreamTX.profile(8)
        #expect(
            cyrinx_stream_tx_enqueue(context.tx, &profile, nil, 1, &handle)
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_stream_tx_enqueue(context.tx, &profile, nil, 0, &handle) == CYRINX_STATUS_OK)
        // A valid profile that is not registered: an altered amplitude with a fresh identity.
        var altered = try StreamTX.profile(8)
        altered.amplitude = 0.21
        #expect(C3V2.restamp(&altered) == CYRINX_STATUS_OK)
        #expect(cyrinx_profile_v2_validate(&altered) == CYRINX_STATUS_OK)
        #expect(
            context.enqueue(.init(profile: altered, payload: [1])).status == CYRINX_STATUS_ERR_UNSUPPORTED)
        // A stale identity fails validation first.
        var stale = try StreamTX.profile(8)
        stale.amplitude = 0.21
        #expect(context.enqueue(.init(profile: stale, payload: [1])).status != CYRINX_STATUS_OK)
        // Longer than the byte limit can ever hold, and longer than the frame.
        #expect(context.enqueue(try Self.message(length: 1_001)).status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        let wide = try StreamTX.Context(StreamTX.config(bytes: 1 << 20))
        let full = try StreamTX.capacity(profile)
        #expect(wide.enqueue(try Self.message(length: full + 1)).status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(wide.enqueue(try Self.message(length: full)).status == CYRINX_STATUS_OK)
        #expect(context.snapshot().messages_accepted == 1)
    }

    @Test func messageLimitMinusAtAndPlusOne() throws {
        let context = try StreamTX.Context(StreamTX.config(messages: 4, prepared: 2))
        for seed in UInt32(1)...3 {
            #expect(context.enqueue(try Self.message(seed: seed)).status == CYRINX_STATUS_OK)
        }
        #expect(context.enqueue(try Self.message(seed: 4)).status == CYRINX_STATUS_OK)
        let before = context.snapshot()
        let rejected = context.enqueue(try Self.message(seed: 5))
        #expect(rejected.status == CYRINX_STREAM_TX_STATUS_QUEUE_FULL)
        #expect(rejected.handle == 0)
        let after = context.snapshot()
        #expect(after.queued_messages == 4 && before.queued_messages == 4)
        #expect(after.messages_accepted == 4 && after.queued_bytes == before.queued_bytes)
        #expect(context.events().count == 4)
    }

    @Test func byteLimitMinusAtAndPlusOne() throws {
        let context = try StreamTX.Context(StreamTX.config(messages: 8, prepared: 2, bytes: 1_000))
        #expect(context.enqueue(try Self.message(length: 999)).status == CYRINX_STATUS_OK)
        #expect(context.snapshot().queued_bytes == 999)
        #expect(context.enqueue(try Self.message(length: 1)).status == CYRINX_STATUS_OK)
        #expect(context.snapshot().queued_bytes == 1_000)
        #expect(context.enqueue(try Self.message(length: 1)).status == CYRINX_STREAM_TX_STATUS_QUEUE_FULL)
        #expect(context.enqueue(try Self.message(length: 0)).status == CYRINX_STATUS_OK)
        #expect(context.snapshot().queued_bytes == 1_000)
    }

    /// A finished message keeps its slot until its terminal event is read: the queue applies
    /// backpressure to a caller that ignores events rather than losing them.
    @Test func slotsAreReclaimedOnlyAfterTerminalEventsAreRead() throws {
        let context = try StreamTX.Context(StreamTX.config(messages: 2, prepared: 2))
        let first = try Self.message(seed: 1)
        _ = try context.enqueueOrThrow(first)
        _ = try context.enqueueOrThrow(try Self.message(seed: 2))
        let frame = try StreamTX.FrameCache().frame(first).count
        let total = 2 * (Self.pads.lead + frame + Self.pads.tail) + Self.pads.gap
        _ = try context.render(total + 10) { 4_096 }
        #expect(context.snapshot().messages_completed == 2)
        #expect(context.enqueue(try Self.message(seed: 3)).status == CYRINX_STREAM_TX_STATUS_QUEUE_FULL)
        let events = context.events()
        #expect(events.map(\.kind) == [1, 1, 2, 3, 4, 2, 3, 4])
        #expect(events.map(\.sequence) == Array(1...8))
        #expect(context.snapshot().queued_messages == 0)
        #expect(context.enqueue(try Self.message(seed: 3)).status == CYRINX_STATUS_OK)
    }

    @Test func renderAndQueriesRejectBadArguments() throws {
        let context = try StreamTX.Context(StreamTX.config())
        #expect(cyrinx_stream_tx_render(context.tx, nil, 1) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_stream_tx_render(context.tx, nil, 0) == CYRINX_STATUS_OK)
        #expect(cyrinx_stream_tx_render(nil, nil, 0) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(context.snapshot().samples_rendered == 0)
        var event = StreamTX.emptyEvent()
        event.abi_version = 9
        #expect(cyrinx_stream_tx_poll_event(context.tx, &event) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        event = StreamTX.emptyEvent()
        #expect(cyrinx_stream_tx_poll_event(context.tx, &event) == CYRINX_STATUS_ERR_NOT_FOUND)
        var snapshot = cyrinx_stream_tx_snapshot_t()
        snapshot.struct_size = CYRINX_STREAM_TX_SNAPSHOT_V1_SIZE - 8
        snapshot.abi_version = CYRINX_STREAM_TX_SNAPSHOT_ABI_VERSION
        #expect(cyrinx_stream_tx_snapshot(context.tx, &snapshot) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_stream_tx_prepare(context.tx, nil) == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(cyrinx_stream_tx_flush(context.tx, nil) == CYRINX_STATUS_OK)
        #expect(cyrinx_stream_tx_reset(context.tx) == CYRINX_STATUS_OK)
    }

    /// A zero-length call with no buffer is allowed in every render phase and changes nothing.
    @Test func zeroLengthRenderWithoutBufferInEveryPhase() throws {
        let message = try Self.message()
        let frame = try StreamTX.FrameCache().frame(message).count
        let context = try StreamTX.Context(StreamTX.config())
        _ = try context.enqueueOrThrow(message)
        var rendered = 0
        for target in [1, Self.pads.lead + 10, Self.pads.lead + frame + 10] {
            _ = try context.render(target - rendered) { 4_096 }
            rendered = target
            let before = context.snapshot()
            #expect(cyrinx_stream_tx_render(context.tx, nil, 0) == CYRINX_STATUS_OK)
            let after = context.snapshot()
            #expect(after.samples_rendered == UInt64(target))
            #expect(after.render_state == before.render_state)
        }
        #expect(context.snapshot().render_state == CYRINX_STREAM_TX_RENDER_TAIL)
    }

    /// The comparison the waveform tests rely on notices a one-sample shift and a one-bit change.
    @Test func referenceComparisonDetectsShiftAndBitChange() throws {
        let cache = StreamTX.FrameCache()
        let reference = try StreamTX.reference([try Self.message()], pads: Self.pads, cache: cache)
        #expect(StreamTX.firstDifference(reference, reference) == nil)
        #expect(StreamTX.firstDifference([0] + reference.dropLast(), reference) != nil)
        var flipped = reference
        let index = Self.pads.lead + 7_000
        flipped[index] = Float(bitPattern: flipped[index].bitPattern ^ 1)
        #expect(StreamTX.firstDifference(flipped, reference) == index)
    }
}
