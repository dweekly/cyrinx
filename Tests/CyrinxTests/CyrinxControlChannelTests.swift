import Accelerate
import CCyrinx
import Foundation
import Testing

/// The control bearer through simulated channels (C3-12): additive white noise, sample-clock
/// offset, exponential echo tails, noise-only and bulk-OFDM-only input, and control frames back to
/// back with bulk frames. Every channel is synthetic; nothing here is an over-the-air result.
/// Each sweep prints its delivery table (`control-channel:` lines), the source of the tables in
/// docs/CONTROL_BEARER.md. Seeds are fixed, so a given FFT backend reproduces the counts.
@Suite(.serialized) struct CyrinxControlChannelTests {
    /// The seeds of one row. A sanitizer run takes only the first: each seed is one more long
    /// computation through the same code.
    static func seeds(_ count: Int) -> [Int] { testCases(Array(0..<count)) { $0 == 0 } }

    /// Frame RMS over the symbols (the chirp and gap excluded), the reference for SNR.
    static func symbolRMS(_ frame: [Float], geometry: UInt32) -> Double {
        let body = frame[(geometry == CYRINX_CONTROL_GEOMETRY_COMPACT ? 6_144 : 8_160)...]
        return (body.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(body.count)).squareRoot()
    }

    struct Outcome {
        var delivered = 0
        var detected = 0
        var trials = 0
        mutating func add(_ other: (delivered: Bool, detected: Bool)) {
            trials += 1
            if other.delivered { delivered += 1 }
            if other.detected { detected += 1 }
        }
    }

    /// Deliver one frame placed at a random offset in silence, through `channel`, with noise at
    /// `snr` dB relative to the clean frame's symbol RMS. Reports whether exactly the sent message
    /// was delivered at a start within `tolerance` samples of the expected one, and whether the
    /// receiver detected a preamble at all.
    static func trial(
        geometry: UInt32, messageClass: UInt32, snr: Double?, seed: UInt64, tolerance: Int = 2,
        channel: ([Float]) -> [Float] = { $0 }, expectedStart: (Int) -> Int = { $0 }
    ) throws -> (delivered: Bool, detected: Bool) {
        var random = Control.Random(state: seed)
        let payload = random.bytes(Control.slot(messageClass))
        let frame = try #require(Control.encode(geometry, messageClass, payload))
        let lead = 4_000 + random.below(20_000)
        var samples = channel(
            [Float](repeating: 0, count: lead) + frame + [Float](repeating: 0, count: 6_000))
        if let snr {
            let rms = symbolRMS(frame, geometry: geometry) / pow(10, snr / 20)
            samples = Control.add(samples, Control.noise(samples.count, rms: rms, seed: random.next()))
        }
        let receiver = try ControlReceiver(ControlReceiver.config(geometry: geometry))
        let events = Control.run(receiver, [Control.Piece(samples: samples)], chunk: { _, _ in 4_800 })
        let messages = events.filter { $0.kind == CYRINX_CONTROL_RX_EVENT_MESSAGE }
        #expect(messages.allSatisfy { Control.payload($0) == payload }, "a wrong payload was delivered")
        let detected = receiver.snapshot().detections > 0
        guard messages.count == 1, let event = messages.first else { return (false, detected) }
        let delivered =
            event.message_class == messageClass
            && abs(Int(event.frame_start_sample) - expectedStart(lead)) <= tolerance
        return (delivered, detected)
    }

    static func report(_ condition: String, _ geometry: UInt32, _ outcome: Outcome) {
        print(
            "control-channel: \(condition) geometry=\(geometry) beacon delivered=\(outcome.delivered)/"
                + "\(outcome.trials) detected=\(outcome.detected)")
    }

    @Test func cleanFramesAreAllDelivered() throws {
        for geometry in Control.geometries {
            for messageClass in Control.classes {
                var outcome = Outcome()
                for seed in Self.seeds(4) {
                    outcome.add(
                        try Self.trial(
                            geometry: geometry, messageClass: messageClass, snr: nil,
                            seed: UInt64(seed) + 100 * UInt64(messageClass)))
                }
                #expect(outcome.delivered == outcome.trials, "geometry \(geometry) class \(messageClass)")
            }
        }
    }

