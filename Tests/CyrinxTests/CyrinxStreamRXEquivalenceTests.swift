import CCyrinx
import Foundation
import Testing

/// C3-09: the streaming receiver delivers, for every frame of an unmodified capture, the payload,
/// ordered block validity, selected receiver and reason that a batch decode of the same frame
/// returns, at the frame's exact absolute sample range, whatever the chunking.
@Suite struct CyrinxStreamRXEquivalenceTests {
    static let layouts = [1, 2]
    static let profileIDs: [UInt32] = Array(1...10)

    /// Every event is a frame, in order, at its encoded offset, with the batch decision.
    static func expectEquivalent(
        _ events: [SRX.Event], _ capture: SRX.Capture, _ references: [SRX.Decision], _ label: String
    ) {
        let frames = events.compactMap(\.frame)
        #expect(frames.count == events.count, "\(label): unexpected gap events")
        #expect(frames.count == capture.frameStarts.count, "\(label): frame count")
        for (index, frame) in frames.enumerated() where index < capture.frameStarts.count {
            let start = UInt64(capture.frameStarts[index])
            #expect(frame.frameStart == start, "\(label): frame \(index) start")
            #expect(frame.frameEnd == start + UInt64(capture.frameSamples), "\(label): frame \(index) end")
            #expect(frame.windowStart <= start, "\(label): frame \(index) window start")
            #expect(frame.windowEnd >= frame.frameEnd, "\(label): frame \(index) window end")
            #expect(frame.decision == references[index], "\(label): frame \(index) decision")
        }
        #expect(
            events.enumerated().allSatisfy { index, event in
                (event.frame?.sequence ?? event.gap?.sequence) == UInt64(index)
            }, "\(label): sequence")
    }

    struct Case {
        var profile: cyrinx_profile_v2_t
        var capture: SRX.Capture
        var references: [SRX.Decision]
    }

    static func makeCase(
        id: UInt32, channels: Int, silences: [Int], seed: UInt64, noise: Float = 0.002
    ) throws -> Case {
        let profile = try #require(SRX.profile(id))
        let capture = try #require(
            SRX.capture(profile, channels: channels, silences: silences, seed: seed, noise: noise))
        let references = try #require(SRX.references(profile, capture))
        return Case(profile: profile, capture: capture, references: references)
    }

    @Test(arguments: profileIDs)
    func wholeCaptureInOnePushMatchesBatch(id: UInt32) throws {
        for channels in Self.layouts {
            let fixture = try Self.makeCase(
                id: id, channels: channels, silences: [3_000, 2_000], seed: UInt64(id) * 7 + UInt64(channels))
            let rx = try #require(SRX.receiver(fixture.profile, for: fixture.capture))
            let events = SRX.feed(rx, fixture.capture, chunks: [fixture.capture.sampleFrames])
            Self.expectEquivalent(events, fixture.capture, fixture.references, "profile \(id) x\(channels)")
            #expect(fixture.references[0].blocksOk > 0, "profile \(id): reference decodes")
        }
    }

    @Test(arguments: [(UInt32(6), 1), (UInt32(8), 2)])
    func oneSamplePushesMatchBatch(id: UInt32, channels: Int) throws {
        let fixture = try Self.makeCase(id: id, channels: channels, silences: [777, 300], seed: 41)
        let rx = try #require(SRX.receiver(fixture.profile, for: fixture.capture))
        let chunks = [Int](repeating: 1, count: fixture.capture.sampleFrames)
        let events = SRX.feed(rx, fixture.capture, chunks: chunks)
        Self.expectEquivalent(events, fixture.capture, fixture.references, "one-sample \(id) x\(channels)")
    }

    /// Split points on both sides of every structural boundary of the frame: chirp start and end,
    /// end of the guard, end of the first cyclic prefix, first symbol end, last sample, and the
    /// end of the decoder's tail margin.
    static func boundaries(_ profile: cyrinx_profile_v2_t, start: Int, frameSamples: Int) -> [Int] {
        let chirp = Int(CYRINX_BULK_CHIRP_LEN)
        let guardEnd = chirp + Int(CYRINX_BULK_GUARD)
        let prefix = Int(profile.cyclic_prefix)
        let symbol = Int(profile.fft_size) + prefix
        let offsets =
            [0, chirp, guardEnd, guardEnd + prefix, guardEnd + symbol]
            + [guardEnd + 2 * symbol + prefix, frameSamples]
            + [frameSamples + Int(CYRINX_STREAM_RX_WINDOW_TAIL_SAMPLES)]
        return offsets.flatMap { offset in [start + offset - 1, start + offset, start + offset + 1] }
    }

    @Test(arguments: [(UInt32(1), 1), (UInt32(8), 2)])
    func boundarySplitsMatchBatch(id: UInt32, channels: Int) throws {
        let fixture = try Self.makeCase(id: id, channels: channels, silences: [5_000, 1_000], seed: 99)
        let total = fixture.capture.sampleFrames
        let splits = Self.boundaries(
            fixture.profile, start: fixture.capture.frameStarts[0], frameSamples: fixture.capture.frameSamples
        )
        for split in splits where split > 0 && split < total {
            let rx = try #require(SRX.receiver(fixture.profile, for: fixture.capture))
            let events = SRX.feed(rx, fixture.capture, chunks: [split, total - split])
            Self.expectEquivalent(events, fixture.capture, fixture.references, "split \(split)")
        }
    }

    /// 32 seeded schedules, round-robin over the 20 profile/layout pairs so every pair runs once
    /// before any repeats. Each capture holds two frames with a short silence between them.
    @Test(arguments: 0..<32)
    func randomChunkSequencesMatchBatch(seed: Int) throws {
        let pairs = Self.profileIDs.flatMap { id in Self.layouts.map { (id, $0) } }
        let (id, channels) = pairs[seed % pairs.count]
        var rng = SRX.Rng(state: UInt64(seed) &* 0x1234_5678 &+ 17)
        let silences = [rng.below(9_000), rng.below(3_000), 300 + rng.below(4_000)]
        let fixture = try Self.makeCase(id: id, channels: channels, silences: silences, seed: UInt64(seed))
        let rx = try #require(SRX.receiver(fixture.profile, for: fixture.capture))
        let chunks = SRX.randomChunks(total: fixture.capture.sampleFrames, seed: UInt64(seed) + 1_000)
        let events = SRX.feed(rx, fixture.capture, chunks: chunks, seed: UInt64(seed) + 2_000)
        Self.expectEquivalent(
            events, fixture.capture, fixture.references, "seed \(seed) profile \(id) x\(channels)")
    }

    @Test(arguments: layouts)
    func zeroGapConsecutiveFramesMatchBatch(channels: Int) throws {
        let fixture = try Self.makeCase(id: 8, channels: channels, silences: [1_500, 0, 0, 0, 600], seed: 5)
        let rx = try #require(SRX.receiver(fixture.profile, for: fixture.capture))
        let chunks = SRX.randomChunks(total: fixture.capture.sampleFrames, seed: 77)
        let events = SRX.feed(rx, fixture.capture, chunks: chunks, seed: 78)
        Self.expectEquivalent(events, fixture.capture, fixture.references, "zero-gap x\(channels)")
    }

    @Test func insertedSilenceShiftsFramesExactly() throws {
        let fixture = try Self.makeCase(id: 3, channels: 1, silences: [0, 48_000, 1, 12_345, 400], seed: 6)
        let rx = try #require(SRX.receiver(fixture.profile, for: fixture.capture))
        let chunks = SRX.randomChunks(total: fixture.capture.sampleFrames, seed: 79)
        let events = SRX.feed(rx, fixture.capture, chunks: chunks)
        Self.expectEquivalent(events, fixture.capture, fixture.references, "inserted silence")
    }

    /// The retained conformance replay for registered profile 8, plain and with the periodic
    /// dropout the conformance corpus applies (zeroed runs; not a declared discontinuity).
    @Test(arguments: [false, true])
    func registeredReplayFixtureMatchesBatch(dropout: Bool) throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/conformance/registered-8-sparse.f32")
        let data = try Data(contentsOf: url)
        var samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        if dropout {
            for index in samples.indices where index % 512 < 8 {
                samples[index] = 0
            }
        }
        let profile = try #require(SRX.profile(8))
        let reference = try #require(SRX.batch(profile, primary: samples, secondary: nil))
        let tail = [Float](repeating: 0, count: Int(CYRINX_STREAM_RX_WINDOW_TAIL_SAMPLES))
        let capture = SRX.Capture(
            channels: 1, interleaved: samples + tail, frameStarts: [], frameSamples: 0, payloads: [])
        let rx = try #require(SRX.receiver(profile, for: capture))
        let events = SRX.feed(rx, capture, chunks: SRX.randomChunks(total: capture.sampleFrames, seed: 3))
        let frames = events.compactMap(\.frame)
        #expect(frames.count == 1 && events.count == 1)
        #expect(frames.first?.decision == reference)
        #expect(reference.blocksOk > 0)
    }
}
