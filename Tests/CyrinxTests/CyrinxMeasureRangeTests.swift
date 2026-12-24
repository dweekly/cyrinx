import CCyrinx
import Foundation
import Testing

/// Two-way ranging (C3-20a): the chirp, first arrivals in a recording, the BeepBeep arithmetic
/// and the pairing of arrival lists, on generated inputs with known answers.
@Suite struct CyrinxMeasureRangeTests {
    static let chirpLength = Int(CYRINX_MEASURE_CHIRP_V1_SAMPLES)
    static let aPeriod: UInt32 = 17760  // 0.37 s, rangefind.py MAC_PERIOD_S
    static let bPeriod: UInt32 = 24000  // 0.5 s, rangefind.py PERIOD_S

    static func chirp(_ shape: UInt32) -> [Float] {
        var out = [Float](repeating: 0, count: chirpLength)
        let status = out.withUnsafeMutableBufferPointer {
            cyrinx_measure_chirp_v1_render(shape, $0.baseAddress, $0.count)
        }
        precondition(status == CYRINX_STATUS_OK)
        return out
    }

    struct Found {
        var status: cyrinx_abi_status_t
        var result: cyrinx_measure_arrivals_result_t
        var arrivals: [Double]
    }

    static func arrivals(
        _ recording: [Float], shape: UInt32, maxCount: UInt32, period: UInt32,
        mask: [Double] = []
    ) -> Found {
        var input = cyrinx_measure_arrivals_input_t()
        input.struct_size = CYRINX_MEASURE_ARRIVALS_INPUT_V1_SIZE
        input.abi_version = CYRINX_MEASURE_ARRIVALS_INPUT_ABI_VERSION
        input.shape = shape
        input.max_count = maxCount
        input.period_samples = period
        input.mask_count = UInt32(mask.count)
        var result = cyrinx_measure_arrivals_result_t()
        result.struct_size = CYRINX_MEASURE_ARRIVALS_RESULT_V1_SIZE
        result.abi_version = CYRINX_MEASURE_ARRIVALS_RESULT_ABI_VERSION
        var out = [Double](repeating: 0, count: Int(maxCount))
        let status = recording.withUnsafeBufferPointer { r in
            mask.withUnsafeBufferPointer { m in
                input.recording = Measure.view(r)
                input.mask_arrivals = mask.isEmpty ? nil : m.baseAddress
                return out.withUnsafeMutableBufferPointer {
                    cyrinx_measure_chirp_arrivals(&input, nil, $0.baseAddress, $0.count, &result)
                }
            }
        }
        return Found(status: status, result: result, arrivals: Array(out.prefix(Int(result.count))))
    }

