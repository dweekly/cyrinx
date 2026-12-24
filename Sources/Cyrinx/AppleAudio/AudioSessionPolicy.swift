// The iOS audio-session policy of the Apple audio adapter, written against a small protocol so
// that it compiles and is tested on every platform with a fake session. The AVAudioSession
// binding is in RemoteIOAudioDevice.swift (iOS only). See docs/APPLE_AUDIO.md, "iOS".

#if canImport(os)
    import os
#endif

/// Which built-in microphone feeds capture on iOS, by the orientation of its AVAudioSession data
/// source. Ignored on macOS.
public enum MicrophoneDataSource: String, Sendable, CaseIterable {
    /// The data source facing the bottom edge (on iPhone the primary voice microphone).
    case bottom
    case front
    case back
    /// Keep whatever the system selected.
    case systemDefault
}

/// The polar pattern asked of the selected built-in microphone data source on iOS. Ignored on
/// macOS. `.stereo` gives two input channels and is what `CaptureLayout.stereo` asks for.
public enum MicrophonePolarPattern: String, Sendable, CaseIterable {
    case omnidirectional
    case cardioid
    case subcardioid
    case stereo
    /// Keep whatever the data source has selected.
    case systemDefault
}

/// What the iOS adapter asks of `AVAudioSession`. The category and mode are fixed (see
/// docs/APPLE_AUDIO.md): play-and-record in measurement mode, default to the speaker,
/// non-mixable. These are the choices left to the caller.
public struct AudioSessionPreferences: Sendable, Equatable {
    public var microphone: MicrophoneDataSource
    /// Applied unless the layout is `.stereo`, which needs `.stereo`.
    public var polarPattern: MicrophonePolarPattern
    /// Requested IO buffer duration in seconds. The system grants a duration it supports, which
    /// is reported; a small request asks for the smallest it allows.
    public var ioBufferDuration: Double
    /// Ask not to be interrupted by ringtones and alerts (the system decides; see the
    /// `setPrefersNoInterruptionsFromSystemAlerts` documentation).
    public var prefersNoInterruptionsFromSystemAlerts: Bool

    public init(
        microphone: MicrophoneDataSource = .bottom, polarPattern: MicrophonePolarPattern = .omnidirectional,
        ioBufferDuration: Double = 0.001, prefersNoInterruptionsFromSystemAlerts: Bool = true
    ) {
        self.microphone = microphone
        self.polarPattern = polarPattern
        self.ioBufferDuration = ioBufferDuration
        self.prefersNoInterruptionsFromSystemAlerts = prefersNoInterruptionsFromSystemAlerts
    }
}

/// What the iOS audio session granted, read back after configuration. Every value is what the
/// system reported, not what was asked for; `steps` lists each call and its outcome in order.
public struct AudioSessionReport: Sendable, Equatable {
    public struct DataSource: Sendable, Equatable {
        public let id: Int
        public let name: String
        public let orientation: String?
        public let location: String?
        public let supportedPolarPatterns: [String]
        public let selectedPolarPattern: String?
    }

    public struct Port: Sendable, Equatable {
        /// Port type, for example "builtInMic", "builtInSpeaker", "builtInReceiver", or the
        /// system's raw type for anything else.
        public let kind: String
        public let name: String
        public let uid: String
        /// Channel names as the system reports them, in channel order.
        public let channels: [String]
        public let dataSources: [DataSource]
        public let selectedDataSourceID: Int?

        public var selectedDataSource: DataSource? {
            dataSources.first { $0.id == selectedDataSourceID }
        }
    }

