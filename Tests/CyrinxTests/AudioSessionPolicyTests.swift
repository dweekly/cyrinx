import Testing

@testable import Cyrinx

/// An `AVAudioSession` stand-in shaped like an iPhone's: a built-in microphone with three data
/// sources (front selected, cardioid), a receiver as the default play-and-record output, and a
/// speaker with two channels. Calls are recorded in order; any call can be made to fail.
/// Unchecked: a test drives it from one thread at a time.
final class FakeAudioSession: AudioSessionControl, @unchecked Sendable {
    struct Failure: Error, CustomStringConvertible {
        let call: String
        var description: String { "fake failure in \(call)" }
    }

    var current: SessionState
    var calls: [String] = []
    var failing: Set<String> = []
    var grantsMeasurement = true
    var defaultToSpeakerWorks = true
    var overrideWorks = true
    var headphones = false
    var hasMicrophone = true
    var grantedRate = 48_000.0
    /// Whether the session is active, as `setActive` and the test's interruptions leave it.
    var isActive = false
    /// Runs as each call arrives, before the call takes effect.
    var onCall: (String) -> Void = { _ in }

    static let speaker = SessionPort(
        kind: .builtInSpeaker, name: "Speaker", uid: "Speaker", channels: ["Speaker 1", "Speaker 2"],
        dataSources: [], selectedDataSourceID: nil)
    static let receiver = SessionPort(
        kind: .builtInReceiver, name: "Receiver", uid: "Built-In Receiver", channels: ["Receiver"],
        dataSources: [], selectedDataSourceID: nil)
    static let headphonePort = SessionPort(
        kind: .other("Headphones"), name: "Headphones", uid: "Wired Headphones", channels: ["L", "R"],
        dataSources: [], selectedDataSourceID: nil)
    static func microphone(selected: Int = 2) -> SessionPort {
        let bottom = SessionDataSource(
            id: 1, name: "Bottom", orientation: .bottom, location: "Lower",
            supportedPolarPatterns: [.omnidirectional, .cardioid, .stereo],
            selectedPolarPattern: .omnidirectional)
        let front = SessionDataSource(
            id: 2, name: "Front", orientation: .front, location: "Upper",
            supportedPolarPatterns: [.omnidirectional, .cardioid, .subcardioid, .stereo],
            selectedPolarPattern: .cardioid)
        let back = SessionDataSource(
            id: 3, name: "Back", orientation: .back, location: "Upper",
            supportedPolarPatterns: [.omnidirectional, .subcardioid], selectedPolarPattern: .subcardioid)
        return SessionPort(
            kind: .builtInMic, name: "iPhone Microphone", uid: "Built-In Microphone", channels: ["Mic"],
            dataSources: [bottom, front, back], selectedDataSourceID: selected)
    }

    init() {
        current = SessionState(
            isPlayAndRecord: false, isMeasurementMode: false, categoryName: "SoloAmbient",
            modeName: "Default",
            options: [], sampleRate: 44_100, preferredSampleRate: 0, ioBufferDuration: 0.023,
            preferredIOBufferDuration: 0, inputLatency: 0, outputLatency: 0.01, inputChannels: 0,
            outputChannels: 2, maximumInputChannels: 0, maximumOutputChannels: 2, inputs: [],
            outputs: [Self.speaker], availableInputs: [Self.microphone()], outputVolume: 0.5,
            otherAudioPlaying: false, recordPermission: "granted", echoCancelledInput: false)
    }

    private func record(_ call: String) throws {
        calls.append(call)
        onCall(call)
        if failing.contains(call) { throw Failure(call: call) }
    }

    private func setOutput(_ port: SessionPort) {
        current.outputs = [port]
        current.outputChannels = port.channels.count
    }

    func state() -> SessionState {
        if !hasMicrophone { current.availableInputs = [] }
        return current
    }

