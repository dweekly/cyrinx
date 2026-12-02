import CCyrinx
import Foundation
import Testing

/// The sounding sweep and the impulse response recovered from a recording of it (C3-20a).
/// Channels are built from discrete taps with known delays and gains, so the recovered response
/// has a known answer.
@Suite struct CyrinxMeasureSweepTests {
    static let sweepLength = Int(CYRINX_MEASURE_ESS_V1_SAMPLES)
    static let taps: [(Int, Double)] = [(0, 1.0), (700, 0.4), (2400, -0.2)]

    @Test func structuresHaveTheirNamedSizes() {
        #expect(MemoryLayout<cyrinx_measure_ir_input_t>.size == Int(CYRINX_MEASURE_IR_INPUT_V1_SIZE))
        #expect(MemoryLayout<cyrinx_measure_ir_result_t>.size == Int(CYRINX_MEASURE_IR_RESULT_V1_SIZE))
        #expect(MemoryLayout<cyrinx_measure_ir_input_t>.offset(of: \.room_tone) == 56)
        #expect(MemoryLayout<cyrinx_measure_ir_result_t>.offset(of: \.horizon_ms) == 88)
    }

    /// The sweep's ends fade in and out, it never exceeds its amplitude, and its instantaneous
    /// frequency rises: zero crossings are denser in the last 10 ms than in the first 100 ms.
    @Test func theSweepIsTheDeclaredExponentialSweep() {
        let x = Measure.sweep(amplitude: 0.5)
        #expect(x.count == Self.sweepLength)
        #expect(x[0] == 0 && abs(x[Self.sweepLength - 1]) < 1e-6)
        #expect(x.map { abs($0) }.max()! <= 0.5)
        #expect(x.map { abs($0) }.max()! > 0.49)
        func crossings(_ slice: ArraySlice<Float>) -> Int {
            zip(slice, slice.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
        }
        let early = Double(crossings(x[960..<5760])) / 4800
        let late = Double(crossings(x[(Self.sweepLength - 1440)..<(Self.sweepLength - 960)])) / 480
        #expect(late > 100 * early)
        var out = [Float](repeating: 0, count: Self.sweepLength - 1)
        let short = out.withUnsafeMutableBufferPointer {
            cyrinx_measure_ess_v1_render(0.5, $0.baseAddress, $0.count)
        }
        #expect(short == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        for bad in [0.0, -0.1, 1.5, Double.nan] {
            var full = [Float](repeating: 0, count: Self.sweepLength)
            let status = full.withUnsafeMutableBufferPointer {
                cyrinx_measure_ess_v1_render(bad, $0.baseAddress, $0.count)
            }
            #expect(status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        }
        var handle: OpaquePointer?
        #expect(cyrinx_measure_sounder_create(0, nil, &handle) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(handle == nil)
    }

    /// Three taps at 0, 700 and 2400 samples with gains 1, 0.4 and -0.2, 10000 samples of lead.
    /// The main tap lands where the sweep ends in the full convolution and each tap is recovered
    /// within 1% of the main tap (the response is band-limited to 60 Hz - 23.5 kHz).
    @Test func knownTapsAreRecoveredAtTheirDelays() throws {
        let capture = Measure.through(
            Measure.sweep(amplitude: 0.5), taps: Self.taps, lead: 10_000, tail: 48_000)
        let call = Measure.impulseResponse(capture: capture)
        let (status, result, ir) = (call.status, call.result, call.ir)
        #expect(status == CYRINX_STATUS_OK)
        #expect(result.validity == CYRINX_MEASURE_VALID)
        #expect(result.support == CYRINX_MEASURE_SUPPORT_OK)
        #expect(result.peak_index == UInt64(10_000 + Self.sweepLength - 1))
        #expect(result.peak_offset == 240)
        #expect(result.ir_length == 240 + 24000)
        #expect(result.horizon_ms == 500)
        let tap = Int(result.peak_offset)
        for (delay, gain) in Self.taps {
            #expect(abs(ir[tap + delay] - gain) < 0.01)
        }
        #expect(abs(result.peak_value - 1) < 0.01)
        #expect(result.noise_validity == CYRINX_MEASURE_NOT_APPLICABLE)
        // Away from the taps the response is small.
        #expect(abs(ir[tap + 1500]) < 0.01)
    }

    /// A recording that stops 1000 samples after the sweep supports 1001 samples after the tap.
    @Test func aRecordingThatEndsEarlyIsReportedWithTheHorizonItSupports() {
        let capture = Measure.through(
            Measure.sweep(amplitude: 0.5), taps: Self.taps, lead: 10_000, tail: 1000)
        let call = Measure.impulseResponse(capture: capture)
        let (status, result, ir) = (call.status, call.result, call.ir)
        #expect(status == CYRINX_STATUS_OK)
        #expect(result.validity == CYRINX_MEASURE_VALID)
        #expect(result.support == CYRINX_MEASURE_SUPPORT_RECORDING_ENDED_EARLY)
        #expect(result.ir_length == 240 + 1001)
        #expect(ir.count == 1241)
        #expect(abs(result.horizon_ms - 1001.0 / 48) < 1e-9)
    }

    /// White noise of standard deviation 1e-3 through the inverse filter has power
    /// 1e-6 times the filter's energy, which scratch/garage/delay_spread.py records as
    /// 8.3359e-05 at amplitude 0.5.
    @Test func roomToneIsMeasuredThroughTheSameFilter() {
        var noise = Measure.Noise(seed: 11)
        let tone = noise.gaussian(8 * 48000, sigma: 1e-3)
        var capture = Measure.through(
            Measure.sweep(amplitude: 0.5), taps: Self.taps, lead: 10_000, tail: 48_000)
        for index in capture.indices { capture[index] += Float(noise.normal() * 1e-3) }
        let call = Measure.impulseResponse(capture: capture, roomTone: tone)
        let (status, result) = (call.status, call.result)
        #expect(status == CYRINX_STATUS_OK)
        #expect(result.noise_validity == CYRINX_MEASURE_VALID)
        #expect(result.noise_samples_used == UInt64(8 * 48000 - Self.sweepLength + 1))
        #expect(abs(result.noise_power / (1e-6 * 8.3359e-05) - 1) < 0.05)
        let expected = 10 * log10(result.peak_value * result.peak_value / result.noise_power)
        #expect(abs(result.peak_to_noise_db - expected) < 1e-9)
        #expect(result.peak_to_noise_db > 60)
    }

    @Test func recordingsThatCannotHoldTheSweepAreRefused() {
        let sweep = Measure.sweep(amplitude: 0.5)
        let short = Measure.impulseResponse(capture: Array(sweep[0..<(Self.sweepLength - 1)]))
        #expect(short.status == CYRINX_STATUS_OK)
        #expect(short.result.validity == CYRINX_MEASURE_INVALID_TOO_SHORT)
        #expect(short.result.ir_length == 0 && short.result.peak_value == 0)

        var clipped = Measure.through(sweep, taps: [(0, 2.5)], lead: 1000, tail: 30_000)
        clipped = clipped.map { max(-1, min(1, $0)) }
        let hot = Measure.impulseResponse(capture: clipped)
        #expect(hot.result.validity == CYRINX_MEASURE_INVALID_CLIPPED)
        #expect(hot.result.capture_clipped > 1000 && hot.result.ir_length == 0)

        var broken = Measure.through(sweep, taps: [(0, 1.0)], lead: 1000, tail: 30_000)
        broken[5] = .nan
        let nan = Measure.impulseResponse(capture: broken)
        #expect(nan.result.validity == CYRINX_MEASURE_INVALID_NONFINITE)
        #expect(nan.result.capture_nonfinite == 1)

        let silent = Measure.impulseResponse(capture: [Float](repeating: 0, count: Self.sweepLength + 1000))
        #expect(silent.result.validity == CYRINX_MEASURE_INVALID_SILENT)

        // A room tone no longer than the inverse filter has no fully overlapped interior.
        var noise = Measure.Noise(seed: 12)
        let tone = noise.gaussian(Self.sweepLength, sigma: 1e-3)
        let toneless = Measure.impulseResponse(
            capture: Measure.through(sweep, taps: [(0, 1)], lead: 0, tail: 30_000),
            roomTone: tone)
        #expect(toneless.result.validity == CYRINX_MEASURE_VALID)
        #expect(toneless.result.noise_validity == CYRINX_MEASURE_INVALID_TOO_SHORT)
        #expect(toneless.result.noise_power == 0 && toneless.result.peak_to_noise_db == 0)
    }

    @Test func malformedInputsAreRejectedWithoutWritingTheResult() {
        let capture = Measure.through(Measure.sweep(amplitude: 0.5), taps: [(0, 1)], lead: 0, tail: 2000)
        var edits: [(inout cyrinx_measure_ir_input_t) -> Void] = []
        edits.append { $0.abi_version = 0 }
        edits.append { $0.struct_size = 8 }
        edits.append { $0.horizon_samples = 0 }
        edits.append { $0.horizon_samples = CYRINX_MEASURE_MAX_HORIZON_SAMPLES + 1 }
        edits.append { $0.pre_tap_samples = CYRINX_MEASURE_MAX_PRE_TAP_SAMPLES + 1 }
        edits.append { $0.clip_threshold = -1 }
        edits.append { $0.capture.stride = 0 }
        edits.append { $0.room_tone.stride = 1 }  // a half-filled room tone is neither present nor absent
        for edit in edits {
            var result = Measure.emptyIRResult()
            result.reserved0 = 77
            let before = result
            var input = Measure.irInput()
            let status = capture.withUnsafeBufferPointer { buffer in
                input.capture = Measure.view(buffer)
                edit(&input)
                return cyrinx_measure_impulse_response(Measure.sounder, &input, nil, 0, &result)
            }
            #expect(status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
            #expect(Measure.sameBytes(before, result))
        }
        // An impulse-response buffer smaller than pre-tap plus horizon is refused up front.
        var input = Measure.irInput()
        var result = Measure.emptyIRResult()
        var small = [Double](repeating: 0, count: 100)
        let status = capture.withUnsafeBufferPointer { buffer in
            input.capture = Measure.view(buffer)
            return small.withUnsafeMutableBufferPointer {
                cyrinx_measure_impulse_response(Measure.sounder, &input, $0.baseAddress, $0.count, &result)
            }
        }
        #expect(status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(result.validity == 0 && result.ir_length == 0)
        #expect(
            cyrinx_measure_impulse_response(nil, &input, nil, 0, &result)
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

    /// Every allocation goes through the injected allocator and is released; making each one fail
    /// in turn returns an internal error, writes no result and leaks nothing.
    @Test func everyAllocationIsInjectedReleasedAndFailureSafe() throws {
        let counter = Measure.CountingAllocator()
        var allocator = counter.c

        var handle: OpaquePointer?
        #expect(cyrinx_measure_sounder_create(0.5, &allocator, &handle) == CYRINX_STATUS_OK)
        let createCalls = counter.calls
        #expect(createCalls > 0 && counter.live == 1 + 1)  // the context and its inverse filter
        let sounder = try #require(handle)
        defer { cyrinx_measure_sounder_destroy(sounder) }

        var noise = Measure.Noise(seed: 13)
        let tone = noise.gaussian(8 * 48000, sigma: 1e-3)
        let capture = Measure.through(Measure.sweep(amplitude: 0.5), taps: Self.taps, lead: 100, tail: 30_000)
        counter.calls = 0
        let good = Measure.impulseResponse(capture: capture, roomTone: tone, sounder: sounder)
        #expect(good.status == CYRINX_STATUS_OK && good.result.noise_validity == CYRINX_MEASURE_VALID)
        let callCalls = counter.calls
        #expect(counter.live == 2)
        for failing in 1...callCalls {
            counter.calls = 0
            counter.failAt = failing
            let failed = Measure.impulseResponse(capture: capture, roomTone: tone, sounder: sounder)
            #expect(failed.status == CYRINX_STATUS_ERR_INTERNAL)
            #expect(failed.result.validity == 0 && failed.result.capture_samples == 0)
            #expect(counter.live == 2)
        }
        for failing in 1...createCalls {
            counter.calls = 0
            counter.failAt = failing
            var other: OpaquePointer?
            #expect(cyrinx_measure_sounder_create(0.5, &allocator, &other) == CYRINX_STATUS_ERR_INTERNAL)
            #expect(other == nil && counter.live == 2)
        }
        counter.failAt = -1
    }

    @Test func anAllocatorWithOneCallbackIsMisuse() {
        let counter = Measure.CountingAllocator()
        var half = counter.c
        half.allocate = nil
        var handle: OpaquePointer?
        #expect(cyrinx_measure_sounder_create(0.5, &half, &handle) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(handle == nil && counter.calls == 0)
    }
}
