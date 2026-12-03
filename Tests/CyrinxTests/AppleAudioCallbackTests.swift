#if os(macOS) || os(iOS)
    import AudioToolbox
    import CCyrinx
    import CCyrinxAudioBridge
    import CRealtimeProbe
    import Foundation
    import Testing

    @testable import Cyrinx

    /// A pump with a mono receiver and a transmitter holding one queued frame, armed, and the two
    /// callback contexts the macOS and iOS devices create, with an input context of 256 frames.
    final class CallbackRig {
        let pump: StreamAudioPump
        let unit: AudioUnit
        let input: OpaquePointer
        let output: OpaquePointer
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        let storage = (0..<2).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: 512) }

        init() throws {
            let (_, profile) = try AudioFixture.shortReceiveProfile()
            let receiver = try StreamReceiver(
                profile: profile, configuration: .init(channelCount: 1, ingressCapacityFrames: 1 << 16))
            pump = try StreamAudioPump(
                receiver: receiver, transmitter: try StreamTransmitter(), scratchFrames: 128)
            pump.outputChannelMask = 2
            _ = try pump.send([7, 7, 7], profile: try BatchPHY.Profile(id: 8))
            _ = try pump.service()
            pump.arm()
            // Never dereferenced: the output callback does not use the unit, and the input
            // callback is given more frames than its context holds, so it takes its error path
            // without calling AudioUnitRender. No audio unit or audio IO is involved.
            unit = AudioUnit(bitPattern: 0x1000)!
            guard let input = cyrinx_audio_bridge_unit_create(pump.bridge, unit, 1, 256),
                let output = cyrinx_audio_bridge_unit_create(pump.bridge, unit, 0, 0)
            else { throw AudioFixture.Failure(description: "cyrinx_audio_bridge_unit_create failed") }
            self.input = input
            self.output = output
            for index in 0..<2 {
                list[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 512 * 4, mData: storage[index])
            }
        }

        deinit {
            cyrinx_audio_bridge_unit_destroy(input)
            cyrinx_audio_bridge_unit_destroy(output)
            free(list.unsafeMutablePointer)
            storage.forEach { $0.deallocate() }
        }

        /// Calls one callback 40 times with 512 frames and advancing host and sample times inside
        /// an allocation-probe window. Returns the allocations and deallocations counted, or nil
        /// when the window could not be opened or closed.
        func probe(input: Bool) -> (allocations: UInt64, deallocations: UInt64)? {
            var stamp = AudioTimeStamp()
            stamp.mFlags = [.sampleTimeValid, .hostTimeValid]
            var flags = AudioUnitRenderActionFlags()
            let inputRef = UnsafeMutableRawPointer(self.input)
            let outputRef = UnsafeMutableRawPointer(output)
            let buffers = list.unsafeMutablePointer
            var allocations: UInt64 = 0
            var deallocations: UInt64 = 0
            var call = 0
            let began = cyrinx_rt_probe_begin()
            while call < 40 {
                stamp.mSampleTime = Double(call * 512)
                stamp.mHostTime = UInt64(1_000_000 + call)
                if input {
                    _ = cyrinx_audio_bridge_input_proc(inputRef, &flags, &stamp, 1, 512, nil)
                } else {
                    _ = cyrinx_audio_bridge_output_proc(outputRef, &flags, &stamp, 0, 512, buffers)
                }
                call += 1
            }
            let ended = cyrinx_rt_probe_end(&allocations, &deallocations)
            return began == 0 && ended == 0 ? (allocations, deallocations) : nil
        }
    }

    /// The Apple audio-unit callbacks the macOS and iOS devices both install, called the way an
    /// audio unit calls them.
    @Suite struct AppleAudioCallbackTests {
        /// `cyrinx_audio_bridge_output_proc` renders the transmitter into the unit's buffers and
        /// records a render anchor with the callback's host and sample times;
        /// `cyrinx_audio_bridge_input_proc`, given more frames than its context holds, counts a
        /// device error, declares the frames missing and records a capture anchor. Neither makes
        /// an allocator call on the calling thread.
        @Test func callbacksDoNotAllocateAndRecordTimestamps() throws {
            let rig = try CallbackRig()
            // Negative control: the probe sees an allocation on this thread.
            var allocations: UInt64 = 0
            var deallocations: UInt64 = 0
            #expect(cyrinx_rt_probe_begin() == 0)
            cyrinx_rt_probe_allocate_once()
            #expect(cyrinx_rt_probe_end(&allocations, &deallocations) == 0)
            #expect(allocations >= 1)
            let output = try #require(rig.probe(input: false))
            #expect(output.allocations == 0 && output.deallocations == 0, "output callback")
            let input = try #require(rig.probe(input: true))
            #expect(input.allocations == 0 && input.deallocations == 0, "input callback")

            let counters = rig.pump.counters()
            #expect(counters.renderCallbacks == 40 && counters.renderFrames == 40 * 512)
            #expect(counters.captureDeviceErrors == 40 && counters.captureDroppedCalls == 40)
            // Channel 1 is routed and carries the frame; channel 0 is silent.
            #expect(UnsafeBufferPointer(start: rig.storage[0], count: 512).allSatisfy { $0 == 0 })
            let timing = try #require(rig.pump.timing())
            // Anchors are unwrapped before comparing. With optional-chained Double comparisons
            // here (`timing.render?.hostSeconds == x`), AddressSanitizer reported a 9-byte read
            // from an 8-byte stack slot with no stack trace (2026-12-02, Xcode 27.2); comparing
            // unwrapped values removed it. The cause in the toolchain was not established.
            let render = try #require(timing.render)
            let capture = try #require(timing.capture)
            let renderHost = try #require(render.hostSeconds)
            let renderTime = try #require(render.deviceSampleTime)
            let captureHost = try #require(capture.hostSeconds)
            let expectedHost = StreamAudioTiming.hostSeconds(1_000_039)
            #expect(render.position == 39 * 512)
            #expect(renderTime == Double(39 * 512))
            #expect(renderHost == expectedHost)
            #expect(capture.position == 39 * 512)
            #expect(captureHost == expectedHost)
            _ = try rig.pump.service()
            #expect(try rig.pump.receiverSnapshot()?.declaredGapSamples == 40 * 512)
            #expect(try rig.pump.transmitterSnapshot()?.samplesRendered == 40 * 512)
        }
    }
#endif
