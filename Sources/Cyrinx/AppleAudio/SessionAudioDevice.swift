#if os(macOS) || os(iOS)
    internal import CCyrinxAudioBridge
    import Foundation
    import os

    /// The audio unit a `SessionAudioDevice` runs: RemoteIO on iOS, a fake in tests.
    protocol SessionAudioUnit: AnyObject {
        /// Starts IO on `bridge` at the session's granted rate and channels. Throws with nothing
        /// left running.
        func start(bridge: OpaquePointer, state: SessionState, input: Bool, output: Bool)
            throws(StreamAudioError)
        /// Stops IO. When it returns no capture or render call is in progress or will start.
        func stop()
    }

    /// The users of one audio session, and the notifications it posts.
    final class AudioSessionOwner: Sendable {
        let control: any AudioSessionControl
        let owners = OSAllocatedUnfairLock(initialState: 0)
        private let handlers = OSAllocatedUnfairLock<[Int: @Sendable (SessionEvent) -> Void]>(initialState: [:])
        private let next = OSAllocatedUnfairLock(initialState: 0)

        init(control: any AudioSessionControl) { self.control = control }

        func register(_ handler: @escaping @Sendable (SessionEvent) -> Void) -> Int {
            let id = next.withLock { value -> Int in
                value += 1
                return value
            }
            handlers.withLock { $0[id] = handler }
            return id
        }
        func unregister(_ id: Int) { handlers.withLock { $0[id] = nil } }
        func deliver(_ event: SessionEvent) {
            for handler in handlers.withLock({ $0.sorted { $0.key < $1.key }.map(\.value) }) { handler(event) }
        }
    }

    /// A device whose capture and playback run on an audio session configured by
    /// `AudioSessionPolicy`.
    final class SessionAudioDevice: StreamAudioDevice {
        private let preferences: AudioSessionPreferences
        private let stereo: Bool
        private let sampleRate: Double
        private let owner: AudioSessionOwner
        private let unit: any SessionAudioUnit
        private let watch = AudioSessionWatch()
        private let noticeTarget = OSAllocatedUnfairLock<Int?>(initialState: nil)
        private var handler = 0
        private var report: AudioSessionReport?
        private var active = false

        init(
            owner: AudioSessionOwner, unit: any SessionAudioUnit,
            preferences: AudioSessionPreferences, capture: CaptureLayout, sampleRate: Double = 48_000
        ) {
            self.owner = owner
            self.unit = unit
            self.preferences = preferences
            stereo = capture == .stereo
            self.sampleRate = sampleRate
            handler = owner.register { [watch, noticeTarget] event in
                let bits = watch.handle(event)
                guard bits != 0 else { return }
                noticeTarget.withLock { address in
                    if let address, let bridge = OpaquePointer(bitPattern: address) {
                        cyrinx_audio_bridge_post_notice(bridge, bits)
                    }
                }
            }
        }

        deinit {
            stop()
            relinquish()
            owner.unregister(handler)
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
            let state = owner.control.state()
            return StreamAudioLatency(
                inputSeconds: state.inputLatency, outputSeconds: state.outputLatency,
                ioBufferSeconds: state.ioBufferDuration,
                source: "AVAudioSession inputLatency, outputLatency, IOBufferDuration")
        }

        /// Configures and activates the session when it is not, or when an event invalidated it.
        private func configured() throws(StreamAudioError) -> SessionState {
            if !active || watch.snapshot().needsConfiguration {
                report = try AudioSessionPolicy.configure(
                    owner.control, preferences: preferences, sampleRate: sampleRate, stereo: stereo)
                if !active { owner.owners.withLock { $0 += 1 } }
                active = true
                watch.configured()
            }
            return owner.control.state()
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
                try unit.start(bridge: bridge, state: state, input: input, output: output)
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
            unit.stop()
        }

        func relinquish() {
            stop()
            noticeTarget.withLock { $0 = nil }
            guard active else { return }
            active = false
            watch.invalidate()
            let last = owner.owners.withLock { owners -> Bool in
                owners = max(0, owners - 1)
                return owners == 0
            }
            if last { do { try owner.control.setActive(false) } catch {} }
        }
    }
#endif