    public let category: String
    public let mode: String
    public let options: [String]
    public let preferredSampleRate: Double
    public let sampleRate: Double
    public let preferredIOBufferDuration: Double
    public let ioBufferDuration: Double
    public let inputLatency: Double
    public let outputLatency: Double
    public let inputChannels: Int
    public let outputChannels: Int
    public let maximumInputChannels: Int
    public let maximumOutputChannels: Int
    public let inputs: [Port]
    public let outputs: [Port]
    /// System output volume, 0 to 1, as reported. The adapter never changes it.
    public let outputVolume: Double
    public let otherAudioPlaying: Bool
    /// "granted", "denied" or "undetermined".
    public let recordPermission: String
    /// Whether echo-cancelled input is on (iOS 18.2 and later), nil where the system cannot say.
    public let echoCancelledInput: Bool?
    public let steps: [String]

    /// One line for logs.
    public var summary: String {
        let input = inputs.first.map { port in
            "\(port.kind) \"\(port.name)\" source=\(port.selectedDataSource?.name ?? "none")"
                + " pattern=\(port.selectedDataSource?.selectedPolarPattern ?? "none")"
        }
        let output = outputs.map { "\($0.kind) \"\($0.name)\" channels=\($0.channels)" }.joined(
            separator: ",")
        return "category=\(category) mode=\(mode) options=\(options) rate=\(Int(sampleRate))"
            + " (preferred \(Int(preferredSampleRate))) ioBuffer=\(ioBufferDuration)"
            + " (preferred \(preferredIOBufferDuration)) inputLatency=\(inputLatency)"
            + " outputLatency=\(outputLatency) inputChannels=\(inputChannels)"
            + " outputChannels=\(outputChannels)"
            + " input=[\(input ?? "none")] output=[\(output)] volume=\(outputVolume)"
            + " echoCancelledInput=\(echoCancelledInput.map(String.init) ?? "unknown")"
            + " recordPermission=\(recordPermission)"
    }

    /// The latencies in the form the timing report uses.
    public var latency: StreamAudioLatency {
        StreamAudioLatency(
            inputSeconds: inputLatency, outputSeconds: outputLatency, ioBufferSeconds: ioBufferDuration,
            source: "AVAudioSession inputLatency, outputLatency, IOBufferDuration")
    }
}

// MARK: - The session seen through a protocol

/// Port types the policy distinguishes.
enum SessionPortKind: Equatable, Sendable {
    case builtInMic
    case builtInSpeaker
    case builtInReceiver
    case other(String)

    var name: String {
        switch self {
        case .builtInMic: return "builtInMic"
        case .builtInSpeaker: return "builtInSpeaker"
        case .builtInReceiver: return "builtInReceiver"
        case .other(let raw): return raw
        }
    }
}

/// Data source orientations the policy selects by.
enum SessionOrientation: String, Equatable, Sendable {
    case top, bottom, front, back, left, right, other
}

struct SessionDataSource: Equatable, Sendable {
    var id: Int
    var name: String
    var orientation: SessionOrientation?
    var location: String?
    var supportedPolarPatterns: [MicrophonePolarPattern]
    var selectedPolarPattern: MicrophonePolarPattern?
}

struct SessionPort: Equatable, Sendable {
    var kind: SessionPortKind
    var name: String
    var uid: String
    var channels: [String]
    var dataSources: [SessionDataSource]
    var selectedDataSourceID: Int?

    var selectedDataSource: SessionDataSource? { dataSources.first { $0.id == selectedDataSourceID } }
}

/// Everything the policy reads from the session, in one value.
struct SessionState: Equatable, Sendable {
    var isPlayAndRecord: Bool
    var isMeasurementMode: Bool
    var categoryName: String
    var modeName: String
    var options: [String]
    var sampleRate: Double
    var preferredSampleRate: Double
    var ioBufferDuration: Double
    var preferredIOBufferDuration: Double
    var inputLatency: Double
    var outputLatency: Double
    var inputChannels: Int
    var outputChannels: Int
    var maximumInputChannels: Int
    var maximumOutputChannels: Int
    var inputs: [SessionPort]
    var outputs: [SessionPort]
    var availableInputs: [SessionPort]
    var outputVolume: Double
    var otherAudioPlaying: Bool
    var recordPermission: String
    var echoCancelledInput: Bool?
}

