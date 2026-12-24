import CCyrinx
import Foundation
import Testing

/// C3-09: discontinuities, overflow, duplication, reset and backpressure. A declared or overflow
/// gap is reported with its exact range, no frame is delivered across it, and the first complete
/// frame after it is delivered with the batch decision.
@Suite struct CyrinxStreamRXFaultTests {
    typealias Equivalence = CyrinxStreamRXEquivalenceTests

    /// Push `capture` in 4096-frame chunks, calling `before(position)` ahead of each chunk so a
    /// test can declare gaps, and processing after each. `skip` ranges are not pushed.
    static func run(
        _ rx: SRX.Receiver, _ capture: SRX.Capture, skip: Range<Int>? = nil,
        before: (Int) -> Void = { _ in }
    ) -> [SRX.Event] {
        var events: [SRX.Event] = []
        capture.interleaved.withUnsafeBufferPointer { buffer in
            var position = 0
            while position < capture.sampleFrames {
                var end = min(position + 4_096, capture.sampleFrames)
                if let skip, position < skip.lowerBound, end > skip.lowerBound {
                    end = skip.lowerBound
                }
                if let skip, skip.contains(position) {
                    before(position)
                    position = skip.upperBound
                    continue
                }
                rx.push(buffer, from: position, to: end)
                position = end
                while rx.process() == CYRINX_STATUS_ERR_BUSY {
                    events += rx.drainAll()
                }
                events += rx.drainAll()
            }
        }
        return events
    }

