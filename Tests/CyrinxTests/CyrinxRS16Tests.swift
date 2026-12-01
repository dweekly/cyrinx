import CCyrinx
import Foundation
import Testing

/// The control bearer's RS(15,11) code over GF(16) (C3-12): agreement with the Python reference on
/// committed vectors, every one- and two-error pattern on sampled codewords, every erasure set up
/// to the budget, overload behavior and argument checks.
@Suite struct CyrinxRS16Tests {
    struct Vectors: Decodable {
        struct Encode: Decodable {
            let message: [UInt8]
            let codeword: [UInt8]
        }
        struct Decode: Decodable {
            let received: [UInt8]
            let erasures: [UInt8]
            let errors: Int
            let sent: [UInt8]
            let expected: [UInt8]?
        }
        let format: String
        let encodes: [Encode]
        let decodes: [Decode]
    }

    static func vectors() throws -> Vectors {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/control/rs16_vectors.json")
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }

    static func encode(_ message: [UInt8]) -> [UInt8]? {
        var codeword = [UInt8](repeating: 0, count: message.count + 4)
        let status = cyrinx_rs16_encode(message, codeword.count, &codeword)
        return status == CYRINX_STATUS_OK ? codeword : nil
    }

    /// Decode a copy; nil on any failure status.
    static func decode(_ received: [UInt8], erasures: [UInt8] = []) -> (word: [UInt8], corrected: UInt32)? {
        var word = received
        var corrected: UInt32 = 99
        let status = cyrinx_rs16_decode(&word, word.count, erasures, erasures.count, &corrected)
        if status != CYRINX_STATUS_OK {
            return nil
        }
        return (word, corrected)
    }

    /// SplitMix64.
    struct Random {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
        mutating func nibble() -> UInt8 { UInt8(below(16)) }
        mutating func nonzero() -> UInt8 { UInt8(1 + below(15)) }
    }

    /// Sampled messages: all zero, all fifteen, and seeded random ones.
    static func sampledCodewords(length: Int, count: Int, seed: UInt64) -> [[UInt8]] {
        var random = Random(state: seed)
        var messages: [[UInt8]] = [
            [UInt8](repeating: 0, count: length - 4), [UInt8](repeating: 15, count: length - 4),
        ]
        while messages.count < count {
            messages.append((0..<(length - 4)).map { _ in random.nibble() })
        }
        return messages.compactMap { encode($0) }
    }

    @Test func fixturesComeFromTheReference() throws {
        let vectors = try Self.vectors()
        #expect(vectors.format == "cyrinx-rs16-vectors-v1")
        // Nonvacuous: every codeword length, every in-budget cell and overloads are present.
        #expect(Set(vectors.encodes.map(\.codeword.count)) == Set(5...15))
        #expect(vectors.decodes.count > 800)
        #expect(vectors.decodes.contains { $0.expected == nil })
        #expect(vectors.decodes.contains { $0.expected != nil && $0.expected != $0.sent })
    }

    @Test func encoderAgreesWithTheReference() throws {
        for vector in try Self.vectors().encodes {
            #expect(Self.encode(vector.message) == vector.codeword, "message \(vector.message)")
        }
    }

    @Test func decoderAgreesWithTheReference() throws {
        var accepted = 0
        var refused = 0
        for vector in try Self.vectors().decodes {
            let got = Self.decode(vector.received, erasures: vector.erasures)
            #expect(got?.word == vector.expected, "received \(vector.received) erasures \(vector.erasures)")
            if got == nil { refused += 1 } else { accepted += 1 }
        }
        #expect(accepted > 400 && refused > 100)
    }

