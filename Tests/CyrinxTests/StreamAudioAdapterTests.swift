import CCyrinx
import CCyrinxAudioBridge
import CRealtimeProbe
import Foundation
import Testing

@testable import Cyrinx

/// C3-14: the Apple PCM adapter with fake audio sources and sinks. Captures are generated with
/// the batch encoder and fed in irregular buffer sizes; rendered output is compared bit for bit
/// with the batch reference. No test plays or records sound.
@Suite struct StreamAudioAdapterTests {
    typealias Fixture = AudioFixture

    // MARK: - Bindings and pump, one thread

    /// A capture fed through the bridge in irregular pieces yields, frame for frame, the batch
    /// decoder's decision for each frame, in mono and in stereo.
    @Test(arguments: [1, 2])
    func captureMatchesBatch(channels: Int) throws {
        let (raw, profile) = try Fixture.shortReceiveProfile()
        let capture = try #require(
            SRX.capture(raw, channels: channels, silences: [3_000, 1_500, 0, 4_000], seed: 21, noise: 0.001))
        let references = try #require(SRX.references(raw, capture))
        let receiver = try StreamReceiver(
            profile: profile,
            configuration: .init(
                channelCount: UInt32(channels), ingressCapacityFrames: UInt64(capture.sampleFrames)))
        let pump = try StreamAudioPump(receiver: receiver, transmitter: nil, scratchFrames: 333)
        pump.arm()
        let planar = Fixture.planar(capture)
        var events: [StreamAudioEvent] = []
        var offset = 0
        for (index, chunk) in SRX.randomChunks(total: capture.sampleFrames, seed: 5).enumerated() {
            Fixture.withPlanar(planar, offset: offset) { _ = pump.capture($0, frameCount: chunk) }
            offset += chunk
            if index % 7 == 0 { events += try pump.service() }
        }
        events += try pump.service()
        #expect(events.gaps.isEmpty)
        #expect(events.frames.map(Fixture.decision) == references)
        #expect(events.frames.map(\.frameStartSample) == capture.frameStarts.map(UInt64.init))
        #expect(references.allSatisfy { $0.blocksOk > 0 })
        let counters = pump.counters()
        #expect(counters.captureFrames == UInt64(capture.sampleFrames))
        #expect(counters.captureDuplicatedCalls == 0)
        #expect(try pump.receiverSnapshot()?.realtimeViolations == 0)
    }

    /// Rendered output equals the batch reference on the routed channels, in irregular buffer
    /// sizes, and is silent on the others.
    @Test(arguments: [SpeakerRouting.left, .right, .both])
    func renderMatchesBatch(speakers: SpeakerRouting) throws {
        let pads = StreamTX.Pads()
        let transmitter = try StreamTransmitter(
            configuration: .init(
                leadInSamples: UInt32(pads.lead), gapSamples: UInt32(pads.gap),
                transitionGapSamples: UInt32(pads.transition), tailSamples: UInt32(pads.tail)))
        let pump = try StreamAudioPump(receiver: nil, transmitter: transmitter, scratchFrames: 500)
        let route = try StreamAudioRoute.plan(
            input: nil, output: Fixture.description(channels: 2), preferences: .init(speakers: speakers))
        pump.outputChannelMask = route.outputChannelMask
        let profile = try BatchPHY.Profile(id: 8)
        let raw = try StreamTX.profile(8)
        let full = StreamTX.Message(profile: raw, payload: C3V2.varied(profile.payloadByteCount, seed: 3))
        let short = StreamTX.Message(profile: raw, payload: C3V2.varied(1_000, seed: 4))
        let messages = [full, short]
        for message in messages { _ = try pump.send(message.payload, profile: profile) }
        _ = try pump.service()  // prepares both before render starts, so there is no underrun
        pump.arm()
        let reference = try StreamTX.reference(messages, pads: pads, cache: StreamTX.FrameCache())
        let output = Fixture.render(
            bridge: pump.bridge, outputs: 2, chunks: SRX.randomChunks(total: reference.count, seed: 9))
        let silence = [Float](repeating: 0, count: reference.count)
        for channel in 0..<2 {
            let routed = route.speakerChannels.contains(channel)
            #expect(StreamTX.firstDifference(output[channel], routed ? reference : silence) == nil)
        }
        let events = try pump.service().transmits
        #expect(events.filter { $0.kind == .completed }.count == 2)
        #expect(pump.counters().renderClippedSamples == 0)
    }

    /// The bindings pass C status codes through unchanged.
    @Test func bindingErrorsCarryCStatus() throws {
        #expect(
            throws: StreamStatusError(
                code: CYRINX_STATUS_ERR_INVALID_ARGUMENT, call: "cyrinx_stream_tx_create")
        ) {
            _ = try StreamTransmitter(configuration: .init(maxQueueMessages: 0))
        }
        let profile = try BatchPHY.Profile(id: 8)
        #expect(
            throws: StreamStatusError(
                code: CYRINX_STATUS_ERR_INVALID_ARGUMENT, call: "cyrinx_stream_rx_create")
        ) {
            _ = try StreamReceiver(profile: profile, configuration: .init(channelCount: 3))
        }
        let transmitter = try StreamTransmitter(configuration: .init(maxQueueMessages: 1, preparedSlots: 1))
        _ = try transmitter.enqueue([1, 2, 3], profile: profile)
        #expect(
            throws: StreamStatusError(
                code: CYRINX_STREAM_TX_STATUS_QUEUE_FULL, call: "cyrinx_stream_tx_enqueue")
        ) {
            _ = try transmitter.enqueue([1], profile: profile)
        }
        #expect(throws: StreamStatusError(code: CYRINX_STATUS_ERR_NOT_FOUND, call: "cyrinx_stream_tx_cancel"))
        {
            try transmitter.cancel(999)
        }
    }
}

