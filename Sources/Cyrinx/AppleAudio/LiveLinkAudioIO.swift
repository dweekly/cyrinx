#if os(macOS)
    import CCyrinx
    internal import CCyrinxAudioBridge

    /// The Mac's default input and output devices driving one C live link (`cyrinx_link.h`).
    /// Experimental.
    ///
    /// The Core Audio callbacks call the link's real-time entry points through the C bridge, so
    /// no Swift code runs on an audio thread. Everything else on the link (commands, `service`,
    /// events) is the caller's: call it from one thread of your choosing while this object runs.
    /// The link is not owned and must outlive this object; its `channel_count` must equal
    /// `route.captureChannels.count`.
    public final class LiveLinkAudioIO {
        public let route: StreamAudioRoute
        private let device = CoreAudioDevice()
        private let bridge: OpaquePointer
        private var running = false

        /// Plans a route on the default devices at 48 kHz, refusing what they cannot do.
        public static func plan(speakers: SpeakerRouting, capture: CaptureLayout) throws(StreamAudioError)
            -> StreamAudioRoute
        {
            let probe = CoreAudioDevice()
            guard let input = try probe.defaultInput() else { throw .noDevice("input") }
            guard let output = try probe.defaultOutput() else { throw .noDevice("output") }
            return try StreamAudioRoute.plan(
                input: input, output: output,
                preferences: .init(sampleRate: 48_000, capture: capture, speakers: speakers))
        }

        public init(link: OpaquePointer, route: StreamAudioRoute, scratchFrames: Int = 4096)
            throws(StreamAudioError)
        {
            guard (1...2).contains(route.captureChannels.count),
                let created = cyrinx_audio_bridge_create(UInt32(clamping: scratchFrames))
            else { throw .bridgeUnavailable }
            bridge = created
            self.route = route
            cyrinx_audio_bridge_attach_link(bridge, link)
            let channels = route.captureChannels
            let secondary = channels.count == 2 ? UInt32(channels[1]) : CYRINX_AUDIO_BRIDGE_NO_CHANNEL
            _ = cyrinx_audio_bridge_set_input_map(bridge, UInt32(channels[0]), secondary)
            cyrinx_audio_bridge_set_routing(bridge, route.outputChannelMask)
        }

        deinit {
            stop()
            cyrinx_audio_bridge_destroy(bridge)
        }

        /// Starts capture and render. The link's sample clock then advances with the devices.
        public func start() throws(StreamAudioError) {
            guard !running else { return }
            // The defaults may have changed since planning: open only the devices the route names.
            guard let input = try device.defaultInput(), let output = try device.defaultOutput(),
                Self.same(input, route.input), Self.same(output, route.output)
            else {
                throw .layoutUnavailable("the default input or output changed since the route was planned")
            }
            cyrinx_audio_bridge_arm(bridge)
            do {
                try device.start(bridge: bridge, route: route, input: true, output: true)
            } catch {
                cyrinx_audio_bridge_disarm(bridge)
                throw error
            }
            running = true
        }

        /// Stops both devices; when it returns no callback is running or will start.
        public func stop() {
            guard running else { return }
            device.stop()
            cyrinx_audio_bridge_disarm(bridge)
            running = false
        }

        private static func same(_ device: AudioDeviceDescription, _ planned: AudioDeviceDescription?) -> Bool
        {
            guard let planned else { return false }
            return device.uid == planned.uid && device.sampleRate == planned.sampleRate
                && device.channelCount == planned.channelCount
        }

        /// What the real-time bridge counted so far.
        public func counters() -> StreamAudioCounters {
            var raw = cyrinx_audio_bridge_counters_t()
            cyrinx_audio_bridge_counters(bridge, &raw)
            return StreamAudioCounters(raw)
        }
    }
#endif
