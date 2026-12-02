import CCyrinx
import Testing

/// The streaming transmitter's rendered PCM against the batch reference (C3-10, gate spec
/// "Waveform equivalence"): every registered profile and payload boundary, one-sample buffers,
/// cuts around every structural boundary, seeded random buffer sizes, and runs of messages
/// crossing every ordered pair of profiles. Digital comparison only; nothing here is acoustic.
@Suite struct CyrinxStreamTXWaveformTests {
    /// A registered profile and a payload length: empty, one byte, one block boundary minus, at
    /// and plus one, and the maximum, on every registered profile. The C encoder zero-fills a
    /// short payload on every profile; on profiles 1 to 5 such a frame need not decode
    /// (NEGATIVE_FINDINGS entry 26), but its waveform is still the reference here.
    struct PayloadCase: Sendable, CustomTestStringConvertible {
        let id: UInt32
        let length: Int
        var testDescription: String { "profile \(id), \(length) bytes" }

        func message() throws -> StreamTX.Message {
            let profile = try StreamTX.profile(id)
            return StreamTX.Message(
                profile: profile, payload: C3V2.varied(length, seed: id &* 7_919 &+ UInt32(length)))
        }
    }

    static let cases: [PayloadCase] = {
        var cases: [PayloadCase] = []
        for id in UInt32(1)...10 {
            guard let profile = C3V2.registryProfile(id: id), let sizes = C3V2.sizes(profile) else {
                continue
            }
            let lengths = [0, 1, 255, 256, 257, sizes.payloadBytes]
            cases += lengths.map { PayloadCase(id: id, length: $0) }
        }
        return cases
    }()

    /// Every profile the transmitter accepts (`cyrinx_profile_v2_get_by_id_all`) is covered: 1 to
    /// 10 by the payload cases and the transition run, 11 to 15 by `deskProfilesMatchBatch`. A
    /// newly registered profile fails here until it is added to one of them.
    @Test func everyRegisteredProfileAndBoundaryIsCovered() {
        #expect(Self.cases.count == 60)
        #expect(Self.cases.filter { $0.length == 0 }.count == 10)
        #expect(Set(Self.cases.map(\.id)) == Set(UInt32(1)...10))
        let accepted = (UInt32(1)...64).filter { CyrinxDeskProfileTests.deskProfile($0) != nil }
        #expect(Set(accepted) == Set(Self.cases.map(\.id)).union(Self.deskIDs))
    }

    /// The desk profiles, 11 to 15: the transmitter takes them from the full registry, so each
    /// is rendered against the batch reference with an empty, a one-block and a full payload,
    /// under seeded random call sizes, in one stream entered from profile 10 and left to
    /// profile 1, so the run also crosses 10 to 11, each desk profile to itself and to the next,
    /// and 15 to 1. Ordered pairs between desk profiles and profiles 1 to 9 are not run.
    static let deskIDs = CyrinxDeskProfileTests.deskIDs

    @Test func deskProfilesMatchBatch() throws {
        let pads = StreamTX.Pads()
        var messages = [
            StreamTX.Message(profile: try StreamTX.profile(10), payload: C3V2.varied(257, seed: 10))
        ]
        for id in Self.deskIDs {
            let profile = try #require(CyrinxDeskProfileTests.deskProfile(id))
            let full = try #require(C3V2.sizes(profile)).payloadBytes
            for length in [0, 256, full] {
                messages.append(
                    StreamTX.Message(
                        profile: profile, payload: C3V2.varied(length, seed: id &* 31 &+ UInt32(length))))
            }
        }
        messages.append(StreamTX.Message(profile: try StreamTX.profile(1), payload: C3V2.varied(1, seed: 1)))
        let cache = StreamTX.FrameCache()
        let expected = try StreamTX.reference(messages, pads: pads, cache: cache)
        let context = try StreamTX.Context(
            StreamTX.config(messages: 4, prepared: 2, bytes: 1 << 20, pads: pads))
        var pending = messages[...]
        var output: [Float] = []
        output.reserveCapacity(expected.count)
        let sizes = StreamTX.randomSizes(seed: 0xDE_5C, maximum: 4_096)
        var events: [cyrinx_stream_tx_event_t] = []
        while output.count < expected.count {
            while let next = pending.first, context.enqueue(next).status == CYRINX_STATUS_OK {
                pending = pending.dropFirst()
            }
            try context.prepareAvailable()
            let size = min(sizes(), expected.count - output.count)
            output += try context.render(size) { size }
            events += context.events()
        }
        events += context.events()
        #expect(pending.isEmpty)
        #expect(StreamTX.firstDifference(output, expected) == nil)
        let completed = events.filter { $0.kind == CYRINX_STREAM_TX_EVENT_COMPLETED }
        #expect(completed.map(\.profile_id) == messages.map(\.id))
        #expect(completed.map { Int($0.pre_samples) } == StreamTX.preSilence(messages, pads: pads))
        #expect(context.snapshot().underrun_samples == 0)
        #expect(context.renderAllocations == 0 && context.renderDeallocations == 0)
        #expect(context.probeFailures == 0)
    }

