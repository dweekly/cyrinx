#if os(macOS) || os(iOS)
    import AudioToolbox
    import CCyrinx
    import CCyrinxAudioBridge
    import CRealtimeProbe
    import Foundation
    import Testing

    @testable import Cyrinx

    /// A pump with a mono receiver and a transmitter holding one queued frame, armed, and the two
    /// callback contexts on an output unit of the platform's kind that is created but never
    /// initialized or started (HAL output on macOS, RemoteIO on iOS): no audio IO happens.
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
            #if os(macOS)
                let subtype = kAudioUnitSubType_HALOutput
            #else
                let subtype = kAudioUnitSubType_RemoteIO
            #endif
            var description = AudioComponentDescription(
                componentType: kAudioUnitType_Output, componentSubType: subtype,
                componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
            guard let component = AudioComponentFindNext(nil, &description) else {
                throw AudioFixture.Failure(description: "no output unit component")
            }
            var created: AudioUnit?
            guard AudioComponentInstanceNew(component, &created) == noErr, let unit = created else {
                throw AudioFixture.Failure(description: "AudioComponentInstanceNew failed")
            }
            self.unit = unit
            guard let input = cyrinx_audio_bridge_unit_create(pump.bridge, unit, 1, 512),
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
            AudioComponentInstanceDispose(unit)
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
        /// records a render anchor with the callback's host and sample times, with no allocator
        /// call on the calling thread. `cyrinx_audio_bridge_input_proc`, with a unit that cannot
        /// render (never initialized), counts a device error, declares the frames missing and
        /// records a capture anchor.
        @Test func callbacksDoNotAllocateAndRecordTimestamps() throws {
            let rig = try CallbackRig()
            let output = try #require(rig.probe(input: false))
            #expect(output.allocations == 0 && output.deallocations == 0, "output callback")
            // The input callback's own work is the bridge capture, covered with the probe in
            // StreamAudioAdapterTests. Here AudioUnitRender fails on a unit that was never
            // initialized: on macOS that failure made no allocator call, while on the iOS 27.2
            // simulator the window with it was measured to allocate (an error path a running unit
            // does not take), so the count is asserted on macOS only.
            let input = try #require(rig.probe(input: true))
            #if os(macOS)
                #expect(input.allocations == 0 && input.deallocations == 0, "input callback")
            #endif

            let counters = rig.pump.counters()
            #expect(counters.renderCallbacks == 40 && counters.renderFrames == 40 * 512)
            #expect(counters.captureDeviceErrors == 40 && counters.captureDroppedCalls == 40)
            // Channel 1 is routed and carries the frame; channel 0 is silent.
            #expect(UnsafeBufferPointer(start: rig.storage[0], count: 512).allSatisfy { $0 == 0 })
            let timing = try #require(rig.pump.timing())
            #expect(timing.render?.position == 39 * 512)
            #expect(timing.render?.deviceSampleTime == Double(39 * 512))
            #expect(timing.render?.hostSeconds == StreamAudioTiming.hostSeconds(1_000_039))
            #expect(timing.capture?.position == 39 * 512)
            #expect(timing.capture?.hostSeconds == StreamAudioTiming.hostSeconds(1_000_039))
            _ = try rig.pump.service()
            #expect(try rig.pump.receiverSnapshot()?.declaredGapSamples == 40 * 512)
            #expect(try rig.pump.transmitterSnapshot()?.samplesRendered == 40 * 512)
        }
    }
#endif
