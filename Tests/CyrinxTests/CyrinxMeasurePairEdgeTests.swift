import CCyrinx
import Foundation
import Testing

/// Edge cases of the passive channel comparison found in review (C3-20a): unequal lengths,
/// constant channels, non-finite samples in either channel, bands with no Welch bin, and too
/// few common samples.
@Suite struct CyrinxMeasurePairEdgeTests {
    /// Review finding: the pair is compared over the common samples with their own means, so a
    /// copy followed by unrelated extra samples is still a duplicate.
    @Test func extraSamplesOnOneChannelDoNotHideADuplicate() {
        var noise = Measure.Noise(seed: 31)
        let a = noise.gaussian(48000, sigma: 0.01)
        let b = a + [Float](repeating: 0.5, count: 9000)
        let (_, result) = Measure.passive([a, b])
        #expect(result.pair.validity == CYRINX_MEASURE_VALID)
        #expect(result.pair.duplication == CYRINX_MEASURE_CHANNELS_DUPLICATE)
        #expect(result.pair.differing_samples == 0)
    }

    /// Review finding: constant channels give no evidence about the microphones.
    @Test func constantChannelsLeaveThePairUndetermined() {
        let a = [Float](repeating: 0.125, count: 8192)
        let (status, result) = Measure.passive([a, a])
        #expect(status == CYRINX_STATUS_OK)
        #expect(Measure.channel(result, 0).validity == CYRINX_MEASURE_VALID)
        #expect(result.pair.validity == CYRINX_MEASURE_INVALID_NO_VARIATION)
        #expect(result.pair.duplication == CYRINX_MEASURE_CHANNELS_UNDETERMINED)
        #expect(result.pair.zero_lag_correlation == 0 && result.pair.differing_samples == 0)
    }

    /// Review finding: a non-finite sample in either channel suppresses the pair's numbers, in
    /// either order.
    @Test func nonFiniteSamplesInEitherChannelSuppressThePair() {
        let zeros = [Float](repeating: 0, count: 8192)
        let infinite = [Float](repeating: .infinity, count: 8192)
        for channels in [[zeros, infinite], [infinite, zeros]] {
            let (_, result) = Measure.passive(channels)
            #expect(result.pair.validity == CYRINX_MEASURE_INVALID_NONFINITE)
            #expect(result.pair.max_abs_difference == 0 && result.pair.differing_samples == 0)
        }
    }

    /// Review finding: a band too narrow to hold a Welch bin is misuse, not a zero reading.
    @Test func aBandWithNoBinIsRejected() {
        let x = Measure.sine(48000, hz: 1000, amplitude: 0.1)
        #expect(
            Measure.passive([x], bands: [(990, 1010)], nfft: 256).status == CYRINX_STATUS_ERR_INVALID_ARGUMENT
        )
        #expect(Measure.passive([x], bands: [(1000, 1001)]).status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(Measure.passive([x], bands: [(990, 1010)]).status == CYRINX_STATUS_OK)
    }

    /// Review finding (round 2): too few common samples cannot tell microphones apart, so the
    /// pair is refused rather than classified from a two-sample overlap.
    @Test func tooFewCommonSamplesLeaveThePairUndetermined() {
        let (status, result) = Measure.passive([[0, 0.25, 0.5], [0.75, 0, 0.125]], nfft: 256)
        #expect(status == CYRINX_STATUS_OK)
        #expect(result.pair.validity == CYRINX_MEASURE_INVALID_TOO_SHORT)
        #expect(result.pair.duplication == CYRINX_MEASURE_CHANNELS_UNDETERMINED)
        #expect(result.pair.best_correlation == 0)
        var noise = Measure.Noise(seed: 32)
        let long = noise.gaussian(8192, sigma: 0.01)
        let short = Array(long[0..<255])
        #expect(
            Measure.passive([long, short], nfft: 256).result.pair.validity == CYRINX_MEASURE_INVALID_TOO_SHORT
        )
        #expect(
            Measure.passive([long, Array(long[0..<256])], nfft: 256).result.pair.duplication
                == CYRINX_MEASURE_CHANNELS_DUPLICATE)
    }
}