    /// Additive white Gaussian noise over the whole band, SNR against the symbols' RMS.
    @Test func whiteNoiseDeliveryRates() throws {
        let seeds = Self.seeds(12)
        var rates: [Double: [UInt32: Int]] = [:]
        for snr in [0.0, -3.0, -6.0, -10.0, -14.0] {
            for geometry in Control.geometries {
                var outcome = Outcome()
                for seed in seeds {
                    outcome.add(
                        try Self.trial(
                            geometry: geometry, messageClass: CYRINX_CONTROL_CLASS_BEACON,
                            snr: snr, seed: UInt64(seed) &* 7_919 &+ UInt64(snr + 50)))
                }
                rates[snr, default: [:]][geometry] = outcome.delivered
                Self.report("awgn snr=\(snr)dB", geometry, outcome)
            }
        }
        for geometry in Control.geometries {
            #expect(rates[0]?[geometry] == seeds.count)
        }
        // The compact frame is shorter and carries less energy: it fails between -3 and -6 dB.
        #expect(rates[-3]![CYRINX_CONTROL_GEOMETRY_COMPACT]! >= seeds.count - 2)
        // Every tone geometry integrates the same 75 ms window per symbol (symbol minus skip), so
        // white noise affects them alike; -10 dB is a regression floor, -14 dB the measured edge.
        for geometry in Control.toneGeometries {
            #expect(rates[-6]?[geometry] == seeds.count)
            #expect(rates[-10]![geometry]! >= seeds.count - 2)
        }
    }

    /// Windowed-sinc resampling of the transmitted stream by (1 + ppm / 10^6).
    static func resample(_ x: [Float], ppm: Double) -> [Float] {
        let ratio = 1 + ppm / 1_000_000
        let count = Int(Double(x.count) / ratio)
        let half = 8
        return (0..<count).map { n -> Float in
            let t = Double(n) * ratio
            let base = Int(t.rounded(.down))
            var sum = 0.0
            for k in (base - half + 1)...(base + half) where k >= 0 && k < x.count {
                let d = t - Double(k)
                let sinc = d == 0 ? 1 : sin(Double.pi * d) / (Double.pi * d)
                let window = 0.5 + 0.5 * cos(Double.pi * d / Double(half))
                sum += Double(x[k]) * sinc * window
            }
            return Float(sum)
        }
    }

    /// Sample-clock offset between transmitter and receiver, 20 dB SNR.
    @Test func clockOffsetDeliveryRates() throws {
        for ppm in [0.0, 8, -8, 30, -30, 60, -60] {
            for geometry in Control.geometries {
                var outcome = Outcome()
                for seed in Self.seeds(4) {
                    outcome.add(
                        try Self.trial(
                            geometry: geometry, messageClass: CYRINX_CONTROL_CLASS_BEACON, snr: 20,
                            seed: UInt64(seed) &+ 31 &* UInt64(ppm + 100),
                            channel: { Self.resample($0, ppm: ppm) },
                            expectedStart: { Int((Double($0) / (1 + ppm / 1_000_000)).rounded()) }))
                }
                Self.report("clock ppm=\(ppm) snr=20dB", geometry, outcome)
                #expect(outcome.delivered == outcome.trials, "ppm \(ppm) geometry \(geometry)")
            }
        }
    }

    /// The compact frame follows a steady stretch or squeeze, such as a path changing at constant
    /// speed: 1000 ppm is 0.34 m/s. The beacon at 0 dB up to that speed.
    @Test func compactFrameFollowsSteadyMotion() throws {
        for ppm in [150.0, -150, 300, -300, 1_000, -1_000, 2_000, -2_000] {
            let beaconSNR = abs(ppm) > 1_000 ? 20.0 : 0.0
            let classes = [CYRINX_CONTROL_CLASS_BEACON: beaconSNR, CYRINX_CONTROL_CLASS_CAPABILITY: 20]
            for (messageClass, snr) in classes {
                var outcome = Outcome()
                for seed in 0..<4 {
                    outcome.add(
                        try Self.trial(
                            geometry: CYRINX_CONTROL_GEOMETRY_COMPACT, messageClass: messageClass, snr: snr,
                            seed: UInt64(seed) &+ 31 &* UInt64(ppm + 5_000), tolerance: 40,
                            channel: { Self.resample($0, ppm: ppm) },
                            expectedStart: { Int((Double($0) / (1 + ppm / 1_000_000)).rounded()) }))
                }
                Self.report("motion ppm=\(ppm) snr=\(snr)dB", messageClass, outcome)
                #expect(outcome.delivered >= 3, "ppm \(ppm) class \(messageClass)")
            }
        }
    }

