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

    /// Turns session events into notices on the bridge of the link that runs. A route change that
    /// leaves the running route as it was (for example one caused by the adapter's own
    /// configuration) posts nothing, so a restart cannot trigger another. Events arrive on system
    /// threads; one lock covers looking the bridge up and posting to it, so nothing is posted
    /// once `detach` has returned.
    final class AudioSessionWatch: Sendable {
        private struct State {
            var bridge: Int?
            var running: SessionRouteSignature?
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        /// IO is about to run on `bridge` over this route.
        func attach(bridge: OpaquePointer, route: SessionRouteSignature) {
            let address = Int(bitPattern: bridge)
            state.withLock {
                $0.bridge = address
                $0.running = route
            }
        }

        /// The link gave its audio up, and its bridge may go.
        func detach() { state.withLock { $0 = State() } }

        func handle(_ event: SessionEvent) {
            state.withLock { state in
                let bits = Self.notices(event, &state)
                if bits != 0, let address = state.bridge, let bridge = OpaquePointer(bitPattern: address) {
                    cyrinx_audio_bridge_post_notice(bridge, bits)
                }
            }
        }

        private static func notices(_ event: SessionEvent, _ state: inout State) -> UInt32 {
            switch event {
            case .interruptionBegan, .interruptionEnded, .mediaServicesLost:
                return CYRINX_AUDIO_BRIDGE_NOTICE_INTERRUPTION
            case .mediaServicesReset:
                return CYRINX_AUDIO_BRIDGE_NOTICE_INTERRUPTION | CYRINX_AUDIO_BRIDGE_NOTICE_DEVICE_DEAD
            case .routeChanged(_, let current):
                guard var changed = state.running, current != changed else { return 0 }
                changed.sampleRate = current.sampleRate
                return changed == current
                    ? CYRINX_AUDIO_BRIDGE_NOTICE_RATE : CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE
            }
        }
    }

    /// The built-in microphone and speaker of a device whose audio goes through an audio session
    /// (iOS), configured by `AudioSessionPolicy` and shared through `AudioSessionOwner`.
    ///
    /// The device holds a claim on the session from planning until it is released, or until an
    /// interruption voids it. Whether audio is interrupted follows from the claim, not from the
    /// order notifications are handled in: a link that started again holds a new one, and a late
    /// notice about the old one finds nothing to do.
    final class SessionAudioDevice: StreamAudioDevice {
        private let settings: AudioSessionOwner.Settings
        private let owner: AudioSessionOwner
        private let unit: any SessionAudioUnit
        private let watch = AudioSessionWatch()
        private let claim: Int
        /// IO has run on the claim held now: the link may repair a session it shares.
        private var hasRun = false
        /// The route as last configured. One that differs is configured again.
        private var route: SessionRouteSignature?
        /// The routes that `defaultInput` and `defaultOutput` described.
        private var planned: (input: SessionRouteSignature?, output: SessionRouteSignature?)
        private var report: AudioSessionReport?

        init(
            owner: AudioSessionOwner, unit: any SessionAudioUnit,
            preferences: AudioSessionPreferences, capture: CaptureLayout, sampleRate: Double = 48_000
        ) {
            self.owner = owner
            self.unit = unit
            settings = .init(preferences: preferences, sampleRate: sampleRate, stereo: capture == .stereo)
            claim = owner.register { [watch] in watch.handle($0) }
        }

        deinit {
            relinquish()
            owner.unregister(claim)
        }

        var interruption: StreamAudioInterruption { owner.interruption(claim) }
        func forgetInterruption() { owner.forgetInterruption(claim) }
        var needsRestart: Bool { SessionRouteSignature(owner.control.state()) != route }
        var retriesRestart: Bool { true }

        func defaultInput() throws(StreamAudioError) -> AudioDeviceDescription? {
            let state = try configured()
            guard state.recordPermission == "granted" else {
                throw .permissionDenied("microphone (record permission \(state.recordPermission))")
            }
            planned.input = SessionRouteSignature(state)
            return AudioSessionPolicy.inputDescription(state)
        }

        func defaultOutput() throws(StreamAudioError) -> AudioDeviceDescription? {
            let state = try configured()
            planned.output = SessionRouteSignature(state)
            return AudioSessionPolicy.outputDescription(state)
        }

        func sessionReport() -> AudioSessionReport? { report }

        func latency() -> StreamAudioLatency? {
            guard owner.holds(claim) else { return report?.latency }
            let state = owner.control.state()
            return StreamAudioLatency(
                inputSeconds: state.inputLatency, outputSeconds: state.outputLatency,
                ioBufferSeconds: state.ioBufferDuration,
                source: "AVAudioSession inputLatency, outputLatency, IOBufferDuration")
        }

        /// Acquires the session when the device holds no valid claim, or when its route changed.
        private func configured() throws(StreamAudioError) -> SessionState {
            if owner.holds(claim) {
                let state = owner.control.state()
                if SessionRouteSignature(state) == route { return state }
            } else {
                hasRun = false
            }
            let grant = try owner.acquire(claim, settings, repairs: hasRun)
            // The claim may have been lost since it was looked at above.
            if !grant.renewed { hasRun = false }
            report = grant.report
            route = SessionRouteSignature(grant.state)
            return grant.state
        }

        func start(bridge: OpaquePointer, route: StreamAudioRoute, input: Bool, output: Bool)
            throws(StreamAudioError)
        {
            stop()
            let state = try configured()
            guard state.sampleRate == route.sampleRate else {
                throw .sampleRateMismatch(
                    direction: "session", device: state.sampleRate, required: route.sampleRate)
            }
            // The route may have changed since planning, while no notice could reach the link:
            // start only on what was planned.
            let signature = SessionRouteSignature(state)
            guard !input || signature == planned.input, !output || signature == planned.output else {
                throw .layoutUnavailable("the audio route changed since it was planned")
            }
            // From here on events reach the bridge; one that came just before is seen by looking
            // again.
            watch.attach(bridge: bridge, route: signature)
            do throws(StreamAudioError) {
                // The claim is looked at last: it may be lost while the route is read.
                guard SessionRouteSignature(owner.control.state()) == signature, owner.holds(claim) else {
                    throw .layoutUnavailable("the audio route changed or was interrupted while starting")
                }
                try unit.start(bridge: bridge, state: state, input: input, output: output)
                guard owner.confirmRunning(claim) else {
                    throw .audioSession(call: "start the audio unit", message: "interrupted")
                }
            } catch {
                stop()
                throw error
            }
            hasRun = true
        }

        func stop() { unit.stop() }

        func yield() {
            stop()
            owner.yield(claim)
        }

        func relinquish() {
            stop()
            watch.detach()
            owner.release(claim)
            hasRun = false
        }
    }
#endif
