import CCyrinx
import Foundation
import Testing

/// A reflection stronger than the direct path (docs/research/decoder-defect-tests-2026-12-02.md,
/// claim 1). The decoder times its FFT window from a correlation peak; when the strongest peak is
/// a late arrival, a window placed on it reads the direct path's next symbol, which no guard
/// length removes. These frames pass through a noiseless two-tap channel, direct path at lag 0
/// and the stronger copy at `lag`, with every arrival inside the profile's guard, so a decoder
/// timed to the earliest arrival has the whole frame.
@Suite struct CyrinxReflectionLockTests {
    static let lead = 3000
    static let tail = 12000

    /// `wave` through taps (gain, lag), with `lead` samples of silence before and `tail` plus the
    /// longest lag after.
    static func twoTap(_ wave: [Float], taps: [(Float, Int)], lead: Int = CyrinxReflectionLockTests.lead)
        -> [Float]
    {
        let longest = taps.map(\.1).max() ?? 0
        var out = [Float](repeating: 0, count: lead + wave.count + tail + longest)
        for (gain, lag) in taps {
            for index in wave.indices { out[lead + lag + index] += gain * wave[index] }
        }
        return out
    }

    static func profile(_ id: UInt32) throws -> cyrinx_profile_v2_t {
        var profile = C3V2.emptyProfile()
        try #require(cyrinx_profile_v2_get_by_id_all(id, &profile) == CYRINX_STATUS_OK)
        return profile
    }

    /// Blocks whose CRC passed and whose bytes are the transmitted ones.
    static func verified(_ decoded: C3V2.Decoded, _ payload: [UInt8]) -> Int {
        guard decoded.status == CYRINX_STATUS_OK else { return 0 }
        let block = Int(CYRINX_BULK_CRC_BLOCK)
        return decoded.mask.indices.filter { index in
            decoded.mask[index] == 1
                && decoded.payload[index * block..<(index + 1) * block]
                    == payload[index * block..<(index + 1) * block]
        }.count
    }

    /// Verified blocks and the block count for one frame of profile `id` through `taps`.
    static func decodeThrough(_ id: UInt32, taps: [(Float, Int)], seed: UInt32) throws -> (Int, Int) {
        let profile = try profile(id)
        let sizes = try #require(C3V2.sizes(profile))
        let payload = C3V2.varied(sizes.payloadBytes, seed: seed)
        let wave = try #require(C3V2.encode(profile, payload: payload))
        let decoded = try #require(C3V2.decode(profile, samples: twoTap(wave, taps: taps)))
        return (verified(decoded, payload), sizes.blocks)
    }

    /// The reviewer's case: profile 13 (guard 8192 samples), direct path 0.8, a 1.0 reflection
    /// 1000 samples later. Before the fix this decoded 0 of 32 blocks.
    @Test func longGuardFrameSurvivesAStrongerReflectionInsideTheGuard() throws {
        let (ok, total) = try Self.decodeThrough(13, taps: [(0.8, 0), (1.0, 1000)], seed: 13)
        #expect(ok == total, "\(ok) of \(total)")
    }

    /// The direct path's chirp starting at the capture's first sample (review of #231): the
    /// look-back includes lag 0, so the capture decodes as it does with one sample of silence first.
    @Test func directPathAtTheFirstSampleIsTaken() throws {
        let profile = try Self.profile(13)
        let sizes = try #require(C3V2.sizes(profile))
        let payload = C3V2.varied(sizes.payloadBytes, seed: 230)
        let wave = try #require(C3V2.encode(profile, payload: payload))
        for lead in [0, 1] {
            let decoded = try #require(
                C3V2.decode(profile, samples: Self.twoTap(wave, taps: [(0.8, 0), (1.0, 1000)], lead: lead)))
            let ok = Self.verified(decoded, payload)
            #expect(ok == sizes.blocks, "lead \(lead): \(ok) of \(sizes.blocks)")
        }
    }

    struct Case: CustomStringConvertible, Sendable {
        var id: UInt32
        var lags: [Int]
        var description: String { "profile \(id)" }
    }

    /// Every lag is at most the guard less the decoder's 24-sample back-off, so the earliest
    /// arrival and the reflection both start inside the guard of a window timed to the direct path.
    static let longGuardLags = [100, 400, 1000, 2000, 4000]
    static let cases =
        [Case(id: 2, lags: [50, 100, 200])]
        + [UInt32(11), 12].map {
            Case(id: $0, lags: longGuardLags)
        } + [Case(id: 13, lags: longGuardLags + [8000])]

    /// Streaming cases: lags inside and beyond the receiver's 256-sample window lead and its
    /// 512-lag peak search.
    static let streamIDs: [UInt32] = [13, 13, 12, 2, 13, 13, 13, 12, 13, 2]
    static let streamLags = [1000, 400, 300, 100, 300, 500, 511, 2000, 4000, 200]

    /// Direct path 0.6 or 0.95 of the reflection, at every lag in the guard: every block.
    @Test(arguments: cases)
    func strongerReflectionAnywhereInTheGuardLosesNoBlock(_ item: Case) throws {
        for direct: Float in [0.6, 0.95] {
            for lag in item.lags {
                let (ok, total) = try Self.decodeThrough(
                    item.id, taps: [(direct, 0), (1.0, lag)], seed: item.id &* 7 &+ UInt32(lag))
                #expect(ok == total, "profile \(item.id), direct \(direct), lag \(lag): \(ok) of \(total)")
            }
        }
    }

    /// The control: the same lags with the reflection the weaker one. This passed before the fix
    /// and must still pass.
    @Test(arguments: cases)
    func weakerReflectionInTheGuardLosesNoBlock(_ item: Case) throws {
        for lag in item.lags {
            let (ok, total) = try Self.decodeThrough(
                item.id, taps: [(1.0, 0), (0.8, lag)], seed: item.id &* 11 &+ UInt32(lag))
            #expect(ok == total, "profile \(item.id), reflection 0.8, lag \(lag): \(ok) of \(total)")
        }
    }

    /// The streaming receiver runs the batch decoder on a window it crops around its own chirp
    /// detection, so it must keep the direct path in that window: a frame through the same
    /// channel, streamed in irregular chunks, is delivered whole.
    @Test(arguments: zip(streamIDs, streamLags))
    func streamingReceiverDeliversAFrameWithAStrongerReflection(id: UInt32, lag: Int) throws {
        let profile = try Self.profile(id)
        let sizes = try #require(C3V2.sizes(profile))
        let payload = C3V2.varied(sizes.payloadBytes, seed: 99 &+ UInt32(lag))
        let wave = try #require(C3V2.encode(profile, payload: payload))
        let samples = Self.twoTap(wave, taps: [(0.8, 0), (1.0, lag)])
        let capture = SRX.Capture(
            channels: 1, interleaved: samples, frameStarts: [Self.lead], frameSamples: sizes.frameSamples,
            payloads: [payload])
        let rx = try #require(SRX.receiver(profile, for: capture))
        let events = SRX.feed(rx, capture, chunks: SRX.randomChunks(total: samples.count, seed: UInt64(lag)))
        let frames = events.compactMap(\.frame)
        try #require(frames.count == 1, "profile \(id), lag \(lag): \(frames.count) frames")
        let frame = frames[0]
        #expect(frame.decision.status == CYRINX_STATUS_OK)
        #expect(frame.decision.payload == payload, "profile \(id), lag \(lag): \(frame.decision.blocksOk)")
    }
}
