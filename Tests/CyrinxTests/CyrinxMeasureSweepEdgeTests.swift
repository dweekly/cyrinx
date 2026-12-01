import CCyrinx
import Foundation
import Testing

/// Edge cases of the impulse response found in review (C3-20a): nothing written to the
/// response buffer on a failed call, a main tap past the recording's end, and constant input.
@Suite struct CyrinxMeasureSweepEdgeTests {
    static let sweepLength = Int(CYRINX_MEASURE_ESS_V1_SAMPLES)

    /// Failing each allocation in turn leaves a sentinel-filled response buffer untouched.
    @Test func aFailedCallWritesNothingToTheResponseBuffer() throws {
        let counter = Measure.CountingAllocator()
        var allocator = counter.c
        var handle: OpaquePointer?
        #expect(cyrinx_measure_sounder_create(0.5, &allocator, &handle) == CYRINX_STATUS_OK)
        let sounder = try #require(handle)
        defer { cyrinx_measure_sounder_destroy(sounder) }
        var noise = Measure.Noise(seed: 41)
        let tone = noise.gaussian(8 * 48000, sigma: 1e-3)
        let capture = Measure.through(Measure.sweep(amplitude: 0.5), taps: [(0, 1)], lead: 100, tail: 30_000)
        counter.calls = 0
        _ = Measure.impulseResponse(capture: capture, roomTone: tone, sounder: sounder)
        let total = counter.calls
        #expect(total >= 4)
        for failing in 1...total {
            counter.calls = 0
            counter.failAt = failing
            var input = Measure.irInput()
            var result = Measure.emptyIRResult()
            var ir = [Double](repeating: -999, count: 24240)
            let status = capture.withUnsafeBufferPointer { c in
                tone.withUnsafeBufferPointer { t in
                    input.capture = Measure.view(c)
                    input.room_tone = Measure.view(t)
                    return ir.withUnsafeMutableBufferPointer {
                        cyrinx_measure_impulse_response(sounder, &input, &$0[0], $0.count, &result)
                    }
                }
            }
            #expect(status == CYRINX_STATUS_ERR_INTERNAL)
            #expect(ir.allSatisfy { $0 == -999 })
            #expect(result.validity == 0 && result.ir_length == 0)
        }
        counter.failAt = -1
    }

    /// The sweep cut off before its end: the main tap would fall past the recording.
    @Test func aMainTapPastTheRecordingIsRefused() {
        let sweep = Measure.sweep(amplitude: 0.5)
        let capture = [Float](repeating: 0, count: 10_000) + Array(sweep[0..<(Self.sweepLength - 10_000)])
        #expect(capture.count == Self.sweepLength)
        let call = Measure.impulseResponse(capture: capture)
        #expect(call.status == CYRINX_STATUS_OK)
        #expect(call.result.validity == CYRINX_MEASURE_INVALID_TOO_SHORT)
        #expect(call.result.ir_length == 0 && call.result.peak_offset == 0 && call.result.peak_value == 0)
    }

    /// A constant capture or room tone has nothing to deconvolve: no tap, no noise floor.
    @Test func constantInputHasNoVariation() {
        let constant = [Float](repeating: 0.25, count: Self.sweepLength + 500)
        let call = Measure.impulseResponse(capture: constant, roomTone: constant)
        #expect(call.result.validity == CYRINX_MEASURE_INVALID_NO_VARIATION)
        #expect(call.result.noise_validity == CYRINX_MEASURE_INVALID_NO_VARIATION)
        #expect(call.result.peak_to_noise_db == 0 && call.result.noise_power == 0)
    }
}