    @Test func declaredGapInsideFrameAbandonsItAndDeliversTheNext() throws {
        let fixture = try Equivalence.makeCase(
            id: 3, channels: 1, silences: [2_000, 3_000, 3_000, 2_000], seed: 8)
        let starts = fixture.capture.frameStarts
        let gap = (starts[1] + 20_000)..<(starts[1] + 25_000)
        let rx = try #require(SRX.receiver(fixture.profile, for: fixture.capture))
        let events = Self.run(rx, fixture.capture, skip: gap) { _ in
            _ = cyrinx_stream_rx_declare_gap(rx.handle, UInt64(gap.count))
        }
        let frames = events.compactMap(\.frame)
        let gaps = events.compactMap(\.gap)
        #expect(
            gaps == [
                SRX.Gap(
                    start: UInt64(gap.lowerBound), end: UInt64(gap.upperBound),
                    causes: CYRINX_STREAM_RX_GAP_DECLARED, sequence: 1)
            ])
        #expect(frames.map(\.frameStart) == [UInt64(starts[0]), UInt64(starts[2])])
        #expect(
            frames.allSatisfy {
                $0.windowEnd <= UInt64(gap.lowerBound) || $0.windowStart >= UInt64(gap.upperBound)
            })
        #expect(frames.first?.decision == fixture.references[0])
        #expect(frames.last?.decision == fixture.references[2])
        let snapshot = rx.snapshot()
        #expect(snapshot.frames_abandoned == 1)
        #expect(snapshot.declared_gaps == 1 && snapshot.declared_gap_samples == UInt64(gap.count))
        #expect(snapshot.reacquiring == 0 && snapshot.reacquire_from_sample == UInt64(gap.upperBound))
        #expect(snapshot.producer_position == UInt64(fixture.capture.sampleFrames))
    }

    /// A gap that cuts only the tail margin after a complete frame still lets that frame through,
    /// and a gap ending just before the next chirp does not stop that frame.
    @Test func gapAfterCompleteFrameKeepsBothNeighbours() throws {
        let fixture = try Equivalence.makeCase(id: 8, channels: 2, silences: [1_000, 4_000, 700], seed: 9)
        let starts = fixture.capture.frameStarts
        let end0 = starts[0] + fixture.capture.frameSamples
        let gap = (end0 + 10)..<(starts[1] - 1)
        let rx = try #require(SRX.receiver(fixture.profile, for: fixture.capture))
        let events = Self.run(rx, fixture.capture, skip: gap) { _ in
            _ = cyrinx_stream_rx_declare_gap(rx.handle, UInt64(gap.count))
        }
        #expect(events.map { $0.frame == nil ? "gap" : "frame" } == ["frame", "gap", "frame"])
        let frames = events.compactMap(\.frame)
        #expect(frames.map(\.decision) == fixture.references)
        #expect(frames.map(\.frameStart) == starts.map { UInt64($0) })
        #expect(frames.first?.windowEnd == UInt64(gap.lowerBound))
        #expect(rx.snapshot().frames_abandoned == 0)
    }

    @Test func duplicatedChunkShiftsLaterFramesWithoutDuplicates() throws {
        let fixture = try Equivalence.makeCase(
            id: 3, channels: 1, silences: [2_000, 3_000, 3_000, 2_000], seed: 10)
        let starts = fixture.capture.frameStarts
        let cut = starts[1] + 30_000
        let duplicate = 777
        var samples = fixture.capture.interleaved
        samples.insert(contentsOf: samples[(cut - duplicate)..<cut], at: cut)
        var capture = fixture.capture
        capture.interleaved = samples
        let rx = try #require(SRX.receiver(fixture.profile, for: capture))
        let events = SRX.feed(rx, capture, chunks: SRX.randomChunks(total: capture.sampleFrames, seed: 11))
        let frames = events.compactMap(\.frame)
        #expect(events.count == frames.count)
        #expect(
            frames.map(\.frameStart) == [UInt64(starts[0]), UInt64(starts[1]), UInt64(starts[2] + duplicate)])
        #expect(frames.first?.decision == fixture.references[0])
        #expect(frames.last?.decision == fixture.references[2])
    }

    /// Without the worker running, a push the ring cannot hold keeps its stored prefix and
    /// reports the rest as one overflow gap with its exact range.
    @Test func overflowReportsExactDroppedRange() throws {
        let fixture = try Equivalence.makeCase(
            id: 3, channels: 1, silences: [1_000, 70_000, 1_000], seed: 12)
        var config = SRX.config(channels: 1, ingress: 50_000)
        config.max_queued_events = 4
        let rx = try #require(SRX.Receiver(fixture.profile, channels: 1, config: config))
        var events: [SRX.Event] = []
        fixture.capture.interleaved.withUnsafeBufferPointer { buffer in
            #expect(rx.push(buffer, from: 0, to: 45_000) == CYRINX_STATUS_OK)
            #expect(rx.push(buffer, from: 45_000, to: 60_000) == CYRINX_STATUS_ERR_BUSY)
            while rx.process() == CYRINX_STATUS_ERR_BUSY {
                events += rx.drainAll()
            }
            var position = 60_000
            while position < fixture.capture.sampleFrames {
                let end = min(position + 1_000, fixture.capture.sampleFrames)
                #expect(rx.push(buffer, from: position, to: end) == CYRINX_STATUS_OK)
                position = end
                while rx.process() == CYRINX_STATUS_ERR_BUSY {
                    events += rx.drainAll()
                }
                events += rx.drainAll()
            }
        }
        #expect(
            events.compactMap(\.gap) == [
                SRX.Gap(
                    start: 50_000, end: 60_000,
                    causes: CYRINX_STREAM_RX_GAP_OVERFLOW, sequence: 0)
            ])
        let frames = events.compactMap(\.frame)
        #expect(frames.map(\.frameStart) == [UInt64(fixture.capture.frameStarts[1])])
        #expect(frames.first?.decision == fixture.references[1])
        let snapshot = rx.snapshot()
        #expect(snapshot.overflow_events == 1 && snapshot.overflow_dropped_samples == 10_000)
        #expect(snapshot.frames_abandoned == 1)
        #expect(snapshot.ingress_high_water_frames == 50_000)
        #expect(snapshot.producer_position == UInt64(fixture.capture.sampleFrames))
    }

    /// When every gap record is in use, further drops merge into one pending gap, so the reported
    /// ranges still tile the dropped samples exactly.
    @Test func exhaustedGapRecordsStillReportExactRanges() throws {
        let profile = try #require(SRX.profile(1))
        let rx = try #require(
            SRX.Receiver(profile, channels: 1, config: SRX.config(channels: 1, ingress: 100)))
        let samples = [Float](repeating: 0.25, count: 1_000)
        samples.withUnsafeBufferPointer { buffer in
            #expect(rx.push(buffer, from: 0, to: 100) == CYRINX_STATUS_OK)
            for index in 0..<40 {
                #expect(
                    rx.push(buffer, from: 100 + index * 10, to: 110 + index * 10) == CYRINX_STATUS_ERR_BUSY)
            }
        }
        var events: [SRX.Event] = []
        while rx.process() == CYRINX_STATUS_ERR_BUSY {
            events += rx.drainAll()
        }
        events += rx.drainAll()
        samples.withUnsafeBufferPointer { buffer in
            #expect(rx.push(buffer, from: 500, to: 501) == CYRINX_STATUS_OK)
        }
        rx.process()
        events += rx.drainAll()
        let gaps = events.compactMap(\.gap)
        #expect(gaps.count == Int(CYRINX_STREAM_RX_GAP_RECORDS) + 1)
        #expect(gaps.first?.start == 100 && gaps.last?.end == 500)
        #expect(zip(gaps, gaps.dropFirst()).allSatisfy { $0.end == $1.start })
        #expect(gaps.allSatisfy { $0.causes == CYRINX_STREAM_RX_GAP_OVERFLOW })
        let snapshot = rx.snapshot()
        #expect(snapshot.overflow_dropped_samples == 400 && snapshot.producer_position == 501)
        #expect(snapshot.consumer_position == 501)
    }

    @Test func fullEventQueueStopsProcessUntilDrained() throws {
        let fixture = try Equivalence.makeCase(id: 8, channels: 1, silences: [500, 0, 0, 500], seed: 13)
        var config = SRX.config(channels: 1, ingress: fixture.capture.sampleFrames)
        config.max_queued_events = 1
        let rx = try #require(SRX.Receiver(fixture.profile, channels: 1, config: config))
        fixture.capture.interleaved.withUnsafeBufferPointer { buffer in
            _ = rx.push(buffer, from: 0, to: fixture.capture.sampleFrames)
        }
        var events: [SRX.Event] = []
        #expect(rx.process() == CYRINX_STATUS_ERR_BUSY)
        while rx.process() == CYRINX_STATUS_ERR_BUSY {
            events += rx.drainAll()
        }
        events += rx.drainAll()
        Equivalence.expectEquivalent(events, fixture.capture, fixture.references, "queue of one")
        #expect(rx.snapshot().process_blocked >= 2)
        #expect(rx.snapshot().event_queue_high_water == 1)
    }
}

