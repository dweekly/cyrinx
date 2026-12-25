import CCyrinx
import Foundation
import Testing

/// The compact geometry's two text classes: 140 or 248 bytes in one 1.15 s frame, off unless a
/// receiver's class mask names them.
@Suite struct CyrinxControlTextTests {
    static let geometry = CYRINX_CONTROL_GEOMETRY_COMPACT
    static let classes = [CYRINX_CONTROL_CLASS_TEXT, CYRINX_CONTROL_CLASS_LONG_TEXT]
    static let everyClass = CYRINX_CONTROL_CLASS_MASK_ALL | CYRINX_CONTROL_CLASS_MASK_TEXT

    static func receiver(
        channels: UInt32 = 1, classMask: UInt32 = CyrinxControlTextTests.everyClass
    ) throws -> ControlReceiver {
        try ControlReceiver(
            ControlReceiver.config(
                geometry: geometry, channels: channels, ingress: 1_440_000, classMask: classMask))
    }

    /// The messages a receiver finds in one mono stream, after noise is added.
    static func messages(
        _ stream: [Float], noise: Double, seed: UInt64, classMask: UInt32 = CyrinxControlTextTests.everyClass
    ) throws -> [cyrinx_control_rx_event_t] {
        let samples = Control.add(stream, Control.noise(stream.count, rms: noise, seed: seed))
        return Control.run(
            try receiver(classMask: classMask), [Control.Piece(samples: samples)],
            chunk: { _, _ in 4_096 })
    }

    static let silence = [Float](repeating: 0, count: 9_000)

    @Test func framesLastTheSameForBothClasses() {
        for messageClass in Self.classes {
            #expect(Control.frameSamples(Self.geometry, messageClass) == 55_296)  // 1.152 s
            for tones in Control.toneGeometries {
                #expect(Control.frameSamples(tones, messageClass) == nil)
                #expect(Control.encode(tones, messageClass, [1]) == nil)
                var config = ControlReceiver.config(geometry: tones, classMask: 1 << messageClass)
                var handle: OpaquePointer?
                #expect(cyrinx_control_rx_create(&config, &handle) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
                #expect(handle == nil)
            }
        }
        #expect(Control.encode(Self.geometry, 6, [1]) == nil)
        for messageClass in Self.classes {
            let tooLong = [UInt8](repeating: 1, count: Control.slot(messageClass) + 1)
            #expect(Control.encode(Self.geometry, messageClass, tooLong) == nil)
        }
    }

    /// Every length arrives with its class, bytes and exact position; bytes after it are zero.
    @Test func everyLengthIsDelivered() throws {
        var random = Control.Random(state: 0x7E47)
        for messageClass in Self.classes {
            let slot = Control.slot(messageClass)
            for length in [0, 1, 20, slot - 1, slot] {
                let payload = random.bytes(length)
                let frame = try #require(Control.encode(Self.geometry, messageClass, payload))
                #expect(frame.allSatisfy { abs($0) <= 0.5 + 1e-6 })
                let found = try Self.messages(
                    Self.silence + frame + Self.silence, noise: 0.02, seed: random.next())
                #expect(found.count == 1)
                let event = try #require(found.first)
                #expect(event.message_class == messageClass && Control.payload(event) == payload)
                #expect(event.frame_start_sample == UInt64(Self.silence.count))
                #expect(event.frame_end_sample == UInt64(Self.silence.count + frame.count))
                let rest = withUnsafeBytes(of: event.payload) { $0.dropFirst(length).allSatisfy { $0 == 0 } }
                #expect(rest)
            }
        }
    }

