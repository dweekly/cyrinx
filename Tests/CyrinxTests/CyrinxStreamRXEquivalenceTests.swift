import CCyrinx
import Foundation
import Testing

/// C3-09: the streaming receiver delivers, for every frame of an unmodified capture, the payload,
/// ordered block validity, selected receiver and reason that a batch decode of the same frame
/// returns, at the frame's exact absolute sample range, whatever the chunking.
@Suite struct CyrinxStreamRXEquivalenceTests {
    static let layouts = [1, 2]
    static let profileIDs: [UInt32] = Array(1...10) + [14, 16]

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

    /// 32 seeded schedules, round-robin over the 24 profile/layout pairs so every pair runs once
    /// before any repeats. Each capture holds two frames with a short silence between them.
    @Test(arguments: testCases(Array(0..<32)) { $0 < profileIDs.count * layouts.count })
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

    /// A lone or cut-off chirp shortly before a complete frame: its failed decode must not hide
    /// the frame that follows it. Lengths are the whole chirp and a chirp interrupted at 2,000.
    @Test(arguments: [Int(CYRINX_BULK_CHIRP_LEN), 2_000])
    func loneChirpBeforeFrameDoesNotHideIt(length: Int) throws {
        let fixture = try Self.makeCase(
            id: 8, channels: 1, silences: [1_000 + length + 1_000, 1_000], seed: 14)
        var samples = fixture.capture.interleaved
        let start = fixture.capture.frameStarts[0]
        for index in 0..<length {
            samples[1_000 + index] += 0.8 * samples[start + index]
        }
        var capture = fixture.capture
        capture.interleaved = samples
        let rx = try #require(SRX.receiver(fixture.profile, for: capture))
        let frames = SRX.feed(rx, capture, chunks: SRX.randomChunks(total: capture.sampleFrames, seed: 15))
            .compactMap(\.frame)
        let delivered = frames.filter { $0.frameStart == UInt64(start) }
        #expect(delivered.map(\.decision) == [fixture.references[0]])
        #expect(frames.allSatisfy { $0.frameStart == UInt64(start) || $0.decision.blocksOk == 0 })
    }
}

/// Truncated transmissions, non-finite samples and producer index limits.
extension CyrinxStreamRXEquivalenceTests {
    /// A frame cut 512 samples short and followed at once by a complete frame: both are found,
    /// because the scan does not skip the first frame's nominal span.
    @Test func truncatedFrameFollowedAtOnceByAnother() throws {
        let fixture = try Self.makeCase(id: 8, channels: 1, silences: [2_000, 0, 1_000], seed: 17)
        let starts = fixture.capture.frameStarts
        var capture = fixture.capture
        capture.interleaved.removeSubrange((starts[1] - 512)..<starts[1])
        let rx = try #require(SRX.receiver(fixture.profile, for: capture))
        let frames = SRX.feed(rx, capture, chunks: SRX.randomChunks(total: capture.sampleFrames, seed: 18))
            .compactMap(\.frame)
        #expect(frames.map(\.frameStart) == [UInt64(starts[0]), UInt64(starts[1] - 512)])
        #expect(frames.last?.decision == fixture.references[1])
    }

    /// A NaN inside the chirp: the frame is located at its true start (non-finite samples read as
    /// zero for detection, as in the FFT stage), so a continuity break right after the frame's
    /// last sample does not cut it, and the decision is the batch one.
    @Test func nonfiniteChirpSampleKeepsTheFrameStart() throws {
        let fixture = try Self.makeCase(id: 8, channels: 1, silences: [3_000, 2_000], seed: 19)
        let start = fixture.capture.frameStarts[0]
        var capture = fixture.capture
        capture.interleaved[start + 2] = .nan
        let reference = try #require(SRX.references(fixture.profile, capture))
        let rx = try #require(SRX.receiver(fixture.profile, for: capture))
        let end = start + capture.frameSamples
        capture.interleaved.withUnsafeBufferPointer { buffer in
            _ = rx.push(buffer, from: 0, to: end)
            #expect(cyrinx_stream_rx_declare_gap(rx.handle, 0) == CYRINX_STATUS_OK)
            _ = rx.push(buffer, from: end, to: capture.sampleFrames)
        }
        rx.process()
        let frames = rx.drainAll().compactMap(\.frame)
        #expect(frames.map(\.frameStart) == [UInt64(start)])
        #expect(frames.map(\.decision) == reference)
    }

    /// Producer calls that would carry the absolute index past UINT64_MAX are refused, and a gap
    /// left waiting for a free record is handed over by a zero-length push.
    @Test func producerIndexCannotWrapAndLastGapCanBeFlushed() throws {
        let profile = try #require(SRX.profile(1))
        var config = SRX.config(channels: 1)
        config.max_queued_events = 64
        let rx = try #require(SRX.Receiver(profile, channels: 1, config: config))
        #expect(cyrinx_stream_rx_declare_gap(rx.handle, 1) == CYRINX_STATUS_OK)
        #expect(cyrinx_stream_rx_declare_gap(rx.handle, .max) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        for _ in 0..<Int(CYRINX_STREAM_RX_GAP_RECORDS) {
            _ = cyrinx_stream_rx_declare_gap(rx.handle, 1)
        }
        rx.process()
        var gaps = rx.drainAll().compactMap(\.gap)
        #expect(gaps.count == Int(CYRINX_STREAM_RX_GAP_RECORDS))
        #expect(rx.snapshot().producer_position == UInt64(CYRINX_STREAM_RX_GAP_RECORDS) + 1)
        #expect(cyrinx_stream_rx_push(rx.handle, nil, 0) == CYRINX_STATUS_OK)
        rx.process()
        gaps += rx.drainAll().compactMap(\.gap)
        #expect(gaps.last?.end == UInt64(CYRINX_STREAM_RX_GAP_RECORDS) + 1)
        #expect(rx.snapshot().consumer_position == UInt64(CYRINX_STREAM_RX_GAP_RECORDS) + 1)
    }
}