/// The calls the policy makes. `AVAudioSession` on iOS; a fake in tests. Each throwing call
/// throws the system's error unchanged.
protocol AudioSessionControl: AnyObject, Sendable {
    func state() -> SessionState
    /// Category play-and-record, mode measurement, option default-to-speaker, nothing else.
    func setPlayAndRecordMeasurement() throws
    func setAllowHapticsAndSystemSoundsDuringRecording(_ value: Bool) throws
    func setPrefersNoInterruptionsFromSystemAlerts(_ value: Bool) throws
    func setPreferredSampleRate(_ rate: Double) throws
    func setPreferredIOBufferDuration(_ seconds: Double) throws
    func setPreferredInputNumberOfChannels(_ count: Int) throws
    func setActive(_ active: Bool) throws
    func setPreferredInput(uid: String) throws
    func setPreferredDataSource(portUID: String, dataSourceID: Int) throws
    func setPreferredPolarPattern(portUID: String, dataSourceID: Int, pattern: MicrophonePolarPattern) throws
    /// Stereo input orientation (needed with the stereo polar pattern): portrait.
    func setPreferredInputOrientationPortrait() throws
    func overrideOutputToSpeaker() throws
}

// MARK: - The policy

/// Configures a session for raw simultaneous capture and playback and reports what it granted.
/// Refuses, rather than adapting, when the session would not give play-and-record in measurement
/// mode, the built-in microphone, or the built-in speaker.
enum AudioSessionPolicy {
    /// The ordered record of every call: "call: ok", "call: failed: error", or a note.
    struct Steps {
        var lines: [String] = []

        /// A call configuration cannot do without: its failure is thrown.
        mutating func required(_ call: String, _ body: () throws -> Void) throws(StreamAudioError) {
            do {
                try body()
                lines.append("\(call): ok")
            } catch {
                lines.append("\(call): failed: \(error)")
                throw .audioSession(call: call, message: "\(error)")
            }
        }

        /// A preference: its failure is recorded and configuration continues, so the grant
        /// read back afterwards decides.
        mutating func optional(_ call: String, _ body: () throws -> Void) {
            do {
                try body()
                lines.append("\(call): ok")
            } catch {
                lines.append("\(call): failed (continuing): \(error)")
            }
        }
    }

    static func configure(
        _ session: AudioSessionControl, preferences: AudioSessionPreferences, sampleRate: Double,
        stereo: Bool
    ) throws(StreamAudioError) -> AudioSessionReport {
        var steps = Steps()
        try activate(session, preferences: preferences, sampleRate: sampleRate, steps: &steps)
        do throws(StreamAudioError) {
            try selectMicrophone(session, preferences: preferences, stereo: stereo, steps: &steps)
            // Output: the built-in speaker, never the receiver.
            if !isBuiltInSpeaker(session.state().outputs) {
                steps.optional("overrideOutputAudioPort(speaker)") { try session.overrideOutputToSpeaker() }
            }
            let granted = session.state()
            try verify(granted)
            return report(granted, steps: steps.lines)
        } catch {
            // A refused configuration does not keep the (non-mixable) session active.
            try? session.setActive(false)
            throw error
        }
    }

    private static func activate(
        _ session: AudioSessionControl, preferences: AudioSessionPreferences, sampleRate: Double,
        steps: inout Steps
    ) throws(StreamAudioError) {
        try steps.required("setCategory(playAndRecord, mode: measurement, options: [defaultToSpeaker])") {
            try session.setPlayAndRecordMeasurement()
        }
        steps.optional("setAllowHapticsAndSystemSoundsDuringRecording(false)") {
            try session.setAllowHapticsAndSystemSoundsDuringRecording(false)
        }
        let noAlerts = preferences.prefersNoInterruptionsFromSystemAlerts
        steps.optional("setPrefersNoInterruptionsFromSystemAlerts(\(noAlerts))") {
            try session.setPrefersNoInterruptionsFromSystemAlerts(noAlerts)
        }
        steps.optional("setPreferredSampleRate(\(sampleRate))") {
            try session.setPreferredSampleRate(sampleRate)
        }
        steps.optional("setPreferredIOBufferDuration(\(preferences.ioBufferDuration))") {
            try session.setPreferredIOBufferDuration(preferences.ioBufferDuration)
        }
        try steps.required("setActive(true)") { try session.setActive(true) }
    }