    @Test func structuresHaveTheirNamedSizes() {
        #expect(
            MemoryLayout<cyrinx_measure_arrivals_input_t>.size == Int(CYRINX_MEASURE_ARRIVALS_INPUT_V1_SIZE))
        #expect(
            MemoryLayout<cyrinx_measure_arrivals_result_t>.size == Int(CYRINX_MEASURE_ARRIVALS_RESULT_V1_SIZE)
        )
        #expect(MemoryLayout<cyrinx_measure_range_result_t>.size == Int(CYRINX_MEASURE_RANGE_RESULT_V1_SIZE))
        #expect(
            MemoryLayout<cyrinx_measure_beepbeep_input_t>.size == Int(CYRINX_MEASURE_BEEPBEEP_INPUT_V1_SIZE))
        #expect(MemoryLayout<cyrinx_measure_beepbeep_input_t>.offset(of: \.a_own) == 80)
    }

    /// Chirps placed at known samples in noise are found there, to within half a sample, once the
    /// other shape's arrivals are blanked.
    @Test func chirpsAreFoundWhereTheyWerePlaced() {
        var noise = Measure.Noise(seed: 51)
        var recording = noise.gaussian(10 * 48000, sigma: 1e-3)
        let starts = [20_000, 40_000, 70_000, 100_000]
        let rising = Self.chirp(CYRINX_MEASURE_CHIRP_RISING)
        for start in starts {
            for (index, sample) in rising.enumerated() { recording[start + index] += 0.2 * sample }
        }
        let falling = Self.chirp(CYRINX_MEASURE_CHIRP_FALLING)
        for (index, sample) in falling.enumerated() { recording[200_000 + index] += 0.2 * sample }
        // A loud chirp of the other shape leaves a smear above the floor; rangefind.py blanks the
        // arrivals of the other shape first, and so does the caller here.
        let found = Self.arrivals(
            recording, shape: CYRINX_MEASURE_CHIRP_RISING, maxCount: 8, period: 10_000, mask: [200_000])
        #expect(found.status == CYRINX_STATUS_OK && found.result.validity == CYRINX_MEASURE_VALID)
        #expect(found.arrivals.count == starts.count)
        for (got, want) in zip(found.arrivals, starts) { #expect(abs(got - Double(want)) < 0.5) }
        let other = Self.arrivals(
            recording, shape: CYRINX_MEASURE_CHIRP_FALLING, maxCount: 8, period: 10_000,
            mask: starts.map { Double($0) })
        #expect(other.arrivals.count == 1 && abs(other.arrivals[0] - 200_000) < 0.5)
    }

    /// The direct sound can be weaker than a reflection after it (rangefind.py FIRST_ARRIVAL_*):
    /// a chirp at 0.6 of a reflection 1.5 ms later is still the arrival.
    @Test func theFirstArrivalIsTheDirectSoundNotTheStrongerReflection() {
        var noise = Measure.Noise(seed: 52)
        var recording = noise.gaussian(4 * 48000, sigma: 1e-4)
        let rising = Self.chirp(CYRINX_MEASURE_CHIRP_RISING)
        for (index, sample) in rising.enumerated() {
            recording[50_000 + index] += 0.12 * sample
            recording[50_072 + index] += 0.2 * sample
        }
        let found = Self.arrivals(recording, shape: CYRINX_MEASURE_CHIRP_RISING, maxCount: 1, period: 17760)
        #expect(found.arrivals.count == 1)
        #expect(abs(found.arrivals[0] - 50_000) < 0.5)
    }

    /// The search back from the strongest peak stays out of a blanked stretch (#196).
    @Test func noArrivalFallsInsideABlankedStretch() {
        var noise = Measure.Noise(seed: 54)
        var recording = noise.gaussian(2 * 48000, sigma: 1e-4)
        for (index, sample) in Self.chirp(CYRINX_MEASURE_CHIRP_RISING).enumerated() {
            recording[50_000 + index] += 0.15 * sample
            recording[51_000 + index] += 0.2 * sample
        }
        let shape = CYRINX_MEASURE_CHIRP_RISING
        let plain = Self.arrivals(recording, shape: shape, maxCount: 1, period: 17760)
        #expect(plain.arrivals.count == 1 && abs(plain.arrivals[0] - 50_000) < 0.5)
        // Blanks up to sample 50,640, between the two.
        let masked = Self.arrivals(recording, shape: shape, maxCount: 1, period: 17760, mask: [48_000])
        #expect(masked.arrivals.count == 1 && abs(masked.arrivals[0] - 51_000) < 0.5)
    }

    /// Nor is an arrival whose highest sample is the first after a blank placed inside it.
    @Test func anArrivalBesideABlankIsNotPlacedInsideIt() {
        var recording = [Float](repeating: 0, count: 96_000)
        for (index, sample) in Self.chirp(CYRINX_MEASURE_CHIRP_RISING).enumerated() {
            recording[49_999 + index] += 0.08 * sample
            recording[50_000 + index] += 0.12 * sample
        }
        let shape = CYRINX_MEASURE_CHIRP_RISING
        let plain = Self.arrivals(recording, shape: shape, maxCount: 1, period: 17760)
        #expect(plain.arrivals.count == 1 && plain.arrivals[0] < 49_999.9)
        let masked = Self.arrivals(recording, shape: shape, maxCount: 1, period: 17760, mask: [47_360])
        #expect(masked.arrivals == [50_000])
    }

    /// The strongest chirp starting on the first sample used to end the search (#196).
    @Test func aChirpAtTheEdgeDoesNotHideTheOthers() {
        var noise = Measure.Noise(seed: 55)
        var recording = noise.gaussian(96_000, sigma: 1e-4)
        let rising = Self.chirp(CYRINX_MEASURE_CHIRP_RISING)
        for (start, level) in [(0, Float(0.25)), (17_760, 0.15), (35_520, 0.15), (53_280, 0.15)] {
            for (index, sample) in rising.enumerated() { recording[start + index] += level * sample }
        }
        let found = Self.arrivals(recording, shape: CYRINX_MEASURE_CHIRP_RISING, maxCount: 4, period: 17760)
        #expect(found.arrivals.count == 3)
        for (got, want) in zip(found.arrivals, [17_760, 35_520, 53_280]) {
            #expect(abs(got - Double(want)) < 0.5)
        }
    }

    @Test func recordingsWithoutChirpsAreStated() {
        let silent = Self.arrivals([Float](repeating: 0, count: 48000), shape: 1, maxCount: 4, period: 17760)
        #expect(silent.status == CYRINX_STATUS_OK && silent.result.validity == CYRINX_MEASURE_INVALID_SILENT)
        let constant = Self.arrivals(
            [Float](repeating: 0.1, count: 48000), shape: 1, maxCount: 4, period: 17760)
        #expect(constant.result.validity == CYRINX_MEASURE_INVALID_NO_VARIATION && constant.arrivals.isEmpty)
        let short = Self.arrivals([Float](repeating: 0.1, count: 100), shape: 1, maxCount: 4, period: 17760)
        #expect(short.result.validity == CYRINX_MEASURE_INVALID_TOO_SHORT)
        var noise = Measure.Noise(seed: 53)
        let quiet = Self.arrivals(noise.gaussian(48000, sigma: 1e-3), shape: 1, maxCount: 4, period: 17760)
        #expect(quiet.result.validity == CYRINX_MEASURE_VALID && quiet.arrivals.isEmpty)
        #expect(
            Self.arrivals([0, 1], shape: 7, maxCount: 4, period: 17760).status
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(
            Self.arrivals([0, 1], shape: 1, maxCount: 0, period: 17760).status
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        // A period under 3 blanks nothing around a find, so one chirp was reported three times
        // (review finding): such periods are refused.
        let one =
            [Float](repeating: 0, count: 5000) + Self.chirp(CYRINX_MEASURE_CHIRP_RISING)
            + [Float](repeating: 0, count: 5000)
        for period in [UInt32(1), 2] {
            #expect(
                Self.arrivals(one, shape: CYRINX_MEASURE_CHIRP_RISING, maxCount: 3, period: period).status
                    == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        }
        let found = Self.arrivals(one, shape: CYRINX_MEASURE_CHIRP_RISING, maxCount: 3, period: 17760)
        #expect(found.arrivals.count == 1 && abs(found.arrivals[0] - 5000) < 0.5)
    }

    static func assumptions(ppm: Double = 50) -> cyrinx_measure_range_assumptions_t {
        cyrinx_measure_range_assumptions_t(
            temperature_c: 20, self_distance_a_m: 0.05, self_distance_b_m: 0.02, max_clock_offset_ppm: ppm)
    }

    /// The four arrival times of one pair of chirps give c/2 x (gap on A - gap on B) / fs plus
    /// the stated self-distance term; the speed of sound and the clock bound are reported.
    @Test func theArithmeticIsBeepBeep() {
        var a = Self.assumptions(ppm: 100)
        var result = cyrinx_measure_range_result_t()
        result.struct_size = CYRINX_MEASURE_RANGE_RESULT_V1_SIZE
        result.abi_version = CYRINX_MEASURE_RANGE_RESULT_ABI_VERSION
        #expect(cyrinx_measure_two_way_range(1000, 3000.5, 7000, 8900, &a, &result) == CYRINX_STATUS_OK)
        let c = 331.3 * (1 + 20 / 273.15).squareRoot()
        #expect(abs(result.speed_of_sound_m_s - c) < 1e-12)
        #expect(abs(result.distance_m - (c / 2 * (2000.5 - 1900) / 48000 + 0.035)) < 1e-12)
        #expect(abs(result.clock_error_bound_m - c / 2 * 100e-6 * 2000.5 / 48000) < 1e-15)
        #expect(result.validity == CYRINX_MEASURE_VALID && result.pairs == 1)
        a.temperature_c = .nan
        #expect(cyrinx_measure_two_way_range(0, 1, 2, 3, &a, &result) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

    /// Arrival lists built from a known geometry: A plays every 0.37 s, B every 0.5 s on clocks
    /// that start 1.234 s apart; each hears its own chirp after its self-distance and the other's
    /// after the range. The pairing recovers the range to floating-point precision.
    @Test func pairingRecoversAKnownRange() {
        let fs = 48000.0, c = 331.3 * (1 + 20 / 273.15).squareRoot(), range = 0.76
        let clockShift = 1.234 * fs  // B's clock reads A's time minus this
        let aPlays = (0..<40).map { 0.5 * fs + Double($0) * 0.37 * fs }
        let bPlays = (0..<8).map { 3.0 * fs + Double($0) * 0.5 * fs }  // on A's time axis
        let aOwn = aPlays.map { $0 + 0.05 / c * fs }
        let aOther = bPlays.map { $0 + range / c * fs }
        let bOwn = bPlays.map { $0 + 0.02 / c * fs - clockShift }
        let bOther = aPlays.map { $0 + range / c * fs - clockShift }.filter { $0 > 0 }
        var input = cyrinx_measure_beepbeep_input_t()
        input.struct_size = CYRINX_MEASURE_BEEPBEEP_INPUT_V1_SIZE
        input.abi_version = CYRINX_MEASURE_BEEPBEEP_INPUT_ABI_VERSION
        input.a_own_count = UInt32(aOwn.count)
        input.a_other_count = UInt32(aOther.count)
        input.b_own_count = UInt32(bOwn.count)
        input.b_other_count = UInt32(bOther.count)
        input.a_period_samples = Self.aPeriod
        input.min_separation_samples = 2880
        input.consistency_samples = 48
        input.max_range_m = 15
        input.assumptions = Self.assumptions()
        var result = cyrinx_measure_range_result_t()
        result.struct_size = CYRINX_MEASURE_RANGE_RESULT_V1_SIZE
        result.abi_version = CYRINX_MEASURE_RANGE_RESULT_ABI_VERSION
        let status = aOwn.withUnsafeBufferPointer { p0 in
            aOther.withUnsafeBufferPointer { p1 in
                bOwn.withUnsafeBufferPointer { p2 in
                    bOther.withUnsafeBufferPointer { p3 in
                        input.a_own = p0.baseAddress
                        input.a_other = p1.baseAddress
                        input.b_own = p2.baseAddress
                        input.b_other = p3.baseAddress
                        return cyrinx_measure_beepbeep(&input, nil, &result)
                    }
                }
            }
        }
        #expect(status == CYRINX_STATUS_OK)
        #expect(result.validity == CYRINX_MEASURE_VALID && result.pairs >= 4)
        #expect(abs(result.distance_m - range) < 1e-9 && result.spread_m < 1e-9)
        // Unsorted lists are misuse.
        let reversed = Array(aOwn.reversed())
        let refused = reversed.withUnsafeBufferPointer { p0 in
            input.a_own = p0.baseAddress
            return cyrinx_measure_beepbeep(&input, nil, &result)
        }
        #expect(refused == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }
}