    /// A steady tone as strong as the signal decides neither the motion estimate nor the timing of the data.
    /// The first frequency is a data carrier whose two training signs differ, the last falls on a pilot:
    /// the two cases that misled an unweighted estimate.
    @Test func compactFrameIgnoresASteadyTone() throws {
        for frequency in [2_085.94, 3_000.0, 6_500.0] {
            var outcome = Outcome()
            for seed in 0..<4 {
                outcome.add(
                    try Self.trial(
                        geometry: CYRINX_CONTROL_GEOMETRY_COMPACT, messageClass: CYRINX_CONTROL_CLASS_BEACON,
                        snr: 20, seed: UInt64(seed) + UInt64(frequency),
                        channel: { samples in
                            let power = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
                            let frame = Control.frameSamples(
                                CYRINX_CONTROL_GEOMETRY_COMPACT, CYRINX_CONTROL_CLASS_BEACON)!
                            let amplitude = (2 * power / Double(frame)).squareRoot()
                            return samples.indices.map {
                                let phase = 2 * Double.pi * frequency * Double($0) / 48_000
                                return samples[$0] + Float(amplitude * sin(phase))
                            }
                        }))
            }
            Self.report("tone \(frequency)Hz", CYRINX_CONTROL_GEOMETRY_COMPACT, outcome)
            #expect(outcome.delivered == 4, "\(frequency) Hz")
        }
    }

    /// A unit direct path plus an exponentially decaying Gaussian tail whose energy decays by
    /// 10 dB in `t10Ms`, scaled so the direct-to-reverberant energy ratio is `drr` dB, cut where it
    /// has decayed by 26 dB.
    static func echo(_ x: [Float], t10Ms: Double, drr: Double, seed: UInt64) -> [Float] {
        let tau = 2 * t10Ms * 48 / log(10)  // amplitude time constant: energy exp(-2n/tau) is -10 dB at t10
        let taps = Int(3 * tau)
        var random = Control.Random(state: seed)
        var h = (0..<taps).map { $0 == 0 ? 0 : random.gaussian() * exp(-Double($0) / tau) }
        let tail = h.reduce(0) { $0 + $1 * $1 }
        let scale = (pow(10, -drr / 10) / tail).squareRoot()
        h = h.map { $0 * scale }
        h[0] = 1
        // vDSP_conv computes out[n] = sum_p a[n + p] f[p]; with the filter reversed and the
        // input led by taps - 1 zeros, that is the causal convolution sum_k h[k] x[n - k].
        let padded = [Float](repeating: 0, count: taps - 1) + x
        var out = [Float](repeating: 0, count: x.count)
        let reversed = h.reversed().map { Float($0) }
        padded.withUnsafeBufferPointer { input in
            vDSP_conv(input.baseAddress!, 1, reversed, 1, &out, 1, vDSP_Length(x.count), vDSP_Length(taps))
        }
        return out
    }

    /// Exponential echo tails with -10 dB decay times spanning the C3-11 measured rooms' 45 to
    /// 123 ms, 20 dB SNR. The expected start is the direct path's; the refinement may lock on an
    /// early reflection, so a start within its window counts.
    @Test func echoDeliveryRates() throws {
        let seeds = Self.seeds(8)
        var rates: [String: [UInt32: Int]] = [:]
        for (t10, drr) in [(45.0, -6.0), (80.0, -6.0), (123.0, -6.0), (123.0, -12.0), (250.0, -12.0)] {
            let condition = "echo t10=\(t10)ms drr=\(drr)dB snr=20dB"
            for geometry in Control.geometries {
                var outcome = Outcome()
                for seed in seeds {
                    let channelSeed = UInt64(seed) &* 104_729 &+ UInt64(t10 - drr)
                    outcome.add(
                        try Self.trial(
                            geometry: geometry, messageClass: CYRINX_CONTROL_CLASS_BEACON, snr: 20,
                            seed: channelSeed,
                            tolerance: Int(CYRINX_CONTROL_RX_REFINE_AFTER),
                            channel: { Self.echo($0, t10Ms: t10, drr: drr, seed: channelSeed) }))
                }
                rates[condition, default: [:]][geometry] = outcome.delivered
                Self.report(condition, geometry, outcome)
            }
        }
        // Regression floors on the rows inside the measured rooms' decay times. The two longer
        // tone geometries and the compact frame, whose guard is 85 ms, decode nearly every trial up
        // to 123 ms; the 120 ms geometry does up to
        // 80 ms and degrades at 123 ms, where the previous symbol's tail reaches its 75 ms window.
        for (condition, row) in rates where !condition.contains("t10=250") {
            for geometry in Control.geometries where geometry != 1 || !condition.contains("t10=123") {
                #expect(row[geometry]! >= seeds.count - 2, "\(condition) geometry \(geometry)")
            }
        }
        // At a 250 ms decay the longest skip still decodes.
        let long = try #require(rates["echo t10=250.0ms drr=-12.0dB snr=20dB"])
        #expect(long[3]! >= seeds.count - 2)
    }
}
