/// Which loudspeakers carry the transmitted signal. The other output channels get silence.
///
/// The default is `.both`. On 2026-11-30 one phone at the acoustic bench decoded cleanly from a
/// Mac's right speaker alone and failed from its left speaker alone, so callers who know their
/// geometry should choose explicitly.
public enum SpeakerRouting: String, Sendable, CaseIterable {
    case left
    case right
    case both

    public static let `default` = SpeakerRouting.both
}

/// Which input channels feed the receiver.
public enum CaptureLayout: String, Sendable, CaseIterable {
    /// The device's stereo pair when it has two or more input channels, otherwise its one
    /// channel. The choice is reported in the route.
    case automatic
    /// The first channel of the device's stereo pair (or its only channel).
    case mono
    /// The device's stereo pair, primary first; refused on a one-channel device.
    case stereo
}

/// One audio device as Core Audio (or a test double) describes it.
public struct AudioDeviceDescription: Sendable, Equatable {
    public let name: String
    public let uid: String
    /// The device's nominal sample rate.
    public let sampleRate: Double
    /// Channels in this direction.
    public let channelCount: Int
    /// The device's preferred stereo pair, 0-based (left, right), when it reports one.
    public let stereoChannels: [Int]
    /// Core Audio transport type as text, for example "built-in" or "usb".
    public let transport: String
    /// The microphone's data source and pattern (iOS), which the port's uid does not tell apart.
    var source: String?

    public init(
        name: String, uid: String, sampleRate: Double, channelCount: Int, stereoChannels: [Int],
        transport: String
    ) {
        self.name = name
        self.uid = uid
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.stereoChannels = stereoChannels
        self.transport = transport
    }

    /// The (left, right) pair: the reported one if valid, else channels 0 and 1, else nil.
    var stereoPair: (Int, Int)? {
        if stereoChannels.count == 2, stereoChannels.allSatisfy({ $0 >= 0 && $0 < channelCount }),
            stereoChannels[0] != stereoChannels[1]
        {
            return (stereoChannels[0], stereoChannels[1])
        }
        return channelCount >= 2 ? (0, 1) : nil
    }
}

/// The realized route of a link: devices, the channels used, and any resampling.
public struct StreamAudioRoute: Sendable, Equatable {
    public let input: AudioDeviceDescription?
    public let output: AudioDeviceDescription?
    /// Rate the C contexts run at (the profile rate).
    public let sampleRate: Double
    /// Device input channels feeding the receiver, primary first.
    public let captureChannels: [Int]
    /// Device output channels carrying the signal.
    public let speakerChannels: [Int]
    public let speakers: SpeakerRouting
    /// The output device rate when the output is resampled from `sampleRate`, else nil.
    public let outputResampledTo: Double?

    public init(
        input: AudioDeviceDescription?, output: AudioDeviceDescription?, sampleRate: Double,
        captureChannels: [Int], speakerChannels: [Int], speakers: SpeakerRouting, outputResampledTo: Double?
    ) {
        self.input = input
        self.output = output
        self.sampleRate = sampleRate
        self.captureChannels = captureChannels
        self.speakerChannels = speakerChannels
        self.speakers = speakers
        self.outputResampledTo = outputResampledTo
    }

    /// The routing mask for `speakerChannels`.
    public var outputChannelMask: UInt32 {
        speakerChannels.reduce(UInt32(0)) { $0 | (UInt32(1) << UInt32($1)) }
    }

    /// One line for logs: devices, rates, channels and resampling.
    public var summary: String {
        var parts: [String] = []
        if let input {
            parts.append(
                "input=\"\(input.name)\" uid=\(input.uid) transport=\(input.transport) "
                    + "rate=\(Int(input.sampleRate)) channels=\(input.channelCount) "
                    + "stereo=\(input.stereoChannels) capture=\(captureChannels)")
        }
        if let output {
            parts.append(
                "output=\"\(output.name)\" uid=\(output.uid) transport=\(output.transport) "
                    + "rate=\(Int(output.sampleRate)) channels=\(output.channelCount) "
                    + "stereo=\(output.stereoChannels) speakers=\(speakers.rawValue) "
                    + "speakerChannels=\(speakerChannels)")
        }
        parts.append("contextRate=\(Int(sampleRate))")
        if let outputResampledTo {
            parts.append("resampling=output \(Int(sampleRate))->\(Int(outputResampledTo)) by Core Audio")
        } else {
            parts.append("resampling=none")
        }
        return parts.joined(separator: " ")
    }

