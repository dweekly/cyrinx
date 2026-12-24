#if os(macOS) || os(iOS)
    /// An interruption by the system, as the link that lost its audio to it sees it.
    enum StreamAudioInterruption: Equatable, Sendable {
        case none
        case active
        /// `resume` is the system's hint; without it the link waits for the caller.
        case ended(resume: Bool)
    }

    /// A device the link drives: `CoreAudioDevice` on macOS, `SessionAudioDevice` on iOS; tests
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
        /// The interruption that took this device's audio away, until it starts again.
        var interruption: StreamAudioInterruption { get }
        /// Whether an interruption is in progress, or began since the device last began to acquire
        /// its audio, so that a failure to start is the interruption's doing.
        var interruptedWhileStarting: Bool { get }
        /// Latencies the platform reports for the running route, if any.
        func latency() -> StreamAudioLatency?
        /// What the iOS audio session granted; nil on macOS.
        func sessionReport() -> AudioSessionReport?
        /// Gives the audio session back (iOS) but keeps reporting its events, so that a link that
        /// could not restart hears when an interruption ends. IO is stopped.
        func release()
        /// Gives up any system audio resource kept between stop and start (iOS: deactivates the
        /// audio session so other apps' audio may resume). Called when the caller stops or closes
        /// the link, not on internal restarts.
        func relinquish()
    }

    extension StreamAudioDevice {
        var interruption: StreamAudioInterruption { .none }
        var interruptedWhileStarting: Bool { false }
        func release() {}
        func latency() -> StreamAudioLatency? { nil }
        func sessionReport() -> AudioSessionReport? { nil }
        func relinquish() {}
    }
#endif
