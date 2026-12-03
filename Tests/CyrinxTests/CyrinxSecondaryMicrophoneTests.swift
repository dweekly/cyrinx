import CCyrinx
import Foundation
import Testing

/// A dead or weak primary microphone (docs/research/decoder-defect-tests-2026-12-02.md, claim 2;
/// issue #143). The decoder synchronizes on one input and compares that input alone with both
/// combined; with two inputs it now also synchronizes on the secondary and keeps that decode when
/// its held-out pilots are clearly better, and says so in the result.
@Suite struct CyrinxSecondaryMicrophoneTests {
    static let lead = 3000
    static let tail = 8000

    /// How one microphone hears the frame.
    struct Mic {
        var gain: Float
        var delay = 0
        var silent = false
    }

    struct Made {
        var payload: [UInt8]
        var first: [Float]
        var second: [Float]
    }

    /// One frame of `id`, as two channels: each a scaled, delayed copy plus its own white noise
    /// 30 dB below the frame (none when `silent`).
    static func capture(_ id: UInt32, primary: Mic, secondary: Mic, seed: UInt32) throws -> Made {
        var profile = C3V2.emptyProfile()
        try #require(cyrinx_profile_v2_get_by_id_all(id, &profile) == CYRINX_STATUS_OK)
        let sizes = try #require(C3V2.sizes(profile))
        let payload = C3V2.varied(sizes.payloadBytes, seed: seed)
        let wave = try #require(C3V2.encode(profile, payload: payload))
        let power = wave.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(wave.count)
        let sigma = Float((power / 1000).squareRoot())
        var rng = DeskChannel.SplitMix(UInt64(seed) &* 31 &+ UInt64(id))
        let count = lead + wave.count + tail
        func channel(_ mic: Mic) -> [Float] {
            var out = [Float](repeating: 0, count: count)
            for index in wave.indices { out[lead + mic.delay + index] += mic.gain * wave[index] }
            if !mic.silent {
                for index in out.indices { out[index] += sigma * Float(rng.gaussian()) }
            }
            return out
        }
        return Made(payload: payload, first: channel(primary), second: channel(secondary))
    }

    static func profile(_ id: UInt32) throws -> cyrinx_profile_v2_t {
        var profile = C3V2.emptyProfile()
        try #require(cyrinx_profile_v2_get_by_id_all(id, &profile) == CYRINX_STATUS_OK)
        return profile
    }

    struct Case: CustomStringConvertible, Sendable {
        var name: String
        var primaryGain: Float
        var primaryDelay: Int
        var silent: Bool
        var secondaryDelay: Int
        var description: String { name }
    }

    // swiftlint:disable trailing_comma
    static let cases = [
        Case(name: "primary silent", primaryGain: 0, primaryDelay: 0, silent: true, secondaryDelay: 0),
        Case(name: "primary noise only", primaryGain: 0, primaryDelay: 0, silent: false, secondaryDelay: 0),
        Case(name: "primary -20 dB", primaryGain: 0.1, primaryDelay: 0, silent: false, secondaryDelay: 0),
        Case(name: "primary -40 dB", primaryGain: 0.01, primaryDelay: 0, silent: false, secondaryDelay: 0),
        Case(
            name: "primary -40 dB, secondary 100 late", primaryGain: 0.01, primaryDelay: 0, silent: false,
            secondaryDelay: 100),
        Case(name: "primary 100 late", primaryGain: 1, primaryDelay: 100, silent: false, secondaryDelay: 0),
    ]
    // swiftlint:enable trailing_comma

    /// Released (8) and clock-corrected (13) receivers: every block, whatever the primary carries,
    /// when the secondary carries the frame at 30 dB.
    @Test(arguments: [UInt32(8), 13], cases)
    func secondaryAloneCarriesTheFrame(id: UInt32, item: Case) throws {
        let profile = try Self.profile(id)
        let made = try Self.capture(
            id, primary: Mic(gain: item.primaryGain, delay: item.primaryDelay, silent: item.silent),
            secondary: Mic(gain: 1, delay: item.secondaryDelay), seed: 143)
        let decision = try #require(SRX.batch(profile, primary: made.first, secondary: made.second))
        #expect(decision.status == CYRINX_STATUS_OK, "profile \(id), \(item.name)")
        #expect(decision.payload == made.payload, "profile \(id), \(item.name): \(decision.blocksOk) blocks")
        print(
            "profile \(id), \(item.name): \(decision.blocksOk) blocks, receiver \(decision.receiver), "
                + "reason \(decision.reason)")
    }