/// Capture that stops right after a frame. The samples before the gap hold the whole frame, but
/// not its nominal length counted from the peak the detector chose, so the receiver has to try
/// the frame before it gives up on it.
extension CyrinxStreamRXFaultTests {
    /// Pushes `capture` in chunks of `chunk` sample frames, declares a gap, and drains.
    static func runToGap(_ rx: SRX.Receiver, _ capture: SRX.Capture, chunk: Int) -> [SRX.Event] {
        var events: [SRX.Event] = []
        capture.interleaved.withUnsafeBufferPointer { buffer in
            var position = 0
            while position < capture.sampleFrames {
                let end = min(position + chunk, capture.sampleFrames)
                #expect(rx.push(buffer, from: position, to: end) == CYRINX_STATUS_OK)
                position = end
                rx.process()
                events += rx.drainAll()
            }
        }
        #expect(cyrinx_stream_rx_declare_gap(rx.handle, 0) == CYRINX_STATUS_OK)
        while rx.process() == CYRINX_STATUS_ERR_BUSY {
            events += rx.drainAll()
        }
        return events + rx.drainAll()
    }

    /// A sender whose clock runs 45 ppm fast plays the frame in about nine samples fewer than its
    /// nominal length. The fixture is cut at the frame's last sample as received.
    @Test(arguments: [480, 204_243])
    func gapAtTheEndOfAFastSendersFrameKeepsIt(chunk: Int) throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/conformance/registered-13-clock-offset.f32")
        let data = try Data(contentsOf: url)
        let samples = Array(data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }.prefix(204_243))
        let profile = try #require(CyrinxDeskProfileTests.deskProfile(13))
        let reference = try #require(SRX.batch(profile, primary: samples, secondary: nil))
        #expect(reference.blocksOk == UInt32(reference.mask.count))
        let capture = SRX.Capture(
            channels: 1, interleaved: samples, frameStarts: [], frameSamples: 0, payloads: [])
        let rx = try #require(SRX.receiver(profile, for: capture))
        // The second run ends at the last sample index there is; the nominal frame end is past it.
        for offset in [0, UInt64.max - UInt64(samples.count)] {
            #expect(cyrinx_stream_rx_reset(rx.handle) == CYRINX_STATUS_OK)
            if offset > 0 {
                #expect(cyrinx_stream_rx_declare_gap(rx.handle, offset) == CYRINX_STATUS_OK)
            }
            let events = Self.runToGap(rx, capture, chunk: chunk).drop { $0.gap?.start == 0 }
            #expect(events.map { $0.frame == nil ? "gap" : "frame" } == ["frame", "gap"])
            let frame = try #require(events.first?.frame)
            #expect(frame.decision == reference)
            #expect(frame.frameEnd == offset + UInt64(samples.count), "a frame does not end after its audio")
            #expect(rx.snapshot().frames_abandoned == 0)
        }
    }

    /// The primary microphone's chirp is too weak to detect and the secondary hears the frame
    /// 320 samples later, so the detected peak is 320 samples after the primary's frame start.
    @Test(arguments: [480, 200_000])
    func gapAfterAFrameDetectedOnTheLaterMicrophoneKeepsIt(chunk: Int) throws {
        let fixture = try Equivalence.makeCase(
            id: 3, channels: 1, silences: [2_000, 600], seed: 21, noise: 0)
        let start = fixture.capture.frameStarts[0]
        let end = start + fixture.capture.frameSamples
        let clean = fixture.capture.interleaved
        var interleaved = [Float](repeating: 0, count: end * 2)
        for index in 0..<end {
            let inChirp = index >= start && index < start + Int(CYRINX_BULK_CHIRP_LEN)
            let tone = 0.2 * Float(sin(2 * Double.pi * 1_000 * Double(index) / 48_000))
            interleaved[index * 2] = inChirp ? 0.1 * clean[index] + tone : clean[index]
            interleaved[index * 2 + 1] = index >= 320 ? clean[index - 320] : 0
        }
        let capture = SRX.Capture(
            channels: 2, interleaved: interleaved, frameStarts: [start],
            frameSamples: fixture.capture.frameSamples, payloads: fixture.capture.payloads)
        let rx = try #require(SRX.receiver(fixture.profile, for: capture))
        let events = Self.runToGap(rx, capture, chunk: chunk)
        #expect(events.map { $0.frame == nil ? "gap" : "frame" } == ["frame", "gap"])
        let frame = try #require(events.first?.frame)
        #expect(frame.decision.payload == fixture.capture.payloads[0])
        #expect(frame.decision.mask.allSatisfy { $0 == 1 })
        #expect(frame.frameEnd == UInt64(end))
    }

    /// A frame that stops far short of its length is still abandoned, not reported.
    @Test func gapInsideAFrameStillAbandonsIt() throws {
        let fixture = try Equivalence.makeCase(id: 8, channels: 1, silences: [40_000, 600], seed: 22)
        var capture = fixture.capture
        let cut = fixture.capture.frameStarts[0] + fixture.capture.frameSamples - 5_000
        capture.interleaved = Array(capture.interleaved.prefix(cut))
        let rx = try #require(SRX.receiver(fixture.profile, for: capture))
        let events = Self.runToGap(rx, capture, chunk: 1_000)
        #expect(events.map { $0.frame == nil ? "gap" : "frame" } == ["gap"])
        #expect(rx.snapshot().frames_abandoned == 1)
    }

    /// A frame cut 100 samples short is tried, since the window can hold one, but its symbols are
    /// noise: no block passes its checksum, so nothing is reported.
    @Test func gapAfterAnUnreadableFrameReportsOnlyTheGap() throws {
        let fixture = try Equivalence.makeCase(id: 8, channels: 1, silences: [40_000, 600], seed: 23)
        var capture = fixture.capture
        let start = fixture.capture.frameStarts[0]
        var rng = SRX.Rng(state: 24)
        for index in (start + Int(CYRINX_BULK_CHIRP_LEN))..<capture.interleaved.count {
            capture.interleaved[index] = 0.05 * rng.unit()
        }
        capture.interleaved = Array(
            capture.interleaved.prefix(start + fixture.capture.frameSamples - 100))
        let rx = try #require(SRX.receiver(fixture.profile, for: capture))
        let events = Self.runToGap(rx, capture, chunk: 1_000)
        #expect(events.map { $0.frame == nil ? "gap" : "frame" } == ["gap"])
        #expect(rx.snapshot().frames_abandoned == 1)
    }
}
