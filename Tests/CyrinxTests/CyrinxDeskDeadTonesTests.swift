import CCyrinx
import Foundation
import Testing

@testable import Cyrinx

/// The clock-corrected receiver on frames whose highest tones never leave the speaker, as with the
/// phones of docs/research/dead-tones-2026-12-24.md. That a loud burst still counts is checked in
/// scratch/sim/test_compare.py, because it takes an echoey room to show it.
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

    /// Profiles 12 and 13 reach 23 kHz. With almost nothing sent above about 21 kHz the pilots
    /// there are noise divided by a near-zero channel. When they entered the symbol's mean error in
    /// full, these frames gave 16 of 42 and 3 of 32 blocks.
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
}
