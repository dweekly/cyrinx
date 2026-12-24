import Foundation
import Testing

@testable import Cyrinx

struct CyrinxAcousticCalibrationTests {
    private static let sampleRate = 48_000.0

    /// 4,096 samples of a tone near `frequency`, on an exact bin, with a second harmonic.
    private static func tone(_ frequency: Double = 3000, harmonic: Float = 0) -> [Float] {
        (0..<4096).map { index in
            let phase = 2 * Double.pi * frequency * Double(index) / sampleRate
            return 0.5 * Float(sin(phase)) + 0.5 * harmonic * Float(sin(2 * phase))
        }
    }

    private static func gain(_ captures: [Float: [Float]], fundamental: Double = 3000) -> Float {
        AcousticCalibration.calibrateOptimalTxGain(
            loopbackSamples: captures, sampleRate: sampleRate, fundamentalHz: fundamental)
    }

    @Test func measuresASecondHarmonic() {
        let thd = AcousticCalibration.calculateTHD(
            samples: Self.tone(harmonic: 0.1), sampleRate: Self.sampleRate, fundamentalHz: 3000)
        #expect(abs(thd - 10) < 0.1)
    }

    @Test func whatCannotBeMeasuredIsNotClean() {
        let (tone, silence) = (Self.tone(), [Float](repeating: 0, count: 4096))
        let unusable: [([Float], Double)] = [(Array(tone.dropLast()), 3000), ([], 3000), (silence, 3000)]
        let outOfRange: [([Float], Double)] = [(tone, 0), (tone, 30_000), (Self.tone(18_000), 18_000)]
        let notFrequencies: [([Float], Double)] = [(tone, .nan), (tone, .infinity), (tone, 1e30)]
        for (samples, fundamental) in unusable + outOfRange + notFrequencies {
            let thd = AcousticCalibration.calculateTHD(
                samples: samples, sampleRate: Self.sampleRate, fundamentalHz: fundamental)
            #expect(thd.isNaN)
            #expect(Self.gain([0.7: samples], fundamental: fundamental) == 0.12)
        }
    }

    @Test func theHighestCleanGainIsChosen() {
        let (clean, distorted) = (Self.tone(), Self.tone(harmonic: 0.1))
        #expect(Self.gain([0.12: clean, 0.2: clean, 0.35: clean, 0.5: distorted, 0.7: clean]) == 0.35)
        // An unusable capture says nothing either way.
        #expect(Self.gain([0.12: clean, 0.2: [], 0.35: clean, 0.5: [], 0.7: []]) == 0.35)
    }
}
