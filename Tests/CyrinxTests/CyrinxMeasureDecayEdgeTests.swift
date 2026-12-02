import CCyrinx
import Foundation
import Testing

/// Edge cases of the delay-spread readout found in review (C3-20a).
@Suite struct CyrinxMeasureDecayEdgeTests {
    static func spread(_ tail: [Double], allocator: cyrinx_measure_allocator_t? = nil)
        -> (status: cyrinx_abi_status_t, result: cyrinx_measure_decay_result_t)
    {
        var result = cyrinx_measure_decay_result_t()
        result.struct_size = CYRINX_MEASURE_DECAY_RESULT_V1_SIZE
        result.abi_version = CYRINX_MEASURE_DECAY_RESULT_ABI_VERSION
        result.reserved0 = 0xA5A5  // a sentinel a failed call must leave in place
        let status = tail.withUnsafeBufferPointer { t in
            guard var allocator else {
                return cyrinx_measure_delay_spread(
                    t.baseAddress, t.count, 0, CYRINX_MEASURE_SUPPORT_OK, 500, nil,
                    &result)
            }
            return cyrinx_measure_delay_spread(
                t.baseAddress, t.count, 0, CYRINX_MEASURE_SUPPORT_OK, 500,
                &allocator, &result)
        }
        return (status, result)
    }

    /// A crossing on the window's last sample is past the horizon whatever the window's length.
    @Test func aCrossingOnTheLastSampleIsUnresolvedAtEveryLength() {
        for count in [12000, 24000, 48000] {
            var tail = [Double](repeating: 0, count: count)
            tail[0] = 1
            tail[count - 2] = 0.5
            let result = Self.spread(tail).result
            let reading = withUnsafeBytes(of: result.readings) {
                $0.bindMemory(to: cyrinx_measure_decay_reading_t.self)[0]
            }
            #expect(reading.validity == CYRINX_MEASURE_UNRESOLVED_AT_HORIZON, "window \(count)")
        }
    }

    /// The workspace comes from the injected allocator; each allocation failing in turn writes no
    /// result and leaks nothing.
    @Test func theWorkspaceUsesTheInjectedAllocator() {
        let tail = (0..<24000).map { exp(-Double($0) / 700) }
        let counter = Measure.CountingAllocator()
        let good = Self.spread(tail, allocator: counter.c)
        #expect(good.status == CYRINX_STATUS_OK && good.result.validity == CYRINX_MEASURE_VALID)
        let total = counter.calls
        #expect(total >= 3 && counter.live == 0)
        for failing in 1...total {
            counter.calls = 0
            counter.failAt = failing
            let failed = Self.spread(tail, allocator: counter.c)
            var untouched = cyrinx_measure_decay_result_t()
            untouched.struct_size = CYRINX_MEASURE_DECAY_RESULT_V1_SIZE
            untouched.abi_version = CYRINX_MEASURE_DECAY_RESULT_ABI_VERSION
            untouched.reserved0 = 0xA5A5
            #expect(failed.status == CYRINX_STATUS_ERR_INTERNAL)
            #expect(Measure.sameBytes(failed.result, untouched))
            #expect(counter.live == 0)
        }
    }

    /// Review finding (round 2): a response sitting exactly at the supplied noise floor has no
    /// energy above it; summation error must not turn that into a zero late share and a
    /// recommended guard.
    @Test func aResponseAtItsNoiseFloorIsNoiseLimited() {
        let tail = (0..<24000).map { $0 % 2 == 0 ? 0.01 : -0.01 }
        let guards = [UInt32](arrayLiteral: 240, 768, 2048, 4096, 8192)
        var out = [cyrinx_measure_guard_energy_t](
            repeating: cyrinx_measure_guard_energy_t(), count: guards.count)
        let status = tail.withUnsafeBufferPointer { t in
            guards.withUnsafeBufferPointer { g in
                out.withUnsafeMutableBufferPointer {
                    cyrinx_measure_guard_energy(
                        t.baseAddress, t.count, 1e-4, g.baseAddress, 5, $0.baseAddress)
                }
            }
        }
        #expect(status == CYRINX_STATUS_OK)
        for e in out {
            #expect(e.validity == CYRINX_MEASURE_NOISE_LIMITED && e.late_fraction == 0)
            #expect(e.ser_validity == CYRINX_MEASURE_NOISE_LIMITED)
        }
    }

