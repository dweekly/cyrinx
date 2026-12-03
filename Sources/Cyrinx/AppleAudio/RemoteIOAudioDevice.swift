#if os(iOS)
    import AVFAudio
    internal import CCyrinxAudioBridge
    import Foundation
    import os

    /// The iPhone's built-in microphone and speaker through one RemoteIO unit, configured by
    /// `AudioSessionPolicy` (play-and-record, measurement mode, default to speaker). The unit's
    /// callbacks are the C functions in `CCyrinxAudioBridge`, so no Swift code runs on the audio
    /// threads. Session notifications become bridge notices through `AudioSessionWatch`; the link
    /// decides what to do with them on its worker.
    final class RemoteIOAudioDevice: StreamAudioDevice {
        private let preferences: AudioSessionPreferences
        private let stereo: Bool
        private let sampleRate: Double
        private let control = AVAudioSessionControl()
        private let watch = AudioSessionWatch()
        /// Bridge address notices go to from the first start until the caller relinquishes the
        /// device. It survives internal stops (an interruption, a restart), so the end of an
        /// interruption still reaches the link; relinquish and deinit clear it under the lock,
        /// after which no observer posts.
        private let noticeTarget = OSAllocatedUnfairLock<Int?>(initialState: nil)
        private var observers: [NSObjectProtocol] = []
        private var unit: AudioUnit?
        private var inputContext: OpaquePointer?
        private var outputContext: OpaquePointer?
        private var report: AudioSessionReport?
        private var active = false
        /// Devices in this process holding the shared session active. The session is
        /// deactivated only when the last one relinquishes, so a probe cannot deactivate a
        /// running link's session.
        private static let owners = OSAllocatedUnfairLock(initialState: 0)

        init(preferences: AudioSessionPreferences, capture: CaptureLayout, sampleRate: Double = 48_000) {
            self.preferences = preferences
            stereo = capture == .stereo
            self.sampleRate = sampleRate
            observers = Self.observers(watch: watch, target: noticeTarget, control: control)
        }

        deinit {
            stop()
            relinquish()
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
        }

        var isInterrupted: Bool { watch.snapshot().interrupted }
        var resumesAfterInterruption: Bool { watch.snapshot().resumes }

        func defaultInput() throws(StreamAudioError) -> AudioDeviceDescription? {
            let state = try configured()
            guard state.recordPermission == "granted" else {
                throw .permissionDenied("microphone (record permission \(state.recordPermission))")
            }
            return AudioSessionPolicy.inputDescription(state)
        }

        func defaultOutput() throws(StreamAudioError) -> AudioDeviceDescription? {
            AudioSessionPolicy.outputDescription(try configured())
        }

        func sessionReport() -> AudioSessionReport? { report }

        func latency() -> StreamAudioLatency? {
            guard active else { return report?.latency }
            let state = control.state()
            return StreamAudioLatency(
                inputSeconds: state.inputLatency, outputSeconds: state.outputLatency,
                ioBufferSeconds: state.ioBufferDuration,
                source: "AVAudioSession inputLatency, outputLatency, IOBufferDuration")
        }

        /// Configures and activates the session when it is not, or when an event invalidated it.
        private func configured() throws(StreamAudioError) -> SessionState {
            if !active || watch.snapshot().needsConfiguration {
                report = try AudioSessionPolicy.configure(
                    control, preferences: preferences, sampleRate: sampleRate, stereo: stereo)
                if !active { Self.owners.withLock { $0 += 1 } }
                active = true
                watch.configured()
            }
            return control.state()
        }

        func start(bridge: OpaquePointer, route: StreamAudioRoute, input: Bool, output: Bool)
            throws(StreamAudioError)
        {
            stop()
            let state = try configured()
            // The route may have changed since planning, while no route notice could reach the
            // link: start only on what was planned.
            try AudioSessionPolicy.verify(state)
            guard state.sampleRate == route.sampleRate else {
                throw .sampleRateMismatch(
                    direction: "session", device: state.sampleRate, required: route.sampleRate)
            }
            if input, !Self.same(AudioSessionPolicy.inputDescription(state), route.input) {
                throw .layoutUnavailable("the input changed since the route was planned")
            }
            if output, !Self.same(AudioSessionPolicy.outputDescription(state), route.output) {
                throw .layoutUnavailable("the output changed since the route was planned")
            }
            do throws(StreamAudioError) {
                try startUnit(bridge: bridge, state: state, input: input, output: output)
            } catch {
                stop()
                throw error
            }
            let address = Int(bitPattern: bridge)
            noticeTarget.withLock { $0 = address }
            watch.started(SessionRouteSignature(state))
        }

        private static func same(_ now: AudioDeviceDescription?, _ planned: AudioDeviceDescription?) -> Bool {
            guard let now, let planned else { return false }
            return now.uid == planned.uid && now.channelCount == planned.channelCount
                && now.sampleRate == planned.sampleRate
        }

        func stop() {
            watch.stopped()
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

        func relinquish() {
            stop()
            noticeTarget.withLock { $0 = nil }
            guard active else { return }
            active = false
            watch.invalidate()
            let last = Self.owners.withLock { owners -> Bool in
                owners = max(0, owners - 1)
                return owners == 0
            }
            if last { do { try control.setActive(false) } catch {} }
        }

        // MARK: - RemoteIO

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

    extension RemoteIOAudioDevice {
        /// Observers run on the posting thread. They touch only the watch and the notice target,
        /// both behind locks, and post with one atomic OR.
        fileprivate static func observers(
            watch: AudioSessionWatch, target: OSAllocatedUnfairLock<Int?>, control: AVAudioSessionControl
        ) -> [NSObjectProtocol] {
            let center = NotificationCenter.default
            let deliver: @Sendable (SessionEvent) -> Void = { event in
                let bits = watch.handle(event)
                guard bits != 0 else { return }
                target.withLock { address in
                    if let address, let bridge = OpaquePointer(bitPattern: address) {
                        cyrinx_audio_bridge_post_notice(bridge, bits)
                    }
                }
            }
            let interruption = center.addObserver(
                forName: AVAudioSession.interruptionNotification, object: nil, queue: nil
            ) { note in
                if let event = interruptionEvent(note.userInfo) { deliver(event) }
            }
            let route = center.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil
            ) { note in
                let raw = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue ?? 0
                deliver(
                    .routeChanged(reason: reasonName(raw), current: SessionRouteSignature(control.state())))
            }
            let lost = center.addObserver(
                forName: AVAudioSession.mediaServicesWereLostNotification, object: nil, queue: nil
            ) { _ in deliver(.mediaServicesLost) }
            let reset = center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil
            ) { _ in deliver(.mediaServicesReset) }
            return [interruption, route, lost, reset]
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
    final class AVAudioSessionControl: AudioSessionControl, Sendable {
        private var session: AVAudioSession { AVAudioSession.sharedInstance() }

        func state() -> SessionState {
            let session = self.session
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
                inputs: session.currentRoute.inputs.map(Self.port),
                outputs: session.currentRoute.outputs.map(Self.port),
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
            if options.contains(.allowBluetoothHFP) { names.append("allowBluetoothHFP") }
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