    /// A receiver that does not ask for the text classes reports none, and still hears what follows.
    @Test func textClassesAreOffByDefault() throws {
        var random = Control.Random(state: 0x0FF)
        let beacon = random.bytes(16)
        for messageClass in Self.classes {
            let text = try #require(Control.encode(Self.geometry, messageClass, random.bytes(100)))
            let next = try #require(Control.encode(Self.geometry, CYRINX_CONTROL_CLASS_BEACON, beacon))
            let found = try Self.messages(
                Self.silence + text + next + Self.silence, noise: 0.01, seed: 5, classMask: 0)
            #expect(found.map(\.message_class) == [CYRINX_CONTROL_CLASS_BEACON])
            #expect(found.first.map(Control.payload) == beacon)
        }
    }

    /// A text frame that cannot be read does not hide a beacon sent right behind it, whether the
    /// frame's data is lost in noise or its sender stopped before most of it.
    @Test func damagedTextDoesNotHideTheNextBeacon() throws {
        var random = Control.Random(state: 0xDA3A)
        for messageClass in Self.classes {
            let slot = Control.slot(messageClass)
            var damaged: [[Float]] = []
            for _ in 0..<2 {
                let frame = try #require(Control.encode(Self.geometry, messageClass, random.bytes(slot)))
                let dataStart = 6_144 + 2 * 8_192
                let noise = Control.noise(frame.count - dataStart, rms: 0.3, seed: random.next())
                damaged.append(Array(frame.prefix(dataStart)) + noise)
                damaged.append(Array(frame.prefix(6_144 + 8_192 + random.below(2 * 8_192))))
            }
            for frame in damaged {
                let beacon = random.bytes(16)
                let next = try #require(Control.encode(Self.geometry, CYRINX_CONTROL_CLASS_BEACON, beacon))
                let found = try Self.messages(
                    Self.silence + frame + next + [Float](repeating: 0, count: 80_000), noise: 0.01,
                    seed: random.next())
                #expect(found.map(\.message_class) == [CYRINX_CONTROL_CLASS_BEACON])
                #expect(found.first.map(Control.payload) == beacon)
            }
        }
    }

    /// Texts, a beacon and a text cut by a gap give the same events however the audio is divided.
    @Test(arguments: [UInt32(1), 2])
    func decisionsDoNotDependOnChunking(channels: UInt32) throws {
        var random = Control.Random(state: 0x7C0 + UInt64(channels))
        let text = try #require(Control.encode(Self.geometry, 4, random.bytes(77)))
        let long = try #require(Control.encode(Self.geometry, 5, random.bytes(201)))
        let beacon = try #require(Control.encode(Self.geometry, 2, random.bytes(16)))
        func piece(_ mono: [Float], gap: UInt64?) -> Control.Piece {
            let lanes = (0..<channels).map { _ in
                Control.add(mono, Control.noise(mono.count, rms: 0.05, seed: random.next()))
            }
            return Control.Piece(samples: Control.interleave(lanes), gapAfter: gap)
        }
        let cut = piece(Self.silence + text + beacon + Array(long.prefix(40_000)), gap: 777)
        let pieces = [cut, piece(Self.silence + long + text + Self.silence, gap: nil)]
        let reference = Control.run(try Self.receiver(channels: channels), pieces, chunk: { $1 })
        let heard = reference.filter { $0.kind == CYRINX_CONTROL_RX_EVENT_MESSAGE }
        #expect(heard.map(\.message_class) == [4, 2, 5, 4])
        for seed in 0..<3 {
            var local = Control.Random(state: UInt64(seed))
            let sizes = [1, 7, 480, 4_096, 50_000]
            let cut = Control.run(
                try Self.receiver(channels: channels), pieces,
                chunk: { _, _ in sizes[local.below(sizes.count)] }, processNow: { local.below(3) == 0 })
            #expect(cut.map(Control.bytes) == reference.map(Control.bytes), "random \(seed)")
        }
    }

