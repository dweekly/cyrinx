import CCyrinx
import Foundation
import Testing

/// The passive room-tone measurement (C3-20a): level, per-band noise spectrum, clipping and
/// non-finite evidence, and whether two channels carry one microphone. Every fixture is
/// generated here with a known answer; tolerances are stated beside each check.
@Suite struct CyrinxMeasurePassiveTests {
    static let seconds4 = 4 * 48000

    @Test func structuresHaveTheirNamedSizes() {
        #expect(MemoryLayout<cyrinx_measure_channel_t>.size == 32)
        #expect(MemoryLayout<cyrinx_measure_band_t>.size == 16)
        #expect(
            MemoryLayout<cyrinx_measure_passive_input_t>.size == Int(CYRINX_MEASURE_PASSIVE_INPUT_V1_SIZE))
        #expect(
            MemoryLayout<cyrinx_measure_passive_result_t>.size == Int(CYRINX_MEASURE_PASSIVE_RESULT_V1_SIZE))
        #expect(MemoryLayout<cyrinx_measure_passive_input_t>.offset(of: \.channels) == 288)
        #expect(MemoryLayout<cyrinx_measure_passive_result_t>.offset(of: \.pair) == 688)
        #expect(MemoryLayout<cyrinx_measure_channel_pair_t>.size == 80)
    }

    /// White noise of standard deviation 0.01: the level is -40 dBFS and each band holds the
    /// fraction of the variance its width is of the 24 kHz spectrum.
    @Test func whiteNoiseLevelAndBandsMatchTheirKnownValues() throws {
        var noise = Measure.Noise(seed: 1)
        let x = noise.gaussian(Self.seconds4, sigma: 0.01)
        let (status, result) = Measure.passive([x], bands: [(0, 24000), (2000, 4000), (12000, 16000)])
        #expect(status == CYRINX_STATUS_OK)
        let ch = Measure.channel(result, 0)
        #expect(ch.validity == CYRINX_MEASURE_VALID)
        #expect(ch.sample_count == UInt64(Self.seconds4))
        #expect(abs(ch.rms_dbfs - -40.0) < 0.1)
        #expect(abs(Measure.bandPower(ch, 0) / 1e-4 - 1) < 0.02)
        // 2 kHz of 24 kHz; 4 kHz of 24 kHz. Welch over 45 segments: within 5%.
        #expect(abs(Measure.bandPower(ch, 1) / (1e-4 * 2000 / 24000) - 1) < 0.05)
        #expect(abs(Measure.bandPower(ch, 2) / (1e-4 * 4000 / 24000) - 1) < 0.05)
        #expect(ch.welch_segments == UInt64((Self.seconds4 - 8192) / 4096 + 1))
        #expect(ch.clipped_count == 0 && ch.nonfinite_count == 0)
        #expect(result.pair.validity == CYRINX_MEASURE_NOT_APPLICABLE)
        #expect(result.pair.duplication == CYRINX_MEASURE_CHANNELS_UNDETERMINED)
    }

    /// A 3 kHz sine of amplitude 0.1 puts 0.005 (A^2/2) in the band that holds it and almost
    /// nothing in one that does not; the DC offset is reported and kept out of the bands.
    @Test func aToneLandsInItsBandAndTheOffsetIsReportedSeparately() {
        let x = Measure.sine(Self.seconds4, hz: 3000, amplitude: 0.1).map { $0 + 0.02 }
        let (_, result) = Measure.passive([x], bands: [(2000, 4000), (5000, 9000)])
        let ch = Measure.channel(result, 0)
        #expect(ch.validity == CYRINX_MEASURE_VALID)
        #expect(abs(Measure.bandPower(ch, 0) / 0.005 - 1) < 0.01)
        #expect(Measure.bandPower(ch, 1) < 1e-9)
        #expect(abs(ch.mean - 0.02) < 1e-4)
        #expect(abs(ch.peak_abs - 0.12) < 1e-3)
    }

    @Test func clippingIsCountedWithItsLongestRunAndRefusesTheLevel() {
        var x = Measure.sine(Self.seconds4, hz: 500, amplitude: 0.5)
        for index in 1000..<1007 { x[index] = 1.0 }
        x[5000] = -0.995
        let (status, result) = Measure.passive([x])
        #expect(status == CYRINX_STATUS_OK)
        let ch = Measure.channel(result, 0)
        #expect(ch.validity == CYRINX_MEASURE_INVALID_CLIPPED)
        #expect(ch.clipped_count == 8)
        #expect(ch.longest_clipped_run == 7)
        #expect(ch.rms == 0 && Measure.bandPower(ch, 0) == 0)
    }

    @Test func nonFiniteSamplesAreCountedAndRefuseEveryNumber() {
        var noise = Measure.Noise(seed: 2)
        var x = noise.gaussian(Self.seconds4, sigma: 0.01)
        x[10] = .nan
        x[20] = .infinity
        x[30] = -.infinity
        let (status, result) = Measure.passive([x])
        #expect(status == CYRINX_STATUS_OK)
        let ch = Measure.channel(result, 0)
        #expect(ch.validity == CYRINX_MEASURE_INVALID_NONFINITE)
        #expect(ch.nonfinite_count == 3)
        #expect(ch.rms == 0 && ch.mean == 0 && ch.rms_dbfs == 0)
    }

    @Test func silenceAndShortRecordingsAreRefusedNotMeasured() {
        let silent = [Float](repeating: 0, count: Self.seconds4)
        #expect(
            Measure.channel(Measure.passive([silent]).result, 0).validity == CYRINX_MEASURE_INVALID_SILENT)
        var noise = Measure.Noise(seed: 3)
        let short = noise.gaussian(8191, sigma: 0.01)
        let refused = Measure.channel(Measure.passive([short]).result, 0)
        #expect(refused.validity == CYRINX_MEASURE_INVALID_TOO_SHORT)
        #expect(refused.sample_count == 8191 && refused.rms == 0)
    }

    /// The Moto G records one microphone on both channels; on 2026-11-30 they differed in 17 of
    /// 324000 samples by one 16-bit step. A copy with that disturbance is a duplicate.
    @Test func oneMicrophoneOnTwoChannelsIsADuplicate() {
        var noise = Measure.Noise(seed: 4)
        let a = noise.gaussian(Self.seconds4, sigma: 0.02)
        var b = a
        for index in stride(from: 0, to: b.count, by: 11_000) { b[index] += 1.0 / 32768 }
        let (_, result) = Measure.passive([a, b])
        #expect(result.pair.validity == CYRINX_MEASURE_VALID)
        #expect(result.pair.duplication == CYRINX_MEASURE_CHANNELS_DUPLICATE)
        #expect(result.pair.best_lag == 0)
        #expect(result.pair.differing_samples == UInt64((b.count + 10_999) / 11_000))
        #expect(result.pair.residual_fraction < 1e-6)
        // A scaled and inverted copy is still one microphone.
        let inverted = a.map { -0.5 * $0 }
        let (_, scaled) = Measure.passive([a, inverted])
        #expect(scaled.pair.duplication == CYRINX_MEASURE_CHANNELS_DUPLICATE)
        #expect(scaled.pair.best_correlation < -0.999_999)
    }

    @Test func aShiftedCopyIsADelayedDuplicateWithItsLag() {
        var noise = Measure.Noise(seed: 5)
        let a = noise.gaussian(Self.seconds4 + 7, sigma: 0.02)
        // b[i] = a[i + 7]: channel 1 leads by 7 samples, so b[i + lag] pairs with a[i] at lag -7.
        let first = Array(a[7...])
        let second = Array(a[0..<(a.count - 7)])
        let (_, result) = Measure.passive([second, first])
        #expect(result.pair.duplication == CYRINX_MEASURE_CHANNELS_DELAYED_DUPLICATE)
        #expect(result.pair.best_lag == -7)
        #expect(abs(result.pair.zero_lag_correlation) < 0.05)
    }

    /// Two microphones of one phone correlated 0.4 to 0.6 in the 2026-07-18 Pixel spike. A pair
    /// built to correlate 0.6 is distinct, and its covariance is the one constructed.
    @Test func correlatedButSeparateMicrophonesAreDistinct() {
        var noise = Measure.Noise(seed: 6)
        let common = noise.gaussian(Self.seconds4, sigma: 0.01)
        let own = noise.gaussian(Self.seconds4, sigma: 0.01)
        let other = noise.gaussian(Self.seconds4, sigma: 0.01)
        let a = zip(common, own).map { $0 * 0.6 + $1 * 0.8 }
        let b = zip(common, other).map { $0 * 0.6 + $1 * 0.8 }
        let (_, result) = Measure.passive([a, b])
        #expect(result.pair.duplication == CYRINX_MEASURE_CHANNELS_DISTINCT)
        #expect(abs(result.pair.zero_lag_correlation - 0.36) < 0.02)
        let cov = withUnsafeBytes(of: result.pair.covariance) { Array($0.bindMemory(to: Double.self)) }
        #expect(abs(cov[0] / 1e-4 - 1) < 0.02 && abs(cov[1] / 0.36e-4 - 1) < 0.06)
    }

    @Test func aSilentSecondChannelLeavesThePairUndetermined() {
        var noise = Measure.Noise(seed: 7)
        let a = noise.gaussian(Self.seconds4, sigma: 0.01)
        let (_, result) = Measure.passive([a, [Float](repeating: 0, count: Self.seconds4)])
        #expect(Measure.channel(result, 0).validity == CYRINX_MEASURE_VALID)
        #expect(result.pair.validity == CYRINX_MEASURE_INVALID_SILENT)
        #expect(result.pair.duplication == CYRINX_MEASURE_CHANNELS_UNDETERMINED)
    }

    /// Interleaved stereo read through strided views gives the same answer as two planar arrays.
    @Test func interleavedViewsMeasureLikePlanarOnes() {
        var noise = Measure.Noise(seed: 8)
        let a = noise.gaussian(48000, sigma: 0.01)
        let b = noise.gaussian(48000, sigma: 0.02)
        var interleaved = [Float]()
        for index in 0..<a.count { interleaved += [a[index], b[index]] }
        let planar = Measure.passive([a, b]).result
        var input = Measure.passiveInput(channels: 2, bands: [(300, 23000)])
        var strided = Measure.emptyPassiveResult()
        let status = interleaved.withUnsafeBufferPointer { buffer in
            withUnsafeMutableBytes(of: &input.channels) { raw in
                let table = raw.bindMemory(to: cyrinx_measure_channel_t.self)
                table[0] = Measure.view(buffer, first: 0, stride: 2)
                table[1] = Measure.view(buffer, first: 1, stride: 2)
            }
            return cyrinx_measure_passive(&input, nil, &strided)
        }
        #expect(status == CYRINX_STATUS_OK)
        #expect(Measure.sameBytes(planar, strided))
    }

    /// Every malformed input is rejected and the result is left exactly as it was.
    @Test func malformedInputsAreRejectedWithoutWritingTheResult() {
        var noise = Measure.Noise(seed: 9)
        let x = noise.gaussian(48000, sigma: 0.01)
        var edits: [(inout cyrinx_measure_passive_input_t) -> Void] = []
        edits.append { $0.abi_version = 2 }
        edits.append { $0.struct_size = CYRINX_MEASURE_PASSIVE_INPUT_V1_SIZE - 1 }
        edits.append { $0.channel_count = 0 }
        edits.append { $0.channel_count = 3 }
        edits.append { $0.welch_nfft = 1000 }
        edits.append { $0.welch_nfft = 128 }
        edits.append { $0.welch_nfft = 131_072 }
        edits.append { $0.band_count = 0 }
        edits.append { $0.band_count = CYRINX_MEASURE_MAX_BANDS + 1 }
        edits.append { $0.bands.0 = cyrinx_measure_band_t(lo_hz: 4000, hi_hz: 2000) }
        edits.append { $0.bands.0 = cyrinx_measure_band_t(lo_hz: 0, hi_hz: 24001) }
        edits.append { $0.bands.0 = cyrinx_measure_band_t(lo_hz: .nan, hi_hz: 2000) }
        edits.append { $0.max_duplicate_lag = CYRINX_MEASURE_MAX_DUPLICATE_LAG + 1 }
        edits.append { $0.clip_threshold = 0 }
        edits.append { $0.clip_threshold = .infinity }
        edits.append { $0.channels.0.stride = 0 }
        edits.append { $0.channels.0.reserved0 = 1 }
        edits.append { $0.channels.0.first_sample = $0.channels.0.sample_count }
        edits.append { $0.channels.0.samples = nil }
        edits.append { $0.channels.0.sample_count = UInt64(CYRINX_MEASURE_MAX_CAPTURE_SAMPLES) + 1 }
        for edit in edits {
            var input = Measure.passiveInput(channels: 1, bands: [(300, 23000)])
            var result = Measure.emptyPassiveResult()
            result.channel_count = 0xDEAD
            let before = result
            let status = x.withUnsafeBufferPointer { buffer in
                input.channels.0 = Measure.view(buffer)
                edit(&input)
                return cyrinx_measure_passive(&input, nil, &result)
            }
            #expect(status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
            #expect(Measure.sameBytes(before, result))
        }
        var input = Measure.passiveInput(channels: 1, bands: [(300, 23000)])
        var result = Measure.emptyPassiveResult()
        #expect(cyrinx_measure_passive(nil, nil, &result) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_measure_passive(&input, nil, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        result.abi_version = 2
        let wrongResult = x.withUnsafeBufferPointer { buffer in
            input.channels.0 = Measure.view(buffer)
            return cyrinx_measure_passive(&input, nil, &result)
        }
        #expect(wrongResult == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

    /// Every allocation goes through the injected allocator and is released; making each one fail
    /// in turn returns an internal error, writes no result and leaks nothing.
    @Test func everyAllocationIsInjectedReleasedAndFailureSafe() {
        var noise = Measure.Noise(seed: 10)
        let a = noise.gaussian(48000, sigma: 0.01)
        let b = noise.gaussian(48000, sigma: 0.01)
        let counter = Measure.CountingAllocator()
        let good = Measure.passive([a, b], allocator: counter.c)
        #expect(good.status == CYRINX_STATUS_OK && counter.live == 0)
        let total = counter.calls
        #expect(total >= 5)
        for failing in 1...total {
            counter.calls = 0
            counter.failAt = failing
            let failed = Measure.passive([a, b], allocator: counter.c)
            #expect(failed.status == CYRINX_STATUS_ERR_INTERNAL)
            #expect(failed.result.channel_count == 0)
            #expect(counter.live == 0)
        }
        var half = counter.c
        half.release = nil
        let refused = Measure.passive([a], allocator: half)
        #expect(refused.status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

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
}
