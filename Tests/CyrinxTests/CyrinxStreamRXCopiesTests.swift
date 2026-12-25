import CCyrinx
import CStreamRxDiagnostics
import Foundation
import Testing

/// A receiver that adds up the copies of a block it could not read: from a later frame, at another place, or
/// from the same frame.
@Suite struct CyrinxStreamRXCopiesTests {
    typealias Shapes = CyrinxStreamRXShapesTests

    /// The same blocks in another order each time, too noisy for most to be read from one frame.
    @Test(arguments: 1...3)
    func blocksSentAgainAtOtherPlacesAreRead(seed: UInt64) throws {
        let profile = try #require(SRX.profile(14))
        let payload = C3V2.varied(11 * 256, seed: UInt32(seed))
        let steps = [1, 4, 7]  // the blocks in turn, then every fourth, then every seventh
        let frames = steps.map { step in
            (profile, Self.blocks(payload, (0..<11).map { ($0 * step + step) % 11 }))
        }
        let air = try Self.noisy(frames, noise: Self.loud, seed: seed)
        let apart = try Self.read([profile], air, of: payload, addCopies: false)
        let added = try Self.read([profile], air, of: payload, addCopies: true)
        #expect(apart.count <= 7, "the noise is meant to be too loud, \(apart.count)")
        #expect(added.count >= 9, "\(added.count), and \(apart.count) without adding up")
        #expect(added.isSuperset(of: apart))
    }

    /// A frame with one block to send holds it at every place.
    @Test func copiesInOneFrameAreAddedUp() throws {
        let profile = try #require(SRX.profile(14))
        let payload = C3V2.varied(256, seed: 5)
        let copies = Self.blocks(payload, Array(repeating: 0, count: 11))
        let air = try Self.noisy([(profile, copies)], noise: 1.2 * Self.loud, seed: 1)
        #expect(try Self.read([profile], air, of: payload, addCopies: false).isEmpty)
        #expect(try Self.read([profile], air, of: payload, addCopies: true) == [0])
    }