/// Restarts against echoes, a delayed primary microphone, and the largest absolute index.
extension CyrinxStreamRXEquivalenceTests {
    /// A frame cut 512 samples short, then at once a second frame whose first 3,072 chirp samples
    /// are zero. The weak chirp lies inside the first frame's span; its own decode recovers CRC-valid
    /// blocks, which confirms it as a new transmission, so it is delivered with the batch decision.
    @Test func restartWithWeakenedPreambleIsDelivered() throws {
        let fixture = try Self.makeCase(id: 8, channels: 1, silences: [2_000, 0, 1_000], seed: 23)
        var capture = fixture.capture
        let restart = fixture.capture.frameStarts[1] - 512
        capture.interleaved.removeSubrange(restart..<(restart + 512))
        for index in restart..<(restart + 3_072) {
            capture.interleaved[index] = 0
        }
        capture.frameStarts = [fixture.capture.frameStarts[0], restart]
        let references = try #require(SRX.references(fixture.profile, capture))
        #expect(references[1].blocksOk == UInt32(C3V2.sizes(fixture.profile)?.blocks ?? 0))
        let rx = try #require(SRX.receiver(fixture.profile, for: capture))
        let frames = SRX.feed(rx, capture, chunks: SRX.randomChunks(total: capture.sampleFrames, seed: 24))
            .compactMap(\.frame)
        #expect(frames.map(\.frameStart) == capture.frameStarts.map { UInt64($0) })
        #expect(frames.last?.decision == references[1])
    }

    /// One transmission plus a 0.8-gain reflection 600 samples late, on a long and a short cyclic
    /// prefix: one frame, with the batch decision for the whole capture, and the reflection's chirp
    /// counted as a suppressed candidate rather than missed or delivered.
    @Test(arguments: [UInt32(1), 8])
    func echoProducesNoSecondFrame(id: UInt32) throws {
        let fixture = try Self.makeCase(id: id, channels: 1, silences: [2_000, 2_000], seed: 25)
        var capture = fixture.capture
        let direct = fixture.capture.interleaved
        for index in 600..<direct.count {
            capture.interleaved[index] += 0.8 * direct[index - 600]
        }
        let reference = try #require(SRX.batch(fixture.profile, primary: capture.interleaved, secondary: nil))
        let rx = try #require(SRX.receiver(fixture.profile, for: capture))
        let events = SRX.feed(rx, capture, chunks: SRX.randomChunks(total: capture.sampleFrames, seed: 26))
        let frames = events.compactMap(\.frame)
        #expect(frames.map(\.frameStart) == [UInt64(fixture.capture.frameStarts[0])])
        #expect(frames.first?.decision == reference)
        #expect(rx.snapshot().suppressed_candidates >= 1)
    }

    /// The secondary microphone hears the frame 320 samples before the primary, so detection
    /// triggers on the secondary; the frame is anchored on the primary's chirp, which the batch
    /// decoder synchronizes on, and the decision equals batch over the whole capture.
    @Test func primaryDelayedBehindSecondaryMatchesBatch() throws {
        let profile = try #require(SRX.profile(8))
        let sizes = try #require(C3V2.sizes(profile))
        let frame = try #require(C3V2.encode(profile, payload: C3V2.varied(sizes.payloadBytes, seed: 31)))
        let lead = 2_000
        let delay = 320
        let total = lead + delay + frame.count + 1_000
        var primary = [Float](repeating: 0, count: total)
        var secondary = [Float](repeating: 0, count: total)
        primary.replaceSubrange((lead + delay)..<(lead + delay + frame.count), with: frame)
        secondary.replaceSubrange(lead..<(lead + frame.count), with: frame)
        let reference = try #require(SRX.batch(profile, primary: primary, secondary: secondary))
        #expect(reference.blocksOk > 0)
        var interleaved = [Float](repeating: 0, count: total * 2)
        for index in 0..<total {
            interleaved[2 * index] = primary[index]
            interleaved[2 * index + 1] = secondary[index]
        }
        let capture = SRX.Capture(
            channels: 2, interleaved: interleaved, frameStarts: [], frameSamples: 0, payloads: [])
        let rx = try #require(SRX.receiver(profile, for: capture))
        let frames = SRX.feed(rx, capture, chunks: SRX.randomChunks(total: total, seed: 32)).compactMap(
            \.frame)
        #expect(frames.map(\.frameStart) == [UInt64(lead + delay)])
        #expect(frames.first?.decision == reference)
    }

