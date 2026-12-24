#if os(macOS) || os(iOS)
    import CCyrinx
    internal import CCyrinxAudioBridge

    /// One C live link (`cyrinx_link.h`) on real audio: the Mac's default input and output
    /// devices, or an iPhone's built-in microphone and speaker. Experimental.
    ///
    /// The audio callbacks call the link's real-time entry points through the C bridge, so no
    /// Swift code runs on an audio thread. Everything else on the link (commands, `service`,
    /// events) is the caller's: call it from one thread of your choosing while this object runs.
    /// The link is not owned and must outlive this object; its `channel_count` must equal
    /// `route.captureChannels.count`.
    public final class LiveLinkAudioIO {
        public let route: StreamAudioRoute
        private let device: any StreamAudioDevice
        private let bridge: OpaquePointer
        private var running = false

        /// Plans a route on the default devices at 48 kHz, refusing what they cannot do. On iOS
        /// this configures and activates the audio session with `session`.
        public static func plan(
            speakers: SpeakerRouting, capture: CaptureLayout, session: AudioSessionPreferences = .init()
        ) throws(StreamAudioError) -> StreamAudioRoute {
            let probe = platformDevice(capture: capture, session: session)
            guard let input = try probe.defaultInput() else { throw .noDevice("input") }
            guard let output = try probe.defaultOutput() else { throw .noDevice("output") }
            return try StreamAudioRoute.plan(
                input: input, output: output,
                preferences: .init(sampleRate: 48_000, capture: capture, speakers: speakers))
        }

        private static func platformDevice(capture: CaptureLayout, session: AudioSessionPreferences)
            -> any StreamAudioDevice
        {
            #if os(macOS)
                CoreAudioDevice()
            #else
                SessionAudioDevice.remoteIO(preferences: session, capture: capture)
            #endif
        }

        public convenience init(
            link: OpaquePointer, route: StreamAudioRoute, scratchFrames: Int = 4096,
            session: AudioSessionPreferences = .init()
        ) throws(StreamAudioError) {
            let capture: CaptureLayout = route.captureChannels.count == 2 ? .stereo : .mono
            try self.init(
                link: link, route: route, scratchFrames: scratchFrames,
                device: Self.platformDevice(capture: capture, session: session))
        }

        init(link: OpaquePointer, route: StreamAudioRoute, scratchFrames: Int, device: any StreamAudioDevice)
            throws(StreamAudioError)
        {
            guard (1...2).contains(route.captureChannels.count),
                let created = cyrinx_audio_bridge_create(UInt32(clamping: scratchFrames))
            else { throw .bridgeUnavailable }
            bridge = created
            self.route = route
            self.device = device
            cyrinx_audio_bridge_attach_link(bridge, link)
            let channels = route.captureChannels
            let secondary = channels.count == 2 ? UInt32(channels[1]) : CYRINX_AUDIO_BRIDGE_NO_CHANNEL
            _ = cyrinx_audio_bridge_set_input_map(bridge, UInt32(channels[0]), secondary)
            cyrinx_audio_bridge_set_routing(bridge, route.outputChannelMask)
        }

        deinit {
            stop()
            device.relinquish()
            cyrinx_audio_bridge_destroy(bridge)
        }

        /// Starts capture and render. The link's sample clock then advances with the devices.
        public func start() throws(StreamAudioError) {
            guard !running else { return }
            // The defaults may have changed since planning: open only the devices the route names.
            do {
                guard let input = try device.defaultInput(), let output = try device.defaultOutput(),
                    Self.same(input, route.input), Self.same(output, route.output)
                else {
                    throw StreamAudioError.layoutUnavailable(
                        "the default input or output changed since the route was planned")
                }
            } catch let error as StreamAudioError {
                device.relinquish()
                throw error
            } catch {
                device.relinquish()
                throw .layoutUnavailable("\(error)")
            }
            cyrinx_audio_bridge_reset_timing(bridge)
            cyrinx_audio_bridge_arm(bridge)
            do {
                try device.start(bridge: bridge, route: route, input: true, output: true)
            } catch {
                cyrinx_audio_bridge_disarm(bridge)
                device.relinquish()
                throw error
            }
            running = true
        }

        /// Stops both directions; when it returns no callback is running or will start. On iOS
        /// the audio session is released, so other apps' audio may resume.
        public func stop() {
            guard running else { return }
            device.stop()
            cyrinx_audio_bridge_disarm(bridge)
            running = false
            device.relinquish()
        }

        private static func same(_ device: AudioDeviceDescription, _ planned: AudioDeviceDescription?) -> Bool
        {
            guard let planned else { return false }
            return device.uid == planned.uid && device.source == planned.source
                && device.sampleRate == planned.sampleRate
                && device.channelCount == planned.channelCount
        }

        /// What the real-time bridge counted so far.
        public func counters() -> StreamAudioCounters {
            var raw = cyrinx_audio_bridge_counters_t()
            cyrinx_audio_bridge_counters(bridge, &raw)
            return StreamAudioCounters(raw)
        }

        /// The latest capture and render callback anchors in the link's own sample clocks, with
        /// the latencies the platform reports. `predictedEchoOffsetSamples` is the derived offset
        /// between a rendered sample's link position and the capture position it is expected at.
        public func timing() -> StreamAudioTiming? {
            StreamAudioTiming.read(bridge: bridge, sampleRate: route.sampleRate, latency: device.latency())
        }

        /// Notice bits posted since the last call (`CYRINX_AUDIO_BRIDGE_NOTICE_*`: route 1, rate 2,
        /// overload 4, interruption 8, device lost 16). The caller decides what to do; this
        /// object does not restart itself.
        public func takeNotices() -> UInt32 { cyrinx_audio_bridge_take_notices(bridge) }

        /// True while the system holds the audio of a started link interrupted (iOS). `stop()`
        /// ends it, since the link then no longer uses audio.
        public var isInterrupted: Bool { device.interruption == .active }

        /// What the iOS audio session granted; nil on macOS.
        public func sessionReport() -> AudioSessionReport? { device.sessionReport() }
    }
#endif
