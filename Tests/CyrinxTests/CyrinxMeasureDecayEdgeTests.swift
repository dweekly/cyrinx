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
            #expect(failed.status == CYRINX_STATUS_ERR_INTERNAL && failed.result.validity == 0)
            #expect(counter.live == 0)
        }
    }
}
