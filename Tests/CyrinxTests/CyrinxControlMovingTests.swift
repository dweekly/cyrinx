import CCyrinx
import Foundation
import Testing

/// The compact geometry's second attempt at a frame, for a phone that moves while it is on the air.
@Suite struct CyrinxControlMovingTests {
    /// The frame over 24 paths within 50 ms, each lengthening or shortening at its own steady rate of up to
    /// 7 cm/s, as when a hand moves the phone in a room with echoes. With `louderAfter`, one echo that many
    /// samples after the direct sound is a third louder than it.
    static func throughMovingEchoes(
        _ frame: [Float], random: inout Control.Random, louderAfter: Double? = nil
    ) -> [Float] {
        func uniform(_ low: Double, _ high: Double) -> Double {
            low + (high - low) * Double(random.below(1 << 30)) / Double(1 << 30)
        }
        var heard = [Float](repeating: 0, count: CyrinxControlTextTests.silence.count + frame.count + 80_000)
        for path in 0..<24 {
            var delay = path == 0 ? 0 : uniform(20, 2_400)
            let sign: Double = random.below(2) == 0 ? 1 : -1
            var gain = path == 0 ? 0.3 : 0.24 * sign * pow(10, -delay / 2_400)
            if let louderAfter, path == 1 { (delay, gain) = (louderAfter, 0.4) }
            let rate = uniform(-200e-6, 200e-6)  // 343 m/s times this is the path's speed
            for index in 0..<(frame.count + 2_500) {
                let at = Double(index) - delay - rate * Double(index)
                let whole = Int(at.rounded(.down))
                guard whole >= 1, whole + 2 < frame.count else { continue }
                // cubic interpolation
                let u = at - Double(whole)
                let (a, b) = (Double(frame[whole - 1]), Double(frame[whole]))
                let (c, d) = (Double(frame[whole + 1]), Double(frame[whole + 2]))
                let first = c - a / 3 - b / 2 - d / 6
                let second = (a + c) / 2 - b
                let third = (d - a) / 6 + (b - c) / 2
                heard[CyrinxControlTextTests.silence.count + index] += Float(
                    gain * (b + u * (first + u * (second + u * third))))
            }
        }
        return heard
    }

    /// A phone moved by hand: each echo changes at its own rate, so the channel the training symbols
    /// showed is gone before the last symbol. The first attempt reads few of these, the second nearly all.
    @Test func textsFromAMovingPhoneAreRead() throws {
        var random = Control.Random(state: 0x30E1)
        var delivered = 0
        for _ in 0..<8 {
            let payload = random.bytes(Int(CYRINX_CONTROL_TEXT_SLOT_BYTES))
            let frame = try #require(
                Control.encode(CyrinxControlTextTests.geometry, CYRINX_CONTROL_CLASS_TEXT, payload))
            let stream = Self.throughMovingEchoes(frame, random: &random)
            let found = try CyrinxControlTextTests.messages(stream, noise: 0.003, seed: random.next())
            #expect(found.allSatisfy { Control.payload($0) == payload })
            delivered += found.count
            // The path that got shorter fastest can win, so the start is known only roughly.
            for event in found {
                #expect(abs(Int(event.frame_start_sample) - CyrinxControlTextTests.silence.count) < 2_400)
                #expect(event.frame_end_sample == event.frame_start_sample + UInt64(frame.count))
            }
        }
        #expect(delivered >= 7, "\(delivered) of 8")
    }

    /// Two microphones that each hear other echoes are put together in the second attempt.
    @Test func aMovingPhoneIsReadWithBothMicrophones() throws {
        var random = Control.Random(state: 0x30E2)
        var together = 0
        for _ in 0..<6 {
            let payload = random.bytes(Int(CYRINX_CONTROL_LONG_TEXT_SLOT_BYTES))
            let frame = try #require(
                Control.encode(CyrinxControlTextTests.geometry, CYRINX_CONTROL_CLASS_LONG_TEXT, payload))
            let lanes = (0..<2).map { _ in
                let heard = Self.throughMovingEchoes(frame, random: &random)
                return Control.add(heard, Control.noise(heard.count, rms: 0.003, seed: random.next()))
            }
            let events = Control.run(
                try CyrinxControlTextTests.receiver(channels: 2),
                [Control.Piece(samples: Control.interleave(lanes))],
                chunk: { _, _ in 4_096 })
            #expect(events.allSatisfy { Control.payload($0) == payload })
            together += events.count { $0.decode_path == CYRINX_CONTROL_RX_PATH_COMBINED }
        }
        #expect(together >= 5, "\(together) of 6")
    }

    /// The frame is timed by its loudest path. When that is an echo, the direct sound came before the start.
    @Test func aDirectSoundWellBeforeALouderEchoIsUsed() throws {
        var random = Control.Random(state: 0x30E3)
        var delivered = 0
        for _ in 0..<8 {
            let payload = random.bytes(Int(CYRINX_CONTROL_LONG_TEXT_SLOT_BYTES))
            let frame = try #require(
                Control.encode(CyrinxControlTextTests.geometry, CYRINX_CONTROL_CLASS_LONG_TEXT, payload))
            let stream = Self.throughMovingEchoes(frame, random: &random, louderAfter: 384)  // 8 ms
            let found = try CyrinxControlTextTests.messages(stream, noise: 0.003, seed: random.next())
            #expect(found.allSatisfy { Control.payload($0) == payload })
            delivered += found.count
        }
        #expect(delivered >= 7, "\(delivered) of 8")
    }

    /// A knock against one microphone spoils the sum of both, and the other alone is still read.
    @Test func aKnockOnOneMicrophoneDoesNotSpoilTheOther() throws {
        var random = Control.Random(state: 0x30E4)
        var delivered = 0
        for _ in 0..<8 {
            let payload = random.bytes(Int(CYRINX_CONTROL_TEXT_SLOT_BYTES))
            let frame = try #require(
                Control.encode(CyrinxControlTextTests.geometry, CYRINX_CONTROL_CLASS_TEXT, payload))
            var lanes = (0..<2).map { _ in
                let heard = Self.throughMovingEchoes(frame, random: &random)
                return Control.add(heard, Control.noise(heard.count, rms: 0.003, seed: random.next()))
            }
            let knock = Control.noise(6_000, rms: 2, seed: random.next())
            for (index, sample) in knock.enumerated() {
                lanes[1][CyrinxControlTextTests.silence.count + 30_000 + index] += sample
            }
            let events = Control.run(
                try CyrinxControlTextTests.receiver(channels: 2),
                [Control.Piece(samples: Control.interleave(lanes))],
                chunk: { _, _ in 4_096 })
            #expect(events.allSatisfy { Control.payload($0) == payload })
            delivered += events.count
        }
        #expect(delivered >= 7, "\(delivered) of 8")
    }
}
