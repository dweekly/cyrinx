import CCyrinx
import CCyrinxAudioBridge
import Foundation
import Testing
import os

@testable import Cyrinx

/// Playout and capture timing anchors of the real-time bridge, and the echo offset derived from
/// them. Digital only: the anchors are fed by hand, as an audio callback would feed them.
@Suite struct StreamAudioTimingTests {
    typealias Fixture = AudioFixture

    static func pump(channels: Int = 1) throws -> StreamAudioPump {
        let (_, profile) = try Fixture.shortReceiveProfile()
        let receiver = try StreamReceiver(
            profile: profile,
            configuration: .init(channelCount: UInt32(channels), ingressCapacityFrames: 1 << 16))
        return try StreamAudioPump(
            receiver: receiver, transmitter: try StreamTransmitter(), scratchFrames: 64)
    }

    /// Capture anchors carry the sink's capture position, declared gaps included; disarmed calls
    /// record nothing; render anchors advance only by what the transmitter rendered.
    @Test func anchorsFollowTheSinkClocks() throws {
        let pump = try Self.pump()
        #expect(pump.timing()?.capture == nil && pump.timing()?.render == nil)
        let silence = [[Float](repeating: 0, count: 300)]
        func capture(_ frames: Int, at time: Double, host: UInt64) {
            Fixture.withPlanar(silence, offset: 0) { pointers in
                _ = cyrinx_audio_bridge_capture_timed(
                    pump.bridge, pointers.baseAddress, 1, frames, time, 1, host)
            }
        }
        capture(100, at: 1_000, host: 0)  // disarmed: nothing recorded
        #expect(pump.timing()?.capture == nil)
        pump.arm()
        capture(100, at: 2_000, host: 5_000)
        var anchor = try #require(pump.timing()?.capture)
        #expect(anchor.calls == 1 && anchor.position == 0 && anchor.frames == 100)
        #expect(anchor.deviceSampleTime == 2_000)
        #expect(anchor.hostSeconds == StreamAudioTiming.hostSeconds(5_000))
        capture(100, at: 2_150, host: 6_000)  // 50 frames lost before this call
        anchor = try #require(pump.timing()?.capture)
        #expect(anchor.position == 150)
        pump.disarm()
        capture(100, at: 2_250, host: 7_000)
        #expect(pump.timing()?.capture?.calls == 2)
        pump.arm()
        capture(100, at: 2_350, host: 0)  // the disarmed 100 frames are declared first
        anchor = try #require(pump.timing()?.capture)
        #expect(anchor.position == 350 && anchor.hostSeconds == nil)
        _ = try pump.service()
        #expect(try pump.receiverSnapshot()?.producerPosition == 450)

        // Render: silence before anything is queued still advances the transmitter clock.
        let outputs = (0..<2).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: 256) }
        defer { outputs.forEach { $0.deallocate() } }
        let pointers: [UnsafeMutablePointer<Float>?] = outputs
        pointers.withUnsafeBufferPointer {
            _ = cyrinx_audio_bridge_render_timed(pump.bridge, $0.baseAddress, 2, 256, 10, 1, 9_000)
            _ = cyrinx_audio_bridge_render_timed(pump.bridge, $0.baseAddress, 2, 128, 266, 1, 9_500)
        }
        let render = try #require(pump.timing()?.render)
        #expect(render.calls == 2 && render.position == 256 && render.frames == 128)
        #expect(render.deviceSampleTime == 266)
        #expect(try pump.transmitterSnapshot()?.samplesRendered == 384)
    }

    /// Anchors continue from an attached context's own clock: a transmitter that already
    /// rendered 480 samples, attached to a new pump, anchors its next call at 480.
    @Test func anchorsStartFromTheAttachedClock() throws {
        let transmitter = try StreamTransmitter()
        var scratch = [Float](repeating: 0, count: 480)
        try scratch.withUnsafeMutableBufferPointer { try transmitter.render(into: $0) }
        let pump = try StreamAudioPump(receiver: nil, transmitter: transmitter, scratchFrames: 64)
        pump.arm()
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: 480)
        defer { buffer.deallocate() }
        var channel: UnsafeMutablePointer<Float>? = buffer
        _ = cyrinx_audio_bridge_render_timed(pump.bridge, &channel, 1, 480, 0, 0, 7)
        #expect(pump.timing()?.render?.position == 480)
        #expect(try pump.transmitterSnapshot()?.samplesRendered == 960)
    }

    /// A receiver that already took 480 samples, attached to a new pump, anchors its next call at
    /// 480, and a break requested before that call is declared there. A fresh receiver has nothing
    /// to break.
    @Test func attachedReceiverKeepsItsClockAndItsBreak() throws {
        let (_, profile) = try Fixture.shortReceiveProfile()
        let receiver = try StreamReceiver(
            profile: profile, configuration: .init(channelCount: 1, ingressCapacityFrames: 1 << 16))
        let silence = [[Float](repeating: 0, count: 480)]
        for (run, gaps) in [[UInt64](), [480]].enumerated() {
            let pump = try StreamAudioPump(receiver: receiver, transmitter: nil, scratchFrames: 64)
            pump.requestBreak()
            pump.arm()
            Fixture.capture(bridge: pump.bridge, silence, chunks: [480])
            #expect(pump.timing()?.capture?.position == UInt64(run * 480))
            let declared = try pump.service().gaps
            #expect(declared.map(\.startSample) == gaps && declared.map(\.endSample) == gaps)
            #expect(pump.counters().captureBreaks == UInt64(gaps.count))
            pump.disarm()
        }
    }

    /// The derived offset: d = (C - R) + (Hr - Hc) * fs + (Lo + Li) * fs.
    @Test func predictedEchoOffset() {
        let capture = StreamAudioTimingAnchor(
            calls: 9, position: 96_000, hostSeconds: 10.0, deviceSampleTime: nil, frames: 256)
        let render = StreamAudioTimingAnchor(
            calls: 9, position: 95_000, hostSeconds: 10.005, deviceSampleTime: nil, frames: 256)
        let latency = StreamAudioLatency(
            inputSeconds: 0.001, outputSeconds: 0.006, ioBufferSeconds: 0.005, source: "test")
        let timing = StreamAudioTiming(sampleRate: 48_000, capture: capture, render: render, latency: latency)
        let expected = 1_000.0 + 0.005 * 48_000 + 0.007 * 48_000
        #expect(abs(timing.predictedEchoOffsetSamples! - expected) < 1e-6)
        let unknown = StreamAudioTiming(sampleRate: 48_000, capture: capture, render: render, latency: nil)
        #expect(unknown.predictedEchoOffsetSamples == nil)
        let noHost = StreamAudioTimingAnchor(
            calls: 1, position: 0, hostSeconds: nil, deviceSampleTime: 0, frames: 1)
        #expect(
            StreamAudioTiming(sampleRate: 48_000, capture: noHost, render: render, latency: latency)
                .predictedEchoOffsetSamples == nil)
    }

    /// A reader on another thread never sees a torn anchor while the render thread rewrites it:
    /// every anchor written has host time = 7 x position + 3 and frames = position mod 1000, and
    /// every anchor read must satisfy both.
    @Test func anchorsReadConsistentlyUnderConcurrentWrites() async throws {
        let pump = try Self.pump()
        pump.arm()
        let address = Int(bitPattern: pump.bridge)
        let done = Atomicish()
        // The number of render calls in the latest anchor the reader has read.
        let seen = OSAllocatedUnfairLock(initialState: UInt64(0))
        async let writer: Void = Fixture.onAudioThread {
            let bridge = OpaquePointer(bitPattern: address)!
            let buffer = UnsafeMutablePointer<Float>.allocate(capacity: 1_000)
            defer { buffer.deallocate() }
            var pointer: UnsafeMutablePointer<Float>? = buffer
            var position: UInt64 = 0
            var calls = 0
            while calls < 20_000 {
                let frames = Int(position % 1_000) == 0 ? 1 : Int(position % 1_000)
                _ = withUnsafeMutablePointer(to: &pointer) {
                    cyrinx_audio_bridge_render_timed(
                        bridge, $0, 1, frames, Double(position), 1, 7 * position + 3)
                }
                position += UInt64(frames)
                calls += 1
                // Now and then, wait until the reader has seen this call's anchor, so reads fall
                // among the writes whatever the scheduler does.
                if calls % 1_000 == 1 { while seen.withLock({ $0 }) < UInt64(calls) {} }
            }
            done.set()
        }
        var reads = 0
        var torn = 0
        var positions = Set<UInt64>()
        while !done.get() || reads == 0 {
            var raw = cyrinx_audio_bridge_timing_t()
            if cyrinx_audio_bridge_timing(pump.bridge, &raw) == 0, raw.render.calls > 0 {
                let r = raw.render
                let framesOK = UInt64(r.frames) == max(1, r.position % 1_000)
                if r.host_time != 7 * r.position + 3 || !framesOK || r.sample_time != Double(r.position) {
                    torn += 1
                }
                reads += 1
                seen.withLock { $0 = r.calls }
                if positions.count < 64 { positions.insert(r.position) }
            }
        }
        await writer
        #expect(torn == 0)
        #expect(positions.count >= 20, "one anchor at each of the writer's 20 stops, at least")
        var last = cyrinx_audio_bridge_timing_t()
        #expect(cyrinx_audio_bridge_timing(pump.bridge, &last) == 0)
        #expect(last.render.calls == 20_000)
    }
}