extension StreamAudioAdapterTests {
    // MARK: - Discontinuities, layouts and counters

    /// One capture call; whether it kept every sample.
    static func captures(_ pump: StreamAudioPump, _ samples: [Float], at time: Double) -> Bool {
        samples.withUnsafeBufferPointer { samples in
            withUnsafePointer(to: samples.baseAddress) {
                pump.capture(.init(start: $0, count: 1), frameCount: samples.count, sampleTime: time)
            }
        }
    }

    /// Device-time jumps become declared gaps of exactly the lost length; a backward step is a
    /// zero-length break; frames delivered while disarmed are declared when re-armed.
    @Test func discontinuitiesAreDeclaredExactly() throws {
        let (_, profile) = try Fixture.shortReceiveProfile()
        let receiver = try StreamReceiver(profile: profile, configuration: .init(channelCount: 1))
        let pump = try StreamAudioPump(receiver: receiver, transmitter: nil)
        let block = [[Float](repeating: 0.01, count: 1_000)]
        // Frames before the first arm are not part of the stream.
        Fixture.capture(bridge: pump.bridge, block, chunks: [1_000], startTime: 0)
        pump.arm()
        Fixture.capture(bridge: pump.bridge, block, chunks: [1_000], startTime: 5_000)  // index 0..<1000
        Fixture.capture(bridge: pump.bridge, block, chunks: [1_000], startTime: 6_480)  // 480 lost
        Fixture.capture(bridge: pump.bridge, block, chunks: [1_000], startTime: 7_000)  // overlap
        pump.disarm()
        #expect(!Self.captures(pump, block[0], at: 8_000))  // dropped, and it says so
        pump.arm()
        Fixture.capture(bridge: pump.bridge, block, chunks: [1_000], startTime: 9_100)  // 100 lost
        pump.requestBreak()
        Fixture.capture(bridge: pump.bridge, block, chunks: [1_000], startTime: 10_100)
        let gaps = try pump.service().gaps
        // Indices: 0..<1000 pushed; 480 lost; 1480..<2480; break; 2480..<3480; 1000 dropped
        // while disarmed plus 100 lost; 4580..<5580; requested break; 5580..<6580.
        #expect(gaps.map(\.startSample) == [1_000, 2_480, 3_480, 5_580])
        #expect(gaps.map { $0.endSample - $0.startSample } == [480, 0, 1_100, 0])
        #expect(gaps.allSatisfy { $0.causes == CYRINX_STREAM_RX_GAP_DECLARED })
        let counters = pump.counters()
        #expect(counters.captureTimestampGaps == 2)
        #expect(counters.captureTimestampGapFrames == 580)
        #expect(counters.captureTimestampBacksteps == 1)
        #expect(counters.captureDisarmedFrames == 1_000)
        #expect(counters.captureBreaks == 1)
        #expect(try pump.receiverSnapshot()?.producerPosition == 6_580)
    }

