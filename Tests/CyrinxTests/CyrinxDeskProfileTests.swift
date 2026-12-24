import CCyrinx
import CV1HeaderConsumer
import Foundation
import Testing

@testable import Cyrinx

/// Desk profiles 11 to 18 and the clock-corrected receiver (docs/DESK_PROFILES.md): the views
/// that hold them, their identity, a consumer built against the header from before receivers
/// were named, and decoding through a synthetic desk channel with both receivers.
@Suite struct CyrinxDeskProfileTests {
    static let deskIDs = Array(UInt32(11)...18)

    static func deskProfile(_ id: UInt32) -> cyrinx_profile_v2_t? {
        var profile = C3V2.emptyProfile()
        guard cyrinx_profile_v2_get_by_id_all(id, &profile) == CYRINX_STATUS_OK else { return nil }
        return profile
    }

    /// The same profile with the released receiver, restamped so it validates.
    static func releasedTwin(_ profile: cyrinx_profile_v2_t) -> cyrinx_profile_v2_t? {
        var twin = profile
        twin.receiver = CYRINX_RECEIVER_RELEASED_V1.rawValue
        return C3V2.restamp(&twin) == CYRINX_STATUS_OK ? twin : nil
    }

    // MARK: - Views

    @Test func existingViewsKeepTheirCountsAndTheAllViewAddsTheDeskProfiles() throws {
        #expect(cyrinx_profile_get_count() == 5)
        #expect(cyrinx_profile_v2_get_count() == 10)
        #expect(cyrinx_profile_v2_get_count_all() == 18)
        for index in 0..<18 {
            var all = C3V2.emptyProfile()
            #expect(cyrinx_profile_v2_get_by_index_all(index, &all) == CYRINX_STATUS_OK)
            #expect(cyrinx_profile_v2_validate(&all) == CYRINX_STATUS_OK, "profile \(all.id)")
            #expect(all.id == UInt32(index + 1))
            if index < 10 {
                // The first ten are the v2 view, byte for byte.
                var v2 = C3V2.emptyProfile()
                #expect(cyrinx_profile_v2_get_by_index(index, &v2) == CYRINX_STATUS_OK)
                #expect(C3V2.bytes(all, 0..<136) == C3V2.bytes(v2, 0..<136))
                #expect(all.receiver == CYRINX_RECEIVER_RELEASED_V1.rawValue)
            } else {
                #expect(all.receiver == CYRINX_RECEIVER_CLOCK_CORRECTED_COHERENT_V1.rawValue)
                #expect(all.payload_scrambler == CYRINX_PAYLOAD_SCRAMBLER_FRAMED_BITS_V1.rawValue)
                #expect(all.classification == CYRINX_CLASSIFICATION_EXPERIMENTAL.rawValue)
            }
            let byID = try #require(Self.deskProfile(all.id))
            #expect(C3V2.bytes(byID, 0..<136) == C3V2.bytes(all, 0..<136))
        }
        // A desk ID is not in the v2 or v1 view, and a miss writes nothing.
        for id in Self.deskIDs {
            let v2 = C3V2.sentinel(bytes: 136, .v2) { cyrinx_profile_v2_get_by_id(id, C3V2.v2($0)) }
            #expect(v2.status == CYRINX_STATUS_ERR_NOT_FOUND)
            #expect(v2.untouched)
            let v1 = C3V2.sentinel(bytes: 128, .v1) { cyrinx_profile_get_by_id(id, C3V2.v1($0)) }
            #expect(v1.status == CYRINX_STATUS_ERR_NOT_FOUND)
            #expect(v1.untouched)
        }
        let pastEnd = C3V2.sentinel(bytes: 136, .v2) { cyrinx_profile_v2_get_by_index_all(18, C3V2.v2($0)) }
        #expect(pastEnd.status == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(pastEnd.untouched)
        let unknown = C3V2.sentinel(bytes: 136, .v2) { cyrinx_profile_v2_get_by_id_all(19, C3V2.v2($0)) }
        #expect(unknown.status == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(unknown.untouched)
        let v1Header = C3V2.sentinel(bytes: 136, C3V2.Header(structSize: 136, version: 1)) {
            cyrinx_profile_v2_get_by_id_all(11, C3V2.v2($0))
        }
        #expect(v1Header.status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(v1Header.untouched)
        #expect(cyrinx_profile_v2_get_by_id_all(11, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_profile_v2_get_by_index_all(0, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

    @Test func deskGeometriesAreTheMeasuredOnes() throws {
        struct Cell {
            var modulation: cyrinx_modulation_t
            var highHz: Double
            var cyclicPrefix: UInt32
            var symbols: UInt32
            var blocks: Int
            var payloadBytes: Int
            var frameSamples: Int
            var codeRate = CYRINX_CODE_RATE_1_2
        }
        var expected: [UInt32: Cell] = [:]
        expected[11] = Cell(
            modulation: CYRINX_MODULATION_QPSK, highHz: 23000, cyclicPrefix: 4096, symbols: 13,
            blocks: 21, payloadBytes: 5376, frameSamples: 190_464)
        expected[12] = Cell(
            modulation: CYRINX_MODULATION_16QAM, highHz: 23000, cyclicPrefix: 4096, symbols: 13,
            blocks: 42, payloadBytes: 10752, frameSamples: 190_464)
        expected[13] = Cell(
            modulation: CYRINX_MODULATION_16QAM, highHz: 23000, cyclicPrefix: 8192, symbols: 10,
            blocks: 32, payloadBytes: 8192, frameSamples: 202_752)
        expected[14] = Cell(
            modulation: CYRINX_MODULATION_QPSK, highHz: 17000, cyclicPrefix: 8192, symbols: 10,
            blocks: 11, payloadBytes: 2816, frameSamples: 202_752)
        expected[15] = Cell(
            modulation: CYRINX_MODULATION_16QAM, highHz: 17000, cyclicPrefix: 8192, symbols: 10,
            blocks: 23, payloadBytes: 5888, frameSamples: 202_752)
        expected[16] = Cell(
            modulation: CYRINX_MODULATION_16QAM, highHz: 17000, cyclicPrefix: 4096, symbols: 15,
            blocks: 47, payloadBytes: 12032, frameSamples: 215_040, codeRate: CYRINX_CODE_RATE_2_3)
        expected[17] = Cell(
            modulation: CYRINX_MODULATION_QPSK, highHz: 17000, cyclicPrefix: 4096, symbols: 3,
            blocks: 3, payloadBytes: 768, frameSamples: 67_584)
        expected[18] = Cell(
            modulation: CYRINX_MODULATION_16QAM, highHz: 17000, cyclicPrefix: 4096, symbols: 4,
            blocks: 12, payloadBytes: 3072, frameSamples: 79_872, codeRate: CYRINX_CODE_RATE_2_3)
        for id in Self.deskIDs {
            let profile = try #require(Self.deskProfile(id))
            let want = try #require(expected[id])
            let sizes = try #require(C3V2.sizes(profile))
            #expect(profile.modulation == want.modulation.rawValue, "profile \(id)")
            #expect(profile.code_rate == want.codeRate.rawValue)
            #expect(profile.low_frequency_hz == 300 && profile.high_frequency_hz == want.highHz)
            #expect(profile.fft_size == 8192 && profile.cyclic_prefix == want.cyclicPrefix)
            #expect(profile.symbol_count == want.symbols && profile.pilot_every == 8)
            #expect(profile.sample_rate == 48000 && profile.amplitude == 0.5 && profile.clip_sigma == 3.3)
            #expect(profile.chirp_f0 == 2000 && profile.chirp_f1 == 16000)
            #expect(sizes.blocks == want.blocks && sizes.payloadBytes == want.payloadBytes)
            #expect(sizes.frameSamples == want.frameSamples)
        }
    }

    // MARK: - Identity

    @Test func identityStreamIsTheV3OneWhenTheReceiverIsNotReleased() throws {
        var desk = try #require(Self.deskProfile(11))
        var stream = [UInt8](repeating: 0xAB, count: 120)
        var length = 0
        #expect(
            cyrinx_profile_v2_serialize_identity(&desk, &stream, stream.count, &length) == CYRINX_STATUS_OK)
        #expect(length == Int(CYRINX_PROFILE_IDENTITY_V3_SERIALIZED_SIZE))
        #expect(Array(stream[..<26]) == Array("cyrinx-profile-identity-v3".utf8))
        #expect(Array(stream[102..<110]) == [0, 0, 0, 1, 0, 0, 0, 1], "scrambler, then receiver")
        #expect(stream[110...].allSatisfy { $0 == 0xAB })

        // The same fields with the released receiver: the v2 stream, which the v3 one extends.
        var released = try #require(Self.releasedTwin(desk))
        var releasedStream = [UInt8](repeating: 0, count: 120)
        #expect(
            cyrinx_profile_v2_serialize_identity(&released, &releasedStream, releasedStream.count, &length)
                == CYRINX_STATUS_OK)
        #expect(length == Int(CYRINX_PROFILE_IDENTITY_V2_SERIALIZED_SIZE))
        #expect(Array(stream[26..<106]) == Array(releasedStream[26..<106]))
        #expect(C3V2.identityHex(released) != C3V2.identityHex(desk))