    func setPlayAndRecordMeasurement() throws {
        try record("category")
        current.isPlayAndRecord = true
        current.isMeasurementMode = grantsMeasurement
        current.categoryName = "PlayAndRecord"
        current.modeName = grantsMeasurement ? "Measurement" : "Default"
        current.options = ["defaultToSpeaker"]
        setOutput(headphones ? Self.headphonePort : defaultToSpeakerWorks ? Self.speaker : Self.receiver)
        if hasMicrophone { current.inputs = [current.availableInputs[0]] }
        current.inputChannels = 1
        current.maximumInputChannels = 2
    }
    func setAllowHapticsAndSystemSoundsDuringRecording(_ value: Bool) throws {
        try record("haptics=\(value)")
    }
    func setPrefersNoInterruptionsFromSystemAlerts(_ value: Bool) throws { try record("noAlerts=\(value)") }
    func setPreferredSampleRate(_ rate: Double) throws {
        try record("rate=\(Int(rate))")
        current.preferredSampleRate = rate
    }
    func setPreferredIOBufferDuration(_ seconds: Double) throws {
        try record("buffer=\(seconds)")
        current.preferredIOBufferDuration = seconds
    }
    func setPreferredInputNumberOfChannels(_ count: Int) throws {
        try record("inputChannels=\(count)")
        let stereo = current.inputs.first?.selectedDataSource?.selectedPolarPattern == .stereo
        current.inputChannels = stereo ? min(count, 2) : 1
    }
    func setActive(_ active: Bool) throws {
        try record("active=\(active)")
        isActive = active
        guard active else { return }
        current.sampleRate = grantedRate
        // The fake's smallest buffer is 64 frames, as some iPhones report.
        current.ioBufferDuration = max(current.preferredIOBufferDuration, 64 / grantedRate)
        current.inputLatency = 0.0011
        current.outputLatency = 0.0063
    }
    func setPreferredInput(uid: String) throws {
        try record("input=\(uid)")
        if let port = current.availableInputs.first(where: { $0.uid == uid }) { current.inputs = [port] }
    }
    func setPreferredDataSource(portUID: String, dataSourceID: Int) throws {
        try record("source=\(dataSourceID)")
        current.availableInputs[0].selectedDataSourceID = dataSourceID
        current.inputs = [current.availableInputs[0]]
    }
    func setPreferredPolarPattern(portUID: String, dataSourceID: Int, pattern: MicrophonePolarPattern) throws
    {
        try record("pattern=\(pattern.rawValue)")
        let index = current.availableInputs[0].dataSources.firstIndex { $0.id == dataSourceID }!
        current.availableInputs[0].dataSources[index].selectedPolarPattern = pattern
        current.inputs = [current.availableInputs[0]]
    }
    func setPreferredInputOrientationPortrait() throws { try record("orientation=portrait") }
    func overrideOutputToSpeaker() throws {
        try record("override=speaker")
        if overrideWorks { setOutput(Self.speaker) }
    }
}

/// The iOS audio-session policy against a fake session: what it asks for, in what order, what
/// it refuses, and that it reports what was granted rather than what was asked for.
@Suite struct AudioSessionPolicyTests {
    static func configure(
        _ session: FakeAudioSession, _ preferences: AudioSessionPreferences = .init(), stereo: Bool = false
    ) throws(StreamAudioError) -> AudioSessionReport {
        try AudioSessionPolicy.configure(
            session, preferences: preferences, sampleRate: 48_000, stereo: stereo)
    }

    /// Default preferences on an iPhone-shaped session: play-and-record in measurement mode is
    /// set first, the session is activated before the input is chosen, the bottom data source
    /// with an omnidirectional pattern replaces the front cardioid one, and the report carries
    /// the granted rate, buffer, latencies and route.
    @Test func defaultsSelectRawBottomOmniOnTheSpeaker() throws {
        let session = FakeAudioSession()
        let report = try Self.configure(session)
        let preferences = ["haptics=false", "noAlerts=true", "rate=48000", "buffer=0.001"]
        let activation = ["category"] + preferences + ["active=true"]
        let input = ["input=Built-In Microphone", "source=1", "pattern=omnidirectional", "inputChannels=1"]
        #expect(session.calls == activation + input)
        #expect(report.mode == "Measurement" && report.category == "PlayAndRecord")
        #expect(report.options == ["defaultToSpeaker"])
        #expect(report.sampleRate == 48_000 && report.preferredSampleRate == 48_000)
        #expect(report.ioBufferDuration == 64 / 48_000.0)
        #expect(report.preferredIOBufferDuration == 0.001)
        #expect(report.inputLatency == 0.0011 && report.outputLatency == 0.0063)
        #expect(report.inputs.first?.selectedDataSource?.name == "Bottom")
        #expect(report.inputs.first?.selectedDataSource?.selectedPolarPattern == "omnidirectional")
        #expect(report.outputs.map(\.kind) == ["builtInSpeaker"])
        #expect(report.outputs.first?.channels.count == 2)
        #expect(report.steps.count == session.calls.count)
        #expect(report.latency.outputSeconds == 0.0063)

        let state = session.state()
        let microphone = try #require(AudioSessionPolicy.inputDescription(state))
        let output = try #require(AudioSessionPolicy.outputDescription(state))
        #expect(microphone.name == "iPhone Microphone [Bottom, omnidirectional]")
        #expect(microphone.channelCount == 1 && microphone.transport == "builtInMic")
        #expect(output.channelCount == 2 && output.stereoChannels == [0, 1])
        let route = try StreamAudioRoute.plan(
            input: microphone, output: output, preferences: .init(capture: .automatic, speakers: .right))
        #expect(route.captureChannels == [0])
        #expect(route.speakerChannels == [1])
    }