    /// The landing review's boundary case (#216): the primary trails the secondary by exactly
    /// CYRINX_STREAM_RX_PEAK_SEARCH_LAGS samples, the last lag the primary search covers. The
    /// frame is anchored on the primary's chirp in one push and in 480-sample pushes.
    @Test func primaryTrailingByTheWholePeakSearchSpanIsAnchoredOnThePrimary() throws {
        let profile = try #require(SRX.profile(8))
        let sizes = try #require(C3V2.sizes(profile))
        let frame = try #require(C3V2.encode(profile, payload: C3V2.varied(sizes.payloadBytes, seed: 33)))
        let lead = 900
        let delay = Int(CYRINX_STREAM_RX_PEAK_SEARCH_LAGS)
        let total = lead + delay + frame.count + 1_000
        var primary = [Float](repeating: 0, count: total)
        var secondary = [Float](repeating: 0, count: total)
        primary.replaceSubrange((lead + delay)..<(lead + delay + frame.count), with: frame)
        secondary.replaceSubrange(lead..<(lead + frame.count), with: frame)
        let capture = SRX.Capture(
            channels: 2, interleaved: Self.interleave(primary, secondary), frameStarts: [], frameSamples: 0,
            payloads: [])
        for chunks in [[total], [Int](repeating: 480, count: total / 480 + 1)] {
            let rx = try #require(SRX.receiver(profile, for: capture))
            let frames = SRX.feed(rx, capture, chunks: chunks).compactMap(\.frame)
            #expect(frames.map(\.frameStart) == [UInt64(lead + delay)])
        }
    }

    /// Interleave two planar channels of equal length.
    static func interleave(_ primary: [Float], _ secondary: [Float]) -> [Float] {
        var interleaved = [Float](repeating: 0, count: primary.count * 2)
        for index in primary.indices {
            interleaved[2 * index] = primary[index]
            interleaved[2 * index + 1] = secondary[index]
        }
        return interleaved
    }

    /// The landing review's late-training case: 320 zero samples inserted into the guard
    /// interval of a profile-3 frame, so the training symbol arrives 320 samples after the chirp
    /// places it. The batch decoder's fine synchronization finds it (up to 400 samples); the
    /// tail margin keeps the shifted frame end in the window, and the decision equals batch.
    @Test func lateTrainingInsideFineSyncRangeMatchesBatch() throws {
        let profile = try #require(SRX.profile(3))
        let sizes = try #require(C3V2.sizes(profile))
        var frame = try #require(C3V2.encode(profile, payload: C3V2.varied(sizes.payloadBytes, seed: 61)))
        frame.insert(contentsOf: [Float](repeating: 0, count: 320), at: Int(CYRINX_BULK_CHIRP_LEN) + 1_024)
        let lead = 2_000
        let samples = [Float](repeating: 0, count: lead) + frame + [Float](repeating: 0, count: 1_000)
        let reference = try #require(SRX.batch(profile, primary: samples, secondary: nil))
        #expect(reference.blocksOk == UInt32(sizes.blocks))
        let capture = SRX.Capture(
            channels: 1, interleaved: samples, frameStarts: [], frameSamples: 0, payloads: [])
        let rx = try #require(SRX.receiver(profile, for: capture))
        let frames = SRX.feed(rx, capture, chunks: [Int](repeating: 480, count: samples.count / 480 + 1))
            .compactMap(\.frame)
        #expect(frames.map(\.frameStart) == [UInt64(lead)])
        #expect(frames.first?.decision == reference)
    }

    /// The landing review's weak-primary case: on a stereo profile-3 frame the primary's chirp is
    /// at 0.1 gain under a 1 kHz tone of amplitude 0.2 (its data unchanged), and the clean
    /// secondary arrives 320 samples later. Detection triggers on the secondary and the primary
    /// does not confirm the chirp, so the decode window reaches back to the primary's chirp; the
    /// decision equals batch, which selects the primary.
    @Test func weakPrimaryChirpBeforeSecondaryTriggerMatchesBatch() throws {
        let profile = try #require(SRX.profile(3))
        let sizes = try #require(C3V2.sizes(profile))
        let frame = try #require(C3V2.encode(profile, payload: C3V2.varied(sizes.payloadBytes, seed: 62)))
        let lead = 2_000
        let delay = 320
        let total = lead + delay + frame.count + 2_000
        var primary = [Float](repeating: 0, count: total)
        var secondary = [Float](repeating: 0, count: total)
        primary.replaceSubrange(lead..<(lead + frame.count), with: frame)
        for index in 0..<Int(CYRINX_BULK_CHIRP_LEN) {
            let tone = 0.2 * Float(sin(2 * Double.pi * 1_000 * Double(index) / 48_000))
            primary[lead + index] = 0.1 * frame[index] + tone
        }
        secondary.replaceSubrange((lead + delay)..<(lead + delay + frame.count), with: frame)
        let reference = try #require(SRX.batch(profile, primary: primary, secondary: secondary))
        #expect(reference.blocksOk == UInt32(sizes.blocks))
        let capture = SRX.Capture(
            channels: 2, interleaved: Self.interleave(primary, secondary), frameStarts: [], frameSamples: 0,
            payloads: [])
        for chunks in [[total], [Int](repeating: 480, count: total / 480 + 1)] {
            let rx = try #require(SRX.receiver(profile, for: capture))
            let frames = SRX.feed(rx, capture, chunks: chunks).compactMap(\.frame)
            #expect(frames.count == 1, "\(frames.map { ($0.frameStart, $0.decision.blocksOk) })")
            #expect(frames.first?.decision == reference)
        }
    }

