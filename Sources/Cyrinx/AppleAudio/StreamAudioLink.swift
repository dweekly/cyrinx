#if os(macOS) || os(iOS)
    import CCyrinx
    internal import CCyrinxAudioBridge

    /// The Apple audio adapter: on macOS the default input and output devices, on iOS the
    /// built-in microphone and speaker through RemoteIO, joined to the C streaming receiver and
    /// transmitter. Experimental.
    ///
    /// The audio callbacks only copy PCM through the C bridge. Decoding, encoding and event
    /// delivery run on this actor every `serviceInterval`, never on an audio thread. Events,
    /// frames included, arrive on `events`, which buffers at most `eventBufferLimit` and then
    /// drops the newest, counting drops in `report().eventsDropped`.
    public actor StreamAudioLink {
        public struct Configuration: Sendable {
            /// Profile to receive, or nil for a send-only link.
            public var receiveProfileID: UInt32?
            /// Whether the link can transmit.
            public var transmit: Bool
            public var speakers: SpeakerRouting
            public var capture: CaptureLayout
            /// Rate the C contexts run at; every registered profile uses 48 kHz.
            public var sampleRate: Double
            /// Let Core Audio resample the output when the output device is not at
            /// `sampleRate`. The route reports it. Input resampling is not implemented.
            public var allowOutputResampling: Bool
            /// Receiver settings; `channelCount` is replaced by the planned capture layout.
            public var receiver: StreamReceiver.Configuration
            public var transmitter: StreamTransmitter.Configuration
            public var eventBufferLimit: Int
            public var serviceInterval: Duration
            /// Frames per bridge copy piece; any callback length is accepted.
            public var scratchFrames: Int
            /// iOS audio-session choices (microphone data source, polar pattern, IO buffer).
            /// Ignored on macOS.
            public var session: AudioSessionPreferences

            public init(
                receiveProfileID: UInt32? = nil, transmit: Bool = false, speakers: SpeakerRouting = .default,
                capture: CaptureLayout = .automatic, sampleRate: Double = 48_000,
                allowOutputResampling: Bool = false, receiver: StreamReceiver.Configuration = .init(),
                transmitter: StreamTransmitter.Configuration = .init(), eventBufferLimit: Int = 256,
                serviceInterval: Duration = .milliseconds(10), scratchFrames: Int = 4_096,
                session: AudioSessionPreferences = .init()
            ) {
                self.receiveProfileID = receiveProfileID
                self.transmit = transmit
                self.speakers = speakers
                self.capture = capture
                self.sampleRate = sampleRate
                self.allowOutputResampling = allowOutputResampling
                self.receiver = receiver
                self.transmitter = transmitter
                self.eventBufferLimit = eventBufferLimit
                self.serviceInterval = serviceInterval
                self.scratchFrames = scratchFrames
                self.session = session
            }

            /// The route preferences this configuration implies.
            public var preferences: StreamAudioRoute.Preferences {
                .init(
                    sampleRate: sampleRate, capture: capture, speakers: speakers,
                    allowOutputResampling: allowOutputResampling)
            }
        }

        /// Everything the link recorded.
        public struct Report: Sendable {
            public let state: StreamAudioState
            /// Lifecycle transitions, oldest first, at most 64.
            public let lifecycle: [StreamAudioState]
            public let route: StreamAudioRoute?
            public let counters: StreamAudioCounters?
            public let receiver: StreamReceiver.Snapshot?
            public let transmitter: StreamTransmitter.Snapshot?
            public let routeChanges: Int
            public let rateChanges: Int
            public let overloads: Int
            public let interruptions: Int
            public let deviceLosses: Int
            public let eventsDropped: Int
            public let consumerGone: Bool
            /// Latest callback anchors and the latencies the platform reports (see
            /// `StreamAudioTiming.predictedEchoOffsetSamples`).
            public let timing: StreamAudioTiming?
            /// What the iOS audio session granted; nil on macOS.
            public let session: AudioSessionReport?
        }

        public nonisolated let events: AsyncStream<StreamAudioEvent>
        public let configuration: Configuration
        /// What `setSpeakers` last chose, if anything; restarts plan with it.
        private var chosenSpeakers: SpeakerRouting?
        private let continuation: AsyncStream<StreamAudioEvent>.Continuation
        // nonisolated(unsafe) only so that deinit, which has exclusive access, can detach the
        // device's session observers from the pump's bridge before the bridge is released; every
        // other use is on the actor.
        nonisolated(unsafe) private let device: any StreamAudioDevice
        private let receiveProfileOverride: BatchPHY.Profile?
        private let servicesItself: Bool
        private var pump: StreamAudioPump?
        private var route: StreamAudioRoute?
        /// The input device of the last start.
        private var capturedFrom: String?
        private var state: StreamAudioState = .idle
        private var lifecycle: [StreamAudioState] = [.idle]
        private var serviceTask: Task<Void, Never>?
        private var deviceRunning = false
        private var routeChanges = 0
        private var rateChanges = 0
        private var overloads = 0
        private var interruptions = 0
        private var deviceLosses = 0
        private var eventsDropped = 0
        private var consumerGone = false

        deinit {
            // Detach session observers from the pump's bridge before it is released.
            device.relinquish()
        }

        /// A link on the system's default input and output devices (macOS), or the built-in
        /// microphone and speaker (iOS).
        public init(configuration: Configuration) {
            self.init(configuration: configuration, device: Self.platformDevice(configuration))
        }

        static func platformDevice(_ configuration: Configuration) -> any StreamAudioDevice {
            #if os(macOS)
                CoreAudioDevice()
            #else
                SessionAudioDevice.remoteIO(
                    preferences: configuration.session, capture: configuration.capture,
                    sampleRate: configuration.sampleRate)
            #endif
        }

        /// `receiveProfile` replaces the registry lookup of `receiveProfileID`, and without
        /// `servicesItself` only `service()` runs a pass (test fixtures).
        init(
            configuration: Configuration, device: any StreamAudioDevice,
            receiveProfile: BatchPHY.Profile? = nil, servicesItself: Bool = true
        ) {
            self.configuration = configuration
            self.device = device
            receiveProfileOverride = receiveProfile
            self.servicesItself = servicesItself
            (events, continuation) = AsyncStream.makeStream(
                of: StreamAudioEvent.self,
                bufferingPolicy: .bufferingOldest(max(1, configuration.eventBufferLimit)))
            continuation.onTermination = { [weak self] reason in
                guard case .cancelled = reason else { return }  // `finished` is our own close()
                Task { await self?.markConsumerGone() }
            }
        }

        /// The route `start()` would use, from the current default devices, without starting
        /// any audio IO. On iOS this configures and activates the audio session, because the
        /// granted rate, channels and route exist only for an active session.
        public static func plannedRoute(_ configuration: Configuration) throws(StreamAudioError)
            -> StreamAudioRoute
        {
            try plan(configuration, device: platformDevice(configuration))
        }

        /// As `plannedRoute`, also returning what the iOS audio session granted (nil on macOS).
        /// Starts no audio IO; on iOS the session is deactivated again before this returns.
        public static func probe(_ configuration: Configuration) throws(StreamAudioError)
            -> (route: StreamAudioRoute, session: AudioSessionReport?)
        {
            let device = platformDevice(configuration)
            defer { device.relinquish() }
            let route = try plan(configuration, device: device)
            return (route, device.sessionReport())
        }

        /// The sample rate of every registered modem profile.
        static let modemSampleRate = 48_000.0

        static func plan(_ configuration: Configuration, device: any StreamAudioDevice)
            throws(StreamAudioError)
            -> StreamAudioRoute
        {
            // Every registered profile is defined at 48 kHz and nothing here converts to it, so
            // another rate would play and decode at the wrong pitch. Refuse before touching the
            // device.
            guard configuration.sampleRate == Self.modemSampleRate else {
                throw .sampleRateMismatch(
                    direction: "configuration", device: configuration.sampleRate,
                    required: Self.modemSampleRate)
            }
            var input: AudioDeviceDescription?
            var output: AudioDeviceDescription?
            if configuration.receiveProfileID != nil {
                guard let found = try device.defaultInput() else { throw .noDevice("input") }
                input = found
            }
            if configuration.transmit {
                guard let found = try device.defaultOutput() else { throw .noDevice("output") }
                output = found
            }
            let route = try StreamAudioRoute.plan(
                input: input, output: output, preferences: configuration.preferences)
            #if os(iOS)
                // RemoteIO runs at the session's rate; the iOS device does not resample.
                if route.outputResampledTo != nil { throw .resamplingUnsupported("output on iOS") }
            #endif
            return route
        }

        /// Plans the route, builds the C contexts on first start, starts device IO and the
        /// service loop. Returns the realized route.
        @discardableResult
        public func start() throws(StreamAudioError) -> StreamAudioRoute {
            guard state != .closed else { throw .notRunning }
            // An interruption nobody has handled yet means the link is not running after all.
            if state == .running, device.interruption != .none { interrupt() }
            if state == .running { return route! }
            if state == .interrupted, let pump { return try startInterrupted(pump: pump) }
            // Notices posted while stopped describe a route this start re-plans anyway.
            _ = pump?.takeNotices()
            _ = pump?.takeOverloads()
            let planned: StreamAudioRoute
            let pump: StreamAudioPump
            do throws(StreamAudioError) {
                planned = try planRoute()
                pump = try preparePump(for: planned)
                do throws(StreamAudioError) {
                    try startDevice(pump: pump, route: planned)
                } catch {
                    transition(.failed("device start: \(error)"))
                    throw error
                }
            } catch {
                // Planning may have acquired the iOS session; a refused start does not keep it.
                device.relinquish()
                throw error
            }
            route = planned
            transition(.running)
            if serviceTask == nil, servicesItself {
                let interval = configuration.serviceInterval
                serviceTask = Task { [weak self] in
                    while !Task.isCancelled {
                        guard let self else { return }
                        await self.tick()
                        try? await Task.sleep(for: interval)
                    }
                }
            }
            return planned
        }

        /// Stops device IO and the service loop after a final service pass. The contexts and
        /// their sample positions are kept, so `start()` resumes with a declared break.
        public func stop() {
            guard state == .running || state == .interrupted || isFailed else { return }
            stopDevice()
            serviceTask?.cancel()
            serviceTask = nil
            // Drain modem events only: a notice handled here could restart IO during shutdown.
            tick(handlingNotices: false)
            if !isFailed { transition(.stopped) }
            device.relinquish()
        }

        /// Stops and ends the event stream. Messages not yet sent to their end are cancelled first,
        /// each with its event if the buffer has room; `stop()` alone keeps them for the next `start()`.
        public func close() {
            guard state != .closed else { return }
            stop()
            do { for event in try pump?.cancelMessages() ?? [] { emit(event) } } catch {
                serviceFailed(error)
            }
            transition(.closed)
            continuation.finish()
        }

        /// Queues one message on the transmitter. A closed link refuses it.
        public func send(_ payload: [UInt8], profileID: UInt32) throws(StreamAudioError) -> UInt64 {
            guard let pump, state != .closed else { throw .notRunning }
            let profile: BatchPHY.Profile
            do { profile = try BatchPHY.Profile(id: profileID) } catch {
                throw .stream(
                    StreamStatusError(code: CYRINX_STATUS_ERR_NOT_FOUND, call: "cyrinx_profile_v2_get_by_id"))
            }
            let message = try pump.send(payload, profile: profile)
            tick()
            return message
        }

        public func cancel(_ message: UInt64) throws(StreamAudioError) {
            guard let pump else { throw .notRunning }
            try pump.cancel(message)
        }

        /// Changes the speakers that carry the signal; takes effect at the next render call and
        /// lasts through restarts.
        public func setSpeakers(_ speakers: SpeakerRouting) throws(StreamAudioError) {
            guard let current = route else { throw .notRunning }
            var preferences = configuration.preferences
            preferences.speakers = speakers
            let replanned = try StreamAudioRoute.plan(
                input: current.input, output: current.output, preferences: preferences)
            pump?.outputChannelMask = replanned.outputChannelMask
            route = replanned
            chosenSpeakers = speakers
        }

        public func report() -> Report {
            Report(
                state: state, lifecycle: lifecycle, route: route, counters: pump?.counters(),
                receiver: (try? pump?.receiverSnapshot()) ?? nil,
                transmitter: (try? pump?.transmitterSnapshot()) ?? nil, routeChanges: routeChanges,
                rateChanges: rateChanges, overloads: overloads, interruptions: interruptions,
                deviceLosses: deviceLosses, eventsDropped: eventsDropped, consumerGone: consumerGone,
                timing: pump?.timing(sampleRate: configuration.sampleRate, latency: device.latency()),
                session: device.sessionReport())
        }

        /// Runs one service pass now (the loop also runs every `serviceInterval`).
        public func service() { tick() }
    }

    // MARK: - Internals

    extension StreamAudioLink {

        private var isFailed: Bool {
            if case .failed = state { return true }
            return false
        }

        /// The caller may always try: the system does not promise to say that an interruption
        /// ended. When it fails the link still hears of the end, or has failed if there is none
        /// to wait for.
        private func startInterrupted(pump: StreamAudioPump) throws(StreamAudioError) -> StreamAudioRoute {
            count(pump.takeNotices(), pump: pump)
            device.forgetInterruption()
            do throws(StreamAudioError) { return try startAgain(pump: pump) } catch {
                device.yield()
                if device.interruption == .none {
                    transition(.failed("device start: \(error)"))
                    device.relinquish()
                }
                throw error
            }
        }

        private func preparePump(for planned: StreamAudioRoute) throws(StreamAudioError) -> StreamAudioPump {
            if let pump {
                // A restart may not change what the receiver was built for.
                if pump.hasReceiver, pump.inputChannelMap.count != planned.captureChannels.count {
                    throw .layoutUnavailable(
                        "receiver was built for \(pump.inputChannelMap.count) channels; "
                            + "the input now offers \(planned.captureChannels.count)")
                }
                return pump
            }
            var receiver: StreamReceiver?
            if let id = configuration.receiveProfileID {
                var settings = configuration.receiver
                settings.channelCount = UInt32(planned.captureChannels.count)
                do {
                    let profile = try receiveProfileOverride ?? BatchPHY.Profile(id: id)
                    receiver = try StreamReceiver(profile: profile, configuration: settings)
                } catch let error as StreamStatusError {
                    throw .stream(error)
                } catch {
                    throw .stream(
                        StreamStatusError(
                            code: CYRINX_STATUS_ERR_NOT_FOUND, call: "cyrinx_profile_v2_get_by_id"))
                }
            }
            var transmitter: StreamTransmitter?
            if configuration.transmit {
                do { transmitter = try StreamTransmitter(configuration: configuration.transmitter) } catch {
                    throw .stream(error)
                }
            }
            let created = try StreamAudioPump(
                receiver: receiver, transmitter: transmitter, scratchFrames: configuration.scratchFrames)
            pump = created
            return created
        }

        /// The route on the current default devices, with the speakers the caller last chose.
        private func planRoute() throws(StreamAudioError) -> StreamAudioRoute {
            var wanted = configuration
            wanted.speakers = chosenSpeakers ?? wanted.speakers
            return try Self.plan(wanted, device: device)
        }

        private func startDevice(pump: StreamAudioPump, route planned: StreamAudioRoute)
            throws(StreamAudioError)
        {
            pump.disarm()
            // Two devices' clocks have nothing in common, so no length can be given to the time between.
            if planned.input?.uid != capturedFrom { pump.forgetDeviceTime() }
            capturedFrom = planned.input?.uid
            if pump.hasReceiver { try pump.setInputChannels(planned.captureChannels) }
            pump.outputChannelMask = planned.outputChannelMask
            pump.requestBreak()
            pump.resetTiming()
            pump.arm()
            do {
                try device.start(
                    bridge: pump.bridge, route: planned, input: pump.hasReceiver, output: pump.hasTransmitter)
            } catch {
                pump.disarm()
                throw error
            }
            deviceRunning = true
        }

        private func stopDevice() {
            if deviceRunning {
                device.stop()
                deviceRunning = false
            }
            pump?.disarm()
        }

        private func markConsumerGone() { consumerGone = true }

        private func transition(_ next: StreamAudioState) {
            guard next != state else { return }
            state = next
            lifecycle.append(next)
            if lifecycle.count > 64 { lifecycle.removeFirst(lifecycle.count - 64) }
            emit(.state(next))
        }

        private func emit(_ event: StreamAudioEvent) {
            if case .dropped = continuation.yield(event) { eventsDropped += 1 }
        }

        /// One service pass; the last one, after the device has stopped, leaves notices alone.
        private func tick(handlingNotices: Bool = true) {
            guard let pump else { return }
            if handlingNotices { handleNotices(pump.takeNotices(), pump: pump) } else { countOverloads(pump) }
            do {
                for event in try handlingNotices ? pump.service() : pump.finishCapture() { emit(event) }
            } catch {
                serviceFailed(error)
            }
        }

        /// Ends a link whose service pass failed: IO stops, the service loop ends and the audio
        /// session is given back, so a failed link does not hold it. `start()` can try again.
        func serviceFailed(_ error: StreamAudioError) {
            stopDevice()
            if let pump { countOverloads(pump) }
            serviceTask?.cancel()
            serviceTask = nil
            transition(.failed("service: \(error)"))
            device.relinquish()
        }

        /// Every overload counts; those since the last pass share one event.
        private func countOverloads(_ pump: StreamAudioPump) {
            let overloaded = pump.takeOverloads()
            overloads += overloaded
            if overloaded > 0 { emit(.overload) }
        }

        private func count(_ bits: UInt32, pump: StreamAudioPump) {
            countOverloads(pump)
            if bits & CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE != 0 { routeChanges += 1 }
            if bits & CYRINX_AUDIO_BRIDGE_NOTICE_RATE != 0 { rateChanges += 1 }
            if bits & CYRINX_AUDIO_BRIDGE_NOTICE_DEVICE_DEAD != 0 { deviceLosses += 1 }
        }

        private func handleNotices(_ bits: UInt32, pump: StreamAudioPump) {
            guard bits != 0 else { return }
            count(bits, pump: pump)
            let interruption = bits & CYRINX_AUDIO_BRIDGE_NOTICE_INTERRUPTION != 0
            let handled = interruption ? handleInterruption(pump: pump) : false
            let routeBits =
                CYRINX_AUDIO_BRIDGE_NOTICE_ROUTE | CYRINX_AUDIO_BRIDGE_NOTICE_RATE
                | CYRINX_AUDIO_BRIDGE_NOTICE_DEVICE_DEAD
            // An interruption handled in this pass has already stopped IO, or restarted it on the
            // current route: a second restart would only break the audio again.
            if bits & routeBits != 0, state == .running, !handled, device.needsRestart {
                restart(pump: pump)
            }
        }

        /// Follows an interruption that took the device's audio away. Returns whether that stopped
        /// or restarted IO: a notice about one that `start()` already resolved changes nothing.
        private func handleInterruption(pump: StreamAudioPump) -> Bool {
            guard state == .running || state == .interrupted else { return false }
            let interruption = device.interruption
            if interruption == .none { return false }
            if interruption == .ended(resume: true) {
                if state == .running { interruptions += 1 }
                restart(pump: pump)
                return true
            }
            // Still interrupted, or ended without the hint to resume, which leaves the link
            // interrupted until the caller starts it.
            guard state == .running else { return false }
            interrupt()
            return true
        }

        /// Stops a running link that lost its audio.
        private func interrupt() {
            interruptions += 1
            stopDevice()
            transition(.interrupted)
        }

        /// Restarts IO after a route change or an interruption. A route the contexts cannot use
        /// stops the link with `failed`; nothing adapts silently. A restart that an interruption
        /// prevented leaves the link interrupted, so that its end resumes it.
        private func restart(pump: StreamAudioPump) {
            for last in device.retriesRestart ? [false, true] : [true] {
                do throws(StreamAudioError) {
                    _ = try startAgain(pump: pump)
                    return
                } catch {
                    if device.interruption != .none {
                        interruptions += 1
                        return transition(.interrupted)
                    }
                    if last {
                        transition(.failed("route: \(error)"))
                        device.relinquish()
                    }
                }
            }
        }

        /// Re-plans on the current default devices and restarts IO with a declared break.
        private func startAgain(pump: StreamAudioPump) throws(StreamAudioError) -> StreamAudioRoute {
            stopDevice()
            let planned = try planRoute()
            _ = try preparePump(for: planned)
            try startDevice(pump: pump, route: planned)
            route = planned
            emit(.routeChanged(planned))
            transition(.running)
            return planned
        }
    }
#endif
