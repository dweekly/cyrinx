import Foundation

/// A synthetic desk channel: an exponentially decaying echo tail reaching 30 ms, a sample-clock
/// offset, and white noise. Written here, independent of the library's resampler.
enum DeskChannel {
    static let leadIn = 3000
    static let tail = 6000
    /// Echo arrivals: delays from 1 to 30 ms, amplitudes 0.2 exp(-delay / 10 ms) with random sign.
    static let echoTaps = 48
    static let snrDB = 25.0

    struct SplitMix {
        var state: UInt64
        init(_ seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }
        mutating func gaussian() -> Double {
            let u = max(uniform(), 1e-300)
            return (-2 * log(u)).squareRoot() * cos(2 * Double.pi * uniform())
        }
    }

    static func apply(_ wave: [Float], ppm: Double, seed: UInt64) -> [Float] {
        var rng = SplitMix(seed &+ 0xD35C)
        let padded = [Float](repeating: 0, count: leadIn) + wave + [Float](repeating: 0, count: tail)
        // Echo: direct path plus the decaying tail.
        var echoed = padded
        for _ in 0..<echoTaps {
            let delay = 48 + Int(rng.uniform() * Double(1440 - 48))
            let sign: Float = rng.next() & 1 == 0 ? 1 : -1
            let gain = sign * Float(0.2 * exp(-Double(delay) / 480))
            padded.withUnsafeBufferPointer { source in
                echoed.withUnsafeMutableBufferPointer { target in
                    for index in delay..<source.count { target[index] += gain * source[index - delay] }
                }
            }
        }
        let shifted = resample(echoed, ppm: ppm)
        let power = wave.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(wave.count)
        let sigma = (power / pow(10, snrDB / 10)).squareRoot()
        return shifted.map { $0 + Float(sigma * rng.gaussian()) }
    }

    /// The direct sound, one echo 7 ms later at 0.6 of its strength whose path grows at this speed,
    /// and white noise 30 dB down. Straight lines between samples are accurate enough for an echo.
    static func addMovingEcho(_ wave: [Float], metresPerSecond: Double, seed: UInt64) -> [Float] {
        var rng = SplitMix(seed &+ 0xEC40)
        let x = [Float](repeating: 0, count: leadIn) + wave + [Float](repeating: 0, count: tail)
        let power = wave.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(wave.count)
        let sigma = (power / 1000).squareRoot()
        return x.indices.map { index in
            let at = Double(index) * (1 - metresPerSecond / 343) - 336
            var sample = Double(x[index]) + sigma * rng.gaussian()
            if at >= 0 {
                let base = Int(at)
                let part = at - Double(base)
                sample += 0.6 * (Double(x[base]) * (1 - part) + Double(x[base + 1]) * part)
            }
            return Float(sample)
        }
    }

    /// out[i] = x(i * (1 + ppm * 1e-6)), windowed-sinc interpolation over 64 taps. A capture made
    /// this way needs resampling by about +ppm to undo.
    static func resample(_ x: [Float], ppm: Double) -> [Float] {
        if ppm == 0 { return x }
        let half = 32
        let scale = 1 + ppm * 1e-6
        var out = [Float](repeating: 0, count: x.count)
        x.withUnsafeBufferPointer { source in
            out.withUnsafeMutableBufferPointer { target in
                for index in 0..<source.count {
                    let time = Double(index) * scale
                    let base = Int(time.rounded(.down))
                    let fraction = time - Double(base)
                    if fraction < 1e-12 {
                        if base < source.count { target[index] = source[base] }
                        continue
                    }
                    // sin(pi (fraction - j)) = (-1)^j sin(pi fraction) for integer j.
                    let sine = sin(Double.pi * fraction) / Double.pi
                    var sum = 0.0
                    for offset in (1 - half)...half {
                        let tap = base + offset
                        if tap < 0 || tap >= source.count { continue }
                        let distance = fraction - Double(offset)
                        let ratio = distance / Double(half)
                        let window = (1 - ratio * ratio) * (1 - ratio * ratio)
                        let sign = offset & 1 == 0 ? 1.0 : -1.0
                        sum += Double(source[tap]) * sign * sine / distance * window
                    }
                    target[index] = Float(sum)
                }
            }
        }
        return out
    }
}