    /// The landing review's early-restart case: the first 450 samples of a profile-3 chirp, then
    /// at once a complete frame at 1/15 gain. The cut-off chirp decodes nothing; the scan resumes
    /// just past its correlation lobe, so the complete frame 450 samples later is still found and
    /// delivered with all its blocks.
    @Test func restartInsidePeakSearchSpanAfterFailedDecodeIsFound() throws {
        let profile = try #require(SRX.profile(3))
        let sizes = try #require(C3V2.sizes(profile))
        let frame = try #require(C3V2.encode(profile, payload: C3V2.varied(sizes.payloadBytes, seed: 63)))
        let lead = 2_000
        let quiet = frame.map { $0 / 15 }
        let samples =
            [Float](repeating: 0, count: lead) + Array(frame[..<450]) + quiet
            + [Float](repeating: 0, count: 1_000)
        let alone = [Float](repeating: 0, count: lead) + quiet + [Float](repeating: 0, count: 1_000)
        let reference = try #require(SRX.batch(profile, primary: alone, secondary: nil))
        #expect(reference.blocksOk == UInt32(sizes.blocks))
        let capture = SRX.Capture(
            channels: 1, interleaved: samples, frameStarts: [], frameSamples: 0, payloads: [])
        let rx = try #require(SRX.receiver(profile, for: capture))
        let frames = SRX.feed(rx, capture, chunks: [samples.count]).compactMap(\.frame)
        let summary = frames.map { ($0.frameStart, $0.decision.blocksOk) }
        #expect(frames.last?.frameStart == UInt64(lead + 450), "\(summary)")
        #expect(frames.last?.decision.blocksOk == UInt32(sizes.blocks), "\(summary)")
    }

    /// Candidates the worker has finished with, by any outcome.
    static func candidatesConsumed(_ snapshot: cyrinx_stream_rx_snapshot_t) -> UInt64 {
        snapshot.frames_delivered + snapshot.frames_abandoned + snapshot.suppressed_candidates
            + snapshot.suppressed_duplicates
    }

    /// The scan cannot stall on a candidate re-anchored behind its trigger. The primary carries a
    /// frame and the secondary the same frame `delay` samples later. After the primary's frame is
    /// delivered the scan resumes 512 samples past its peak; with a delay just beyond that, the
    /// secondary triggers there and the primary check, which looks back up to 768 samples, finds
    /// the delivered frame's peak again. Resuming from that peak alone would re-trigger on the
    /// same audio forever; the worker must instead finish with a bounded number of candidates.
    @Test(arguments: [520, 600, 700])
    func candidateReanchoredBehindItsTriggerStillAdvances(delay: Int) throws {
        let profile = try #require(SRX.profile(8))
        let sizes = try #require(C3V2.sizes(profile))
        let frame = try #require(C3V2.encode(profile, payload: C3V2.varied(sizes.payloadBytes, seed: 64)))
        let lead = 2_000
        let total = lead + delay + frame.count + 1_000
        var primary = [Float](repeating: 0, count: total)
        var secondary = [Float](repeating: 0, count: total)
        primary.replaceSubrange(lead..<(lead + frame.count), with: frame)
        secondary.replaceSubrange((lead + delay)..<(lead + delay + frame.count), with: frame)
        let capture = SRX.Capture(
            channels: 2, interleaved: Self.interleave(primary, secondary), frameStarts: [], frameSamples: 0,
            payloads: [])
        let rx = try #require(SRX.receiver(profile, for: capture))
        let frames = SRX.feed(rx, capture, chunks: [total]).compactMap(\.frame)
        #expect(frames.first?.frameStart == UInt64(lead))
        #expect(Self.candidatesConsumed(rx.snapshot()) <= 8, "\(Self.candidatesConsumed(rx.snapshot()))")
    }