    /// The three blocks of a short frame, and then the same ones in a long frame.
    @Test func copiesInFramesOfDifferentFormatsAreAddedUp() throws {
        let profiles = try [17, 14].map { try #require(SRX.profile($0)) }
        let payload = C3V2.varied(11 * 256, seed: 9)
        let short = (profiles[0], Self.blocks(payload, [0, 1, 2]))
        let long = (profiles[1], Self.blocks(payload, (0..<11).reversed()))
        let air = try Self.noisy([short, long], noise: Self.loud, seed: 4)
        let first = Set(0..<3)
        let apart = try Self.read(profiles, air, of: payload, addCopies: false).intersection(first)
        let added = try Self.read(profiles, air, of: payload, addCopies: true).intersection(first)
        #expect(apart.count < 3)
        #expect(added == first)
    }

    /// Blocks that differ in one byte, and so in their CRC, are told apart, and mostly added to their own copies.
    @Test func nearlyEqualBlocksAreToldApart() throws {
        let profile = try #require(SRX.profile(14))
        var payload = [UInt8](repeating: 0, count: 11 * 256)
        for block in 0..<11 {
            payload[block * 256 + 7] = UInt8(block)
        }
        let frames = [1, 4, 7, 3].map { step in
            (profile, Self.blocks(payload, (0..<11).map { ($0 * step + step) % 11 }))
        }
        var apart = 0
        var added = 0
        for seed in UInt64(1)...3 {
            let air = try Self.noisy(frames, noise: Self.loud, seed: seed)
            apart += try Self.read([profile], air, of: payload, addCopies: false).count
            added += try Self.read([profile], air, of: payload, addCopies: true).count
        }
        #expect(added >= 27 && added > apart, "of 33: \(added), and \(apart) without adding up")
    }

    /// The live link does not go by such a block when it asks whose sound this was.
    @Test func aBlockReadFromSeveralCopiesIsMarked() throws {
        let profile = try #require(SRX.profile(14))
        let payload = C3V2.varied(11 * 256, seed: 1)
        let order = Array(0..<11)
        let air = try Self.noisy(
            [(profile, Self.blocks(payload, order)), (profile, Self.blocks(payload, order))],
            noise: Self.loud, seed: 1)
        let alone = try Shapes.listen([profile], air).frames
        let frames = try Shapes.listen([profile], air, addCopies: true).frames
        #expect(alone.first?.validity == frames.first?.validity)
        let before: [UInt8] = try #require(alone.last).validity
        let after: [UInt8] = try #require(frames.last).validity
        #expect(after.contains(2))
        // What was read without adding up stays as it was, and the rest is marked where it was won.
        let expected: [UInt8] = zip(before, after).map { (was: UInt8, now: UInt8) -> UInt8 in
            was == 0 && now == 2 ? 2 : was
        }
        #expect(after == expected)
    }

    /// The same short message twice, too noisy on the first microphone, and the second time also clean on the
    /// other one, a little later. Adding up reads it first, but only the clean copy says that it was sent now.
    @Test func aCleanCopyIsReportedAfterOneThatWasAddedUp() throws {
        let profile = try #require(SRX.profile(17))
        let payload = C3V2.varied(3 * 256, seed: 3)
        let clean = try #require(C3V2.encode(profile, payload: payload))
        var addedFirst = 0
        for seed in UInt64(1)...6 {
            let air = try Self.noisy([(profile, payload), (profile, payload)], noise: Self.loud, seed: seed)
            var second = [Float](repeating: 0, count: air.count)
            let from = 9_000 + clean.count + 9_600 + 9_000
            second.replaceSubrange(from..<(from + clean.count), with: clean)
            let frames = try Shapes.listen([profile], air, second: second, addCopies: true).frames
            addedFirst += frames.contains { $0.validity.contains(2) } ? 1 : 0
            #expect(frames.contains { $0.validity == [1, 1, 1] }, "\(frames.map(\.validity)), seed \(seed)")
        }
        #expect(addedFirst > 0, "the noise is meant to leave some to be added up")
    }

    /// Frames of different blocks, with an echo that is tried as a frame of its own, are read as without it.
    @Test func differentBlocksAreNotAddedUp() throws {
        let profile = try #require(SRX.profile(14))
        let sent = (1...3).map { (profile, C3V2.varied(11 * 256, seed: $0)) }
        let air = try Shapes.echo(Self.noisy(sent, noise: 0.7 * Self.loud, seed: 2), delay: 9_000, gain: 0.5)
        let frames = try Shapes.listen([profile], air).frames
        #expect(frames.contains { $0.blocksOk > 0 && $0.blocksOk < 11 }, "some blocks are meant to be lost")
        #expect(try Shapes.listen([profile], air, addCopies: true).frames == frames)
    }

    static let loud: Float = 0.2

    static func blocks(_ payload: [UInt8], _ order: [Int]) -> [UInt8] {
        order.flatMap { payload[($0 * 256)..<(($0 + 1) * 256)] }
    }

    static func noisy(
        _ frames: [(cyrinx_profile_v2_t, [UInt8])], noise: Float, seed: UInt64
    ) throws -> [Float] {
        var air = [Float](repeating: 0, count: 9_000)
        for (profile, payload) in frames {
            air += try #require(C3V2.encode(profile, payload: payload)) + [Float](repeating: 0, count: 9_600)
        }
        air += [Float](repeating: 0, count: 260_000)
        var rng = SRX.Rng(state: seed)
        return air.map { $0 + noise * rng.unit() }
    }

    /// Which blocks of `payload` were read, wherever they were. Nothing else may be.
    static func read(
        _ profiles: [cyrinx_profile_v2_t], _ air: [Float], of payload: [UInt8], addCopies: Bool
    ) throws -> Set<Int> {
        let sent = (0..<(payload.count / 256)).map { blocks(payload, [$0]) }
        var found: Set<Int> = []
        for frame in try Shapes.listen(profiles, air, addCopies: addCopies).frames {
            for (place, valid) in frame.validity.enumerated() where valid != 0 {
                found.insert(try #require(sent.firstIndex(of: blocks(frame.payload, [place]))))
            }
        }
        return found
    }
}