    /// A full ingress ring is an overflow gap the receiver records exactly, never a block.
    @Test func ingressOverflowIsReported() throws {
        let (_, profile) = try Fixture.shortReceiveProfile()
        let receiver = try StreamReceiver(
            profile: profile, configuration: .init(channelCount: 2, ingressCapacityFrames: 4_096))
        let pump = try StreamAudioPump(receiver: receiver, transmitter: nil, scratchFrames: 3_000)
        pump.arm()
        let block = [[Float](repeating: 0, count: 10_000), [Float](repeating: 0, count: 10_000)]
        Fixture.capture(bridge: pump.bridge, block, chunks: [10_000])
        let gaps = try pump.service().gaps
        // The bridge pushes in scratch-sized pieces, so the loss can arrive as several
        // contiguous overflow gaps; together they cover exactly the dropped frames.
        #expect(gaps.first?.startSample == 4_096)
        #expect(gaps.last?.endSample == 10_000)
        #expect(zip(gaps, gaps.dropFirst()).allSatisfy { $0.endSample == $1.startSample })
        #expect(gaps.allSatisfy { $0.causes == CYRINX_STREAM_RX_GAP_OVERFLOW })
        #expect(try pump.receiverSnapshot()?.overflowDroppedSamples == 10_000 - 4_096)
        #expect(pump.counters().captureOverflowCalls == 1)
    }