    /// The receiver is never used: when default-to-speaker does not take effect the output is
    /// overridden to the speaker; when that fails too, configuration refuses.
    @Test func receiverIsOverriddenOrRefused() throws {
        let session = FakeAudioSession()
        session.defaultToSpeakerWorks = false
        let report = try Self.configure(session)
        #expect(session.calls.last == "override=speaker")
        #expect(report.outputs.map(\.kind) == ["builtInSpeaker"])

        let stuck = FakeAudioSession()
        stuck.defaultToSpeakerWorks = false
        stuck.overrideWorks = false
        #expect(
            throws: StreamAudioError.audioSession(
                call: "output route", message: "output is [\"builtInReceiver\"], not the built-in speaker")
        ) {
            try Self.configure(stuck)
        }
        // The refused configuration gives the session back.
        #expect(stuck.calls.last == "active=false")

        let wired = FakeAudioSession()
        wired.headphones = true
        wired.overrideWorks = false
        #expect(throws: StreamAudioError.self) { try Self.configure(wired) }
    }

    /// A session that does not grant measurement mode is refused (its processing would be on),
    /// as is a failed category or activation; failed preferences are recorded and configuration
    /// continues, so the grant decides.
    @Test func refusalsAndRecordedFailures() throws {
        let processed = FakeAudioSession()
        processed.grantsMeasurement = false
        #expect(throws: StreamAudioError.self) { try Self.configure(processed) }

        let noCategory = FakeAudioSession()
        noCategory.failing = ["category"]
        do {
            _ = try Self.configure(noCategory)
            Issue.record("configured without a category")
        } catch {
            guard case .audioSession(let call, let message) = error else {
                Issue.record("wrong error \(error)")
                return
            }
            #expect(call.hasPrefix("setCategory(playAndRecord, mode: measurement"))
            #expect(message == "fake failure in category")
        }
        #expect(noCategory.calls == ["category"])

        let inactive = FakeAudioSession()
        inactive.failing = ["active=true"]
        #expect(throws: StreamAudioError.self) { try Self.configure(inactive) }
        #expect(!inactive.calls.contains { $0.hasPrefix("input=") })

        let preferences = FakeAudioSession()
        preferences.failing = ["rate=48000", "buffer=0.001", "noAlerts=true"]
        preferences.grantedRate = 44_100
        let report = try Self.configure(preferences)
        #expect(report.sampleRate == 44_100)
        #expect(
            report.steps.contains { $0.hasPrefix("setPreferredSampleRate(48000.0): failed (continuing)") })
        // The granted rate, not the requested one, reaches planning, which refuses it.
        let state = preferences.state()
        #expect(
            throws: StreamAudioError.sampleRateMismatch(direction: "input", device: 44_100, required: 48_000)
        ) {
            try StreamAudioRoute.plan(
                input: AudioSessionPolicy.inputDescription(state), output: nil, preferences: .init())
        }

        let deaf = FakeAudioSession()
        deaf.hasMicrophone = false
        #expect(throws: StreamAudioError.noDevice("built-in microphone")) { try Self.configure(deaf) }
    }

    /// Data source and pattern choices: a source the device does not expose keeps the system's
    /// selection, an unsupported pattern keeps the source's, `.systemDefault` changes nothing,
    /// and each case says so in the steps.
    @Test func dataSourceAndPatternFallbacks() throws {
        let back = FakeAudioSession()
        let report = try Self.configure(back, .init(microphone: .back, polarPattern: .cardioid))
        #expect(back.calls.contains("source=3"))
        #expect(!back.calls.contains { $0.hasPrefix("pattern=") })
        #expect(report.steps.contains { $0.hasPrefix("polar pattern cardioid not supported by Back") })
        #expect(report.inputs.first?.selectedDataSource?.selectedPolarPattern == "subcardioid")

        let untouched = FakeAudioSession()
        let kept = try Self.configure(
            untouched, .init(microphone: .systemDefault, polarPattern: .systemDefault))
        #expect(!untouched.calls.contains { $0.hasPrefix("source=") || $0.hasPrefix("pattern=") })
        #expect(kept.inputs.first?.selectedDataSource?.name == "Front")
        #expect(kept.steps.contains("data source: system selection kept (Front)"))

        let topless = FakeAudioSession()
        topless.current.availableInputs[0].dataSources.removeFirst()  // no bottom source
        let fallback = try Self.configure(topless)
        #expect(fallback.steps.contains { $0.hasPrefix("data source bottom not exposed") })
        #expect(fallback.inputs.first?.selectedDataSource?.name == "Front")
        #expect(fallback.inputs.first?.selectedDataSource?.selectedPolarPattern == "omnidirectional")
    }

    /// Stereo capture asks for the stereo pattern, the portrait input orientation and two
    /// channels; a source without the stereo pattern leaves one channel, which planning refuses.
    @Test func stereoCaptureNeedsTheStereoPattern() throws {
        let session = FakeAudioSession()
        _ = try Self.configure(session, stereo: true)
        #expect(session.calls.contains("pattern=stereo"))
        #expect(session.calls.contains("orientation=portrait"))
        #expect(session.calls.contains("inputChannels=2"))
        let input = try #require(AudioSessionPolicy.inputDescription(session.state()))
        #expect(input.channelCount == 2)
        let route = try StreamAudioRoute.plan(input: input, output: nil, preferences: .init(capture: .stereo))
        #expect(route.captureChannels == [0, 1])

        // The stereo pattern asked for with an automatic layout keeps its two channels.
        let automatic = FakeAudioSession()
        _ = try Self.configure(automatic, .init(polarPattern: .stereo), stereo: false)
        #expect(automatic.calls.contains("inputChannels=2"))
        #expect(AudioSessionPolicy.inputDescription(automatic.state())?.channelCount == 2)

        let back = FakeAudioSession()
        _ = try Self.configure(back, .init(microphone: .back), stereo: true)
        let mono = try #require(AudioSessionPolicy.inputDescription(back.state()))
        #expect(mono.channelCount == 1)
        #expect(throws: StreamAudioError.self) {
            try StreamAudioRoute.plan(input: mono, output: nil, preferences: .init(capture: .stereo))
        }
    }
}

