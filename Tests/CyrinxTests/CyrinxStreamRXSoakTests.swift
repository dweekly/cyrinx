import CCyrinx
import CStreamRxDiagnostics
import Foundation
import Testing

/// C3-09: the 1,000-frame continuous replay, memory bounds, reset, and the real-time-path proof
/// for the producer calls (an instrumented allocator and guarded DSP entry points with negative
/// controls, plus a static audit of the producer source region).
@Suite struct CyrinxStreamRXSoakTests {
    typealias Equivalence = CyrinxStreamRXEquivalenceTests

    /// Profile 8 cut to `symbols` data symbols and restamped: a valid registry-shaped v2 profile
    /// with short frames, so a thousand-frame replay stays cheap in debug and sanitizer builds.
    static func shortProfile(symbols: UInt32) -> cyrinx_profile_v2_t? {
        guard var profile = SRX.profile(8) else { return nil }
        profile.symbol_count = symbols
        profile.classification = CYRINX_CLASSIFICATION_INTERNAL_TEST_FIXTURE.rawValue
        guard C3V2.restamp(&profile) == CYRINX_STATUS_OK else { return nil }
        for blocks in UInt32(1)...64 {
            profile.block_count = blocks
            if cyrinx_profile_v2_validate(&profile) == CYRINX_STATUS_OK { return profile }
        }
        return nil
    }

    /// The soak profile: CYRINX_STREAM_RX_SOAK_PROFILE names a registered profile for a
    /// full-length run; otherwise the short profile.
    static func soakProfile() -> cyrinx_profile_v2_t? {
        if let raw = ProcessInfo.processInfo.environment["CYRINX_STREAM_RX_SOAK_PROFILE"],
            let id = UInt32(raw)
        {
            return SRX.profile(id)
        }
        return shortProfile(symbols: 2)
    }

    struct SoakPlan {
        var frames: [[Float]]
        var payloads: [[UInt8]]
        var silences: [Int]
        var starts: [Int]
    }

    /// 1,000 frames cycling through eight payloads, half back to back, the rest after a random
    /// silence of up to 3,000 samples.
    static func soakPlan(_ profile: cyrinx_profile_v2_t, count: Int) throws -> SoakPlan {
        let sizes = try #require(C3V2.sizes(profile))
        var payloads: [[UInt8]] = []
        var frames: [[Float]] = []
        for index in 0..<8 {
            let payload = C3V2.varied(sizes.payloadBytes, seed: UInt32(index) &* 2_654_435_761 &+ 1)
            payloads.append(payload)
            frames.append(try #require(C3V2.encode(profile, payload: payload)))
        }
        var rng = SRX.Rng(state: 2_026)
        var silences: [Int] = []
        var starts: [Int] = []
        var position = 0
        for _ in 0..<count {
            let silence = rng.below(2) == 0 ? 0 : 1 + rng.below(3_000)
            silences.append(silence)
            starts.append(position + silence)
            position += silence + sizes.frameSamples
        }
        return SoakPlan(frames: frames, payloads: payloads, silences: silences, starts: starts)
    }

    /// Stream the plan through `rx` fifty frames at a time in seeded random chunks.
    static func stream(_ plan: SoakPlan, into rx: SRX.Receiver, tail: Int) -> [SRX.Event] {
        var events: [SRX.Event] = []
        var index = 0
        var seed: UInt64 = 0
        while index < plan.starts.count {
            var batch: [Float] = []
            for frame in index..<min(index + 50, plan.starts.count) {
                batch += [Float](repeating: 0, count: plan.silences[frame])
                batch += plan.frames[frame % plan.frames.count]
            }
            index += 50
            if index >= plan.starts.count {
                batch += [Float](repeating: 0, count: tail)
            }
            let capture = SRX.Capture(
                channels: 1, interleaved: batch, frameStarts: [], frameSamples: 0, payloads: [])
            seed += 1
            events += SRX.feed(
                rx, capture, chunks: SRX.randomChunks(total: batch.count, seed: seed), seed: seed)
        }
        return events
    }

    @Test func thousandFrameReplayIsExactAndBounded() throws {
        let profile = try #require(Self.soakProfile())
        let plan = try Self.soakPlan(profile, count: 1_000)
        let allocator = SRX.CountingAllocator()
        var required: UInt64 = 0
        var config = SRX.config(channels: 1)
        var mutableProfile = profile
        #expect(cyrinx_stream_rx_required_bytes(&mutableProfile, &config, &required) == CYRINX_STATUS_OK)
        var rx: SRX.Receiver? = try #require(SRX.Receiver(profile, channels: 1, allocator: allocator.table))
        #expect(allocator.allocations == 1 && UInt64(allocator.liveBytes) == required)

        let events = Self.stream(plan, into: try #require(rx), tail: 1_000)
        let frames = events.compactMap(\.frame)
        #expect(events.count == frames.count, "no gap events")
        #expect(
            frames.map(\.frameStart) == plan.starts.map { UInt64($0) },
            "no duplicate, missing or reordered frame")
        #expect(frames.map(\.sequence) == (0..<UInt64(plan.starts.count)).map { $0 })
        for (index, frame) in frames.enumerated() {
            #expect(
                frame.decision.payload == plan.payloads[index % plan.payloads.count], "frame \(index) payload"
            )
            #expect(frame.decision.mask.allSatisfy { $0 == 1 }, "frame \(index) validity")
        }

        let snapshot = try #require(rx).snapshot()
        #expect(snapshot.frames_delivered == 1_000 && snapshot.frames_abandoned == 0)
        #expect(snapshot.context_bytes == required && required <= UInt64(CYRINX_STREAM_RX_MAX_CONTEXT_BYTES))
        #expect(snapshot.history_high_water_frames <= snapshot.history_capacity_frames)
        #expect(snapshot.ingress_high_water_frames <= snapshot.ingress_capacity_frames)
        #expect(snapshot.event_queue_high_water <= UInt64(snapshot.max_queued_events))
        #expect(snapshot.realtime_violations == 0)
        #expect(allocator.allocations == 1 && allocator.deallocations == 0, "no allocation after create")
        #expect(UInt64(allocator.peakBytes) == required)

        #expect(cyrinx_stream_rx_reset(try #require(rx).handle) == CYRINX_STATUS_OK)
        #expect(allocator.allocations == 1 && allocator.deallocations == 0, "reset keeps the allocation")
        rx = nil
        #expect(allocator.deallocations == 1 && allocator.liveBytes == 0)
    }