    @Test func everySingleAndDoubleErrorIsCorrected() {
        for length in [15, 11, 5] {
            let count = length == 15 ? 10 : 3
            for codeword in Self.sampledCodewords(length: length, count: count, seed: UInt64(length)) {
                for position in 0..<length {
                    for flip in UInt8(1)...15 {
                        var bad = codeword
                        bad[position] ^= flip
                        let got = Self.decode(bad)
                        #expect(got?.word == codeword && got?.corrected == 1)
                    }
                }
                for first in 0..<length {
                    for second in (first + 1)..<length {
                        for flipA in UInt8(1)...15 {
                            for flipB in UInt8(1)...15 {
                                var bad = codeword
                                bad[first] ^= flipA
                                bad[second] ^= flipB
                                let got = Self.decode(bad)
                                if got?.word != codeword || got?.corrected != 2 {
                                    Issue.record("length \(length) errors at \(first),\(second)")
                                    return
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Every erasure set of every size up to four, each combined with random hard errors filling
    /// the rest of the budget (2e + f <= 4) at seeded positions and values.
    @Test func everyErasureSetWithinTheBudgetIsCorrected() {
        var random = Random(state: 0xE5A5)
        let codewords = Self.sampledCodewords(length: 15, count: 4, seed: 77)
        func subsets(_ size: Int, from start: Int = 0) -> [[Int]] {
            if size == 0 { return [[]] }
            if start >= 15 { return [] }
            return (start..<15).flatMap { first in subsets(size - 1, from: first + 1).map { [first] + $0 } }
        }
        var trials = 0
        for erasureCount in 0...4 {
            for erased in subsets(erasureCount) {
                for codeword in codewords {
                    var bad = codeword
                    for position in erased { bad[position] ^= random.nibble() }
                    let free = (0..<15).filter { !erased.contains($0) }
                    let errors = (4 - erasureCount) / 2
                    var errorPositions: [Int] = []
                    while errorPositions.count < errors {
                        let pick = free[random.below(free.count)]
                        if !errorPositions.contains(pick) { errorPositions.append(pick) }
                    }
                    for position in errorPositions { bad[position] ^= random.nonzero() }
                    let got = Self.decode(bad, erasures: erased.map { UInt8($0) })
                    trials += 1
                    if got?.word != codeword {
                        Issue.record("erasures \(erased) errors \(errorPositions)")
                        return
                    }
                }
            }
        }
        #expect(trials == 4 * (1 + 15 + 105 + 455 + 1_365))
    }

    /// Beyond the budget the decoder refuses or returns some other codeword within the budget
    /// of what was received; it never returns a non-codeword or touches the buffer on refusal.
    @Test func overloadRefusesOrReturnsANearbyCodeword() {
        var random = Random(state: 0x0E7)
        var refused = 0
        var miscorrected = 0
        for trial in 0..<3_000 {
            let codeword = Self.sampledCodewords(length: 15, count: 3, seed: UInt64(trial))[2]
            var bad = codeword
            var positions: [Int] = []
            let errors = 3 + trial % 4
            while positions.count < errors {
                let pick = random.below(15)
                if !positions.contains(pick) { positions.append(pick) }
            }
            for position in positions { bad[position] ^= random.nonzero() }
            var word = bad
            let status = cyrinx_rs16_decode(&word, 15, nil, 0, nil)
            if status == CYRINX_STATUS_ERR_DECODE {
                #expect(word == bad)
                refused += 1
                continue
            }
            #expect(status == CYRINX_STATUS_OK)
            #expect(Self.encode(Array(word[0..<11])) == word)
            #expect(zip(word, bad).filter { $0 != $1 }.count <= 2)
            if word != codeword { miscorrected += 1 }
        }
        #expect(refused > 0 && miscorrected > 0)
    }

    @Test func badArgumentsAreRefusedWithoutWriting() {
        let message = [UInt8](repeating: 3, count: 11)
        var out = [UInt8](repeating: 0xAA, count: 16)
        #expect(cyrinx_rs16_encode(nil, 15, &out) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_rs16_encode(message, 15, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_rs16_encode(message, 4, &out) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(cyrinx_rs16_encode(message, 16, &out) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        var high = message
        high[5] = 16
        #expect(cyrinx_rs16_encode(high, 15, &out) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(out == [UInt8](repeating: 0xAA, count: 16))

        let codeword = Self.encode(message)!
        var corrupted = codeword
        corrupted[0] ^= 1
        func refused(_ word: [UInt8], _ length: Int, _ erasures: [UInt8]?, _ count: Int) -> Bool {
            var copy = word
            let status: Int32
            if let erasures {
                status = cyrinx_rs16_decode(&copy, length, erasures, count, nil)
            } else {
                status = cyrinx_rs16_decode(&copy, length, nil, count, nil)
            }
            return status == CYRINX_STATUS_ERR_INVALID_ARGUMENT && copy == word
        }
        #expect(cyrinx_rs16_decode(nil, 15, nil, 0, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(refused(corrupted, 4, [], 0))
        #expect(refused(corrupted + [0], 16, [], 0))
        #expect(refused(corrupted, 15, nil, 1))
        #expect(refused(corrupted, 15, [15], 1))
        #expect(refused(corrupted, 15, [3, 3], 2))
        #expect(refused(corrupted, 15, [0, 1, 2, 3, 4], 5))
        var high16 = corrupted
        high16[14] = 16
        #expect(refused(high16, 15, [], 0))
        // In place: encode may overwrite its own message buffer.
        var inPlace = message + [0, 0, 0, 0]
        let status = inPlace.withUnsafeMutableBufferPointer { buffer in
            cyrinx_rs16_encode(buffer.baseAddress, 15, buffer.baseAddress)
        }
        #expect(status == CYRINX_STATUS_OK)
        #expect(inPlace == codeword)
    }
}