    /// Property over seeded stereo delays in both directions and seeded chunk schedules: across
    /// successive process calls the scan position never moves back, and whenever a call finished
    /// with at least one candidate, the scan position moved strictly forward.
    @Test(arguments: 0..<12)
    func scanPositionAdvancesWithEveryCandidate(seed: Int) throws {
        var rng = SRX.Rng(state: UInt64(seed) &* 0x9E37_79B9 &+ 17)
        let profile = try #require(SRX.profile(seed % 2 == 0 ? 8 : 1))
        let sizes = try #require(C3V2.sizes(profile))
        let frame = try #require(
            C3V2.encode(profile, payload: C3V2.varied(sizes.payloadBytes, seed: UInt32(70 + seed))))
        let delay = Int(rng.next() % 1_500)
        let secondaryLate = rng.next() % 2 == 0
        let lead = 1_500
        let total = lead + delay + 2 * frame.count + 3_000
        var primary = [Float](repeating: 0, count: total)
        var secondary = [Float](repeating: 0, count: total)
        for copy in 0..<2 {
            let base = lead + copy * (frame.count + 1_000)
            let (p, q) = secondaryLate ? (base, base + delay) : (base + delay, base)
            primary.replaceSubrange(p..<(p + frame.count), with: frame.map { 0.7 * $0 })
            secondary.replaceSubrange(q..<(q + frame.count), with: frame)
        }
        let capture = SRX.Capture(
            channels: 2, interleaved: Self.interleave(primary, secondary), frameStarts: [], frameSamples: 0,
            payloads: [])
        let rx = try #require(SRX.receiver(profile, for: capture))
        var position = 0
        var lastSearch = rx.snapshot().search_position
        var lastCandidates = Self.candidatesConsumed(rx.snapshot())
        capture.interleaved.withUnsafeBufferPointer { buffer in
            for chunk in SRX.randomChunks(total: total, seed: UInt64(seed) + 90) {
                _ = rx.push(buffer, from: position, to: position + chunk)
                position += chunk
                while rx.process() == CYRINX_STATUS_ERR_BUSY {
                    _ = rx.drainAll()
                }
                _ = rx.drainAll()
                let snapshot = rx.snapshot()
                let candidates = Self.candidatesConsumed(snapshot)
                #expect(snapshot.search_position >= lastSearch)
                if candidates > lastCandidates {
                    #expect(snapshot.search_position > lastSearch, "delay \(delay)")
                }
                lastSearch = snapshot.search_position
                lastCandidates = candidates
            }
        }
        #expect(lastCandidates <= 16, "\(lastCandidates) candidates for two frames")
    }

    /// A stereo profile-3 frame whose primary chirp is at 0.1 gain under a 1 kHz tone of amplitude
    /// 0.2 (data unchanged), the other channel offset by `skew` samples (positive: secondary
    /// later; negative: secondary earlier), optionally with `guardDelay` zero samples inserted
    /// into both channels' guard intervals, starting `lead` samples into the capture.
    static func weakPrimaryCapture(
        profile: cyrinx_profile_v2_t, payloadSeed: UInt32, lead: Int, skew: Int, guardDelay: Int = 0
    ) throws -> (primary: [Float], secondary: [Float]) {
        let sizes = try #require(C3V2.sizes(profile))
        var frame = try #require(
            C3V2.encode(profile, payload: C3V2.varied(sizes.payloadBytes, seed: payloadSeed)))
        if guardDelay > 0 {
            frame.insert(
                contentsOf: [Float](repeating: 0, count: guardDelay), at: Int(CYRINX_BULK_CHIRP_LEN) + 1_024)
        }
        let total = lead + abs(skew) + frame.count + 2_000
        var primary = [Float](repeating: 0, count: total)
        var secondary = [Float](repeating: 0, count: total)
        let primaryStart = skew >= 0 ? lead : lead - skew
        let secondaryStart = skew >= 0 ? lead + skew : lead
        primary.replaceSubrange(primaryStart..<(primaryStart + frame.count), with: frame)
        for index in 0..<Int(CYRINX_BULK_CHIRP_LEN) {
            let tone = 0.2 * Float(sin(2 * Double.pi * 1_000 * Double(index) / 48_000))
            primary[primaryStart + index] = 0.1 * frame[index] + tone
        }
        secondary.replaceSubrange(secondaryStart..<(secondaryStart + frame.count), with: frame)
        return (primary, secondary)
    }

    /// The weak-primary case in both arrival orders, in 480-sample pushes, with the frame
    /// starting at several offsets including one just past a history compaction boundary (the
    /// review's 165,045, and 165,517 and 165,554, which lost every block before the fix in 480-sample
    /// pushes from sample 0): every arrangement the batch decoder recovers is recovered streaming,
    /// with the batch decision and one frame.
    @Test(arguments: [320, -320])
    func weakPrimaryMatchesBatchAcrossCompactionBoundaries(skew: Int) throws {
        let profile = try #require(SRX.profile(3))
        let sizes = try #require(C3V2.sizes(profile))
        for lead in [2_000, 165_045, 165_517, 165_554] {
            let (primary, secondary) = try Self.weakPrimaryCapture(
                profile: profile, payloadSeed: 65, lead: lead, skew: skew)
            let reference = try #require(SRX.batch(profile, primary: primary, secondary: secondary))
            #expect(reference.blocksOk == UInt32(sizes.blocks), "lead \(lead) skew \(skew): batch")
            let capture = SRX.Capture(
                channels: 2, interleaved: Self.interleave(primary, secondary), frameStarts: [],
                frameSamples: 0,
                payloads: [])
            let rx = try #require(SRX.receiver(profile, for: capture))
            let chunks = [Int](repeating: 480, count: primary.count / 480 + 1)
            let frames = SRX.feed(rx, capture, chunks: chunks).compactMap(\.frame)
            let summary = frames.map { ($0.frameStart, $0.decision.blocksOk) }
            #expect(frames.count == 1, "lead \(lead) skew \(skew): \(summary)")
            #expect(frames.first?.decision == reference, "lead \(lead) skew \(skew): \(summary)")
        }
    }

    /// The review's late-primary case: the clean secondary's chirp first, the weak primary 320
    /// samples later, and 320 samples inserted into both guard intervals. The peak comes from the
    /// secondary alone, so the tail must cover the primary's later end as well as fine sync.
    @Test func latePrimaryWithLateTrainingMatchesBatch() throws {
        let profile = try #require(SRX.profile(3))
        let sizes = try #require(C3V2.sizes(profile))
        let (primary, secondary) = try Self.weakPrimaryCapture(
            profile: profile, payloadSeed: 66, lead: 2_000, skew: -320, guardDelay: 320)
        let reference = try #require(SRX.batch(profile, primary: primary, secondary: secondary))
        #expect(reference.blocksOk == UInt32(sizes.blocks))
        let capture = SRX.Capture(
            channels: 2, interleaved: Self.interleave(primary, secondary), frameStarts: [], frameSamples: 0,
            payloads: [])
        let rx = try #require(SRX.receiver(profile, for: capture))
        let frames = SRX.feed(rx, capture, chunks: [Int](repeating: 480, count: primary.count / 480 + 1))
            .compactMap(\.frame)
        #expect(frames.count == 1, "\(frames.map { ($0.frameStart, $0.decision.blocksOk) })")
        #expect(frames.first?.decision == reference)
    }

    /// The review's same-start case: a clean profile-8 frame on the primary and the same frame
    /// 600 samples later on the secondary, in 480-sample pushes. The secondary's later chirp
    /// re-anchors on the delivered frame's own start; it is a duplicate, so one frame is delivered.
    @Test func secondaryCopyReanchoredOnTheDeliveredStartIsADuplicate() throws {
        let profile = try #require(SRX.profile(8))
        let sizes = try #require(C3V2.sizes(profile))
        let frame = try #require(C3V2.encode(profile, payload: C3V2.varied(sizes.payloadBytes, seed: 67)))
        let lead = 2_000
        let total = lead + 600 + frame.count + 2_000
        var primary = [Float](repeating: 0, count: total)
        var secondary = [Float](repeating: 0, count: total)
        primary.replaceSubrange(lead..<(lead + frame.count), with: frame)
        secondary.replaceSubrange((lead + 600)..<(lead + 600 + frame.count), with: frame)
        let capture = SRX.Capture(
            channels: 2, interleaved: Self.interleave(primary, secondary), frameStarts: [], frameSamples: 0,
            payloads: [])
        let rx = try #require(SRX.receiver(profile, for: capture))
        let frames = SRX.feed(rx, capture, chunks: [Int](repeating: 480, count: total / 480 + 1))
            .compactMap(\.frame)
        #expect(frames.map(\.frameStart) == [UInt64(lead)])
        #expect(frames.first?.decision.blocksOk == UInt32(sizes.blocks))
    }

    /// The landing review's dynamic-range case: 3,000 samples at 0.8, 5,000 zeros, a profile-3
    /// frame scaled by 1e-6, then 6,000 zeros. The frame is found and decoded the same whether
    /// the capture arrives in one push or in 480-sample pushes (one push used to find nothing,
    /// because the quiet window's energy was lost behind the loud prefix).
    @Test func quietFrameAfterLoudPrefixIsFoundInAnyPushSchedule() throws {
        let profile = try #require(SRX.profile(3))
        let sizes = try #require(C3V2.sizes(profile))
        let frame = try #require(C3V2.encode(profile, payload: C3V2.varied(sizes.payloadBytes, seed: 68)))
        let start = 8_000
        let samples =
            [Float](repeating: 0.8, count: 3_000) + [Float](repeating: 0, count: 5_000)
            + frame.map { $0 * 1e-6 }
            + [Float](repeating: 0, count: 6_000)
        let reference = try #require(
            SRX.batch(profile, primary: Array(samples[start..<(start + frame.count)]), secondary: nil))
        #expect(reference.blocksOk == UInt32(sizes.blocks))
        let capture = SRX.Capture(
            channels: 1, interleaved: samples, frameStarts: [], frameSamples: 0, payloads: [])
        for chunks in [[samples.count], [Int](repeating: 480, count: samples.count / 480 + 1)] {
            let rx = try #require(SRX.receiver(profile, for: capture))
            let frames = SRX.feed(rx, capture, chunks: chunks).compactMap(\.frame)
            let summary = frames.map { ($0.frameStart, $0.decision.blocksOk) }
            #expect(frames.map(\.frameStart) == [UInt64(start)], "chunks \(chunks.count): \(summary)")
            #expect(frames.first?.decision.blocksOk == UInt32(sizes.blocks), "chunks \(chunks.count)")
        }
    }

    /// A gap that ends at the largest absolute index: the worker reports it and then idles,
    /// without forming an index past the end of its history, and further audio is refused.
    @Test func gapToTheLargestIndexLeavesTheWorkerIdle() throws {
        let profile = try #require(SRX.profile(1))
        let rx = try #require(SRX.Receiver(profile, channels: 1))
        #expect(cyrinx_stream_rx_declare_gap(rx.handle, .max) == CYRINX_STATUS_OK)
        #expect(rx.process() == CYRINX_STATUS_OK)
        let expected = SRX.Gap(start: 0, end: .max, causes: CYRINX_STREAM_RX_GAP_DECLARED, sequence: 0)
        #expect(rx.drainAll().compactMap(\.gap) == [expected])
        #expect(rx.process() == CYRINX_STATUS_OK)
        let samples = [Float](repeating: 0.5, count: 8)
        #expect(cyrinx_stream_rx_push(rx.handle, samples, 8) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        let snapshot = rx.snapshot()
        #expect(snapshot.consumer_position == .max && snapshot.search_position == .max)
        #expect(snapshot.acquisition_state == CYRINX_STREAM_RX_STATE_SEARCHING && rx.drainOne() == nil)
    }
}

