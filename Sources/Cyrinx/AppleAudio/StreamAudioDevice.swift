#if os(macOS) || os(iOS)
    /// A device the link drives: `CoreAudioDevice` on macOS, `RemoteIOAudioDevice` on iOS; tests
    /// supply doubles. A device calls the bridge's C capture and render functions from its own
    /// threads and posts notices with `cyrinx_audio_bridge_post_notice`.
    protocol StreamAudioDevice: AnyObject {
        func defaultInput() throws(StreamAudioError) -> AudioDeviceDescription?
        func defaultOutput() throws(StreamAudioError) -> AudioDeviceDescription?
        /// Starts IO for the planned route. `bridge` is the pump's C bridge.
        func start(bridge: OpaquePointer, route: StreamAudioRoute, input: Bool, output: Bool)
            throws(StreamAudioError)
        /// Stops IO. When it returns no capture or render call is in progress or will start.
        func stop()
        /// True while the system holds audio interrupted.
        var isInterrupted: Bool { get }
        /// Whether IO should restart when an interruption ends (iOS: the system's should-resume
        /// hint). A link that does not resume stays `interrupted` until the caller starts it.
        var resumesAfterInterruption: Bool { get }
        /// Latencies the platform reports for the running route, if any.
        func latency() -> StreamAudioLatency?
        /// What the iOS audio session granted; nil on macOS.
        func sessionReport() -> AudioSessionReport?
        /// Gives up any system audio resource kept between stop and start (iOS: deactivates the
        /// audio session so other apps' audio may resume). Called when the caller stops or closes
        /// the link, not on internal restarts.
        func relinquish()
    }

    extension StreamAudioDevice {
        var resumesAfterInterruption: Bool { true }
        func latency() -> StreamAudioLatency? { nil }
        func sessionReport() -> AudioSessionReport? { nil }
        func relinquish() {}
    }
#endif
