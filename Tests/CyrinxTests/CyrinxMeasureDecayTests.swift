import CCyrinx
import Foundation
import Testing

/// Delay spread, guard energy and the guard policy (C3-20a) on impulse responses with known
/// decays. Crossing times are exact to the sample on noiseless fixtures; noisy fixtures state
/// their tolerance.
@Suite struct CyrinxMeasureDecayTests {
    static let sampleRate = 48000.0

    static func emptyDecay() -> cyrinx_measure_decay_result_t {
        var result = cyrinx_measure_decay_result_t()
        result.struct_size = CYRINX_MEASURE_DECAY_RESULT_V1_SIZE
        result.abi_version = CYRINX_MEASURE_DECAY_RESULT_ABI_VERSION
        return result
    }

    static func spread(
        _ tail: [Double], noise: Double = 0, support: UInt32 = CYRINX_MEASURE_SUPPORT_OK,
        horizonMs: Double = 500
    ) -> (status: cyrinx_abi_status_t, result: cyrinx_measure_decay_result_t) {
        var result = emptyDecay()
        let status = tail.withUnsafeBufferPointer {
            cyrinx_measure_delay_spread($0.baseAddress, $0.count, noise, support, horizonMs, nil, &result)
        }
        return (status, result)
    }

    static func reading(_ result: cyrinx_measure_decay_result_t, _ index: Int)
        -> cyrinx_measure_decay_reading_t
    {
        withUnsafeBytes(of: result.readings) { $0.bindMemory(to: cyrinx_measure_decay_reading_t.self)[index] }
    }

    /// Energy e^(-n/tau): the remaining energy from sample i is e^(-i/tau) of the total (the
    /// window holds 70 time constants), so -10 dB falls at the first i > tau ln 10.
    static func exponential(tau: Double, count: Int = 24000) -> [Double] {
        (0..<count).map { exp(-Double($0) / (2 * tau)) }
    }

    /// The first sample at which e^(-i/tau) drops below 10^(dB/10), in ms.
    static func crossingMs(tau: Double, dB: Double) -> Double {
        (floor(-tau * dB / 10 * log(10)) + 1) / 48
    }

