import CCyrinx
import Foundation
import Testing

/// SHA-256 over every event and every rendered sample of both ends.
private func digest(_ pair: LinkVirtualChannel) -> [UInt8] {
    var bytes: [UInt8] = []
    for end in [pair.a, pair.b] {
        for event in end.events { withUnsafeBytes(of: event) { bytes.append(contentsOf: $0) } }
        end.rendered.withUnsafeBytes { bytes.append(contentsOf: $0) }
    }
    return sha256(bytes)
}

/// One run: start both ends, exchange one byte each way, stop after at most 40 s of audio.
private func run(seed: UInt64) throws -> (digest: [UInt8], delivered: Bool) {
    let pair = try makeLinkPair(seed: seed)
    exchange(pair, fromA: [0xA5], fromB: [0x5A], seconds: 40)
    let confirmedA = pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).last?.outcome
    let confirmedB = pair.b.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).last?.outcome
    let delivered =
        confirmedA == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED
        && confirmedB == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED
    return (digest(pair), delivered)
}

@Suite("Live link: determinism")
struct CyrinxLinkDeterminismTests {
    @Test("Each of 100 seeds gives byte-identical events and audio when run twice", arguments: 0..<100)
    func identicalPerSeed(seed: Int) throws {
        let first = try run(seed: UInt64(seed) &+ 1000)
        let second = try run(seed: UInt64(seed) &+ 1000)
        #expect(first.digest == second.digest)
        #expect(first.delivered == second.delivered)
    }

    @Test("Different seeds give different runs")
    func seedsDiffer() throws {
        #expect(try run(seed: 2000).digest != run(seed: 2001).digest)
    }
}