/// Duplicates: a reflection that decodes, and the same payload sent again, inside a delivered
/// frame's span. Over the air (desk profile 12, Pixel 7a, 2026-12-01) a reflection 735 samples
/// after a frame decoded 15 of 42 blocks and was delivered as a fourth frame for three sent.
extension CyrinxStreamRXEquivalenceTests {
    /// A registered profile with a 4,096-sample cyclic prefix (FFT 8,192, eight symbols), so a
    /// path 735 samples late lies inside the prefix, as on the desk profile, and restamped.
    static func longPrefixProfile(_ base: UInt32) -> cyrinx_profile_v2_t? {
        guard var profile = SRX.profile(base) else { return nil }
        profile.fft_size = 8_192
        profile.cyclic_prefix = 4_096
        profile.symbol_count = 8
        profile.classification = CYRINX_CLASSIFICATION_INTERNAL_TEST_FIXTURE.rawValue
        guard C3V2.restamp(&profile) == CYRINX_STATUS_OK else { return nil }
        for blocks in UInt32(1)...200 {
            profile.block_count = blocks
            if cyrinx_profile_v2_validate(&profile) == CYRINX_STATUS_OK { return profile }
        }
        return nil
    }

    /// Payload blocks that are CRC-valid in `frame` and differ from `payload`.
    static func wrongValidBlocks(_ frame: SRX.Frame, _ payload: [UInt8]) -> Int {
        let size = Int(CYRINX_BULK_CRC_BLOCK)
        return frame.decision.mask.indices.filter { block in
            frame.decision.mask[block] == 1
                && Array(frame.decision.payload[(block * size)..<((block + 1) * size)])
                    != Array(payload[(block * size)..<((block + 1) * size)])
        }.count
    }