    /// The built-in microphone, a data source and a polar pattern.
    private static func selectMicrophone(
        _ session: AudioSessionControl, preferences: AudioSessionPreferences, stereo: Bool, steps: inout Steps
    ) throws(StreamAudioError) {
        guard let mic = session.state().availableInputs.first(where: { $0.kind == .builtInMic }) else {
            steps.lines.append("availableInputs: no built-in microphone")
            throw .noDevice("built-in microphone")
        }
        try steps.required("setPreferredInput(\(mic.name))") { try session.setPreferredInput(uid: mic.uid) }
        let source = chooseDataSource(mic, preferences.microphone, steps: &steps.lines)
        if let source, source.id != mic.selectedDataSourceID {
            steps.optional("setPreferredDataSource(\(source.name))") {
                try session.setPreferredDataSource(portUID: mic.uid, dataSourceID: source.id)
            }
        }
        let pattern = stereo ? MicrophonePolarPattern.stereo : preferences.polarPattern
        if let source, pattern != .systemDefault {
            if source.supportedPolarPatterns.contains(pattern) {
                steps.optional("setPreferredPolarPattern(\(pattern.rawValue)) on \(source.name)") {
                    try session.setPreferredPolarPattern(
                        portUID: mic.uid, dataSourceID: source.id, pattern: pattern)
                }
            } else {
                steps.lines.append(
                    "polar pattern \(pattern.rawValue) not supported by \(source.name) "
                        + "(supported: \(source.supportedPolarPatterns.map(\.rawValue))); kept "
                        + "\(source.selectedPolarPattern?.rawValue ?? "none")")
            }
        } else if source == nil, pattern != .systemDefault {
            steps.lines.append("polar pattern \(pattern.rawValue) not applied: no data source to apply it to")
        }
        if pattern == .stereo {
            steps.optional("setPreferredInputOrientation(portrait)") {
                try session.setPreferredInputOrientationPortrait()
            }
        }
        // The stereo pattern gives two channels whatever the layout; `.mono` then uses the first.
        let channels = pattern == .stereo ? 2 : 1
        steps.optional("setPreferredInputNumberOfChannels(\(channels))") {
            try session.setPreferredInputNumberOfChannels(channels)
        }
    }

    /// Refuses a grant that would process the signal or use another microphone or speaker.
    static func verify(_ granted: SessionState) throws(StreamAudioError) {
        guard granted.isPlayAndRecord, granted.isMeasurementMode else {
            throw .audioSession(
                call: "category and mode",
                message:
                    "granted \(granted.categoryName) / \(granted.modeName), not play-and-record / measurement"
            )
        }
        guard granted.inputs.first?.kind == .builtInMic else {
            throw .audioSession(
                call: "input route",
                message: "input is \(granted.inputs.map(\.kind.name)), not the built-in microphone")
        }
        guard isBuiltInSpeaker(granted.outputs) else {
            throw .audioSession(
                call: "output route",
                message: "output is \(granted.outputs.map(\.kind.name)), not the built-in speaker")
        }
    }

