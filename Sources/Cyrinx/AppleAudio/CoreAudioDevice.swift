#if os(macOS)
    import AudioToolbox
    internal import CCyrinxAudioBridge
    import CoreAudio

    /// The system default input and output devices through two AUHAL units (input-only and
    /// output-only). The units' callbacks are the C functions in `CCyrinxAudioBridge`, so no
    /// Swift code runs on the audio threads. Discovery reads device properties only; it never
    /// starts IO and never changes a device setting or the system defaults.
    final class CoreAudioDevice: StreamAudioDevice {
        private var inputUnit: AudioUnit?
        private var outputUnit: AudioUnit?
        private var inputContext: OpaquePointer?
        private var outputContext: OpaquePointer?
        private var listeners: [(AudioObjectID, AudioObjectPropertyAddress)] = []
        private var listenerBridge: OpaquePointer?
        private var inputDevice: AudioObjectID?
        private var outputDevice: AudioObjectID?

        deinit { stop() }

        func defaultInput() throws(StreamAudioError) -> AudioDeviceDescription? {
            guard let id = try Self.defaultDevice(input: true) else { return nil }
            return try Self.describe(id, input: true)
        }

        func defaultOutput() throws(StreamAudioError) -> AudioDeviceDescription? {
            guard let id = try Self.defaultDevice(input: false) else { return nil }
            return try Self.describe(id, input: false)
        }

        func start(bridge: OpaquePointer, route: StreamAudioRoute, input: Bool, output: Bool)
            throws(StreamAudioError)
        {
            stop()
            do throws(StreamAudioError) {
                listenerBridge = bridge
                if input, let description = route.input {
                    let id = try openDefault(description, input: true)
                    try startInput(bridge: bridge, device: id, description: description)
                    inputDevice = id
                }
                if output, let description = route.output {
                    let id = try openDefault(description, input: false)
                    try startOutput(
                        bridge: bridge, device: id, channels: description.channelCount,
                        clientRate: route.sampleRate)
                    outputDevice = id
                }
            } catch {
                stop()
                throw error
            }
        }

        func stop() {
            for unit in [inputUnit, outputUnit].compactMap({ $0 }) {
                AudioOutputUnitStop(unit)  // synchronous: no callback runs after it returns
                AudioUnitUninitialize(unit)
                AudioComponentInstanceDispose(unit)
            }
            inputUnit = nil
            outputUnit = nil
            inputDevice = nil
            outputDevice = nil
            if let inputContext { cyrinx_audio_bridge_unit_destroy(inputContext) }
            if let outputContext { cyrinx_audio_bridge_unit_destroy(outputContext) }
            inputContext = nil
            outputContext = nil
            if let listenerBridge {
                for (object, address) in listeners {
                    var address = address
                    AudioObjectRemovePropertyListener(
                        object, &address, cyrinx_audio_bridge_property_listener,
                        UnsafeMutableRawPointer(listenerBridge))
                }
            }
            listeners = []
            listenerBridge = nil
        }

        /// Reported latencies of the running devices: (device latency + latency of the first
        /// stream) / nominal rate per direction, and the IO buffer frame size. The safety offset is
        /// left out: it is a scheduling distance from the hardware position, and the callback
        /// timestamps (input and output time, not the time the callback ran) already exclude it.
        /// Read from Core Audio properties, not measured.
        func latency() -> StreamAudioLatency? {
            guard inputDevice != nil || outputDevice != nil else { return nil }
            func seconds(_ id: AudioObjectID?, _ scope: AudioObjectPropertyScope) -> Double? {
                guard let id,
                    let rate: Float64 = try? Self.property(id, kAudioDevicePropertyNominalSampleRate),
                    rate > 0
                else { return nil }
                let device: UInt32 = (try? Self.property(id, kAudioDevicePropertyLatency, scope: scope)) ?? 0
                var stream: UInt32 = 0
                if let first: AudioStreamID = try? Self.property(
                    id, kAudioDevicePropertyStreams, scope: scope)
                {
                    stream = (try? Self.property(first, kAudioStreamPropertyLatency)) ?? 0
                }
                return (Double(device) + Double(stream)) / rate
            }
            var buffer: Double?
            if let id = outputDevice ?? inputDevice,
                let frames: UInt32 = try? Self.property(id, kAudioDevicePropertyBufferFrameSize),
                let rate: Float64 = try? Self.property(id, kAudioDevicePropertyNominalSampleRate), rate > 0
            {
                buffer = Double(frames) / rate
            }
            return StreamAudioLatency(
                inputSeconds: seconds(inputDevice, kAudioObjectPropertyScopeInput),
                outputSeconds: seconds(outputDevice, kAudioObjectPropertyScopeOutput),
                ioBufferSeconds: buffer,
                source: "Core Audio device latency + stream latency, buffer frame size")
        }

        // MARK: - Units

        private static func makeHALUnit() throws(StreamAudioError) -> AudioUnit {
            var description = AudioComponentDescription(
                componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
            guard let component = AudioComponentFindNext(nil, &description) else {
                throw .coreAudio(call: "AudioComponentFindNext(HALOutput)", status: -1)
            }
            var unit: AudioUnit?
            try check(AudioComponentInstanceNew(component, &unit), "AudioComponentInstanceNew")
            guard let unit else { throw .coreAudio(call: "AudioComponentInstanceNew", status: -1) }
            return unit
        }

        private static func floatFormat(rate: Double, channels: Int) -> AudioStreamBasicDescription {
            AudioStreamBasicDescription(
                mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
                    | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                mChannelsPerFrame: UInt32(channels),
                mBitsPerChannel: 32, mReserved: 0)
        }

        private func startInput(
            bridge: OpaquePointer, device: AudioObjectID, description: AudioDeviceDescription
        )
            throws(StreamAudioError)
        {
            let unit = try Self.makeHALUnit()
            inputUnit = unit
            try Self.set(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(1))
            try Self.set(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(0))
            try Self.set(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device)
            // The client side of the input element runs at the device rate (planning refused any
            // other), so AUHAL converts only the sample format, never the rate.
            try Self.set(
                unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                Self.floatFormat(rate: description.sampleRate, channels: description.channelCount))
            try Self.set(
                unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, UInt32(8_192))
            let maxFrames: UInt32 = try Self.get(
                unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0)
            guard
                let context = cyrinx_audio_bridge_unit_create(
                    bridge, unit, UInt32(description.channelCount), maxFrames)
            else { throw .bridgeUnavailable }
            inputContext = context
            let callback = AURenderCallbackStruct(
                inputProc: cyrinx_audio_bridge_input_proc, inputProcRefCon: UnsafeMutableRawPointer(context))
            try Self.set(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, callback)
            try Self.check(AudioUnitInitialize(unit), "AudioUnitInitialize(input)")
            try Self.check(AudioOutputUnitStart(unit), "AudioOutputUnitStart(input)")
        }

        private func startOutput(
            bridge: OpaquePointer, device: AudioObjectID, channels: Int, clientRate: Double
        )
            throws(StreamAudioError)
        {
            let unit = try Self.makeHALUnit()
            outputUnit = unit
            try Self.set(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device)
            // One client channel per device channel, so routing addresses device channels
            // directly. A client rate unlike the device's makes AUHAL resample; planning allows
            // that only when asked, and reports it.
            try Self.set(
                unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                Self.floatFormat(rate: clientRate, channels: channels))
            guard let context = cyrinx_audio_bridge_unit_create(bridge, unit, 0, 0) else {
                throw .bridgeUnavailable
            }
            outputContext = context
            let callback = AURenderCallbackStruct(
                inputProc: cyrinx_audio_bridge_output_proc, inputProcRefCon: UnsafeMutableRawPointer(context))
            try Self.set(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, callback)
            try Self.check(AudioUnitInitialize(unit), "AudioUnitInitialize(output)")
            try Self.check(AudioOutputUnitStart(unit), "AudioOutputUnitStart(output)")
        }

        // MARK: - Listeners

        private func addListener(
            _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
            scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
        ) {
            guard let listenerBridge else { return }
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectHasProperty(object, &address) else { return }
            let status = AudioObjectAddPropertyListener(
                object, &address, cyrinx_audio_bridge_property_listener,
                UnsafeMutableRawPointer(listenerBridge))
            if status == noErr { listeners.append((object, address)) }
        }

        /// Follows the default device of one direction and returns the planned one. When something
        /// changed since the route was planned, before anything here listened, a route notice makes the
        /// link plan again; until then the planned device runs, not another one with its layout.
        private func openDefault(_ planned: AudioDeviceDescription, input: Bool) throws(StreamAudioError)
            -> AudioObjectID
        {
            let selector =
                input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
            addListener(AudioObjectID(kAudioObjectSystemObject), selector)
            guard let id = Self.device(uid: planned.uid) else {
                throw .noDevice("\(input ? "input" : "output") \(planned.name)")
            }
            try watchDevice(
                id, scope: input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput)
            let current = try Self.defaultDevice(input: input)
            let description = try Self.describe(id, input: input)
            if current != id || description != planned, let listenerBridge {
                cyrinx_audio_bridge_post_notice(listenerBridge, CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE)
            }
            return id
        }

        private func watchDevice(_ id: AudioObjectID, scope: AudioObjectPropertyScope)
            throws(StreamAudioError)
        {
            addListener(id, kAudioDevicePropertyNominalSampleRate)
            addListener(id, kAudioDeviceProcessorOverload)
            addListener(id, kAudioDevicePropertyDeviceIsAlive)
            addListener(id, kAudioDevicePropertyStreamConfiguration, scope: scope)
            addListener(id, kAudioDevicePropertyDataSource, scope: scope)
            addListener(id, kAudioDevicePropertyPreferredChannelsForStereo, scope: scope)
        }
    }

    extension CoreAudioDevice {
        // MARK: - Discovery

        static func defaultDevice(input: Bool) throws(StreamAudioError) -> AudioObjectID? {
            let selector =
                input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice
            let id: AudioObjectID = try property(AudioObjectID(kAudioObjectSystemObject), selector)
            return id == kAudioObjectUnknown ? nil : id
        }

        /// The device with this identity, or nil when it is gone.
        static func device(uid: String) -> AudioObjectID? {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var wanted = uid as CFString
            var id = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            let status = withUnsafePointer(to: &wanted) { wanted in
                AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size),
                    wanted, &size, &id)
            }
            return status == noErr && id != kAudioObjectUnknown ? id : nil
        }

        static func describe(_ id: AudioObjectID, input: Bool) throws(StreamAudioError)
            -> AudioDeviceDescription
        {
            let scope = input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
            let rate: Float64 = try property(id, kAudioDevicePropertyNominalSampleRate)
            let transport: UInt32 = (try? property(id, kAudioDevicePropertyTransportType)) ?? 0
            var stereo: [Int] = []
            if let pair: (UInt32, UInt32) = try? property(
                id, kAudioDevicePropertyPreferredChannelsForStereo, scope: scope),
                pair.0 > 0, pair.1 > 0
            {
                stereo = [Int(pair.0) - 1, Int(pair.1) - 1]  // Core Audio numbers channels from 1
            }
            return AudioDeviceDescription(
                name: string(id, kAudioObjectPropertyName) ?? "?",
                uid: string(id, kAudioDevicePropertyDeviceUID) ?? "?",
                sampleRate: rate, channelCount: try channelCount(id, scope: scope), stereoChannels: stereo,
                transport: transportName(transport))
        }

        private static func channelCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope)
            throws(StreamAudioError)
            -> Int
        {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope,
                mElement: kAudioObjectPropertyElementMain)
            var size: UInt32 = 0
            try check(AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size), "StreamConfiguration size")
            guard size > 0 else { return 0 }
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
            defer { raw.deallocate() }
            try check(AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw), "StreamConfiguration")
            let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
            return list.reduce(0) { $0 + Int($1.mNumberChannels) }
        }

        private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var value: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else {
                return nil
            }
            return value.takeRetainedValue() as String
        }

        // swiftlint:disable:next cyclomatic_complexity
        private static func transportName(_ code: UInt32) -> String {
            switch code {
            case kAudioDeviceTransportTypeBuiltIn: return "built-in"
            case kAudioDeviceTransportTypeUSB: return "usb"
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "bluetooth"
            case kAudioDeviceTransportTypeAggregate: return "aggregate"
            case kAudioDeviceTransportTypeVirtual: return "virtual"
            case kAudioDeviceTransportTypeHDMI: return "hdmi"
            case kAudioDeviceTransportTypeDisplayPort: return "displayport"
            case kAudioDeviceTransportTypeAirPlay: return "airplay"
            case kAudioDeviceTransportTypeThunderbolt: return "thunderbolt"
            case 0: return "unknown"
            default: return String(format: "0x%08x", code)
            }
        }

        // MARK: - Property helpers

        private static func property<T>(
            _ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
            scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
        ) throws(StreamAudioError) -> T {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var size = UInt32(MemoryLayout<T>.size)
            let raw = UnsafeMutableRawPointer.allocate(
                byteCount: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment)
            defer { raw.deallocate() }
            try check(
                AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw),
                "AudioObjectGetPropertyData(\(selector))")
            return raw.load(as: T.self)
        }

        private static func set<T>(
            _ unit: AudioUnit, _ property: AudioUnitPropertyID, _ scope: AudioUnitScope,
            _ element: AudioUnitElement,
            _ value: T
        ) throws(StreamAudioError) {
            let status = withUnsafeBytes(of: value) { bytes in
                AudioUnitSetProperty(unit, property, scope, element, bytes.baseAddress, UInt32(bytes.count))
            }
            try check(status, "AudioUnitSetProperty(\(property))")
        }

        private static func get<T>(
            _ unit: AudioUnit, _ property: AudioUnitPropertyID, _ scope: AudioUnitScope,
            _ element: AudioUnitElement
        ) throws(StreamAudioError) -> T {
            var size = UInt32(MemoryLayout<T>.size)
            let raw = UnsafeMutableRawPointer.allocate(
                byteCount: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment)
            defer { raw.deallocate() }
            try check(
                AudioUnitGetProperty(unit, property, scope, element, raw, &size),
                "AudioUnitGetProperty(\(property))")
            return raw.load(as: T.self)
        }

        private static func check(_ status: OSStatus, _ call: String) throws(StreamAudioError) {
            if status != noErr { throw .coreAudio(call: call, status: status) }
        }
    }
#endif