    /// A reflection at 0.9 gain, 735 samples late, with the direct path blocked after the
    /// preamble: the frame decodes on the direct timing and the reflection decodes on its own,
    /// with the same blocks. One frame is delivered; the reflection is a suppressed duplicate.
    /// Profiles 1 and 6 are the unscrambled and scrambled forms of the same geometry.
    @Test(arguments: [UInt32(1), 6])
    func decodableReflectionIsNotASecondFrame(base: UInt32) throws {
        let profile = try #require(Self.longPrefixProfile(base))
        let sizes = try #require(C3V2.sizes(profile))
        let payload = C3V2.varied(sizes.payloadBytes, seed: 51)
        let frame = try #require(C3V2.encode(profile, payload: payload))
        let start = 2_000
        let source = [Float](repeating: 0, count: start) + frame + [Float](repeating: 0, count: 3_000)
        var mixed = source
        for index in source.indices {
            let direct = index < start + Int(CYRINX_BULK_CHIRP_LEN) + 735 ? source[index] : 0
            mixed[index] = direct + (index >= 735 ? 0.9 * source[index - 735] : 0)
        }
        let capture = SRX.Capture(
            channels: 1, interleaved: mixed, frameStarts: [], frameSamples: 0, payloads: [])
        let rx = try #require(SRX.receiver(profile, for: capture))
        let frames = SRX.feed(rx, capture, chunks: SRX.randomChunks(total: mixed.count, seed: 52)).compactMap(
            \.frame)
        #expect(frames.map(\.frameStart) == [UInt64(start)])
        #expect(
            frames.first.map { $0.decision.blocksOk > 0 && Self.wrongValidBlocks($0, payload) == 0 } == true)
        #expect(rx.snapshot().suppressed_duplicates == 1)
    }

    /// A frame cut off and the same payload sent again at once, on an unscrambled and a scrambled
    /// profile. The cut-off frame still decodes every block, so the retransmission recovers nothing
    /// new and is a suppressed duplicate: the payload is delivered once, and every delivered valid
    /// block is correct.
    @Test(arguments: [UInt32(3), 8])
    func retransmissionOfTheSamePayloadIsDeliveredOnce(id: UInt32) throws {
        let profile = try #require(SRX.profile(id))
        let sizes = try #require(C3V2.sizes(profile))
        let payload = C3V2.varied(sizes.payloadBytes, seed: 53)
        let frame = try #require(C3V2.encode(profile, payload: payload))
        let cut = frame.count - frame.count / 20
        let start = 2_000
        let samples =
            [Float](repeating: 0, count: start) + Array(frame[..<cut]) + frame
            + [Float](repeating: 0, count: 1_000)
        let capture = SRX.Capture(
            channels: 1, interleaved: samples, frameStarts: [], frameSamples: 0, payloads: [])
        let rx = try #require(SRX.receiver(profile, for: capture))
        let frames = SRX.feed(rx, capture, chunks: SRX.randomChunks(total: samples.count, seed: 54))
            .compactMap(\.frame)
        let decoded = frames.filter { $0.decision.blocksOk > 0 }
        #expect(decoded.count == 1, "\(frames.map { ($0.frameStart, $0.decision.blocksOk) })")
        #expect(frames.allSatisfy { Self.wrongValidBlocks($0, payload) == 0 })
        if frames.first?.decision.blocksOk ?? 0 > 0 {
            #expect(frames.count == 1 && rx.snapshot().suppressed_duplicates == 1)
        }
    }

    /// The review's reproduction: a profile-1 frame cut off, then at once the full frame at lower
    /// gain with its last byte changed. Every block the cut-off frame recovered matches, but the
    /// restart recovers blocks (including the changed byte) the first lacked, so it is delivered
    /// with the batch decision, and nothing is counted as a duplicate.
    @Test func restartWithChangedBytesIsDelivered() throws {
        let profile = try #require(SRX.profile(1))
        let sizes = try #require(C3V2.sizes(profile))
        let first = (0..<sizes.payloadBytes).map { UInt8(truncatingIfNeeded: $0) }
        var second = first
        second[second.count - 1] ^= 0x7f
        let frameA = try #require(C3V2.encode(profile, payload: first))
        let frameB = try #require(C3V2.encode(profile, payload: second))
        let cut = min(162_000, frameA.count - 1_000)
        let start = 2_000
        let samples =
            [Float](repeating: 0, count: start) + frameA[..<cut].map { 0.7 * $0 } + frameB.map { 0.5 * $0 }
            + [Float](repeating: 0, count: 1_000)
        let capture = SRX.Capture(
            channels: 1, interleaved: samples, frameStarts: [start, start + cut], frameSamples: frameA.count,
            payloads: [])
        let references = try #require(SRX.references(profile, capture))
        #expect(references[1].blocksOk == UInt32(sizes.blocks))
        let rx = try #require(SRX.receiver(profile, for: capture))
        let frames = SRX.feed(rx, capture, chunks: SRX.randomChunks(total: samples.count, seed: 57))
            .compactMap(\.frame)
        let summary = frames.map { ($0.frameStart, $0.decision.blocksOk) }
        #expect(frames.map(\.frameStart) == [UInt64(start), UInt64(start + cut)], "\(summary)")
        #expect(frames.last?.decision == references[1])
        #expect(frames.last.map { Self.wrongValidBlocks($0, second) } == 0)
        #expect(rx.snapshot().suppressed_duplicates == 0)
    }
}