    private static func chooseDataSource(
        _ mic: SessionPort, _ preference: MicrophoneDataSource, steps: inout [String]
    ) -> SessionDataSource? {
        let wanted: SessionOrientation?
        switch preference {
        case .bottom: wanted = .bottom
        case .front: wanted = .front
        case .back: wanted = .back
        case .systemDefault: wanted = nil
        }
        let names = mic.dataSources.map(\.name)
        guard let wanted else {
            steps.append("data source: system selection kept (\(mic.selectedDataSource?.name ?? "none"))")
            return mic.selectedDataSource
        }
        if let match = mic.dataSources.first(where: { $0.orientation == wanted }) { return match }
        steps.append(
            "data source \(wanted.rawValue) not exposed (exposed: \(names)); system selection kept "
                + "(\(mic.selectedDataSource?.name ?? "none"))")
        return mic.selectedDataSource
    }

    static func isBuiltInSpeaker(_ outputs: [SessionPort]) -> Bool {
        outputs.count == 1 && outputs[0].kind == .builtInSpeaker
    }

    static func report(_ state: SessionState, steps: [String]) -> AudioSessionReport {
        func port(_ port: SessionPort) -> AudioSessionReport.Port {
            AudioSessionReport.Port(
                kind: port.kind.name, name: port.name, uid: port.uid, channels: port.channels,
                dataSources: port.dataSources.map {
                    AudioSessionReport.DataSource(
                        id: $0.id, name: $0.name, orientation: $0.orientation?.rawValue,
                        location: $0.location,
                        supportedPolarPatterns: $0.supportedPolarPatterns.map(\.rawValue),
                        selectedPolarPattern: $0.selectedPolarPattern?.rawValue)
                },
                selectedDataSourceID: port.selectedDataSourceID)
        }
        return AudioSessionReport(
            category: state.categoryName, mode: state.modeName, options: state.options,
            preferredSampleRate: state.preferredSampleRate, sampleRate: state.sampleRate,
            preferredIOBufferDuration: state.preferredIOBufferDuration,
            ioBufferDuration: state.ioBufferDuration,
            inputLatency: state.inputLatency, outputLatency: state.outputLatency,
            inputChannels: state.inputChannels, outputChannels: state.outputChannels,
            maximumInputChannels: state.maximumInputChannels,
            maximumOutputChannels: state.maximumOutputChannels,
            inputs: state.inputs.map(port), outputs: state.outputs.map(port),
            outputVolume: state.outputVolume,
            otherAudioPlaying: state.otherAudioPlaying, recordPermission: state.recordPermission,
            echoCancelledInput: state.echoCancelledInput, steps: steps)
    }

    /// The input as a device description: the built-in microphone at the granted rate and
    /// channel count. Its name carries the data source and polar pattern.
    static func inputDescription(_ state: SessionState) -> AudioDeviceDescription? {
        guard let port = state.inputs.first else { return nil }
        let source = port.selectedDataSource
        let detail =
            source.map { " [\($0.name), \($0.selectedPolarPattern?.rawValue ?? "no pattern")]" } ?? ""
        return AudioDeviceDescription(
            name: port.name + detail, uid: port.uid, sampleRate: state.sampleRate,
            channelCount: state.inputChannels, stereoChannels: state.inputChannels >= 2 ? [0, 1] : [],
            transport: port.kind.name)
    }

    /// The output as a device description: the built-in speaker at the granted rate and channel
    /// count. With two channels the pair is (0, 1) in the order the port lists them.
    static func outputDescription(_ state: SessionState) -> AudioDeviceDescription? {
        guard let port = state.outputs.first else { return nil }
        return AudioDeviceDescription(
            name: port.name, uid: port.uid, sampleRate: state.sampleRate, channelCount: state.outputChannels,
            stereoChannels: state.outputChannels >= 2 ? [0, 1] : [], transport: port.kind.name)
    }
}

// MARK: - Session events

/// The parts of a running route whose change requires a restart.
struct SessionRouteSignature: Equatable, Sendable {
    /// Play-and-record in measurement mode: leaving it (another component setting the mode) is a
    /// change the link must restart for.
    var measurement: Bool
    var inputUID: String?
    var inputDataSourceID: Int?
    var inputPolarPattern: MicrophonePolarPattern?
    var outputKinds: [String]
    var sampleRate: Double
    var inputChannels: Int
    var outputChannels: Int

