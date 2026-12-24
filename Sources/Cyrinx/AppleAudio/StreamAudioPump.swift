import CCyrinx
internal import CCyrinxAudioBridge

/// A failure of the audio adapter. C status codes and Core Audio `OSStatus` values are carried
/// unchanged.
public enum StreamAudioError: Error, Equatable, Sendable {
    /// A streaming C context failed.
    case stream(StreamStatusError)
    /// The real-time bridge could not be allocated.
    case bridgeUnavailable
    /// A configuration change was attempted while the bridge was armed or a callback was running.
    case busy
    /// The receiver expects `receiver` channels but the input map supplies `mapped`.
    case channelMismatch(receiver: Int, mapped: Int)
    /// The operation needs a transmitter or receiver the pump was built without.
    case notConfigured(String)
    /// No default device exists in this direction ("input" or "output").
    case noDevice(String)
    /// The device runs at `device` Hz but the contexts need `required` Hz, and resampling was
    /// not allowed.
    case sampleRateMismatch(direction: String, device: Double, required: Double)
    /// Resampling in this direction is not implemented.
    case resamplingUnsupported(String)
    /// The device does not have the channels the requested layout or routing needs.
    case layoutUnavailable(String)
    /// A Core Audio call failed.
    case coreAudio(call: String, status: Int32)
    case notRunning
    /// An audio session call (iOS `AVAudioSession`) failed, or the session did not grant what
    /// capture or playback needs. `call` names the step; `message` is the system's error text or
    /// what was granted instead.
    case audioSession(call: String, message: String)
    /// The user has not granted access the link needs ("microphone").
    case permissionDenied(String)
}

/// What the real-time bridge counted. Each value is exact; together they are not one instant.
public struct StreamAudioCounters: Sendable, Equatable {
    public let captureCallbacks: UInt64
    public let captureFrames: UInt64
    /// Frames delivered while the bridge was disarmed, declared to the receiver as a gap.
    public let captureDisarmedFrames: UInt64
    /// Capture calls in which the receiver's ingress ring was full.
    public let captureOverflowCalls: UInt64
    /// Forward jumps of the device clock: frames the device lost.
    public let captureTimestampGaps: UInt64
    public let captureTimestampGapFrames: UInt64
    /// The device clock went backwards or overlapped (declared as a zero-length break).
    public let captureTimestampBacksteps: UInt64
    /// Continuity breaks declared on request, for example after a route change.
    public let captureBreaks: UInt64
    /// Calls whose samples could not be read, declared missing.
    public let captureDroppedCalls: UInt64
    public let captureDeviceErrors: UInt64
    /// Samples at or beyond full scale, per receiver channel (primary, secondary).
    public let captureClippedSamples: [UInt64]
    public let captureNonfiniteSamples: UInt64
    /// Stereo calls whose two channels were bit-identical: a duplicated, not a second,
    /// microphone.
    public let captureDuplicatedCalls: UInt64
    public let captureMaxFrames: UInt64
    public let renderCallbacks: UInt64
    public let renderFrames: UInt64
    /// Frames rendered as silence because the bridge was disarmed or had no transmitter.
    public let renderSilentFrames: UInt64
    public let renderErrors: UInt64
    /// Transmitter samples beyond full scale.
    public let renderClippedSamples: UInt64
    public let renderMaxFrames: UInt64
    public let noticesPosted: UInt64

    init(_ raw: cyrinx_audio_bridge_counters_t) {
        captureCallbacks = raw.capture_callbacks
        captureFrames = raw.capture_frames
        captureDisarmedFrames = raw.capture_disarmed_frames
        captureOverflowCalls = raw.capture_overflow_calls
        captureTimestampGaps = raw.capture_timestamp_gaps
        captureTimestampGapFrames = raw.capture_timestamp_gap_frames
        captureTimestampBacksteps = raw.capture_timestamp_backsteps
        captureBreaks = raw.capture_breaks
        captureDroppedCalls = raw.capture_dropped_calls
        captureDeviceErrors = raw.capture_device_errors
        captureClippedSamples = [raw.capture_clipped_samples.0, raw.capture_clipped_samples.1]
        captureNonfiniteSamples = raw.capture_nonfinite_samples
        captureDuplicatedCalls = raw.capture_duplicated_calls
        captureMaxFrames = raw.capture_max_frames
        renderCallbacks = raw.render_callbacks
        renderFrames = raw.render_frames
        renderSilentFrames = raw.render_silent_frames
        renderErrors = raw.render_errors
        renderClippedSamples = raw.render_clipped_samples
        renderMaxFrames = raw.render_max_frames
        noticesPosted = raw.notices_posted
    }
}

/// Something the adapter reports, in the order the worker observed it.
public enum StreamAudioEvent: Sendable, Equatable {
    /// A frame the C receiver decoded.
    case frame(StreamReceiver.Frame)
    /// A discontinuity in the captured input.
    case gap(StreamReceiver.Gap)
    /// A transmitter event: accepted, first/final sample handed to the output, completed,
    /// cancelled.
    case transmit(StreamTransmitter.Event)
    /// A lifecycle transition of a device-backed link.
    case state(StreamAudioState)
    /// The device route was re-read after the system reported a change.
    case routeChanged(StreamAudioRoute)
    /// The device reported a processor overload. Lost input appears as a `gap`.
    case overload
}