/// Retained two-microphone replay and detection on either channel.
extension CyrinxStreamRXEquivalenceTests {
    static func fixtureFloats(_ path: String) throws -> [Float] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(path)
        return try Data(contentsOf: url).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    /// The 16-QAM rate-3/4 test geometry of the batch replay runner (Tests/BatchReplay/Profiles.h,
    /// key 3) as a validated v2 profile.
    static func goldenQAM16Profile() -> cyrinx_profile_v2_t? {
        guard var profile = SRX.profile(1) else { return nil }
        profile.id = 0xF003
        profile.classification = CYRINX_CLASSIFICATION_INTERNAL_TEST_FIXTURE.rawValue
        profile.modulation = CYRINX_MODULATION_16QAM.rawValue
        profile.code_rate = CYRINX_CODE_RATE_3_4.rawValue
        profile.low_frequency_hz = 1_101.5625
        profile.high_frequency_hz = 22_992.1875
        profile.symbol_count = 4
        profile.block_count = 4
        guard C3V2.restamp(&profile) == CYRINX_STATUS_OK,
            cyrinx_profile_v2_validate(&profile) == CYRINX_STATUS_OK
        else { return nil }
        return profile
    }

    /// The retained two-microphone golden capture, in which the primary channel alone recovers
    /// nothing and the receiver selects maximal-ratio combining. The primary channel's chirp
    /// correlation is far below the detection threshold, so detection must use both channels.
    @Test(arguments: [false, true])
    func goldenTwoMicrophoneReplayMatchesBatch(reversed: Bool) throws {
        let profile = try #require(Self.goldenQAM16Profile())
        let first = try Self.fixtureFloats("Fixtures/golden/qam16_r34_mrc/rx_wave.bin")
        let second = try Self.fixtureFloats("Fixtures/golden/qam16_r34_mrc/rx_wave2.bin")
        let (primary, secondary) = reversed ? (second, first) : (first, second)
        let count = min(primary.count, secondary.count)
        let reference = try #require(
            SRX.batch(profile, primary: Array(primary[..<count]), secondary: Array(secondary[..<count])))
        #expect(reference.receiver == UInt32(CYRINX_BULK_DIVERSITY_MRC) && reference.blocksOk == 4)
        var interleaved = [Float](repeating: 0, count: (count + 512) * 2)
        for index in 0..<count {
            interleaved[2 * index] = primary[index]
            interleaved[2 * index + 1] = secondary[index]
        }
        let capture = SRX.Capture(
            channels: 2, interleaved: interleaved, frameStarts: [], frameSamples: 0, payloads: [])
        let rx = try #require(SRX.receiver(profile, for: capture))
        let events = SRX.feed(rx, capture, chunks: SRX.randomChunks(total: capture.sampleFrames, seed: 9))
        #expect(events.compactMap(\.frame).map(\.decision) == [reference])
    }

    /// A frame the primary microphone hears too faintly to cross a detection threshold of 0.5,
    /// while the second one hears it clearly: detection on either channel finds it, and the decode
    /// (which synchronizes on the primary, as batch does) matches batch. A mono receiver fed the
    /// primary channel alone finds nothing, so the second channel is what found the frame.
    @Test func frameFaintOnPrimaryIsFoundOnSecondary() throws {
        let profile = try #require(SRX.profile(8))
        let sizes = try #require(C3V2.sizes(profile))
        let frame = try #require(C3V2.encode(profile, payload: C3V2.varied(sizes.payloadBytes, seed: 77)))
        let lead = 3_000
        let total = lead + frame.count + 2_000
        var rng = SRX.Rng(state: 404)
        var interleaved = [Float](repeating: 0, count: total * 2)
        for index in 0..<total {
            let sample = index >= lead && index < lead + frame.count ? frame[index - lead] : 0
            interleaved[2 * index] = 0.045 * sample + 0.05 * rng.unit()
            interleaved[2 * index + 1] = sample + 0.002 * rng.unit()
        }
        let capture = SRX.Capture(
            channels: 2, interleaved: interleaved, frameStarts: [lead], frameSamples: frame.count,
            payloads: [])
        let references = try #require(SRX.references(profile, capture))
        #expect(references[0].blocksOk > 0 && references[0].receiver == UInt32(CYRINX_BULK_DIVERSITY_MRC))
        var config = SRX.config(channels: 2, ingress: total)
        config.detection_threshold = 0.5
        let rx = try #require(SRX.Receiver(profile, channels: 2, config: config))
        let events = SRX.feed(rx, capture, chunks: SRX.randomChunks(total: total, seed: 16))
        Self.expectEquivalent(events, capture, references, "faint primary")

        let mono = SRX.Capture(
            channels: 1, interleaved: capture.channel(0, 0..<total), frameStarts: [], frameSamples: 0,
            payloads: [])
        config.channel_count = 1
        let monoRx = try #require(SRX.Receiver(profile, channels: 1, config: config))
        #expect(SRX.feed(monoRx, mono, chunks: [total]).isEmpty, "primary alone stays below the threshold")
    }
}