    @Test func structuresHaveTheirNamedSizes() {
        #expect(MemoryLayout<cyrinx_measure_decay_reading_t>.size == 40)
        #expect(MemoryLayout<cyrinx_measure_decay_result_t>.size == Int(CYRINX_MEASURE_DECAY_RESULT_V1_SIZE))
        #expect(MemoryLayout<cyrinx_measure_guard_energy_t>.size == 40)
        #expect(
            MemoryLayout<cyrinx_measure_guard_policy_input_t>.size
                == Int(CYRINX_MEASURE_GUARD_POLICY_INPUT_V1_SIZE))
        #expect(
            MemoryLayout<cyrinx_measure_guard_policy_result_t>.size
                == Int(CYRINX_MEASURE_GUARD_POLICY_RESULT_V1_SIZE))
    }

    /// An exponential decay whose -10 dB point is 16.5 ms (half a sample past 792) reads the next
    /// sample, 16.52 ms, and the -15 and -20 dB points 1.5 and 2 times later, to the sample. The
    /// time constant keeps every crossing half a sample from an integer, so rounding cannot move it.
    @Test func anExponentialDecayReadsItsAnalyticCrossings() {
        let tau = 792.5 / log(10)
        let (status, result) = Self.spread(Self.exponential(tau: tau))
        #expect(status == CYRINX_STATUS_OK)
        #expect(result.validity == CYRINX_MEASURE_VALID)
        #expect(result.truncated == 0)
        for (index, dB) in [-10.0, -15.0, -20.0].enumerated() {
            let r = Self.reading(result, index)
            #expect(r.validity == CYRINX_MEASURE_VALID)
            #expect(r.threshold_db == dB)
            #expect(abs(r.ms - Self.crossingMs(tau: tau, dB: dB)) < 1e-9)
            #expect(r.ms_low <= r.ms && r.ms <= r.ms_high)
        }
        #expect(abs(Self.reading(result, 0).ms - 16.5) < 0.05)
    }

    /// Two slopes: a fast decay holding 99% of the energy and a slow one holding 1%. The -10 dB
    /// point follows the fast slope; the -20 dB point lies where the slow tail dominates.
    @Test func aTwoSlopeDecayReadsEachSlopeWhereItGoverns() {
        let fast = 200.0, slow = 4000.0
        let energy = (0..<24000).map { (index: Int) -> Double in
            let at = Double(index)
            return 0.99 / fast * exp(-at / fast) + 0.01 / slow * exp(-at / slow)
        }
        let tail = energy.map { $0.squareRoot() }
        let (_, result) = Self.spread(tail)
        // Expected crossings by direct summation of the same energies.
        var remaining = [Double](repeating: 0, count: energy.count)
        var acc = 0.0
        for index in stride(from: energy.count - 1, through: 0, by: -1) {
            acc += energy[index]
            remaining[index] = acc
        }
        for (index, dB) in [-10.0, -15.0, -20.0].enumerated() {
            let first = remaining.firstIndex { 10 * log10($0 / remaining[0]) < dB }!
            #expect(abs(Self.reading(result, index).ms - Double(first) / 48) < 1e-9)
        }
        // The fast slope alone would cross -20 dB at 200 ln(100) samples, 19.2 ms; the slow tail
        // holds it later.
        #expect(Self.reading(result, 0).ms < 12)
        #expect(Self.reading(result, 2).ms > 20)
    }

    /// One reflection at 30 ms with a quarter of the main tap's energy: every threshold reads the
    /// reflection, 30 ms plus one sample (scratch/garage/test_delay_spread.py pins the same).
    @Test func aDiscreteReflectionIsFoundAtEveryThreshold() {
        var tail = [Double](repeating: 0, count: 24000)
        tail[0] = 1
        tail[1440] = 0.5
        let (_, result) = Self.spread(tail)
        for index in 0..<3 {
            #expect(abs(Self.reading(result, index).ms - 1441.0 / 48) < 1e-9)
        }
    }

    /// A decay in a known noise floor (noise 0.7% of the window's energy, past the 0.1% at which
    /// it is negligible) is truncated where the fit meets the floor plus the 10 dB margin, about
    /// 50 ms; the -10 dB figure stays within 1 ms of the noiseless answer.
    @Test func aNoisyDecayIsTruncatedAtTheFloorAndStillReadsTheDecay() {
        let tau = 792.5 / log(10)
        var noise = Measure.Noise(seed: 21)
        let sigma = 0.01
        let tail = Self.exponential(tau: tau).map { $0 + noise.normal() * sigma }
        let (_, result) = Self.spread(tail, noise: sigma * sigma)
        #expect(result.validity == CYRINX_MEASURE_VALID)
        #expect(result.truncated == 1)
        #expect(result.noise_fraction > 1e-3)
        #expect(result.truncation_ms > 30 && result.truncation_ms < 200)
        // The fit's slope is the decay's: 10 log10(e) / tau dB per sample.
        let slope = -10 * log10(M_E) / tau * 48
        #expect(abs(result.fit_slope_db_per_ms / slope - 1) < 0.05)
        let r = Self.reading(result, 0)
        #expect(r.truncated == 1)
        #expect(abs(r.ms - Self.crossingMs(tau: tau, dB: -10)) < 1)
    }

    /// A response whose last sample still holds 5% of its energy (-13 dB) crosses -10 dB at
    /// once but has not fallen 15 or 20 dB by the end of a covered horizon: those are
    /// unresolved there; the same tail from a recording that ended early is window-limited.
    @Test func aCrossingPastTheWindowIsNamedNotGuessed() {
        var tail = [Double](repeating: 0, count: 12000)
        tail[0] = 1
        tail[11999] = (0.05 / 0.95).squareRoot()
        let covered = Self.spread(tail, horizonMs: 250).result
        #expect(Self.reading(covered, 0).validity == CYRINX_MEASURE_VALID)
        #expect(Self.reading(covered, 2).validity == CYRINX_MEASURE_UNRESOLVED_AT_HORIZON)
        #expect(Self.reading(covered, 2).ms == 0)
        let short = Self.spread(tail, support: CYRINX_MEASURE_SUPPORT_RECORDING_ENDED_EARLY, horizonMs: 250)
            .result
        #expect(Self.reading(short, 2).validity == CYRINX_MEASURE_WINDOW_LIMITED)
        #expect(short.validity == CYRINX_MEASURE_VALID)
    }

    /// A lone tap in noise that is not negligible has no diffuse decay to fit, and a response
    /// drowned in noise meets the floor at once: both are stated, neither is a number.
    @Test func undecidableResponsesCarryTheirReason() {
        var noise = Measure.Noise(seed: 22)
        var tap = (0..<24000).map { _ in noise.normal() * 0.01 }
        tap[0] = 1
        let lone = Self.spread(tap, noise: 1e-4).result
        #expect(lone.validity == CYRINX_MEASURE_UNSUPPORTED_FIT)
        #expect(
            Self.reading(lone, 0).validity == CYRINX_MEASURE_UNSUPPORTED_FIT && Self.reading(lone, 0).ms == 0)

        let silent = Self.spread([Double](repeating: 0, count: 100)).result
        #expect(silent.validity == CYRINX_MEASURE_INVALID_SILENT)
        let one = Self.spread([1]).result
        #expect(one.validity == CYRINX_MEASURE_INVALID_TOO_SHORT)
        var broken = Self.exponential(tau: 300)
        broken[7] = .infinity
        #expect(Self.spread(broken).result.validity == CYRINX_MEASURE_INVALID_NONFINITE)
    }

    @Test func malformedDelaySpreadCallsWriteNothing() {
        let tail = Self.exponential(tau: 300)
        var result = Self.emptyDecay()
        result.reserved0 = 5
        let before = result
        tail.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress
            let n = buffer.count
            let ok = CYRINX_MEASURE_SUPPORT_OK
            #expect(
                cyrinx_measure_delay_spread(nil, n, 0, ok, 500, nil, &result)
                    == CYRINX_STATUS_ERR_INVALID_ARGUMENT
            )
            #expect(
                cyrinx_measure_delay_spread(base, n, -1, ok, 500, nil, &result)
                    == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
            #expect(
                cyrinx_measure_delay_spread(base, n, .nan, ok, 500, nil, &result)
                    == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
            #expect(
                cyrinx_measure_delay_spread(base, n, 0, 7, 500, nil, &result)
                    == CYRINX_STATUS_ERR_INVALID_ARGUMENT
            )
            #expect(
                cyrinx_measure_delay_spread(base, n, 0, ok, .infinity, nil, &result)
                    == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
            #expect(
                cyrinx_measure_delay_spread(base, n, 0, ok, 500, nil, nil)
                    == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        }
        #expect(Measure.sameBytes(before, result))
        var wrong = Self.emptyDecay()
        wrong.abi_version = 9
        let status = tail.withUnsafeBufferPointer {
            cyrinx_measure_delay_spread(
                $0.baseAddress, $0.count, 0, CYRINX_MEASURE_SUPPORT_OK, 500, nil, &wrong)
        }
        #expect(status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

    static func guards(_ tail: [Double], noise: Double = 0, _ lengths: [UInt32])
        -> [cyrinx_measure_guard_energy_t]
    {
        var out = [cyrinx_measure_guard_energy_t](
            repeating: cyrinx_measure_guard_energy_t(), count: lengths.count)
        let status = tail.withUnsafeBufferPointer { t in
            lengths.withUnsafeBufferPointer { g in
                out.withUnsafeMutableBufferPointer {
                    cyrinx_measure_guard_energy(
                        t.baseAddress, t.count, noise, g.baseAddress, UInt32(g.count), $0.baseAddress)
                }
            }
        }
        precondition(status == CYRINX_STATUS_OK)
        return out
    }

    /// Taps at 0 and 1000 samples with energies 1 and 0.25: a 768-sample guard leaves 0.2 of the
    /// energy late and sees a 6.02 dB signal-to-echo ratio; 2048 leaves none; 30000 is longer
    /// than the window.
    @Test func guardEnergyOfKnownTaps() {
        var tail = [Double](repeating: 0, count: 24000)
        tail[0] = 1
        tail[1000] = 0.5
        let out = Self.guards(tail, [768, 2048, 30000])
        #expect(out[0].validity == CYRINX_MEASURE_VALID && abs(out[0].late_fraction - 0.2) < 1e-12)
        #expect(
            out[0].ser_validity == CYRINX_MEASURE_VALID
                && abs(out[0].signal_to_echo_db - 10 * log10(4)) < 1e-9)
        #expect(out[1].validity == CYRINX_MEASURE_VALID && out[1].late_fraction == 0)
        // Nothing outside a window that holds both taps: no echo stands clear of the (zero) noise.
        #expect(out[1].ser_validity == CYRINX_MEASURE_NOISE_LIMITED)
        #expect(
            out[2].validity == CYRINX_MEASURE_WINDOW_LIMITED
                && out[2].ser_validity == CYRINX_MEASURE_WINDOW_LIMITED)
        #expect(out[2].guard_samples == 30000)
    }

    /// With a known noise floor the late fraction removes the noise's expected energy: an
    /// exponential decay in noise reads within 0.01 of its noiseless late fraction.
    @Test func guardEnergyRemovesTheNoiseFloor() {
        let tau = 792.0 / log(10)
        let clean = Self.exponential(tau: tau)
        var noise = Measure.Noise(seed: 23)
        let sigma = 3e-3
        let noisy = clean.map { $0 + noise.normal() * sigma }
        let reference = Self.guards(clean, [768])[0]
        let measured = Self.guards(noisy, noise: sigma * sigma, [768])[0]
        #expect(abs(reference.late_fraction - exp(-768 / tau)) < 1e-6)
        #expect(abs(measured.late_fraction - reference.late_fraction) < 0.01)
        #expect(measured.late_fraction_raw > measured.late_fraction)
        let drowned = Self.guards(noisy.map { $0 * 1e-3 }, noise: sigma * sigma, [768])[0]
        #expect(drowned.validity == CYRINX_MEASURE_NOISE_LIMITED && drowned.late_fraction == 0)
    }
}