        // Room for the v2 stream but not the v3 one: nothing written.
        var short = [UInt8](repeating: 0xAB, count: 109)
        length = -1
        #expect(
            cyrinx_profile_v2_serialize_identity(&desk, &short, short.count, &length)
                == CYRINX_STATUS_ERR_BUFFER_TOO_SMALL)
        #expect(length == -1)
        #expect(short.allSatisfy { $0 == 0xAB })
    }

    @Test func changingTheReceiverChangesTheIdentity() throws {
        let desk = try #require(Self.deskProfile(13))
        // The receiver alone, digest left as it was: no longer a valid profile, and no batch call
        // accepts it.
        var switched = desk
        switched.receiver = CYRINX_RECEIVER_RELEASED_V1.rawValue
        #expect(cyrinx_profile_v2_validate(&switched) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        var byte: UInt8 = 0
        var sample: Float = 0
        var result = C3Support.emptyResult()
        #expect(
            cyrinx_batch_encode_v2(&switched, &byte, 0, &sample, 0, &result)
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        // Restamped, it is a valid profile with another identity, and back again it is the desk one.
        #expect(C3V2.restamp(&switched) == CYRINX_STATUS_OK)
        #expect(cyrinx_profile_v2_validate(&switched) == CYRINX_STATUS_OK)
        #expect(C3V2.identityHex(switched) != C3V2.identityHex(desk))
        switched.receiver = CYRINX_RECEIVER_CLOCK_CORRECTED_COHERENT_V1.rawValue
        #expect(C3V2.restamp(&switched) == CYRINX_STATUS_OK)
        #expect(C3V2.identityHex(switched) == C3V2.identityHex(desk))

        var unknown = desk
        unknown.receiver = 7
        #expect(cyrinx_profile_v2_validate(&unknown) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(C3V2.restamp(&unknown) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

    /// Code built against the header from before receivers were named, run against this library,
    /// still enumerates the ten profiles of the v2 view with their digests, sees the old reserved
    /// field as zero on every one, and does not find a desk profile.
    @Test func consumerBuiltAgainstThePreviousHeaderSeesTheTenItKnew() throws {
        #expect(cyrinx_v2_header_consumer_count() == 10)
        for index in 0..<10 {
            var id: UInt32 = 0
            var reserved: UInt32 = 99
            var identity = [UInt8](repeating: 0, count: 32)
            #expect(
                cyrinx_v2_header_consumer_profile_at(index, &id, &reserved, &identity) == CYRINX_STATUS_OK)
            #expect(id == UInt32(index + 1))
            #expect(reserved == 0)
            let current = try #require(C3V2.registryProfile(id: id))
            #expect(C3Support.digestHex(identity) == C3V2.identityHex(current))
        }
        var id: UInt32 = 0
        var reserved: UInt32 = 0
        var identity = [UInt8](repeating: 0, count: 32)
        #expect(
            cyrinx_v2_header_consumer_profile_at(10, &id, &reserved, &identity) == CYRINX_STATUS_ERR_NOT_FOUND
        )
        #expect(cyrinx_v2_header_consumer_lookup(8) == CYRINX_STATUS_OK)
        for desk in Self.deskIDs {
            #expect(cyrinx_v2_header_consumer_lookup(desk) == CYRINX_STATUS_ERR_NOT_FOUND)
        }
    }

    /// The streaming transmitter accepts every registered profile, desk profiles included, and
    /// prepares their frames.
    @Test func streamingTransmitterAcceptsTheDeskProfiles() throws {
        let context = try StreamTX.Context(StreamTX.config(bytes: 1 << 20))
        for id in Self.deskIDs {
            let profile = try #require(Self.deskProfile(id))
            let message = StreamTX.Message(profile: profile, payload: C3V2.varied(128, seed: id))
            #expect(context.enqueue(message).status == CYRINX_STATUS_OK, "profile \(id)")
        }
        #expect(try context.prepareAvailable() > 0)
    }

    // MARK: - Swift binding

    @Test func batchPHYListsKeepTheirLengthsAndTheFullListAddsTheDeskProfiles() throws {
        #expect(try BatchPHY.Profile.registered().map(\.id) == [1, 2, 3, 4, 5])
        #expect(try BatchPHY.Profile.registeredIncludingScrambled().map(\.id) == Array(1...10))
        let all = try BatchPHY.Profile.allRegistered()
        #expect(all.map(\.id) == Array(1...18))
        #expect(all.prefix(10).allSatisfy { !$0.isClockCorrected && $0.receiver == 0 })
        #expect(all.suffix(8).allSatisfy { $0.isClockCorrected && $0.isScrambled })
        #expect(Set(all.map(\.identitySHA256)).count == 18)
        let desk = try BatchPHY.Profile(id: 12)
        #expect(desk.receiver == CYRINX_RECEIVER_CLOCK_CORRECTED_COHERENT_V1.rawValue)
        #expect(desk.payloadByteCount == 10752 && desk.frameSampleCount == 190_464)
    }

}

