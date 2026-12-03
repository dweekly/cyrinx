internal import CCyrinxAudioBridge

#if canImport(Darwin)
    import Darwin
#endif

/// Latencies the operating system reports for the realized route. Reported values, not
/// measurements: no test in this repository has checked them against sound in air.
public struct StreamAudioLatency: Sendable, Equatable {
    /// Seconds between sound reaching the microphone and the host time of the capture callback
    /// that delivers it, as reported. nil when the platform reported nothing.
    public let inputSeconds: Double?
    /// Seconds between the host time of a render callback and its first sample leaving the
    /// speaker, as reported.
    public let outputSeconds: Double?
    /// The IO buffer duration granted, in seconds.
    public let ioBufferSeconds: Double?
    /// Where the numbers came from, for example
    /// "AVAudioSession inputLatency, outputLatency, IOBufferDuration".
    public let source: String

    public init(inputSeconds: Double?, outputSeconds: Double?, ioBufferSeconds: Double?, source: String) {
        self.inputSeconds = inputSeconds
        self.outputSeconds = outputSeconds
        self.ioBufferSeconds = ioBufferSeconds
        self.source = source
    }
}

/// The latest audio callback in one direction: where it was in the C context's sample clock and
/// when the audio system said it happened.
public struct StreamAudioTimingAnchor: Sendable, Equatable {
    /// Callbacks recorded in this direction so far.
    public let calls: UInt64
    /// Sample position of the callback's first frame: the receiver's or link's capture clock
    /// (declared gaps included), or the transmitter's or link's render clock.
    public let position: UInt64
    /// Host clock of the callback converted to seconds, nil when the audio system gave none.
    public let hostSeconds: Double?
    /// The device's sample time for the callback, when it gave one.
    public let deviceSampleTime: Double?
    public let frames: UInt32

    public init(
        calls: UInt64, position: UInt64, hostSeconds: Double?, deviceSampleTime: Double?, frames: UInt32
    ) {
        self.calls = calls
        self.position = position
        self.hostSeconds = hostSeconds
        self.deviceSampleTime = deviceSampleTime
        self.frames = frames
    }

    init?(_ raw: cyrinx_audio_bridge_anchor_t) {
        guard raw.calls > 0 else { return nil }
        self.init(
            calls: raw.calls, position: raw.position,
            hostSeconds: raw.host_time == 0 ? nil : StreamAudioTiming.hostSeconds(raw.host_time),
            deviceSampleTime: raw.has_sample_time != 0 ? raw.sample_time : nil, frames: raw.frames)
    }
}

/// Playout and capture timing of a running adapter: the latest callback anchors in each
/// direction and the latencies the platform reports. Everything here is reported or derived;
/// nothing is measured against sound in air.
public struct StreamAudioTiming: Sendable, Equatable {
    public let sampleRate: Double
    public let capture: StreamAudioTimingAnchor?
    public let render: StreamAudioTimingAnchor?
    public let latency: StreamAudioLatency?

    public init(
        sampleRate: Double, capture: StreamAudioTimingAnchor?, render: StreamAudioTimingAnchor?,
        latency: StreamAudioLatency?
    ) {
        self.sampleRate = sampleRate
        self.capture = capture
        self.render = render
        self.latency = latency
    }

    /// The capture-clock position at which a rendered sample is predicted to be heard, minus its
    /// render-clock position: render sample `n` is expected at capture position `n + d`.
    ///
    /// With render anchor (R, Hr), capture anchor (C, Hc), reported output latency Lo and input
    /// latency Li, all at rate `fs`:
    ///
    ///     d = (C - R) + (Hr - Hc) * fs + (Lo + Li) * fs
    ///
    /// It assumes both clocks advance at the nominal rate between the anchors, that the render
    /// callback's host time is when its first sample reaches the output hardware and the capture
    /// callback's host time is when its first sample left the input hardware (so the latencies
    /// add on both sides), and it ignores the acoustic path (about 3 samples per 2 cm). nil
    /// until both directions have an anchor with a host time and the latencies are known.
    /// A derived estimate, not a measurement.
    public var predictedEchoOffsetSamples: Double? {
        guard let capture, let render, let hc = capture.hostSeconds, let hr = render.hostSeconds,
            let input = latency?.inputSeconds, let output = latency?.outputSeconds
        else { return nil }
        let positions = Double(capture.position) - Double(render.position)
        return positions + (hr - hc) * sampleRate + (output + input) * sampleRate
    }

    /// Converts host-clock ticks to seconds (mach timebase on Apple platforms; nanoseconds
    /// elsewhere).
    static func hostSeconds(_ ticks: UInt64) -> Double {
        #if canImport(Darwin)
            var base = mach_timebase_info_data_t()
            mach_timebase_info(&base)
            return Double(ticks) * Double(base.numer) / Double(base.denom) / 1e9
        #else
            return Double(ticks) / 1e9
        #endif
    }

    /// Anchors read from a bridge, with the given latencies.
    static func read(bridge: OpaquePointer, sampleRate: Double, latency: StreamAudioLatency?)
        -> StreamAudioTiming?
    {
        var raw = cyrinx_audio_bridge_timing_t()
        guard cyrinx_audio_bridge_timing(bridge, &raw) == 0 else { return nil }
        return StreamAudioTiming(
            sampleRate: sampleRate, capture: StreamAudioTimingAnchor(raw.capture),
            render: StreamAudioTimingAnchor(raw.render), latency: latency)
    }
}