    /// What a caller asks of a route.
    public struct Preferences: Sendable, Equatable {
        /// Rate the C contexts run at; every registered profile uses 48 kHz.
        public var sampleRate: Double
        public var capture: CaptureLayout
        public var speakers: SpeakerRouting
        /// Let Core Audio resample the output when the output device runs at another rate.
        public var allowOutputResampling: Bool

        public init(
            sampleRate: Double = 48_000, capture: CaptureLayout = .automatic,
            speakers: SpeakerRouting = .default,
            allowOutputResampling: Bool = false
        ) {
            self.sampleRate = sampleRate
            self.capture = capture
            self.speakers = speakers
            self.allowOutputResampling = allowOutputResampling
        }
    }

    /// Plans a route from device descriptions, refusing rather than silently adapting: a rate
    /// mismatch without permission, a stereo request on a mono device, or a single speaker on a
    /// one-channel output.
    public static func plan(
        input: AudioDeviceDescription?, output: AudioDeviceDescription?, preferences: Preferences
    ) throws(StreamAudioError) -> StreamAudioRoute {
        let captureChannels = try input.map { device throws(StreamAudioError) in
            try Self.captureChannels(device, preferences)
        }
        let speakers = try output.map { device throws(StreamAudioError) in
            try Self.speakerChannels(device, preferences)
        }
        return StreamAudioRoute(
            input: input, output: output, sampleRate: preferences.sampleRate,
            captureChannels: captureChannels ?? [],
            speakerChannels: speakers?.channels ?? [], speakers: preferences.speakers,
            outputResampledTo: speakers?.resampledTo)
    }

    private static func captureChannels(_ input: AudioDeviceDescription, _ preferences: Preferences)
        throws(StreamAudioError) -> [Int]
    {
        guard input.sampleRate == preferences.sampleRate else {
            throw .sampleRateMismatch(
                direction: "input", device: input.sampleRate, required: preferences.sampleRate)
        }
        guard input.channelCount >= 1 else { throw .layoutUnavailable("input has no channels") }
        let pair = input.stereoPair
        switch preferences.capture {
        case .automatic: return pair.map { [$0.0, $0.1] } ?? [0]
        case .mono: return [pair?.0 ?? 0]
        case .stereo:
            guard let pair else {
                throw .layoutUnavailable("stereo capture needs two input channels; device has 1")
            }
            return [pair.0, pair.1]
        }
    }

    private static func speakerChannels(_ output: AudioDeviceDescription, _ preferences: Preferences)
        throws(StreamAudioError) -> (channels: [Int], resampledTo: Double?)
    {
        var resampledTo: Double?
        if output.sampleRate != preferences.sampleRate {
            guard preferences.allowOutputResampling else {
                throw .sampleRateMismatch(
                    direction: "output", device: output.sampleRate, required: preferences.sampleRate)
            }
            resampledTo = output.sampleRate
        }
        guard output.channelCount >= 1, output.channelCount <= 32 else {
            throw .layoutUnavailable("output has \(output.channelCount) channels; 1 to 32 supported")
        }
        guard let pair = output.stereoPair else {
            guard preferences.speakers == .both else {
                throw .layoutUnavailable(
                    "\(preferences.speakers.rawValue) speaker needs a stereo output; device has 1")
            }
            return ([0], resampledTo)
        }
        switch preferences.speakers {
        case .left: return ([pair.0], resampledTo)
        case .right: return ([pair.1], resampledTo)
        case .both: return ([pair.0, pair.1], resampledTo)
        }
    }
}
