import CCyrinx
import Foundation

/// Helpers for the C measurement tests (cyrinx_measure.h): deterministic noise, channel views,
/// and calls that keep the sample arrays alive for the duration of the C call.
enum Measure {
    static let sampleRate = Double(CYRINX_MEASURE_SAMPLE_RATE)

    /// SplitMix64 with Box-Muller normals, so fixtures are the same on every run.
    struct Noise {
        var state: UInt64

        init(seed: UInt64) { state = seed }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }

        mutating func normal() -> Double {
            let u1 = max(uniform(), 1e-300)
            let u2 = uniform()
            return (-2 * log(u1)).squareRoot() * cos(2 * Double.pi * u2)
        }

        mutating func gaussian(_ count: Int, sigma: Double) -> [Float] {
            (0..<count).map { _ in Float(normal() * sigma) }
        }
    }

    static func sine(_ count: Int, hz: Double, amplitude: Double) -> [Float] {
        (0..<count).map { Float(amplitude * sin(2 * Double.pi * hz * Double($0) / sampleRate)) }
    }

    static func view(_ pointer: UnsafeBufferPointer<Float>, first: UInt64 = 0, stride: UInt32 = 1)
        -> cyrinx_measure_channel_t
    {
        cyrinx_measure_channel_t(
            samples: pointer.baseAddress, sample_count: UInt64(pointer.count), first_sample: first,
            stride: stride, reserved0: 0)
    }

    static func passiveInput(channels: Int, bands: [(Double, Double)], nfft: UInt32 = 8192)
        -> cyrinx_measure_passive_input_t
    {
        var input = cyrinx_measure_passive_input_t()
        input.struct_size = CYRINX_MEASURE_PASSIVE_INPUT_V1_SIZE
        input.abi_version = CYRINX_MEASURE_PASSIVE_INPUT_ABI_VERSION
        input.channel_count = UInt32(channels)
        input.welch_nfft = nfft
        input.band_count = UInt32(bands.count)
        input.max_duplicate_lag = 64
        input.clip_threshold = 0.99
        withUnsafeMutableBytes(of: &input.bands) { raw in
            let table = raw.bindMemory(to: cyrinx_measure_band_t.self)
            for (index, band) in bands.enumerated() {
                table[index] = cyrinx_measure_band_t(lo_hz: band.0, hi_hz: band.1)
            }
        }
        return input
    }

    static func emptyPassiveResult() -> cyrinx_measure_passive_result_t {
        var result = cyrinx_measure_passive_result_t()
        result.struct_size = CYRINX_MEASURE_PASSIVE_RESULT_V1_SIZE
        result.abi_version = CYRINX_MEASURE_PASSIVE_RESULT_ABI_VERSION
        return result
    }

    /// Run the passive measurement on one or two channels; `edit` may change the input after the
    /// channel views are set.
    static func passive(
        _ channels: [[Float]], bands: [(Double, Double)] = [(300, 23000)], nfft: UInt32 = 8192,
        allocator: cyrinx_measure_allocator_t? = nil,
        edit: (inout cyrinx_measure_passive_input_t) -> Void = { _ in }
    ) -> (status: cyrinx_abi_status_t, result: cyrinx_measure_passive_result_t) {
        var input = passiveInput(channels: channels.count, bands: bands, nfft: nfft)
        var result = emptyPassiveResult()
        let first = channels[0]
        let second = channels.count > 1 ? channels[1] : []
        let status = first.withUnsafeBufferPointer { a in
            second.withUnsafeBufferPointer { b in
                withUnsafeMutableBytes(of: &input.channels) { raw in
                    let table = raw.bindMemory(to: cyrinx_measure_channel_t.self)
                    table[0] = view(a)
                    if channels.count > 1 { table[1] = view(b) }
                }
                edit(&input)
                guard var allocator else { return cyrinx_measure_passive(&input, nil, &result) }
                return cyrinx_measure_passive(&input, &allocator, &result)
            }
        }
        return (status, result)
    }

    static func channel(_ result: cyrinx_measure_passive_result_t, _ index: Int)
        -> cyrinx_measure_passive_channel_t
    {
        withUnsafeBytes(of: result.channels) {
            $0.bindMemory(to: cyrinx_measure_passive_channel_t.self)[index]
        }
    }

    static func bandPower(_ channel: cyrinx_measure_passive_channel_t, _ index: Int) -> Double {
        withUnsafeBytes(of: channel.band_power) { $0.bindMemory(to: Double.self)[index] }
    }

    /// An allocator that counts live blocks and can be told to fail its n-th call.
    final class CountingAllocator {
        var live = 0
        var calls = 0
        var failAt = -1

        /// The C allocator; valid while this object is alive.
        var c: cyrinx_measure_allocator_t {
            cyrinx_measure_allocator_t(
                allocate: { user, bytes in
                    let counter = Unmanaged<CountingAllocator>.fromOpaque(user!).takeUnretainedValue()
                    counter.calls += 1
                    if counter.calls == counter.failAt { return nil }
                    counter.live += 1
                    return malloc(bytes)
                },
                release: { user, pointer in
                    let counter = Unmanaged<CountingAllocator>.fromOpaque(user!).takeUnretainedValue()
                    counter.live -= 1
                    free(pointer)
                },
                user: Unmanaged.passUnretained(self).toOpaque())
        }
    }

    /// Whether two values of a C struct have identical bytes.
    static func sameBytes<T>(_ a: T, _ b: T) -> Bool {
        withUnsafeBytes(of: a) { x in withUnsafeBytes(of: b) { y in x.elementsEqual(y) } }
    }
}