    /// Clipped, non-finite and duplicated input is counted; a missing channel is declared
    /// missing rather than invented.
    @Test func inputEvidenceIsCounted() throws {
        let (_, profile) = try Fixture.shortReceiveProfile()
        let receiver = try StreamReceiver(profile: profile, configuration: .init(channelCount: 2))
        let pump = try StreamAudioPump(receiver: receiver, transmitter: nil)
        try pump.setInputChannels([1, 0])
        #expect(pump.inputChannelMap == [1, 0])
        pump.arm()
        #expect(throws: StreamAudioError.busy) { try pump.setInputChannels([0, 1]) }
        let same: [Float] = [0.5, 1.0, -1.5, .nan]
        Fixture.capture(bridge: pump.bridge, [same, same], chunks: [4])
        Fixture.capture(bridge: pump.bridge, [[0.1, 0.2], [0.3, 0.4]], chunks: [2])
        Fixture.capture(bridge: pump.bridge, [[0.1, 0.2, 0.3]], chunks: [3])  // channel 1 missing
        let counters = pump.counters()
        #expect(counters.captureDuplicatedCalls == 1)
        #expect(counters.captureClippedSamples == [2, 2])
        #expect(counters.captureNonfiniteSamples == 2)
        #expect(counters.captureDroppedCalls == 1)
        let gaps = try pump.service().gaps
        #expect(gaps.map(\.startSample) == [6])
        #expect(gaps.map(\.endSample) == [9])
        #expect(throws: StreamAudioError.channelMismatch(receiver: 2, mapped: 1)) {
            pump.disarm()
            try pump.setInputChannels([0])
        }
    }

    /// Routing and layout planning refuses what the device cannot do instead of adapting.
    @Test func routePlanningRefusesSilentFallback() throws {
        let stereo = Fixture.description(channels: 2)
        let mono = Fixture.description(channels: 1)
        func plan(
            input: AudioDeviceDescription? = nil, output: AudioDeviceDescription? = nil,
            capture: CaptureLayout = .automatic,
            speakers: SpeakerRouting = .both, resample: Bool = false
        ) throws(StreamAudioError) -> StreamAudioRoute {
            try StreamAudioRoute.plan(
                input: input, output: output,
                preferences: .init(capture: capture, speakers: speakers, allowOutputResampling: resample))
        }
        #expect(try plan(input: stereo).captureChannels == [0, 1])
        #expect(try plan(input: mono).captureChannels == [0])
        #expect(try plan(input: stereo, capture: .mono).captureChannels == [0])
        #expect(throws: StreamAudioError.self) { try plan(input: mono, capture: .stereo) }
        #expect(try plan(output: stereo, speakers: .right).speakerChannels == [1])
        #expect(try plan(output: stereo, speakers: .left).outputChannelMask == 1)
        #expect(try plan(output: mono).speakerChannels == [0])
        #expect(throws: StreamAudioError.self) { try plan(output: mono, speakers: .left) }
        let swapped = AudioDeviceDescription(
            name: "s", uid: "s", sampleRate: 48_000, channelCount: 4, stereoChannels: [3, 2], transport: "usb"
        )
        #expect(try plan(input: swapped).captureChannels == [3, 2])
        #expect(try plan(output: swapped, speakers: .right).speakerChannels == [2])
        let slow = Fixture.description(rate: 44_100, channels: 2)
        #expect(
            throws: StreamAudioError.sampleRateMismatch(direction: "input", device: 44_100, required: 48_000)
        ) {
            try plan(input: slow)
        }
        #expect(
            throws: StreamAudioError.sampleRateMismatch(direction: "output", device: 44_100, required: 48_000)
        ) {
            try plan(output: slow)
        }
        let resampled = try plan(output: slow, resample: true)
        #expect(resampled.outputResampledTo == 44_100)
        #expect(resampled.summary.contains("resampling=output 48000->44100"))
        #expect(SpeakerRouting.default == .both)
    }

    /// Cancelling a message mid-frame keeps what was rendered, reports its exact range, and
    /// silences the output from there.
    @Test func cancelMidFrameReportsRenderedRange() throws {
        let transmitter = try StreamTransmitter(configuration: .init(leadInSamples: 100, tailSamples: 100))
        let pump = try StreamAudioPump(receiver: nil, transmitter: transmitter)
        pump.outputChannelMask = 1
        let profile = try BatchPHY.Profile(id: 8)
        let message = try pump.send(C3V2.varied(profile.payloadByteCount, seed: 1), profile: profile)
        _ = try pump.service()
        pump.arm()
        let first = Fixture.render(bridge: pump.bridge, outputs: 1, chunks: [700, 300])
        try pump.cancel(message)
        let rest = Fixture.render(bridge: pump.bridge, outputs: 1, chunks: [512, 512])
        let events = try pump.service().transmits
        let cancelled = try #require(events.first { $0.kind == .cancelled })
        #expect(cancelled.message == message)
        #expect(cancelled.renderedFirst == 100)
        #expect(cancelled.renderedCount == 900)
        #expect(first[0][100..<1_000].contains { $0 != 0 })
        #expect(rest[0].allSatisfy { $0 == 0 })
    }

    /// The bridge's capture and render calls make no allocator call on their thread, with the
    /// receiver and transmitter attached and working.
    @Test func realtimeEntriesDoNotAllocate() throws {
        let (raw, profile) = try Fixture.shortReceiveProfile()
        let capture = try #require(SRX.capture(raw, channels: 2, silences: [2_000, 2_000], seed: 3))
        let receiver = try StreamReceiver(
            profile: profile, configuration: .init(channelCount: 2, ingressCapacityFrames: 1 << 20))
        let transmitter = try StreamTransmitter()
        let pump = try StreamAudioPump(receiver: receiver, transmitter: transmitter, scratchFrames: 256)
        pump.outputChannelMask = 3
        _ = try pump.send([1, 2, 3], profile: try BatchPHY.Profile(id: 8))
        _ = try pump.service()
        pump.arm()
        let planar = Fixture.planar(capture)
        let outputs = (0..<2).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: 1_000) }
        defer { outputs.forEach { $0.deallocate() } }
        let outputPointers: [UnsafeMutablePointer<Float>?] = outputs
        // Negative control: the probe sees an allocation on this thread.
        var allocations: UInt64 = 0
        var deallocations: UInt64 = 0
        let began = cyrinx_rt_probe_begin()
        cyrinx_rt_probe_allocate_once()
        let ended = cyrinx_rt_probe_end(&allocations, &deallocations)
        #expect(began == 0 && ended == 0)
        #expect(allocations >= 1)
        try Fixture.withPlanar(planar, offset: 0) { inputs in
            try outputPointers.withUnsafeBufferPointer { outs in
                let began = cyrinx_rt_probe_begin()
                _ = cyrinx_audio_bridge_capture(
                    pump.bridge, inputs.baseAddress, 2, capture.sampleFrames, 0, 1)
                // A `for` loop over a range allocated inside this closure in a debug build
                // (measured: one allocation per iteration with an empty body), so count by hand.
                var call = 0
                while call < 50 {
                    _ = cyrinx_audio_bridge_render(pump.bridge, outs.baseAddress, 2, 1_000)
                    call += 1
                }
                let ended = cyrinx_rt_probe_end(&allocations, &deallocations)
                #expect(began == 0 && ended == 0)
                #expect(allocations == 0)
                #expect(deallocations == 0)
                _ = try pump.service()
            }
        }
        #expect(try pump.receiverSnapshot()?.realtimeViolations == 0)
    }
}
