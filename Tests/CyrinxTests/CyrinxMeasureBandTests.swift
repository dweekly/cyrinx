import CCyrinx
import Foundation
import Testing

/// The band-limited impulse response (C3-20a).
@Suite struct CyrinxMeasureBandTests {
    /// A single unit tap limited to 2-4 kHz has a band-limited main tap of 2 x 2000 / 48000 (the
    /// one-sided band's share of the spectrum, both halves of a real response), and a 30 ms
    /// reflection of gain 0.5 is still there at its delay. A band holding no bin of the
    /// deconvolution is still valid input; a malformed band is misuse.
    @Test func aBandLimitedResponseKeepsItsTapsAtTheBandsShare() throws {
        let capture = Measure.through(
            Measure.sweep(amplitude: 0.5), taps: [(0, 1.0), (1440, 0.5)], lead: 5000, tail: 30_000)
        var input = Measure.irInput()
        var result = Measure.emptyIRResult()
        var band = cyrinx_measure_band_t(lo_hz: 2000, hi_hz: 4000)
        var ir = [Double](repeating: 0, count: 24240)
        let status = capture.withUnsafeBufferPointer { c in
            input.capture = Measure.view(c)
            return ir.withUnsafeMutableBufferPointer {
                cyrinx_measure_impulse_response_band(
                    Measure.sounder, &input, &band, $0.baseAddress, $0.count, &result)
            }
        }
        #expect(status == CYRINX_STATUS_OK && result.validity == CYRINX_MEASURE_VALID)
        let tap = Int(result.peak_offset)
        #expect(abs(ir[tap] - 2 * 2000.0 / 48000) < 0.005)
        #expect(abs(ir[tap + 1440] - 0.5 * 2 * 2000.0 / 48000) < 0.005)
        var bad = cyrinx_measure_band_t(lo_hz: 5000, hi_hz: 4000)
        let refused = capture.withUnsafeBufferPointer { c in
            input.capture = Measure.view(c)
            return cyrinx_measure_impulse_response_band(Measure.sounder, &input, &bad, nil, 0, &result)
        }
        #expect(refused == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        let missing = capture.withUnsafeBufferPointer { c in
            input.capture = Measure.view(c)
            return cyrinx_measure_impulse_response_band(Measure.sounder, &input, nil, nil, 0, &result)
        }
        #expect(missing == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }
}
