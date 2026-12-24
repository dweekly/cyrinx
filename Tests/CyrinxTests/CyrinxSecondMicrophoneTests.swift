import CCyrinx
import Testing

/// Desk frames whose first microphone turns noisy after the training symbols: the clock-corrected
/// receiver falls back to the second one alone (docs/research/second-microphone-2026-12-24.md).
@Suite struct CyrinxSecondMicrophoneTests {
    struct Capture {
        var profile: cyrinx_profile_v2_t
        var payload: [UInt8]
        var clean: [Float]
        var noisy: [Float]
    }

    /// Bytes that differ between blocks as well as within one, so that a misplaced block shows.
    static func payload(_ count: Int, sender: Int = 0) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: ($0 &+ sender &* 977) &* 31 &+ ($0 >> 8) &* 7) }
    }

    /// The transmitted wave with silence around it, and a copy with noise at about twice its peak from
    /// `from` of the way through the frame to `to`.
    static func capture(id: UInt32, from: Double, to: Double) throws -> Capture {
        var profile = C3V2.emptyProfile()
        #expect(cyrinx_profile_v2_get_by_id_all(id, &profile) == CYRINX_STATUS_OK)
        let sizes = try #require(C3V2.sizes(profile))
        let payload = Self.payload(sizes.payloadBytes)
        let wave = try #require(C3V2.encode(profile, payload: payload))
        let clean = [Float](repeating: 0, count: 3000) + wave + [Float](repeating: 0, count: 6000)
        var noisy = clean
        var state: UInt32 = 12345
        for index in 3000 + Int(Double(wave.count) * from)..<3000 + Int(Double(wave.count) * to) {
            state = state &* 1_664_525 &+ 1_013_904_223
            noisy[index] += Float(Int32(bitPattern: state)) / Float(Int32.max)
        }
        return Capture(profile: profile, payload: payload, clean: clean, noisy: noisy)
    }

    @Test(arguments: [UInt32(12), 14])
    func aFrameIsReadFromTheSecondMicrophoneWhenTheFirstTurnsNoisy(id: UInt32) throws {
        let capture = try Self.capture(id: id, from: 0.25, to: 1)
        let alone = try #require(C3V2.decode(capture.profile, samples: capture.noisy))
        #expect(alone.mask.contains(0), "the noise has to matter")
        let both = try #require(
            C3V2.decode(capture.profile, samples: capture.noisy, second: capture.clean))
        #expect(both.status == CYRINX_STATUS_OK)
        #expect(both.mask.allSatisfy { $0 == 1 })
        #expect(both.payload == capture.payload)
        #expect(both.result.blocks_ok == both.result.blocks_total)
    }

    /// Nothing good is replaced, and a hopeless second microphone changes nothing.
    @Test func aNoisySecondMicrophoneLeavesTheFirstAsItWas() throws {
        let capture = try Self.capture(id: 14, from: 0.25, to: 1)
        let both = try #require(
            C3V2.decode(capture.profile, samples: capture.clean, second: capture.noisy))
        #expect(both.mask.allSatisfy { $0 == 1 })
        #expect(both.payload == capture.payload)
        let alone = try #require(C3V2.decode(capture.profile, samples: capture.noisy))
        let twice = try #require(
            C3V2.decode(capture.profile, samples: capture.noisy, second: capture.noisy))
        #expect(twice.mask == alone.mask && twice.payload == alone.payload)
        #expect(twice.result.blocks_ok == alone.result.blocks_ok)
    }

    /// Two frames in one capture: the first microphone hears the first frame better and loses the end of it
    /// to noise, the second hears the other frame better. Blocks of the other frame are valid too, and
    /// must not be mixed in.
    @Test func blocksOfAnotherFrameAreNotMixedIn() throws {
        var profile = C3V2.emptyProfile()
        #expect(cyrinx_profile_v2_get_by_id_all(14, &profile) == CYRINX_STATUS_OK)
        let sizes = try #require(C3V2.sizes(profile))
        let payload = Self.payload(sizes.payloadBytes)
        let wave = try #require(C3V2.encode(profile, payload: payload))
        let other = try #require(C3V2.encode(profile, payload: Self.payload(sizes.payloadBytes, sender: 1)))
        let gap = [Float](repeating: 0, count: 8000)
        let lead = [Float](repeating: 0, count: 3000)
        var first = lead + wave + gap + other.map { $0 / 2 } + gap
        let second = lead + wave.map { $0 / 2 } + gap + other + gap
        var state: UInt32 = 12345
        for index in 3000 + wave.count * 7 / 10..<3000 + wave.count {
            state = state &* 1_664_525 &+ 1_013_904_223
            first[index] += Float(Int32(bitPattern: state)) / Float(Int32.max)
        }
        let decoded = try #require(C3V2.decode(profile, samples: first, second: second))
        let good = decoded.mask.indices.filter { decoded.mask[$0] == 1 }
        #expect(!good.isEmpty && good.count < sizes.blocks, "\(good.count) of \(sizes.blocks)")
        for block in good {
            let bytes = block * 256..<(block + 1) * 256
            #expect(decoded.payload[bytes] == payload[bytes], "block \(block)")
        }
    }

    /// Two senders overlap, each microphone mostly hears its own, and noise ends the first one's frame.
    /// The second microphone reads all of the other sender's blocks. Taking the missing ones made a
    /// frame that counted as whole and was a mix.
    @Test func aFrameIsNotFilledUpFromAnotherSender() throws {
        var profile = C3V2.emptyProfile()
        #expect(cyrinx_profile_v2_get_by_id_all(12, &profile) == CYRINX_STATUS_OK)
        let sizes = try #require(C3V2.sizes(profile))
        let payload = Self.payload(sizes.payloadBytes)
        let mine = try #require(C3V2.encode(profile, payload: payload))
        let other = try #require(
            C3V2.encode(profile, payload: Self.payload(sizes.payloadBytes, sender: 1)))
        let length = 3000 + mine.count + 9000
        let delay = 6000
        var first = [Float](repeating: 0, count: length)
        var second = first
        for index in mine.indices {
            first[3000 + index] += mine[index]
            second[3000 + index] += mine[index] / 50
            first[3000 + delay + index] += other[index] / 50
            second[3000 + delay + index] += other[index]
        }
        var state: UInt32 = 12345
        for index in 3000 + mine.count * 8 / 10..<3000 + mine.count {
            state = state &* 1_664_525 &+ 1_013_904_223
            first[index] += 0.7 * Float(Int32(bitPattern: state)) / Float(Int32.max)
        }
        let decoded = try #require(C3V2.decode(profile, samples: first, second: second))
        let good = decoded.mask.indices.filter { decoded.mask[$0] == 1 }
        #expect(!good.isEmpty && good.count < sizes.blocks, "\(good.count) of \(sizes.blocks)")
        for block in good {
            let bytes = block * 256..<(block + 1) * 256
            #expect(decoded.payload[bytes] == payload[bytes], "block \(block)")
        }
    }

    /// A first microphone with nothing but noise can put the frame's start too late for a whole frame to
    /// follow, which used to fail the decode. Its start is found by the loudest match, so the noise here
    /// carries a copy of the frame's opening near the end.
    @Test func aFalseStartOnTheFirstMicrophoneLeavesTheSecond() throws {
        var profile = C3V2.emptyProfile()
        #expect(cyrinx_profile_v2_get_by_id_all(14, &profile) == CYRINX_STATUS_OK)
        let sizes = try #require(C3V2.sizes(profile))
        let payload = Self.payload(sizes.payloadBytes)
        let wave = try #require(C3V2.encode(profile, payload: payload))
        let second = [Float](repeating: 0, count: 3000) + wave + [Float](repeating: 0, count: 6000)
        var first = [Float](repeating: 0, count: second.count)
        let late = second.count - 40_000
        for index in 0..<40_000 { first[late + index] = wave[index] }
        let alone = try #require(C3V2.decode(profile, samples: first))
        #expect(alone.status == CYRINX_STATUS_ERR_DECODE)
        let both = try #require(C3V2.decode(profile, samples: first, second: second))
        #expect(both.status == CYRINX_STATUS_OK)
        #expect(both.payload == payload && both.mask.allSatisfy { $0 == 1 })
    }
}