    /// Reset from each state the worker can be in, then replay the capture: the result equals a
    /// fresh receiver's, indices restart at 0 and the generation counts the resets.
    @Test func resetAtEveryStateBoundaryRestartsCleanly() throws {
        let fixture = try Equivalence.makeCase(id: 3, channels: 1, silences: [9_000, 600], seed: 21)
        let rx = try #require(SRX.receiver(fixture.profile, for: fixture.capture))
        let start = fixture.capture.frameStarts[0]
        var seen = Set<UInt32>()
        var generation: UInt32 = 0
        let strided = stride(from: 1_000, to: fixture.capture.sampleFrames, by: 2_047).map { $0 }
        let cuts = strided + [start + 4_100, fixture.capture.sampleFrames]
        for cut in cuts {
            fixture.capture.interleaved.withUnsafeBufferPointer { buffer in
                _ = rx.push(buffer, from: 0, to: cut)
            }
            rx.process()
            let before = rx.snapshot()
            seen.insert(before.queued_events > 0 ? 99 : before.acquisition_state)
            #expect(cyrinx_stream_rx_reset(rx.handle) == CYRINX_STATUS_OK)
            generation += 1
            let after = rx.snapshot()
            #expect(after.generation == generation && after.queued_events == 0)
            #expect(
                after.producer_position == 0 && after.consumer_position == 0 && after.search_position == 0)
            #expect(
                after.acquisition_state == CYRINX_STREAM_RX_STATE_SEARCHING && after.frames_delivered == 0)
            #expect(rx.drainOne() == nil)
        }
        let states =
            [CYRINX_STREAM_RX_STATE_SEARCHING, CYRINX_STREAM_RX_STATE_PEAK_PENDING]
            + [CYRINX_STREAM_RX_STATE_FRAME_PENDING, 99]
        #expect(seen.isSuperset(of: states), "states reached: \(seen.sorted())")
        let events = SRX.feed(
            rx, fixture.capture, chunks: SRX.randomChunks(total: fixture.capture.sampleFrames, seed: 4))
        Equivalence.expectEquivalent(events, fixture.capture, fixture.references, "after resets")
        #expect(events.first?.frame?.generation == generation)
    }
}