/// Decoding desk profiles through a synthetic desk channel with both receivers. Runs on both FFT
/// backends (scripts/test-accelerate.sh).
@Suite struct CyrinxDeskReceiverTests {
    static let deskIDs = CyrinxDeskProfileTests.deskIDs

    static func deskProfile(_ id: UInt32) -> cyrinx_profile_v2_t? { CyrinxDeskProfileTests.deskProfile(id) }

    static func releasedTwin(_ profile: cyrinx_profile_v2_t) -> cyrinx_profile_v2_t? {
        CyrinxDeskProfileTests.releasedTwin(profile)
    }

    /// One frame of `profile` with a seeded random payload, through `DeskChannel`.
    static func capture(_ profile: cyrinx_profile_v2_t, ppm: Double, seed: UInt64) throws -> (
        [UInt8], [Float]
    ) {
        let sizes = try #require(C3V2.sizes(profile))
        var rng = DeskChannel.SplitMix(seed)
        let payload = (0..<sizes.payloadBytes).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
        let wave = try #require(C3V2.encode(profile, payload: payload))
        return (payload, DeskChannel.apply(wave, ppm: ppm, seed: seed))
    }

    static func verifiedBlocks(_ decoded: C3V2.Decoded, _ payload: [UInt8]) -> Int {
        guard decoded.status == CYRINX_STATUS_OK else { return 0 }
        let block = Int(CYRINX_BULK_CRC_BLOCK)
        return decoded.mask.indices.filter { index in
            decoded.mask[index] == 1
                && decoded.payload[index * block..<(index + 1) * block]
                    == payload[index * block..<(index + 1) * block]
        }.count
    }