    /// Review finding (round 3): a noiseless 1,024-sample tail with a unit main tap and a 2^-15
    /// echo at sample 500 has a real late share after a 240-sample guard (about 9.3e-10); the
    /// roundoff margin scales with the late energy, so it is not zeroed.
    @Test func aSmallEchoAfterAStrongTapIsNotRoundedAway() {
        var tail = [Double](repeating: 0, count: 1024)
        tail[0] = 1
        tail[500] = 1.0 / 32768
        let guards: [UInt32] = [240, 768]
        var out = [cyrinx_measure_guard_energy_t](repeating: cyrinx_measure_guard_energy_t(), count: 2)
        let status = tail.withUnsafeBufferPointer { t in
            guards.withUnsafeBufferPointer { g in
                out.withUnsafeMutableBufferPointer {
                    cyrinx_measure_guard_energy(t.baseAddress, t.count, 0, g.baseAddress, 2, $0.baseAddress)
                }
            }
        }
        #expect(status == CYRINX_STATUS_OK)
        #expect(out[0].validity == CYRINX_MEASURE_VALID)
        #expect(abs(out[0].late_fraction - out[0].late_fraction_raw) < 1e-15 && out[0].late_fraction > 9e-10)
        #expect(out[1].late_fraction == 0)
        // Review round 4: the signal-to-echo ratio is measurable too: 10 log10(2^30) = 90.309 dB.
        #expect(out[0].ser_validity == CYRINX_MEASURE_VALID)
        #expect(abs(out[0].signal_to_echo_db - 10 * log10(Double(1 << 30))) < 1e-9)
    }

    static func guardEnergy(_ tail: [Double], noise: Double, guards: [UInt32])
        -> [cyrinx_measure_guard_energy_t]
    {
        var out = [cyrinx_measure_guard_energy_t](
            repeating: cyrinx_measure_guard_energy_t(), count: guards.count)
        let status = tail.withUnsafeBufferPointer { t in
            guards.withUnsafeBufferPointer { g in
                out.withUnsafeMutableBufferPointer {
                    cyrinx_measure_guard_energy(
                        t.baseAddress, t.count, noise, g.baseAddress, UInt32(guards.count), $0.baseAddress)
                }
            }
        }
        #expect(status == CYRINX_STATUS_OK)
        return out
    }

    /// Review round 6: the inside window's tolerance scales with its own energy. Three equal
    /// 2^-15 steps on a +/-0.5 tail at noise power 0.25: one inside a 240-sample guard, two after.
    @Test func theInsideToleranceIsTheWindowsOwn() {
        var tail = (0..<96_000).map { $0 % 2 == 0 ? 0.5 : -0.5 }
        for i in [0, 1000, 2000] { tail[i] += tail[i] > 0 ? 1.0 / 32768 : -1.0 / 32768 }
        let e = Self.guardEnergy(tail, noise: 0.25, guards: [240])[0]
        #expect(e.ser_validity == CYRINX_MEASURE_VALID)
        #expect(abs(e.signal_to_echo_db + 10 * log10(2.0)) < 1e-3)
    }

    /// Review round 6: the ratio in dB never overflows to infinity. For exp(-i/23) and an
    /// 8192-sample guard every sample outside the best window is below the measurable range, so
    /// the ratio is NOISE_LIMITED rather than +inf.
    @Test func aVeryLargeRatioIsNotInfinite() {
        let tail = (0..<24_000).map { exp(-Double($0) / 23.0) }
        let e = Self.guardEnergy(tail, noise: 0, guards: [8192])[0]
        #expect(e.ser_validity == CYRINX_MEASURE_NOISE_LIMITED && e.signal_to_echo_db == 0)
    }