    /// One message rendered one sample per call, then idle silence.
    @Test(arguments: cases)
    func oneSampleBuffersMatchBatch(payloadCase: PayloadCase) throws {
        let pads = StreamTX.Pads()
        let message = try payloadCase.message()
        let cache = StreamTX.FrameCache()
        let expected =
            try StreamTX.reference([message], pads: pads, cache: cache) + [Float](repeating: 0, count: 64)
        let context = try StreamTX.Context(StreamTX.config(pads: pads))
        let handle = try context.enqueueOrThrow(message)
        let output = try context.render(expected.count) { 1 }
        #expect(StreamTX.firstDifference(output, expected) == nil)
        #expect(context.renderAllocations == 0 && context.renderDeallocations == 0)
        #expect(context.probeFailures == 0)

        let frame = try cache.frame(message).count
        let events = StreamTX.byKind(context.events(), message: handle)
        #expect(events[CYRINX_STREAM_TX_EVENT_ACCEPTED]?.sample_index == 0)
        #expect(events[CYRINX_STREAM_TX_EVENT_FIRST_SAMPLE]?.sample_index == UInt64(pads.lead))
        #expect(events[CYRINX_STREAM_TX_EVENT_FINAL_SAMPLE]?.sample_index == UInt64(pads.lead + frame - 1))
        let completed = try #require(events[CYRINX_STREAM_TX_EVENT_COMPLETED])
        #expect(completed.sample_index == UInt64(pads.lead + frame + pads.tail))
        #expect(completed.rendered_first == UInt64(pads.lead) && completed.rendered_count == UInt64(frame))
        #expect(
            completed.pre_kind == CYRINX_STREAM_TX_PRE_LEAD_IN && completed.pre_samples == UInt32(pads.lead))
        #expect(completed.frame_samples == UInt64(frame))
        #expect(events[CYRINX_STREAM_TX_EVENT_CANCELLED] == nil)
        #expect(context.snapshot().underrun_samples == 0)
    }

    /// Two messages of one profile, rendered with calls that end one sample before, at, and one
    /// sample after every boundary: lead-in, chirp, guard, every symbol, tail, gap, and the
    /// second frame's own boundaries.
    @Test(arguments: cases)
    func cutsAroundEveryBoundaryMatchBatch(payloadCase: PayloadCase) throws {
        let pads = StreamTX.Pads()
        let message = try payloadCase.message()
        let cache = StreamTX.FrameCache()
        let expected =
            try StreamTX.reference([message, message], pads: pads, cache: cache)
            + [Float](repeating: 0, count: 16)
        let frame = try cache.frame(message).count
        let symbol = Int(message.profile.fft_size + message.profile.cyclic_prefix)
        let preamble = Int(CYRINX_STREAM_TX_FRAME_PREAMBLE_SAMPLES)
        // Frame start, chirp end, and every symbol boundary from the end of the guard to the frame end.
        let inFrame = [0, 4_096] + Array(stride(from: preamble, through: frame, by: symbol))
        let firstStart = pads.lead
        let secondStart = pads.lead + frame + pads.tail + pads.gap
        var boundaries = inFrame.map { firstStart + $0 } + inFrame.map { secondStart + $0 }
        boundaries += [firstStart + frame + pads.tail, secondStart + frame + pads.tail]
        let cuts = boundaries.flatMap { [$0 - 1, $0, $0 + 1] }

        let context = try StreamTX.Context(StreamTX.config(pads: pads))
        _ = try context.enqueueOrThrow(message)
        _ = try context.enqueueOrThrow(message)
        #expect(inFrame.last == frame, "the frame is a whole number of symbols after the preamble")
        let output = try context.render(expected.count, cuts: cuts)
        #expect(StreamTX.firstDifference(output, expected) == nil)
        #expect(context.renderAllocations == 0 && context.renderDeallocations == 0)
        #expect(context.probeFailures == 0)
        let kinds = context.events().filter { $0.kind == CYRINX_STREAM_TX_EVENT_COMPLETED }.map(\.pre_kind)
        #expect(kinds == [CYRINX_STREAM_TX_PRE_LEAD_IN, CYRINX_STREAM_TX_PRE_GAP])
    }

    /// 32 seeded random buffer-size sequences, distributed round-robin over the 60 profile and
    /// payload pairs (so no pair repeats), taking every second pair to spread them over all
    /// profiles.
    @Test(arguments: 0..<32)
    func randomBufferSizesMatchBatch(seed: Int) throws {
        let payloadCase = Self.cases[(seed * 2 + seed / 30) % Self.cases.count]
        let pads = StreamTX.Pads()
        let message = try payloadCase.message()
        let cache = StreamTX.FrameCache()
        let expected =
            try StreamTX.reference([message], pads: pads, cache: cache)
            + [Float](repeating: 0, count: 4_000)
        let context = try StreamTX.Context(StreamTX.config(pads: pads))
        _ = try context.enqueueOrThrow(message)
        let output = try context.render(
            expected.count, sizes: StreamTX.randomSizes(seed: UInt64(seed) &+ 0xC3_10))
        #expect(
            StreamTX.firstDifference(output, expected) == nil, "seed \(seed), \(payloadCase.testDescription)")
        #expect(context.renderAllocations == 0 && context.renderDeallocations == 0)
        #expect(context.probeFailures == 0)
    }

    /// A de Bruijn order of the ten profiles: 101 messages in which every ordered pair of
    /// profiles, a profile followed by itself included, occurs once as consecutive messages.
    static func everyTransition() -> [UInt32] {
        let symbols = 10
        var sequence: [Int] = []
        var word = [Int](repeating: 0, count: 3)
        func generate(_ t: Int, _ p: Int) {
            if t > 2 {
                if 2 % p == 0 { sequence += word[1...p] }
                return
            }
            word[t] = word[t - p]
            generate(t + 1, p)
            for value in (word[t - p] + 1)..<symbols {
                word[t] = value
                generate(t + 1, t)
            }
        }
        generate(1, 1)
        return (sequence + [sequence[0]]).map { UInt32($0 + 1) }
    }

    @Test func transitionOrderCoversEveryOrderedPair() {
        let order = Self.everyTransition()
        #expect(order.count == 101)
        let pairs = Set(zip(order, order.dropFirst()).map { "\($0)>\($1)" })
        #expect(pairs.count == 100)
    }

    @Test func consecutiveMessagesCrossingEveryProfileTransitionMatchBatch() throws {
        let pads = StreamTX.Pads()
        var messages: [StreamTX.Message] = []
        for id in Self.everyTransition() {
            let profile = try StreamTX.profile(id)
            let length = id <= 5 ? try StreamTX.capacity(profile) : 257
            messages.append(StreamTX.Message(profile: profile, payload: C3V2.varied(length, seed: id)))
        }
        let cache = StreamTX.FrameCache()
        let expected = try StreamTX.reference(messages, pads: pads, cache: cache)
        let context = try StreamTX.Context(
            StreamTX.config(messages: 8, prepared: 4, bytes: 1 << 20, pads: pads))
        var pending = messages[...]
        var output: [Float] = []
        output.reserveCapacity(expected.count)
        let sizes = StreamTX.randomSizes(seed: 0xD0_B1, maximum: 4_096)
        var events: [cyrinx_stream_tx_event_t] = []
        while output.count < expected.count {
            while let next = pending.first, context.enqueue(next).status == CYRINX_STATUS_OK {
                pending = pending.dropFirst()
            }
            try context.prepareAvailable()
            let size = min(sizes(), expected.count - output.count)
            output += try context.render(size) { size }
            events += context.events()
        }
        events += context.events()
        #expect(pending.isEmpty)
        #expect(StreamTX.firstDifference(output, expected) == nil)
        let completed = events.filter { $0.kind == CYRINX_STREAM_TX_EVENT_COMPLETED }
        #expect(completed.map(\.profile_id) == messages.map(\.id))
        #expect(completed.map { Int($0.pre_samples) } == StreamTX.preSilence(messages, pads: pads))
        let transitions = completed.dropFirst().filter { $0.pre_kind == CYRINX_STREAM_TX_PRE_TRANSITION }
            .count
        #expect(transitions == 90)
        let snapshot = context.snapshot()
        #expect(snapshot.underrun_samples == 0)
        #expect(snapshot.messages_completed == 101)
        #expect(context.renderAllocations == 0 && context.renderDeallocations == 0)
        #expect(context.probeFailures == 0)
    }
}
