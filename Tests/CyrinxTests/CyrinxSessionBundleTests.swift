import CCyrinx
import Foundation
import Testing

private let confirmed = CYRINX_SESSION_OUTCOME_RECEIPT_CONFIRMED

/// The messages of a bundle, split independently of the engine's decoder; other frames whole.
func bundleParts(_ bytes: [UInt8]) -> [[UInt8]] {
    guard wireType(bytes) == 12 else { return [bytes] }
    var (found, at): ([[UInt8]], Int) = ([], 1)
    while at < bytes.count {
        found.append(Array(bytes[(at + 1)...].prefix(Int(bytes[at]))))
        at += 1 + Int(bytes[at])
    }
    return found
}

/// Bundles: a receipt, a short text and the change of turn in one control frame
/// (docs/SESSION_MESSAGES.md, "Bundles").
@Suite struct CyrinxSessionBundleTests {
    private func bundle(_ parts: [[UInt8]]) -> [UInt8] {
        parts.reduce(into: [0x2C]) { $0 += [UInt8($1.count)] + $1 }
    }

    private func types(_ link: MessageLink, after index: Int) -> [[UInt8]] {
        link.air.frames[index...].map { bundleParts($0.bytes).map(wireType) }
    }

    @Test("A text each way with receipts takes three frames, each a bundle of the usual messages")
    func threeFrames() throws {
        let link = try flaggedLink(seed: 21, flags: CYRINX_SESSION_BUNDLE)
        try #require(link.establish())
        link.run(until: link.air.now + 60_000) { link.nodes[0].snapshot().connection.turn == 1 }
        let before = link.air.frames.count
        let first = link.send(0, [1, 2, 3], reliable: true)
        let second = link.send(1, [4, 5], reliable: true)
        link.run(until: link.air.now + 60_000) { link.settled }
        #expect(link.transfer(0, first.handle)?.outcome == confirmed)
        #expect(link.transfer(1, second.handle)?.outcome == confirmed)
        #expect(link.claimed == [[[4, 5]], [[1, 2, 3]]])
        #expect(types(link, after: before).prefix(3) == [[11, 4], [8, 11, 6], [8, 4]])
        let tag = link.nodes[0].snapshot().connection.tag
        let sent = bundleParts(link.air.frames[before].bytes)
        #expect(sent[0] == makeText(tag: tag, id: 0x8001, [1, 2, 3]))
        #expect(link.air.frames[before].bytes == bundle(sent) && sent[1].count == 16)
    }

    @Test("What does not fit beside a text goes in a frame of its own; the longest bundle is 248 bytes")
    func theLongestBundle() throws {
        // 1 + 17 for the turn + 11 around the text leaves 219 bytes.
        for (count, together) in [(219, true), (220, false), (238, false)] {
            let link = try flaggedLink(seed: 22, flags: CYRINX_SESSION_BUNDLE)
            try #require(link.establish())
            link.run(until: link.air.now + 60_000) { link.nodes[0].snapshot().connection.turn == 1 }
            let before = link.air.frames.count
            let message = [UInt8](repeating: 7, count: count)
            let sent = link.send(0, message, reliable: true)
            link.run(until: link.air.now + 60_000) { link.settled }
            #expect(link.transfer(0, sent.handle)?.outcome == confirmed && link.claimed[1] == [message])
            #expect(types(link, after: before).first == (together ? [11, 4] : [11]))
            #expect(link.air.frames.allSatisfy { $0.bytes.count <= 248 })
        }
    }

    @Test("Best-effort texts still follow each other in one turn; only the last hands the turn over")
    func bestEffortTexts() throws {
        let link = try flaggedLink(seed: 23, flags: CYRINX_SESSION_BUNDLE)
        try #require(link.establish())
        link.run(until: link.air.now + 60_000) { link.nodes[0].snapshot().connection.turn == 1 }
        let sent = (0..<3).map { link.send(0, [UInt8($0)], reliable: false) }
        link.run(until: link.air.now + 60_000) { link.settled }
        #expect(link.claimed[1] == [[0], [1], [2]])
        for message in sent {
            #expect(link.transfer(0, message.handle)?.outcome == CYRINX_SESSION_OUTCOME_BEST_EFFORT_COMPLETE)
        }
    }

    @Test("A refused bundle counts once and changes nothing; its parts are taken as if they came alone")
    func malformedBundles() throws {
        let link = try flaggedLink(seed: 24, flags: 0)  // one that arrives is taken without the flag
        try #require(link.establish())
        let (tag, _) = link.peerAddress(of: 1)
        let text = makeText(tag: tag, id: 0x8001, [1])
        let other = makeText(tag: tag, id: 0x8002, [2])
        let before = link.nodes[1].snapshot()
        var malformed = [[0x2C], bundle([text]), bundle([text, other]), bundle([text, []])]
        malformed.append(bundle([bundle([text, other]), text]))
        malformed.append(bundle([text, [0x26]]) + [0])
        malformed.append([0x2C, 200] + text)
        for bytes in malformed { link.inject(1, control: bytes) }
        #expect(
            link.nodes[1].snapshot().control_rejected == before.control_rejected + UInt64(malformed.count))
        link.drainMailboxes()
        #expect(link.claimed[1].isEmpty)
        // A good text before a turn that does not decode is still the text it is.
        link.inject(1, control: bundle([text, [0x24, 1, 2]]))
        #expect(
            link.nodes[1].snapshot().control_rejected
                == before.control_rejected + UInt64(malformed.count) + 1)
        link.drainMailboxes()
        #expect(link.claimed[1] == [[1]])
    }

    @Test("Cancelled or closed while a bundle is on the air: no false outcome, and the connection ends once")
    func endedOnTheAir() throws {
        for closing in [false, true] {
            let link = try flaggedLink(seed: 25, flags: CYRINX_SESSION_BUNDLE)
            try #require(link.establish())
            link.run(until: link.air.now + 60_000) { link.nodes[0].snapshot().connection.turn == 1 }
            let sent = link.send(0, [9], reliable: true)
            link.run(until: link.air.now + 200) { false }
            let command = closing ? CYRINX_SESSION_INPUT_DISCONNECT : CYRINX_SESSION_INPUT_CANCEL
            link.air.command(0, command) { $0.handle = closing ? link.connection[0] : sent.handle }
            link.run(until: link.air.now + 120_000) { false }
            #expect(link.settled && link.falseReceipts(from: 0).isEmpty)
            #expect(link.transfer(0, sent.handle)?.outcome != CYRINX_SESSION_OUTCOME_FAILED)
            let state = link.nodes[0].snapshot().connection.state
            #expect((state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue) == closing)
        }
    }
}
