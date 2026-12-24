import CCyrinx
import Foundation
import Testing

@testable import Cyrinx

/// The clock-corrected receiver on frames whose highest tones never leave the speaker, as with the
/// phones of docs/research/simulated-rooms-2026-12-24.md, and on a loud burst, which must still count.
@Suite struct CyrinxDeskDeadTonesTests {
    /// Zero-phase low-pass: 257 taps, Blackman window, 6 dB down at `cutoff`, over 70 dB down from
    /// 1 kHz above it.
    static func lowPass(_ wave: [Float], cutoff: Double) -> [Float] {
        let half = 128
        let edge = 2 * cutoff / 48000
        let taps = (-half...half).map { offset -> Double in
            let turn = Double.pi * Double(offset) / Double(half)
            let window = 0.42 + 0.5 * cos(turn) + 0.08 * cos(2 * turn)
            let angle = Double.pi * edge * Double(offset)
            return window * edge * (offset == 0 ? 1 : sin(angle) / angle)
        }
        return wave.indices.map { index in
            var sum = 0.0
            for tap in max(0, half - index)..<min(taps.count, wave.count - index + half) {
                sum += taps[tap] * Double(wave[index + tap - half])
            }
            return Float(sum)
        }
    }

    static func payload(_ profile: cyrinx_profile_v2_t, seed: UInt64) throws -> [UInt8] {
        let sizes = try #require(C3V2.sizes(profile))
        var rng = DeskChannel.SplitMix(seed)
        return (0..<sizes.payloadBytes).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
    }

    /// Profiles 12 and 13 reach 23 kHz. With nothing sent above 20 kHz the pilots there are noise
    /// divided by a near-zero channel. When they entered the symbol's mean error in full, these
    /// frames gave 16 of 42 and 3 of 32 blocks.
    @Test(arguments: [(UInt32(12), UInt64(1253)), (13, 1351)])
    func aFrameWithoutItsHighestTonesIsRead(id: UInt32, seed: UInt64) throws {
        let desk = try #require(CyrinxDeskProfileTests.deskProfile(id))
        let payload = try Self.payload(desk, seed: seed)
        let wave = Self.lowPass(try #require(C3V2.encode(desk, payload: payload)), cutoff: 20_000)
        let decoded = try #require(
            C3V2.decode(desk, samples: DeskChannel.apply(wave, ppm: 0, seed: seed)))
        let ok = CyrinxDeskReceiverTests.verifiedBlocks(decoded, payload)
        #expect(ok == decoded.mask.count, "profile \(id): \(ok) of \(decoded.mask.count)")
    }

    /// 200 ms of noise at four times the frame's level spoils most pilots of the symbols it covers,
    /// so their error has to stay high: about 0.36 for this frame, against 0.12 without the burst
    /// and 0.17 if each pilot counted as at most 1 whatever the others did.
    @Test func aLoudBurstStillCountsInTheSymbolsItCovers() throws {
        let seed: UInt64 = 1361
        let desk = try #require(CyrinxDeskProfileTests.deskProfile(13))
        let payload = try Self.payload(desk, seed: seed)
        let wave = try #require(C3V2.encode(desk, payload: payload))
        var samples = DeskChannel.apply(wave, ppm: 0, seed: seed)
        let quiet = try #require(C3V2.decode(desk, samples: samples))
        let level = (wave.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(wave.count)).squareRoot()
        var rng = DeskChannel.SplitMix(seed &+ 0xB57)
        let start = DeskChannel.leadIn + wave.count / 2
        for index in start..<start + 9600 { samples[index] += Float(4 * level * rng.gaussian()) }
        let burst = try #require(C3V2.decode(desk, samples: samples))
        #expect(CyrinxDeskReceiverTests.verifiedBlocks(burst, payload) == burst.mask.count)
        #expect(quiet.result.evm_rms < 0.2)
        #expect(burst.result.evm_rms > 0.25)
    }
}