/// Lifecycle of a device-backed link.
public enum StreamAudioState: Sendable, Equatable {
    case idle
    case running
    /// The system interrupted audio; the link resumes when the interruption ends.
    case interrupted
    case stopped
    /// The link stopped itself; the string says why.
    case failed(String)
    case closed
}

/// The adapter core: the C streaming receiver and transmitter joined to the real-time bridge an
/// audio callback calls. Portable; it touches no audio API. Experimental.
///
/// The object is not `Sendable`. Its owner plays the control and worker roles: it configures,
/// arms, calls `service()` and `send(_:profile:)`. `capture` and `render` are the real-time
/// entry points; a device driver calls the same C functions from its callbacks (see
/// docs/APPLE_AUDIO.md), and an application that supplies its own PCM source and sink may call
/// these methods from one capture thread and one render thread it owns.
public final class StreamAudioPump {
    let bridge: OpaquePointer
    private let receiver: StreamReceiver?
    private let transmitter: StreamTransmitter?
    private var inputChannels: [Int]

    /// `scratchFrames` sizes the bridge's copy buffers; callbacks of any length are accepted
    /// and copied in pieces of at most this many frames.
    public init(receiver: StreamReceiver?, transmitter: StreamTransmitter?, scratchFrames: Int = 4_096)
        throws(StreamAudioError)
    {
        guard scratchFrames > 0, scratchFrames <= 1 << 20,
            let bridge = cyrinx_audio_bridge_create(UInt32(scratchFrames))
        else { throw .bridgeUnavailable }
        self.bridge = bridge
        self.receiver = receiver
        self.transmitter = transmitter
        inputChannels = receiver.map { Array(0..<Int($0.configuration.channelCount)) } ?? [0]
        cyrinx_audio_bridge_attach_rx(bridge, receiver?.context)
        cyrinx_audio_bridge_attach_tx(bridge, transmitter?.context)
        if let receiver, receiver.configuration.channelCount == 2 {
            _ = cyrinx_audio_bridge_set_input_map(bridge, 0, 1)
        }
    }

    deinit {
        cyrinx_audio_bridge_disarm(bridge)
        cyrinx_audio_bridge_destroy(bridge)
    }

    public var hasReceiver: Bool { receiver != nil }
    public var hasTransmitter: Bool { transmitter != nil }
    /// The receiver's profile, when there is a receiver.
    public var receiveProfile: BatchPHY.Profile? { receiver?.profile }

    /// Capture and render calls in progress right now.
    public var activeCalls: Int { Int(cyrinx_audio_bridge_active_calls(bridge)) }

    /// Device channels (0-based) feeding the receiver's primary and, for stereo, secondary
    /// channel.
    public var inputChannelMap: [Int] { inputChannels }

    /// Chooses the device channels that feed the receiver. Only while disarmed.
    public func setInputChannels(_ channels: [Int]) throws(StreamAudioError) {
        guard !isArmed, activeCalls == 0 else { throw .busy }
        let expected = Int(receiver?.configuration.channelCount ?? 1)
        guard channels.count == expected, channels.allSatisfy({ $0 >= 0 && $0 < 1 << 16 }) else {
            throw .channelMismatch(receiver: expected, mapped: channels.count)
        }
        let secondary = channels.count == 2 ? UInt32(channels[1]) : CYRINX_AUDIO_BRIDGE_NO_CHANNEL
        _ = cyrinx_audio_bridge_set_input_map(bridge, UInt32(channels[0]), secondary)
        inputChannels = channels
    }

    /// Output channels (bit c is channel c, 0-based) that carry the transmitter's signal; the
    /// others get silence. Takes effect at the next render call.
    public var outputChannelMask: UInt32 {
        get { cyrinx_audio_bridge_routing(bridge) }
        set { cyrinx_audio_bridge_set_routing(bridge, newValue) }
    }

    public private(set) var isArmed = false

    /// Starts feeding capture into the receiver and rendering the transmitter.
    public func arm() {
        cyrinx_audio_bridge_arm(bridge)
        isArmed = true
    }

    /// Capture is dropped (and declared as a gap once re-armed); render writes silence.
    public func disarm() {
        cyrinx_audio_bridge_disarm(bridge)
        isArmed = false
    }

    /// The next capture call declares a zero-length break before its samples.
    public func requestBreak() { cyrinx_audio_bridge_request_break(bridge) }

    /// Forgets the timing anchors, so timing never pairs anchors from two runs of a device. Only
    /// while no capture or render call can run; the sample positions are kept.
    func resetTiming() { cyrinx_audio_bridge_reset_timing(bridge) }

    /// The next capture comes from another device, whose sample times cannot be compared with the
    /// last one's. Only while no capture call can run.
    func forgetDeviceTime() { cyrinx_audio_bridge_forget_device_time(bridge) }

