#if os(iOS)
    import AVFAudio
    internal import CCyrinxAudioBridge
    import Foundation
    import os

    extension SessionAudioDevice {
        /// The iPhone's built-in microphone and speaker through one RemoteIO unit, on the
        /// process's shared `AVAudioSession`.
        static func remoteIO(
            preferences: AudioSessionPreferences, capture: CaptureLayout, sampleRate: Double = 48_000
        ) -> SessionAudioDevice {
            SessionAudioDevice(
                owner: AVAudioSessionOwner.shared, unit: RemoteIOUnit(), preferences: preferences,
                capture: capture, sampleRate: sampleRate)
        }
    }

    /// One RemoteIO unit. Its callbacks are the C functions in `CCyrinxAudioBridge`, so no Swift
    /// code runs on the audio threads.
    final class RemoteIOUnit: SessionAudioUnit {
        private var unit: AudioUnit?
        private var inputContext: OpaquePointer?
        private var outputContext: OpaquePointer?

        deinit { stop() }

        func start(bridge: OpaquePointer, state: SessionState, input: Bool, output: Bool)
            throws(StreamAudioError)
        {
            stop()
            do throws(StreamAudioError) {
                try startUnit(bridge: bridge, state: state, input: input, output: output)
            } catch {
                stop()
                throw error
            }
        }

        func stop() {
            if let unit {
                AudioOutputUnitStop(unit)  // synchronous: no callback runs after it returns
                AudioUnitUninitialize(unit)
                AudioComponentInstanceDispose(unit)
            }
            unit = nil
            if let inputContext { cyrinx_audio_bridge_unit_destroy(inputContext) }
            if let outputContext { cyrinx_audio_bridge_unit_destroy(outputContext) }
            inputContext = nil
            outputContext = nil
        }

        private static let outputBus: AudioUnitElement = 0
        private static let inputBus: AudioUnitElement = 1

        private func startUnit(bridge: OpaquePointer, state: SessionState, input: Bool, output: Bool)
            throws(StreamAudioError)
        {
            let unit = try Self.makeUnit()
            self.unit = unit
            try Self.configure(unit, state: state, input: input, output: output)
            let maxFrames: UInt32 = try Self.get(
                unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0)
            if input {
                guard
                    let context = cyrinx_audio_bridge_unit_create(
                        bridge, unit, UInt32(state.inputChannels), maxFrames)
                else { throw .bridgeUnavailable }
                inputContext = context
                let callback = AURenderCallbackStruct(
                    inputProc: cyrinx_audio_bridge_input_proc,
                    inputProcRefCon: UnsafeMutableRawPointer(context))
                try Self.set(
                    unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, Self.inputBus,
                    callback)
            }
            if output {
                guard let context = cyrinx_audio_bridge_unit_create(bridge, unit, 0, 0) else {
                    throw .bridgeUnavailable
                }
                outputContext = context
                let callback = AURenderCallbackStruct(
                    inputProc: cyrinx_audio_bridge_output_proc,
                    inputProcRefCon: UnsafeMutableRawPointer(context))
                try Self.set(
                    unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, Self.outputBus,
                    callback)
            }
            try Self.check(AudioUnitInitialize(unit), "AudioUnitInitialize(RemoteIO)")
            try Self.check(AudioOutputUnitStart(unit), "AudioOutputUnitStart(RemoteIO)")
        }

        private static func makeUnit() throws(StreamAudioError) -> AudioUnit {
            var description = AudioComponentDescription(
                componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_RemoteIO,
                componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
            guard let component = AudioComponentFindNext(nil, &description) else {
                throw .coreAudio(call: "AudioComponentFindNext(RemoteIO)", status: -1)
            }
            var created: AudioUnit?
            try check(AudioComponentInstanceNew(component, &created), "AudioComponentInstanceNew")
            guard let unit = created else { throw .coreAudio(call: "AudioComponentInstanceNew", status: -1) }
            return unit
        }

        /// Enables the directions in use and sets client formats at the granted rate (planning
        /// refused any other), one non-interleaved Float32 buffer per hardware channel, so
        /// RemoteIO converts only the sample format.
        private static func configure(_ unit: AudioUnit, state: SessionState, input: Bool, output: Bool)
            throws(StreamAudioError)
        {
            try set(
                unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, inputBus,
                UInt32(input ? 1 : 0))
            try set(
                unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, outputBus,
                UInt32(output ? 1 : 0))
            if input {
                try set(
                    unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, inputBus,
                    floatFormat(rate: state.sampleRate, channels: state.inputChannels))
            }
            if output {
                try set(
                    unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, outputBus,
                    floatFormat(rate: state.sampleRate, channels: state.outputChannels))
            }
            try set(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, UInt32(4_096))
        }

        private static func floatFormat(rate: Double, channels: Int) -> AudioStreamBasicDescription {
            AudioStreamBasicDescription(
                mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
                    | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        }

        private static func set<T>(
            _ unit: AudioUnit, _ property: AudioUnitPropertyID, _ scope: AudioUnitScope,
            _ element: AudioUnitElement, _ value: T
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

    // MARK: - Notifications

    /// The process's shared audio session: its notifications reach every device.
    enum AVAudioSessionOwner {
        static let shared: AudioSessionOwner = {
            let owner = AudioSessionOwner(control: AVAudioSessionControl())
            observe { owner.deliver($0) }
            return owner
        }()

        /// Observes for the life of the process. The observers run on the posting thread.
        private static func observe(_ deliver: @escaping @Sendable (SessionEvent) -> Void) {
            let center = NotificationCenter.default
            let control = AVAudioSessionControl()
            _ = center.addObserver(
                forName: AVAudioSession.interruptionNotification, object: nil, queue: nil
            ) { note in
                if let event = interruptionEvent(note.userInfo) { deliver(event) }
            }
            _ = center.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil
            ) { note in
                let raw = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue ?? 0
                deliver(
                    .routeChanged(reason: reasonName(raw), current: SessionRouteSignature(control.state())))
            }
            _ = center.addObserver(
                forName: AVAudioSession.mediaServicesWereLostNotification, object: nil, queue: nil
            ) { _ in deliver(.mediaServicesLost) }
            _ = center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil
            ) { _ in deliver(.mediaServicesReset) }
        }

        fileprivate static func interruptionEvent(_ info: [AnyHashable: Any]?) -> SessionEvent? {
            guard let raw = (info?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue,
                let type = AVAudioSession.InterruptionType(rawValue: raw)
            else { return nil }
            switch type {
            case .began: return .interruptionBegan
            case .ended:
                let options = (info?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
                return .interruptionEnded(
                    shouldResume: AVAudioSession.InterruptionOptions(rawValue: options).contains(
                        .shouldResume))
            @unknown default: return nil
            }
        }

        fileprivate static func reasonName(_ raw: UInt) -> String {
            switch AVAudioSession.RouteChangeReason(rawValue: raw) {
            case .newDeviceAvailable: return "newDeviceAvailable"
            case .oldDeviceUnavailable: return "oldDeviceUnavailable"
            case .categoryChange: return "categoryChange"
            case .override: return "override"
            case .wakeFromSleep: return "wakeFromSleep"
            case .noSuitableRouteForCategory: return "noSuitableRouteForCategory"
            case .routeConfigurationChange: return "routeConfigurationChange"
            default: return "unknown(\(raw))"
            }
        }
    }

    /// `AudioSessionControl` on the shared `AVAudioSession`.
    final class AVAudioSessionControl: AudioSessionControl {
        private var session: AVAudioSession { AVAudioSession.sharedInstance() }

        func state() -> SessionState {
            let session = self.session
            let route = session.currentRoute  // read once, so inputs and outputs belong together
            var echo: Bool?
            if #available(iOS 18.2, *) { echo = session.isEchoCancelledInputEnabled }
            return SessionState(
                isPlayAndRecord: session.category == .playAndRecord,
                isMeasurementMode: session.mode == .measurement,
                categoryName: session.category.rawValue, modeName: session.mode.rawValue,
                options: Self.names(session.categoryOptions), sampleRate: session.sampleRate,
                preferredSampleRate: session.preferredSampleRate, ioBufferDuration: session.ioBufferDuration,
                preferredIOBufferDuration: session.preferredIOBufferDuration,
                inputLatency: session.inputLatency,
                outputLatency: session.outputLatency, inputChannels: session.inputNumberOfChannels,
                outputChannels: session.outputNumberOfChannels,
                maximumInputChannels: session.maximumInputNumberOfChannels,
                maximumOutputChannels: session.maximumOutputNumberOfChannels,
                inputs: route.inputs.map(Self.port),
                outputs: route.outputs.map(Self.port),
                availableInputs: (session.availableInputs ?? []).map(Self.port),
                outputVolume: Double(session.outputVolume), otherAudioPlaying: session.isOtherAudioPlaying,
                recordPermission: Self.permission(), echoCancelledInput: echo)
        }

        func setPlayAndRecordMeasurement() throws {
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
        }
        func setAllowHapticsAndSystemSoundsDuringRecording(_ value: Bool) throws {
            try session.setAllowHapticsAndSystemSoundsDuringRecording(value)
        }
        func setPrefersNoInterruptionsFromSystemAlerts(_ value: Bool) throws {
            try session.setPrefersNoInterruptionsFromSystemAlerts(value)
        }
        func setPreferredSampleRate(_ rate: Double) throws { try session.setPreferredSampleRate(rate) }
        func setPreferredIOBufferDuration(_ seconds: Double) throws {
            try session.setPreferredIOBufferDuration(seconds)
        }
        func setPreferredInputNumberOfChannels(_ count: Int) throws {
            try session.setPreferredInputNumberOfChannels(count)
        }
        func setActive(_ active: Bool) throws {
            if active {
                try session.setActive(true)
            } else {
                try session.setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
        func setPreferredInput(uid: String) throws {
            guard let port = session.availableInputs?.first(where: { $0.uid == uid }) else {
                throw SessionLookupError(what: "input \(uid)")
            }
            try session.setPreferredInput(port)
        }
        func setPreferredDataSource(portUID: String, dataSourceID: Int) throws {
            let (port, source) = try lookup(portUID: portUID, dataSourceID: dataSourceID)
            try port.setPreferredDataSource(source)
        }
        func setPreferredPolarPattern(portUID: String, dataSourceID: Int, pattern: MicrophonePolarPattern)
            throws
        {
            let (_, source) = try lookup(portUID: portUID, dataSourceID: dataSourceID)
            guard let value = Self.pattern(pattern) else {
                throw SessionLookupError(what: "pattern \(pattern)")
            }
            try source.setPreferredPolarPattern(value)
        }
        func setPreferredInputOrientationPortrait() throws {
            try session.setPreferredInputOrientation(.portrait)
        }
        func overrideOutputToSpeaker() throws { try session.overrideOutputAudioPort(.speaker) }

        private func lookup(portUID: String, dataSourceID: Int) throws
            -> (AVAudioSessionPortDescription, AVAudioSessionDataSourceDescription)
        {
            guard let port = session.availableInputs?.first(where: { $0.uid == portUID }),
                let source = port.dataSources?.first(where: { $0.dataSourceID.intValue == dataSourceID })
            else { throw SessionLookupError(what: "data source \(dataSourceID) of \(portUID)") }
            return (port, source)
        }

        private static func port(_ port: AVAudioSessionPortDescription) -> SessionPort {
            let kind: SessionPortKind
            switch port.portType {
            case .builtInMic: kind = .builtInMic
            case .builtInSpeaker: kind = .builtInSpeaker
            case .builtInReceiver: kind = .builtInReceiver
            default: kind = .other(port.portType.rawValue)
            }
            return SessionPort(
                kind: kind, name: port.portName, uid: port.uid,
                channels: (port.channels ?? []).map(\.channelName),
                dataSources: (port.dataSources ?? []).map(dataSource),
                selectedDataSourceID: port.selectedDataSource?.dataSourceID.intValue)
        }

        private static func dataSource(_ source: AVAudioSessionDataSourceDescription) -> SessionDataSource {
            SessionDataSource(
                id: source.dataSourceID.intValue, name: source.dataSourceName,
                orientation: source.orientation.map(orientation), location: source.location?.rawValue,
                supportedPolarPatterns: (source.supportedPolarPatterns ?? []).compactMap(pattern),
                selectedPolarPattern: source.selectedPolarPattern.flatMap(pattern))
        }

        private static func orientation(_ value: AVAudioSession.Orientation) -> SessionOrientation {
            switch value {
            case .top: return .top
            case .bottom: return .bottom
            case .front: return .front
            case .back: return .back
            case .left: return .left
            case .right: return .right
            default: return .other
            }
        }

        private static func pattern(_ value: AVAudioSession.PolarPattern) -> MicrophonePolarPattern? {
            switch value {
            case .omnidirectional: return .omnidirectional
            case .cardioid: return .cardioid
            case .subcardioid: return .subcardioid
            case .stereo: return .stereo
            default: return nil
            }
        }

        private static func pattern(_ value: MicrophonePolarPattern) -> AVAudioSession.PolarPattern? {
            switch value {
            case .omnidirectional: return .omnidirectional
            case .cardioid: return .cardioid
            case .subcardioid: return .subcardioid
            case .stereo: return .stereo
            case .systemDefault: return nil
            }
        }

        private static func names(_ options: AVAudioSession.CategoryOptions) -> [String] {
            var names: [String] = []
            if options.contains(.mixWithOthers) { names.append("mixWithOthers") }
            if options.contains(.duckOthers) { names.append("duckOthers") }
            // The same option: Xcode 26 (Swift 6.2) gave it a new name.
            #if compiler(>=6.2)
                let handsFree = AVAudioSession.CategoryOptions.allowBluetoothHFP
            #else
                let handsFree = AVAudioSession.CategoryOptions.allowBluetooth
            #endif
            if options.contains(handsFree) { names.append("allowBluetoothHFP") }
            if options.contains(.defaultToSpeaker) { names.append("defaultToSpeaker") }
            if options.contains(.interruptSpokenAudioAndMixWithOthers) {
                names.append("interruptSpokenAudioAndMixWithOthers")
            }
            if options.contains(.allowBluetoothA2DP) { names.append("allowBluetoothA2DP") }
            if options.contains(.allowAirPlay) { names.append("allowAirPlay") }
            if options.contains(.overrideMutedMicrophoneInterruption) {
                names.append("overrideMutedMicrophoneInterruption")
            }
            return names
        }

        private static func permission() -> String {
            switch AVAudioApplication.shared.recordPermission {
            case .granted: return "granted"
            case .denied: return "denied"
            case .undetermined: return "undetermined"
            @unknown default: return "unknown"
            }
        }
    }

    struct SessionLookupError: Error, CustomStringConvertible {
        let what: String
        var description: String { "not found: \(what)" }
    }
#endif