    static let offsetsPPM: [Double] = [0, 8, -8, 30, -30, 60, -60]

    /// The digital evidence for docs/DESK_PROFILES.md: every block at every offset with the
    /// clock-corrected receiver. The released receiver decodes the same capture through the same
    /// profile restamped with the released receiver; its result is printed beside, not asserted.
    @Test(arguments: deskIDs)
    func clockCorrectedReceiverRecoversEveryBlockThroughADeskChannel(id: UInt32) throws {
        let desk = try #require(Self.deskProfile(id))
        let released = try #require(Self.releasedTwin(desk))
        var row: [String] = []
        let offsets = Array(Self.offsetsPPM.enumerated())
        for (index, ppm) in testCases(offsets, reduced: { $0.element == 60 }) {
            let (payload, rx) = try Self.capture(desk, ppm: ppm, seed: UInt64(id) * 100 + UInt64(index))
            let corrected = try #require(C3V2.decode(desk, samples: rx))
            let blocks = corrected.mask.count
            let correctedOK = Self.verifiedBlocks(corrected, payload)
            #expect(corrected.status == CYRINX_STATUS_OK)
            #expect(correctedOK == blocks, "profile \(id) at \(ppm) ppm: \(correctedOK) of \(blocks)")
            let releasedOK = Self.verifiedBlocks(try #require(C3V2.decode(released, samples: rx)), payload)
            row.append("\(ppm) ppm: \(correctedOK)/\(blocks) vs released \(releasedOK)/\(blocks)")
        }
        print("desk profile \(id), clock-corrected vs released: " + row.joined(separator: "; "))
    }

    /// A device carried towards or away from the other stretches the frame like a clock offset of
    /// v / c: 1000 ppm is 34 cm/s. That is past the search for audio clocks, so the wider one that
    /// follows it has to find it.
    @Test(arguments: [UInt32(12), 14])
    func clockCorrectedReceiverFollowsAMovingDevice(id: UInt32) throws {
        let desk = try #require(Self.deskProfile(id))
        let offsets = Array([-1000.0, -500, 500, 1000].enumerated())
        for (index, ppm) in testCases(offsets, reduced: { $0.offset == 0 }) {
            let (payload, rx) = try Self.capture(desk, ppm: ppm, seed: UInt64(id) * 1000 + UInt64(index))
            let decoded = try #require(C3V2.decode(desk, samples: rx))
            let ok = Self.verifiedBlocks(decoded, payload)
            #expect(ok == decoded.mask.count, "profile \(id) at \(ppm) ppm: \(ok) of \(decoded.mask.count)")
        }
    }

    /// An echo that gets longer at 2 cm/s: the channel measured at the start of the frame is wrong
    /// by its end, so the profile's own receiver loses blocks. The echo-following receiver, chosen
    /// by restamping the profile, reads them all.
    @Test func echoFollowingReceiverReadsAFrameWithAMovingEcho() throws {
        let desk = try #require(Self.deskProfile(14))
        var following = desk
        following.receiver = CYRINX_RECEIVER_ECHO_FOLLOWING_EXPERIMENTAL.rawValue
        #expect(C3V2.restamp(&following) == CYRINX_STATUS_OK)
        let sizes = try #require(C3V2.sizes(desk))
        var rng = DeskChannel.SplitMix(21)
        let payload = (0..<sizes.payloadBytes).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
        let wave = try #require(C3V2.encode(desk, payload: payload))
        let rx = DeskChannel.addMovingEcho(wave, metresPerSecond: 0.02, seed: 21)
        let held = Self.verifiedBlocks(try #require(C3V2.decode(desk, samples: rx)), payload)
        let decoded = try #require(C3V2.decode(following, samples: rx))
        let followed = Self.verifiedBlocks(decoded, payload)
        #expect(held < decoded.mask.count, "the channel is meant to be too much for this receiver")
        #expect(followed == decoded.mask.count, "\(followed) of \(decoded.mask.count), \(held) without")
        #expect(decoded.result.blocks_ok == UInt32(followed))
    }

    /// The batch replay's desk fixture, made by the Python reference modem through its own channel
    /// with a 45 ppm clock offset (scratch/hw20k/desk_replay_capture.py): the released receiver
    /// loses blocks of it and the profile's own receiver recovers the transmitted bytes.
    @Test func replayFixtureNeedsTheClockCorrectedReceiver() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/conformance/registered-13-clock-offset.f32")
        let bytes = try Data(contentsOf: url)
        let samples = bytes.withUnsafeBytes { raw in
            (0..<bytes.count / 4).map {
                Float(
                    bitPattern: UInt32(
                        littleEndian: raw.loadUnaligned(
                            fromByteOffset: $0 * 4, as: UInt32.self)))
            }
        }
        let desk = try #require(Self.deskProfile(13))
        let corrected = try #require(C3V2.decode(desk, samples: samples))
        #expect(corrected.status == CYRINX_STATUS_OK)
        #expect(corrected.mask.allSatisfy { $0 == 1 })
        // The digest of the transmitted payload, computed by the generator, not by a decoder.
        #expect(
            C3Support.sha256Hex(corrected.payload)
                == "1508f4cabb79d73cb5c88baa977ae08418015ca8175e5c708df5c819486daf79")
        let twin = try #require(Self.releasedTwin(desk))
        let released = try #require(C3V2.decode(twin, samples: samples))
        #expect(released.status == CYRINX_STATUS_OK)
        #expect(released.mask.filter { $0 == 1 }.count < corrected.mask.count)
    }