    /// The frame over 24 paths within 50 ms, each lengthening or shortening at its own steady rate of up to
    /// 7 cm/s, as when a hand moves the phone in a room with echoes.
    static func throughMovingEchoes(_ frame: [Float], random: inout Control.Random) -> [Float] {
        func uniform(_ low: Double, _ high: Double) -> Double {
            low + (high - low) * Double(random.below(1 << 30)) / Double(1 << 30)
        }
        var heard = [Float](repeating: 0, count: silence.count + frame.count + 80_000)
        for path in 0..<24 {
            let delay = path == 0 ? 0 : uniform(20, 2_400)
            let sign: Double = random.below(2) == 0 ? 1 : -1
            let gain = path == 0 ? 0.3 : 0.24 * sign * pow(10, -delay / 2_400)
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
                heard[silence.count + index] += Float(gain * (b + u * (first + u * (second + u * third))))
            }
        }
        return heard
    }

    /// A phone moved by hand: each echo changes at its own rate, so the channel the training symbols
    /// showed is gone before the last symbol. The first attempt reads few of these, the second all.
    @Test func textsFromAMovingPhoneAreRead() throws {
        var random = Control.Random(state: 0x30E1)
        var delivered = 0
        for _ in 0..<8 {
            let payload = random.bytes(Int(CYRINX_CONTROL_TEXT_SLOT_BYTES))
            let frame = try #require(Control.encode(Self.geometry, CYRINX_CONTROL_CLASS_TEXT, payload))
            let stream = Self.throughMovingEchoes(frame, random: &random)
            let found = try Self.messages(stream, noise: 0.003, seed: random.next())
            #expect(found.allSatisfy { Control.payload($0) == payload })
            delivered += found.count
            // The path that got shorter fastest can win, so the start is known only roughly.
            for event in found {
                #expect(abs(Int(event.frame_start_sample) - Self.silence.count) < 2_400)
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
            let frame = try #require(Control.encode(Self.geometry, CYRINX_CONTROL_CLASS_LONG_TEXT, payload))
            let lanes = (0..<2).map { _ in
                let heard = Self.throughMovingEchoes(frame, random: &random)
                return Control.add(heard, Control.noise(heard.count, rms: 0.003, seed: random.next()))
            }
            let events = Control.run(
                try Self.receiver(channels: 2), [Control.Piece(samples: Control.interleave(lanes))],
                chunk: { _, _ in 4_096 })
            #expect(events.allSatisfy { Control.payload($0) == payload })
            together += events.count { $0.decode_path == CYRINX_CONTROL_RX_PATH_COMBINED }
        }
        #expect(together >= 5, "\(together) of 6")
    }

    /// White noise by the frame's own symbol level: full texts at 3 dB, where the shorter class has
    /// two copies of each bit, and long ones at 6 dB.
    @Test func noiseFloorsOfFullMessages() throws {
        var random = Control.Random(state: 0x5E1F)
        for (messageClass, snr) in [(CYRINX_CONTROL_CLASS_TEXT, 3.0), (CYRINX_CONTROL_CLASS_LONG_TEXT, 6.0)] {
            var delivered = 0
            for _ in 0..<8 {
                let payload = random.bytes(Control.slot(messageClass))
                let frame = try #require(Control.encode(Self.geometry, messageClass, payload))
                let body = frame[6_144...]
                let rms = (body.reduce(0) { $0 + Double($1) * Double($1) } / Double(body.count)).squareRoot()
                let found = try Self.messages(
                    Self.silence + frame + Self.silence, noise: rms * pow(10, -snr / 20), seed: random.next())
                delivered += found.contains { Control.payload($0) == payload } ? 1 : 0
            }
            #expect(delivered >= 7, "class \(messageClass) at \(snr) dB: \(delivered) of 8")
        }
    }

    /// The measure of the path follows white noise, does not depend on volume, and ignores a clock
    /// difference between the devices. The noise is set by the power on the carriers, 2 to 10 kHz.
    @Test func effectiveSignalToNoiseFollowsTheNoise() throws {
        let frame = try #require(Control.encode(Self.geometry, CYRINX_CONTROL_CLASS_BEACON, [1, 2, 3]))
        let body = frame[6_144...]
        let power = body.reduce(0) { $0 + Double($1) * Double($1) } / Double(body.count)
        // 100 parts per million slow: linear interpolation is exact enough at these noise levels.
        let slow = (0..<frame.count - 8).map { index -> Float in
            let at = Double(index) * 0.9999
            let whole = Int(at)
            let part = Float(at - Double(whole))
            return frame[whole] * (1 - part) + frame[whole + 1] * part
        }
        for snr in [6.0, 12.0, 18.0] {
            // White noise spreads over 24 kHz, the signal over 8.
            let noise = (power * 3).squareRoot() * pow(10, -snr / 20)
            for (signal, gain) in [(frame, Float(1)), (frame, 0.1), (slow, 1)] {
                let stream = (Self.silence + signal + Self.silence).map { $0 * gain }
                let found = try Self.messages(stream, noise: noise * Double(gain), seed: 11)
                let read = try #require(found.first).effective_snr_db
                #expect(abs(read - snr) < 1.5, "\(snr) dB read as \(read)")
            }
        }
    }

    /// Two microphones with their own noise count together, 3 dB more, whichever of them is read first.
    /// A second channel that repeats the first adds nothing, also when it is quieter and has a click where
    /// nothing is measured.
    @Test func effectiveSignalToNoiseCountsBothMicrophones() throws {
        let frame = try #require(Control.encode(Self.geometry, CYRINX_CONTROL_CLASS_BEACON, [1, 2, 3]))
        let body = frame[6_144...]
        let power = body.reduce(0) { $0 + Double($1) * Double($1) } / Double(body.count)
        let stream = Self.silence + frame + Self.silence
        let noise = (power * 3).squareRoot() * pow(10, -12.0 / 20)
        let first = Control.add(stream, Control.noise(stream.count, rms: noise, seed: 21))
        let second = Control.add(stream, Control.noise(stream.count, rms: noise, seed: 22))
        var copy = first.map { $0 * 0.5 }
        copy[Self.silence.count + 5_000] += 0.01
        let cases = [([first, second], 15.0), ([first, first], 12), ([first, copy], 12), ([first], 12)]
        for (channels, expected) in cases {
            let events = Control.run(
                try Self.receiver(channels: UInt32(channels.count)),
                [Control.Piece(samples: Control.interleave(channels))], chunk: { _, _ in 4_096 })
            let message = try #require(events.first { $0.kind == CYRINX_CONTROL_RX_EVENT_MESSAGE })
            let read = message.effective_snr_db
            #expect(abs(read - expected) < 1, "\(channels.count) channels read as \(read)")
        }
    }

    /// Noise that both microphones share does not average out. Which of them comes first makes no
    /// difference, and the poorer one never makes the reading worse than the better one alone.
    @Test(arguments: [0.3, 0.7, -0.5])
    func sharedNoiseReadsTheSameInEitherOrder(gain: Float) throws {
        let (stream, noise) = try Self.beaconAndNoise()
        let near = Control.add(stream, noise)
        let far = Control.add(stream.map { $0 * gain }, noise)
        let one = try Self.read([near])
        let (nearFirst, farFirst) = (try Self.read([near, far]), try Self.read([far, near]))
        #expect(abs(nearFirst - farFirst) < 0.1, "\(nearFirst) and \(farFirst)")
        #expect(nearFirst > one - 0.1 && nearFirst < one + 1.2, "\(nearFirst) of two, \(one) of one")
    }

    /// Shared noise that reaches the second microphone at another time than the signal does is weakened on
    /// some carriers when the two are added, and that is a real gain: decoded that way (SIMULATED), profile
    /// 16 needs about 3 dB less.
    @Test(arguments: [48, 128])
    func sharedNoiseThatArrivesAtAnotherTimeIsAGain(late: Int) throws {
        let (stream, noise) = try Self.beaconAndNoise()
        let near = Control.add(stream, noise)
        let far = Control.add([Float](repeating: 0, count: late) + stream.dropLast(late), noise)
        let (one, two) = (try Self.read([near]), try Self.read([near, far]))
        #expect(two > one + 1.5 && two < one + 3.5, "\(two) of two, \(one) of one")
    }

    /// But a second microphone whose body, noise and all, is only a later copy of the first one's adds
    /// nothing, also when its chirp is not late.
    @Test(arguments: [48, 128])
    func aLaterCopyWithItsNoiseAddsNothing(late: Int) throws {
        let (stream, noise) = try Self.beaconAndNoise()
        let near = Control.add(stream, noise)
        let chirpEnd = Self.silence.count + 5_000
        let far = near[..<chirpEnd] + near[(chirpEnd - late)..<(near.count - late)]
        let (one, two) = (try Self.read([near]), try Self.read([near, Array(far)]))
        #expect(abs(two - one) < 0.6, "\(two) of two, \(one) of one")
    }

    /// Exactly no noise at all is still a number, within the measure's range.
    @Test func silenceBetweenTheSymbolsIsNotInfinite() throws {
        let frame = try #require(Control.encode(Self.geometry, CYRINX_CONTROL_CLASS_BEACON, [1, 2, 3]))
        let stream = Self.silence + frame + Self.silence
        let events = Control.run(
            try Self.receiver(channels: 2),
            [Control.Piece(samples: Control.interleave([stream, stream]))], chunk: { _, _ in 4_096 })
        let read = try #require(events.first { $0.kind == CYRINX_CONTROL_RX_EVENT_MESSAGE }).effective_snr_db
        #expect(read > 20 && read < 28.1, "\(read)")
    }

    /// A caller built before effective_snr_db was added gets the event it knows, and nothing past its end.
    @Test func aCallerWithTheOlderEventCanStillDrain() throws {
        let frame = try #require(Control.encode(Self.geometry, CYRINX_CONTROL_CLASS_BEACON, [1, 2, 3]))
        let rx = try Self.receiver(channels: 1)
        let stream = Self.silence + frame + Self.silence
        #expect(rx.push(stream[...]) == CYRINX_STATUS_OK)
        #expect(rx.process() == CYRINX_STATUS_OK)
        var event = cyrinx_control_rx_event_t()
        event.struct_size = CYRINX_CONTROL_RX_EVENT_V1_SIZE
        event.abi_version = CYRINX_CONTROL_RX_EVENT_ABI_VERSION
        event.effective_snr_db = 99
        #expect(cyrinx_control_rx_drain(rx.rx, &event) == CYRINX_STATUS_OK)
        #expect(event.kind == CYRINX_CONTROL_RX_EVENT_MESSAGE && event.payload_len == 3)
        #expect(event.struct_size == CYRINX_CONTROL_RX_EVENT_V1_SIZE && event.effective_snr_db == 99)
    }
}

extension CyrinxControlTextTests {
    /// A beacon between silence, and noise 12 dB below it.
    static func beaconAndNoise() throws -> (stream: [Float], noise: [Float]) {
        let frame = try #require(Control.encode(geometry, CYRINX_CONTROL_CLASS_BEACON, [1, 2, 3]))
        let body = frame[6_144...]
        let power = body.reduce(0) { $0 + Double($1) * Double($1) } / Double(body.count)
        let stream = silence + frame + silence
        let rms = (power * 3).squareRoot() * pow(10, -12.0 / 20)
        return (stream, Control.noise(stream.count, rms: rms, seed: 21))
    }

    /// The path measure of the one message these microphones hear.
    static func read(_ channels: [[Float]]) throws -> Double {
        let events = Control.run(
            try receiver(channels: UInt32(channels.count)),
            [Control.Piece(samples: Control.interleave(channels))], chunk: { _, _ in 4_096 })
        return try #require(events.first { $0.kind == CYRINX_CONTROL_RX_EVENT_MESSAGE }).effective_snr_db
    }
}