#if canImport(os)
    /// Session notifications turned into bridge notices: only changes to the running route
    /// post, so the adapter's own reconfiguration cannot loop.
    @Suite struct AudioSessionWatchTests {
        static func signature(_ change: (inout SessionState) -> Void = { _ in }) throws
            -> SessionRouteSignature
        {
            let session = FakeAudioSession()
            _ = try AudioSessionPolicy.configure(
                session, preferences: .init(), sampleRate: 48_000, stereo: false)
            var state = session.state()
            change(&state)
            return SessionRouteSignature(state)
        }

        @Test func routeChangesPostOnlyWhenTheRunningRouteChanged() throws {
            let watch = AudioSessionWatch()
            let running = try Self.signature()
            #expect(watch.handle(.routeChanged(reason: "override", current: running)) == 0)  // not running
            watch.started(running)
            #expect(watch.snapshot().needsConfiguration == false)
            #expect(watch.handle(.routeChanged(reason: "categoryChange", current: running)) == 0)
            #expect(watch.snapshot().routeChangesIgnored == 1)
            let faster = try Self.signature { $0.sampleRate = 44_100 }
            #expect(watch.handle(.routeChanged(reason: "routeConfigurationChange", current: faster)) == 2)
            #expect(watch.snapshot().needsConfiguration)
            let headset = try Self.signature { $0.outputs = [FakeAudioSession.headphonePort] }
            #expect(watch.handle(.routeChanged(reason: "newDeviceAvailable", current: headset)) == 1)
            // Another component taking the session out of measurement mode is a change.
            let processed = try Self.signature { $0.isMeasurementMode = false }
            #expect(watch.handle(.routeChanged(reason: "categoryChange", current: processed)) == 1)
            let otherSource = try Self.signature { $0.inputs[0].selectedDataSourceID = 2 }
            #expect(
                watch.handle(.routeChanged(reason: "routeConfigurationChange", current: otherSource)) == 1)
            watch.stopped()
            #expect(watch.handle(.routeChanged(reason: "newDeviceAvailable", current: headset)) == 0)
        }

        @Test func interruptionsAndMediaResets() {
            let watch = AudioSessionWatch()
            #expect(watch.handle(.interruptionBegan) == 8)
            #expect(watch.snapshot().interrupted)
            #expect(watch.handle(.interruptionEnded(shouldResume: false)) == 8)
            #expect(!watch.snapshot().interrupted && !watch.snapshot().resumes)
            #expect(watch.snapshot().needsConfiguration)
            #expect(watch.handle(.interruptionEnded(shouldResume: true)) == 8)
            #expect(watch.snapshot().resumes)
            #expect(watch.handle(.mediaServicesLost) == 8)
            #expect(watch.snapshot().interrupted && !watch.snapshot().resumes)
            #expect(watch.handle(.mediaServicesReset) == 8 | 16)
            let state = watch.snapshot()
            #expect(!state.interrupted && state.resumes && state.needsConfiguration)
            #expect(state.interruptions == 1 && state.mediaResets == 1)
            for _ in 0..<40 { _ = watch.handle(.interruptionBegan) }
            #expect(watch.snapshot().log.count == 32)
        }
    }
#endif