    /// A silent primary is reported as the secondary alone, with its own reason.
    @Test(arguments: [UInt32(8), 13])
    func silentPrimaryIsReportedAsSecondary(id: UInt32) throws {
        let profile = try Self.profile(id)
        let made = try Self.capture(id, primary: Mic(gain: 0, silent: true), secondary: Mic(gain: 1), seed: 7)
        let decision = try #require(SRX.batch(profile, primary: made.first, secondary: made.second))
        if id == 8 {
            // Profile 8's guard is too short for a window timed on silence to hold the frame, so
            // only the secondary-synchronized decode finds it.
            #expect(decision.receiver == UInt32(CYRINX_BULK_DIVERSITY_SECONDARY))
            #expect(decision.reason == UInt32(CYRINX_BULK_AUTO_REASON_SECONDARY_IMPROVED))
        }
        #expect(decision.payload == made.payload)
    }

    /// Swapping the two channels of a capture gives the same bytes either way.
    @Test(arguments: [UInt32(8), 13])
    func swappedChannelsDecodeAlike(id: UInt32) throws {
        let profile = try Self.profile(id)
        let made = try Self.capture(id, primary: Mic(gain: 0), secondary: Mic(gain: 1), seed: 11)
        let forward = try #require(SRX.batch(profile, primary: made.first, secondary: made.second))
        let swapped = try #require(SRX.batch(profile, primary: made.second, secondary: made.first))
        #expect(forward.payload == made.payload && swapped.payload == made.payload)
    }

    /// The control: two healthy channels keep the choice the released policy makes (primary or
    /// combined, synchronized on the primary), so a capture both channels carry decodes as before.
    @Test(arguments: [UInt32(8), 13])
    func healthyChannelsKeepTheReleasedChoice(id: UInt32) throws {
        let profile = try Self.profile(id)
        let made = try Self.capture(id, primary: Mic(gain: 1), secondary: Mic(gain: 0.6), seed: 21)
        let decision = try #require(SRX.batch(profile, primary: made.first, secondary: made.second))
        #expect(decision.payload == made.payload)
        #expect(
            [CYRINX_BULK_AUTO_REASON_MRC_IMPROVED, CYRINX_BULK_AUTO_REASON_PRIMARY_MARGIN_NOT_MET].map(
                UInt32.init
            )
            .contains(decision.reason), "reason \(decision.reason)")
    }

    /// The streaming receiver detects on either channel and decodes with the batch decoder, so a
    /// frame only the secondary carries is delivered whole and reported as the secondary's.
    @Test(arguments: [UInt32(8), 13])
    func streamingReceiverDeliversAFrameOnlyTheSecondaryCarries(id: UInt32) throws {
        let profile = try Self.profile(id)
        let made = try Self.capture(
            id, primary: Mic(gain: 0, silent: true), secondary: Mic(gain: 1), seed: 31)
        var interleaved = [Float](repeating: 0, count: made.first.count * 2)
        for index in made.first.indices {
            interleaved[2 * index] = made.first[index]
            interleaved[2 * index + 1] = made.second[index]
        }
        let sizes = try #require(C3V2.sizes(profile))
        let capture = SRX.Capture(
            channels: 2, interleaved: interleaved, frameStarts: [Self.lead], frameSamples: sizes.frameSamples,
            payloads: [made.payload])
        let rx = try #require(SRX.receiver(profile, for: capture))
        let frames = SRX.feed(rx, capture, chunks: SRX.randomChunks(total: capture.sampleFrames, seed: 5))
            .compactMap(\.frame)
        try #require(frames.count == 1, "\(frames.count) frames")
        #expect(frames[0].decision.payload == made.payload, "\(frames[0].decision.blocksOk) blocks")
    }
}
