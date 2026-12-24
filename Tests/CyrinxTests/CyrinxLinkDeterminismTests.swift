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

/// One run: start both ends, exchange one byte each way once connected, and stop after
/// `seconds` of audio, finished or not.
private struct RunResult {
    let digest: [UInt8]
    let transmissions: UInt64
    let delivered: Bool
}

private func run(seed: UInt64, seconds: Double) throws -> RunResult {
    let pair = try makeLinkPair(seed: seed)
    exchange(pair, fromA: [0xA5], fromB: [0x5A], seconds: seconds)
    let confirmedA = pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).last?.outcome
    let confirmedB = pair.b.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).last?.outcome
    let delivered =
        confirmedA == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED
        && confirmedB == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED
    return RunResult(
        digest: digest(pair),
        transmissions: pair.a.snapshot().transmissions + pair.b.snapshot().transmissions,
        delivered: delivered)
}

/// Each run is joined twice and compared byte for byte. The 100-seed sweep covers the first
/// 20 s of every run (start, beacons, discovery, election and usually the CONNECT); three seeds
/// run through a whole exchange. Running all 100 through an exchange took about 20 CPU minutes in
/// a debug build and far longer under the sanitizers (docs/LIVE_LINK.md).
@Suite("Live link: a message whose events were lost")
struct CyrinxLinkMailboxTests {
    @Test("A received message whose events were all dropped is found with mailbox_peek and claimed")
    func peekFindsUnannouncedMessage() throws {
        let pair = try makeLinkPair(seed: 11, configureB: { $0.event_capacity = 1 })
        pair.b.pollsEvents = false  // B never reads its events: the queue overflows
        pair.a.start()
        pair.b.start()
        let message = Array("found without its events".utf8)
        var sent = false
        let confirmed = pair.run(seconds: 150) {
            if !sent && pair.a.isConnected {
                pair.a.send(message)
                sent = true
            }
            return pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).last?.outcome
                == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED
        }
        #expect(confirmed)
        let snapshot = pair.b.snapshot()
        #expect(snapshot.events_dropped > 0 && snapshot.mailbox_count == 1)
        var transfer: UInt64 = 0
        var length = 0
        #expect(cyrinx_link_mailbox_peek(pair.b.link, &transfer, &length) == CYRINX_STATUS_OK)
        #expect(length == message.count)
        #expect(pair.b.claim(transfer) == message)
        #expect(cyrinx_link_mailbox_peek(pair.b.link, &transfer, &length) == CYRINX_STATUS_ERR_NOT_FOUND)
    }
}

@Suite("Live link: determinism")
struct CyrinxLinkDeterminismTests {
    @Test(
        "Each of 100 seeds gives byte-identical events and audio over its first 20 s",
        .tags(.manySeeds), arguments: testCases(Array(1...100)) { $0 <= 2 })
    func identicalPerSeed(seed: UInt64) throws {
        let first = try run(seed: seed &+ 999, seconds: 20)
        let second = try run(seed: seed &+ 999, seconds: 20)
        #expect(
            first.transmissions >= 2, "both ends transmitted: there is audio and channel behaviour to compare"
        )
        #expect(first.digest == second.digest)
    }

    @Test(
        "A whole exchange is byte-identical when run twice",
        arguments: testCases([1, 2, 3] as [UInt64]) { $0 == 1 })
    func identicalFullExchange(seed: UInt64) throws {
        let first = try run(seed: seed &+ 3000, seconds: 200)
        let second = try run(seed: seed &+ 3000, seconds: 200)
        #expect(first.delivered, "the exchange completed")
        #expect(first.digest == second.digest)
        #expect(first.delivered == second.delivered)
    }

    @Test("Different seeds give different runs")
    func seedsDiffer() throws {
        #expect(try run(seed: 2000, seconds: 15).digest != run(seed: 2001, seconds: 15).digest)
    }
}
