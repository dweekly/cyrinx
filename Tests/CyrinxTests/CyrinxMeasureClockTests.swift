import CCyrinx
import Foundation
import Testing

/// The clock offset between two devices (C3-20a), measured from a frame's repeated training
/// symbols by the estimator the clock-corrected receiver uses.
@Suite struct CyrinxMeasureClockTests {
    /// One frame of registered profile `id`, with `lead` samples of silence either side.
    static func frame(profile id: UInt32, lead: Int = 4800) throws -> (
        profile: cyrinx_profile_v2_t, wave: [Float]
    ) {
        var profile = cyrinx_profile_v2_t()
        profile.struct_size = CYRINX_PROFILE_V2_SIZE
        profile.abi_version = CYRINX_PROFILE_V2_ABI_VERSION
        try #require(cyrinx_profile_v2_get_by_id(id, &profile) == CYRINX_STATUS_OK)
        let payload = (0..<64).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) }
        let wave = try #require(C3V2.encode(profile, payload: payload))
        let pad = [Float](repeating: 0, count: lead)
        return (profile, pad + wave + pad)
    }

    /// x read at times i (1 + ppm 1e-6) by windowed-sinc interpolation (32 taps each side).
    static func stretch(_ x: [Float], ppm: Double) -> [Float] {
        let scale = 1 + ppm * 1e-6
        return (0..<x.count).map { i in
            let t = Double(i) * scale
            let base = Int(t.rounded(.down))
            var acc = 0.0
            for k in (base - 31)...(base + 32) where k >= 0 && k < x.count {
                let d = t - Double(k)
                let sinc = d == 0 ? 1 : sin(Double.pi * d) / (Double.pi * d)
                let window = 0.5 + 0.5 * cos(Double.pi * d / 32)
                acc += Double(x[k]) * sinc * window
            }
            return Float(acc)
        }
    }

    static func measure(_ profile: cyrinx_profile_v2_t, _ x: [Float])
        -> (status: cyrinx_abi_status_t, result: cyrinx_measure_clock_result_t)
    {
        var profile = profile
        var result = cyrinx_measure_clock_result_t()
        result.struct_size = CYRINX_MEASURE_CLOCK_RESULT_V1_SIZE
        result.abi_version = CYRINX_MEASURE_CLOCK_RESULT_ABI_VERSION
        let status = x.withUnsafeBufferPointer { buffer in
            var view = Measure.view(buffer)
            return cyrinx_measure_clock_offset(&profile, &view, 150, nil, &result)
        }
        return (status, result)
    }

    /// A frame recorded on a clock 30 ppm off reads back as that offset within 1 ppm, with the
    /// sign that removes it; the same frame on a shared clock reads within 1 ppm of zero.
    @Test func aKnownClockOffsetIsRecovered() throws {
        let (profile, x) = try Self.frame(profile: 2)
        let (status, still) = Self.measure(profile, x)
        #expect(status == CYRINX_STATUS_OK && still.validity == CYRINX_MEASURE_VALID)
        #expect(abs(still.ppm) < 1)
        #expect(still.coherence > 0.9 && still.passes >= 1)
        #expect(still.effective_bin_fraction > CYRINX_MEASURE_CLOCK_MIN_EFFECTIVE_BIN_FRACTION)
        for offset in [30.0, -8.0] {
            let (_, moved) = Self.measure(profile, Self.stretch(x, ppm: offset))
            #expect(moved.validity == CYRINX_MEASURE_VALID)
            #expect(abs(moved.ppm + offset) < 1, "measured \(moved.ppm) for a stretch of \(offset)")
        }
    }

    @Test func recordingsWithoutAFrameAreStated() throws {
        let (profile, x) = try Self.frame(profile: 2)
        #expect(Self.measure(profile, Array(x.prefix(1000))).1.validity == CYRINX_MEASURE_INVALID_TOO_SHORT)
        #expect(
            Self.measure(profile, [Float](repeating: 0, count: x.count)).1.validity
                == CYRINX_MEASURE_INVALID_SILENT)
        var noisy = x
        noisy[17] = .nan
        #expect(Self.measure(profile, noisy).1.validity == CYRINX_MEASURE_INVALID_NONFINITE)
        var noise = Measure.Noise(seed: 61)
        let hiss = noise.gaussian(x.count, sigma: 0.01)
        let (status, none) = Self.measure(profile, hiss)
        #expect(status == CYRINX_STATUS_OK)
        // Noise spreads over the band with no coherence between the training symbols, and a tone
        // has coherence on a handful of bins; neither is a frame (review finding, round 1).
        #expect(none.validity == CYRINX_MEASURE_NOT_APPLICABLE && none.ppm == 0)
        var tone = [Float](repeating: 0, count: x.count)
        for index in 2000..<26000 {
            tone[index] = Float(0.1 * sin(2 * Double.pi * 3000 * Double(index) / 48000))
        }
        let (_, toneResult) = Self.measure(profile, tone)
        #expect(toneResult.validity == CYRINX_MEASURE_NOT_APPLICABLE && toneResult.ppm == 0)
        var broken = profile
        broken.fft_size = 3
        #expect(Self.measure(broken, x).0 == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }
}