    init(_ state: SessionState) {
        let input = state.inputs.first
        measurement = state.isPlayAndRecord && state.isMeasurementMode
        inputUID = input?.uid
        inputDataSourceID = input?.selectedDataSourceID
        inputPolarPattern = input?.selectedDataSource?.selectedPolarPattern
        outputKinds = state.outputs.map(\.kind.name)
        sampleRate = state.sampleRate
        inputChannels = state.inputChannels
        outputChannels = state.outputChannels
    }
}

/// Session notifications in platform-neutral form.
enum SessionEvent: Equatable, Sendable {
    case interruptionBegan
    case interruptionEnded(shouldResume: Bool)
    case mediaServicesLost
    case mediaServicesReset
    case routeChanged(reason: String, current: SessionRouteSignature)
}

#if canImport(os)
    /// Turns session events into the bridge's notice bits and the device's interruption state.
    /// Notifications arrive on system threads while the link's worker reads the state, so it is
    /// kept behind a lock. A route change that leaves the running route as it was (for example
    /// one caused by the adapter's own configuration) posts nothing, so a restart cannot trigger
    /// another.
    final class AudioSessionWatch: Sendable {
        struct State: Equatable, Sendable {
            var running: SessionRouteSignature?
            var interrupted = false
            var resumes = true
            var needsConfiguration = true
            var interruptions = 0
            var routeChangesIgnored = 0
            var mediaResets = 0
            /// The last 32 events and what was done, oldest first.
            var log: [String] = []
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func snapshot() -> State { state.withLock { $0 } }

        /// IO started on this route.
        func started(_ signature: SessionRouteSignature) {
            state.withLock {
                $0.running = signature
                $0.needsConfiguration = false
            }
        }

        /// The session was configured and activated.
        func configured() { state.withLock { $0.needsConfiguration = false } }

        /// IO stopped; route changes no longer matter.
        func stopped() { state.withLock { $0.running = nil } }

        /// The session must be configured again before the next start (after deactivation).
        func invalidate() { state.withLock { $0.needsConfiguration = true } }

        /// Returns the notice bits to post (`CYRINX_AUDIO_BRIDGE_NOTICE_*`); 0 for none.
        func handle(_ event: SessionEvent) -> UInt32 {
            state.withLock { state in
                let bits = Self.apply(event, to: &state)
                state.log.append("\(event) -> notices \(bits)")
                if state.log.count > 32 { state.log.removeFirst(state.log.count - 32) }
                return bits
            }
        }

        private static func apply(_ event: SessionEvent, to state: inout State) -> UInt32 {
            let interruption: UInt32 = 8  // CYRINX_AUDIO_BRIDGE_NOTICE_INTERRUPTION
            let route: UInt32 = 1  // CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE
            let rate: UInt32 = 2  // CYRINX_AUDIO_BRIDGE_NOTICE_RATE
            let dead: UInt32 = 16  // CYRINX_AUDIO_BRIDGE_NOTICE_DEVICE_DEAD
            switch event {
            case .interruptionBegan:
                state.interrupted = true
                state.interruptions += 1
                return interruption
            case .interruptionEnded(let shouldResume):
                state.interrupted = false
                state.resumes = shouldResume
                state.needsConfiguration = true
                return interruption
            case .mediaServicesLost:
                state.interrupted = true
                state.resumes = false
                return interruption
            case .mediaServicesReset:
                state.interrupted = false
                state.resumes = true
                state.needsConfiguration = true
                state.mediaResets += 1
                return interruption | dead
            case .routeChanged(_, let current):
                guard let running = state.running else { return 0 }
                guard current != running else {
                    state.routeChangesIgnored += 1
                    return 0
                }
                state.needsConfiguration = true
                var changed = running
                changed.sampleRate = current.sampleRate
                return changed == current ? rate : route
            }
        }
    }
#endif