    /// Real-time capture entry: `channels` holds one buffer of `frameCount` samples per device
    /// channel. `sampleTime` is the device time of the first frame when the source has one; a
    /// forward jump is declared as missing frames. Returns false when samples were lost.
    @discardableResult
    public func capture(
        _ channels: UnsafeBufferPointer<UnsafePointer<Float>?>, frameCount: Int, sampleTime: Double? = nil
    ) -> Bool {
        cyrinx_audio_bridge_capture(
            bridge, channels.baseAddress, UInt32(channels.count), frameCount, sampleTime ?? 0,
            sampleTime == nil ? 0 : 1) == 0
    }

    /// Real-time render entry: writes `frameCount` samples to each buffer. Returns false when
    /// silence was written for want of an armed transmitter.
    @discardableResult
    public func render(_ channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>?>, frameCount: Int) -> Bool
    {
        cyrinx_audio_bridge_render(bridge, channels.baseAddress, UInt32(channels.count), frameCount) == 0
    }

    /// Worker step: runs the receiver until it has consumed what was captured, drains its
    /// events, prepares queued messages and drains transmitter events. Decoding happens here.
    public func service() throws(StreamAudioError) -> [StreamAudioEvent] {
        var events: [StreamAudioEvent] = []
        do {
            if let receiver { try Self.service(receiver, into: &events) }
            if let transmitter { try Self.service(transmitter, into: &events) }
        } catch {
            throw .stream(error)
        }
        return events
    }

    /// The last worker step once capture has ended: a frame whose end was captured is decoded now
    /// instead of waiting for the samples after it. The receiver learns of the end from a zero-length
    /// gap, which is left out of the events, so `sequence` skips one number here.
    func finishCapture() throws(StreamAudioError) -> [StreamAudioEvent] {
        var events = try service()
        guard let receiver, !isArmed, activeCalls == 0 else { return events }
        let end: UInt64
        do {
            end = try receiver.snapshot().producerPosition
            _ = try receiver.declareGap(missingFrames: 0)
        } catch { throw .stream(error) }
        events += try service().filter { event in
            if case .gap(let gap) = event { gap.startSample != end || gap.endSample != end } else { true }
        }
        return events
    }

    /// Cancels every unfinished message and returns the events. Only while no render call can run.
    func cancelMessages() throws(StreamAudioError) -> [StreamAudioEvent] {
        guard let transmitter else { return [] }
        do { try transmitter.reset() } catch { throw .stream(error) }
        return try service()
    }

    private static func service(_ receiver: StreamReceiver, into events: inout [StreamAudioEvent])
        throws(StreamStatusError)
    {
        while true {
            let outcome = try receiver.process()
            while let event = try receiver.drain() {
                switch event {
                case .frame(let frame): events.append(.frame(frame))
                case .gap(let gap): events.append(.gap(gap))
                }
            }
            if outcome == .consumedAll { return }
        }
    }

    private static func service(_ transmitter: StreamTransmitter, into events: inout [StreamAudioEvent])
        throws(StreamStatusError)
    {
        while let event = try transmitter.nextEvent() { events.append(.transmit(event)) }
        while case .prepared = try transmitter.prepare() {}
        while let event = try transmitter.nextEvent() { events.append(.transmit(event)) }
    }

    /// Queues one message for transmission and returns its handle.
    public func send(_ payload: [UInt8], profile: BatchPHY.Profile) throws(StreamAudioError) -> UInt64 {
        guard let transmitter else { throw .notConfigured("transmitter") }
        do { return try transmitter.enqueue(payload, profile: profile) } catch { throw .stream(error) }
    }

    public func cancel(_ message: UInt64) throws(StreamAudioError) {
        guard let transmitter else { throw .notConfigured("transmitter") }
        do { try transmitter.cancel(message) } catch { throw .stream(error) }
    }

    public func counters() -> StreamAudioCounters {
        var raw = cyrinx_audio_bridge_counters_t()
        cyrinx_audio_bridge_counters(bridge, &raw)
        return StreamAudioCounters(raw)
    }

    /// The latest capture and render callback anchors, with `latency` attached (see
    /// `StreamAudioTiming`). nil only when a consistent copy could not be read.
    public func timing(sampleRate: Double = 48_000, latency: StreamAudioLatency? = nil) -> StreamAudioTiming?
    {
        StreamAudioTiming.read(bridge: bridge, sampleRate: sampleRate, latency: latency)
    }

    public func receiverSnapshot() throws(StreamAudioError) -> StreamReceiver.Snapshot? {
        do { return try receiver?.snapshot() } catch { throw .stream(error) }
    }

    public func transmitterSnapshot() throws(StreamAudioError) -> StreamTransmitter.Snapshot? {
        do { return try transmitter?.snapshot() } catch { throw .stream(error) }
    }

    /// Notice bits posted by listeners since the last call (`CYRINX_AUDIO_BRIDGE_NOTICE_*`).
    func takeNotices() -> UInt32 { cyrinx_audio_bridge_take_notices(bridge) }

    /// How many overload notices were posted since the last call; the bits above hold only one.
    func takeOverloads() -> Int { Int(cyrinx_audio_bridge_take_overloads(bridge)) }
}