    /// Review rounds 7 and 8: turning a recording down changes no decision. exp(-i/23) at full
    /// gain and at 1e-8: guards whose late samples are measurable agree; for 8192 and 8554, whose
    /// late samples lie some 3,000 dB under the main tap, the late share is NOISE_LIMITED at
    /// both gains, so a zero-threshold policy recommends neither.
    @Test func theRecordingsGainChangesNothing() {
        let tail = (0..<24_000).map { exp(-Double($0) / 23.0) }
        let guards: [UInt32] = [240, 768, 2048, 4096, 8192, 8554]
        let loud = Self.guardEnergy(tail, noise: 0, guards: guards)
        let quiet = Self.guardEnergy(tail.map { $0 * 1e-8 }, noise: 0, guards: guards)
        for (a, b) in zip(loud, quiet) {
            #expect(a.validity == b.validity && a.ser_validity == b.ser_validity, "guard \(a.guard_samples)")
            #expect(
                abs(a.late_fraction - b.late_fraction) <= 1e-9 * a.late_fraction, "guard \(a.guard_samples)")
            #expect(abs(a.signal_to_echo_db - b.signal_to_echo_db) < 1e-6, "guard \(a.guard_samples)")
        }
        for e in loud + quiet where e.guard_samples >= 8192 {
            #expect(e.validity == CYRINX_MEASURE_NOISE_LIMITED, "guard \(e.guard_samples)")
        }
        #expect(loud[0].validity == CYRINX_MEASURE_VALID && loud[0].late_fraction > 0)
    }

    /// Review round 9: the cutoff is relative to the peak, so exp(-i/23.17) with an 8192 guard
    /// gets the same state at gain 1 and 1e-8; one negligible sample does not turn a measurable
    /// late sum into NOISE_LIMITED; a subnormal peak still gives the right late share.
    @Test func theMeasurableRangeIsRelativeToThePeak() {
        let tail = (0..<24_000).map { exp(-Double($0) / 23.17) }
        let loud = Self.guardEnergy(tail, noise: 0, guards: [8192])[0]
        let quiet = Self.guardEnergy(tail.map { $0 * 1e-8 }, noise: 0, guards: [8192])[0]
        #expect(loud.validity == quiet.validity && loud.ser_validity == quiet.ser_validity)
        #expect(abs(loud.late_fraction - quiet.late_fraction) <= 1e-9 * loud.late_fraction)

        var taps = [Double](repeating: 0, count: 1024)
        taps[0] = 1
        taps[500] = 0.001
        let plain = Self.guardEnergy(taps, noise: 1e-8, guards: [240])[0]
        taps[1023] = 1e-180
        let speck = Self.guardEnergy(taps, noise: 1e-8, guards: [240])[0]
        #expect(plain.validity == speck.validity && plain.late_fraction == speck.late_fraction)

        let tiny = Self.guardEnergy([1e-309, 5e-310, 0, 0], noise: 0, guards: [1])[0]
        #expect(tiny.validity == CYRINX_MEASURE_VALID && abs(tiny.late_fraction - 0.2) < 1e-6)
    }

    /// Review round 9: samples whose squares all underflow have no energy curve; the delay
    /// readout is silent, as delay_spread.measure says.
    @Test func aTailWithNoIntegratedEnergyIsSilent() {
        let tail = (0..<24_000).map { 1e-200 * exp(-Double($0) / 23.0) }
        var result = cyrinx_measure_decay_result_t()
        result.struct_size = CYRINX_MEASURE_DECAY_RESULT_V1_SIZE
        result.abi_version = CYRINX_MEASURE_DECAY_RESULT_ABI_VERSION
        let status = tail.withUnsafeBufferPointer {
            cyrinx_measure_delay_spread(
                $0.baseAddress, $0.count, 0, CYRINX_MEASURE_SUPPORT_OK, 500, nil, &result)
        }
        #expect(status == CYRINX_STATUS_OK)
        let readings = withUnsafeBytes(of: result.readings) {
            Array($0.bindMemory(to: cyrinx_measure_decay_reading_t.self))
        }
        #expect(readings.allSatisfy { $0.validity == CYRINX_MEASURE_INVALID_SILENT })
    }
}