    /// The receiver is an argument of each decode, not process state: alternating the two
    /// receivers on one capture gives each the same answer every time.
    @Test func receiverIsChosenPerDecode() throws {
        let desk = try #require(Self.deskProfile(14))
        let released = try #require(Self.releasedTwin(desk))
        let (_, rx) = try Self.capture(desk, ppm: 30, seed: 77)
        let first = try #require(C3V2.decode(desk, samples: rx))
        let firstReleased = try #require(C3V2.decode(released, samples: rx))
        let second = try #require(C3V2.decode(desk, samples: rx))
        let secondReleased = try #require(C3V2.decode(released, samples: rx))
        #expect(first.payload == second.payload && first.mask == second.mask)
        #expect(first.result.evm_rms == second.result.evm_rms)
        #expect(firstReleased.payload == secondReleased.payload && firstReleased.mask == secondReleased.mask)
        #expect(firstReleased.result.evm_rms == secondReleased.result.evm_rms)
        #expect(first.result.evm_rms != firstReleased.result.evm_rms)
        // The result reports the profile it was given, so the two are told apart.
        #expect(
            withUnsafeBytes(of: first.result.profile_identity_sha256) { Array($0) }
                != withUnsafeBytes(of: firstReleased.result.profile_identity_sha256) { Array($0) })
    }

    /// Two microphones, each with its own echo and noise, the clock offset common to both:
    /// BatchPHY decodes the pair, through the profile's own receiver.
    @Test func batchPHYDecodesTwoMicrophonesWithAClockOffset() throws {
        let profile = try BatchPHY.Profile(id: 12)
        var rng = DeskChannel.SplitMix(4242)
        let payload = (0..<profile.payloadByteCount).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
        let wave = try BatchPHY.encode(payload, profile: profile).samples
        let first = DeskChannel.apply(wave, ppm: -30, seed: 1)
        let second = DeskChannel.apply(wave, ppm: -30, seed: 2)
        let decoded = try BatchPHY.decode(
            primary: BatchPHY.Channel(first), secondary: BatchPHY.Channel(second), profile: profile)
        #expect(decoded.blockValidity.allSatisfy { $0 == 1 })
        #expect(decoded.payload == payload)
        #expect(decoded.metrics.profileIdentitySHA256 == profile.identitySHA256)
    }
}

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
