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

    /// A connection whose opener sends `text` on being told of it; with `disturb`, an outdated callback
    /// reaches the other side just as its first moment ends. Returns how long its receipt took.
    private func firstReceipt(disturb: Bool) throws -> UInt64 {
        let link = try flaggedLink(seed: 28, flags: CYRINX_SESSION_BUNDLE)
        let air = link.air
        var began: [UInt64] = [0, 0]
        air.afterEvent = { [unowned link] node in
            let snapshot = link.nodes[node].snapshot()
            guard snapshot.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue, began[node] == 0
            else { return }
            began[node] = link.air.now
            link.connection[node] = snapshot.connection.id
            if node == 0 { link.send(node, [1, 2], reliable: true) }
            guard node == 1, disturb else { return }
            var outdated = SessionEngine.emptyInput(CYRINX_SESSION_INPUT_TX_DONE)
            outdated.epoch = snapshot.epoch
            outdated.token = 9999
            link.air.schedule(at: link.air.now + 300, node: node, event: .input(outdated), first: true)
        }
        defer { air.afterEvent = { _ in } }
        try #require(link.establish())
        link.run(until: air.now + 60_000) { link.settled }
        #expect((link.nodes[1].snapshot().stale_results > 0) == disturb)
        let receipt = try #require(air.frames.first { bundleParts($0.bytes).map(wireType) == [8, 6] })
        return receipt.start - began[1]
    }

    @Test("An outdated callback as the first moment ends does not lose the receipt's wake-up")
    func outdatedCallback() throws {
        #expect(try firstReceipt(disturb: false) == 401)
        #expect(try firstReceipt(disturb: true) <= 401)
    }

    @Test("A long message half received does not wait for the first moment to pass")
    func longMessageFirst() throws {
        let link = try MessageLink(seed: 29) { _, config in
            withTexts(&config)
            config.association_flags |= CYRINX_SESSION_BUNDLE
            config.lbt_guard_ticks = 20_000
            config.idle_poll_ticks = 20_000
            config.turn_lease_ticks = 40_960
            config.link_timeout_ticks = 200_000
            config.reassembly_timeout_ticks = 10_000
            config.frames_per_turn = 1
        }
        let message = (0..<30_000).map { UInt8(truncatingIfNeeded: $0) }
        var (began, sent): (Bool, UInt64) = (false, 0)
        link.air.afterEvent = { [unowned link] node in
            let connection = link.nodes[node].snapshot().connection
            guard node == 0, !began, connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue else {
                return
            }
            began = true
            link.connection[node] = connection.id
            sent = link.send(node, message, reliable: true).handle
        }
        defer { link.air.afterEvent = { _ in } }
        try #require(link.establish())
        link.run(until: link.air.now + 400_000) { link.settled }
        #expect(link.transfer(0, sent)?.outcome == confirmed && link.claimed[1] == [message])
    }

    @Test("What each application sends on being told of the connection goes in its first transmission")
    func firstReplyCarriesTheText() throws {
        for answers in [true, false] {
            let link = try flaggedLink(seed: 28, flags: CYRINX_SESSION_BUNDLE)
            let (air, texts) = (link.air, [[UInt8]([1, 2]), [3]])
            var (began, sent): ([UInt64], [UInt64]) = ([0, 0], [0, 0])
            air.afterEvent = { [unowned link] node in
                let connection = link.nodes[node].snapshot().connection
                guard connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue, began[node] == 0 else {
                    return
                }
                began[node] = link.air.now
                link.connection[node] = connection.id
                if node == 0 || answers { sent[node] = link.send(node, texts[node], reliable: true).handle }
            }
            defer { air.afterEvent = { _ in } }
            try #require(link.establish())
            link.run(until: air.now + 60_000) { link.settled }
            let first = try #require(
                air.frames.firstIndex { bundleParts($0.bytes).map(wireType).contains(11) })
            let frames = air.frames[first...].prefix(3)
            #expect(link.transfer(0, sent[0])?.outcome == confirmed)
            if answers {
                #expect(
                    link.transfer(1, sent[1])?.outcome == confirmed && link.claimed == [[[3]], [[1, 2]]])
                #expect(types(link, after: first).prefix(3) == [[11, 4], [8, 11, 6], [8, 4]])
            } else {
                // With nothing to say the receipt goes after the moment kept for it: the guard and a third, from the
                // first call after the one that opened the connection.
                #expect(types(link, after: first).prefix(2) == [[11, 4], [8, 6]])
                let wait = try #require(frames.dropFirst().first).start - began[1]
                #expect(wait == 401)
            }
        }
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

    @Test("An acknowledgement with a long bitmap goes in a frame of its own, not beside a text")
    func longAcknowledgement() throws {
        let link = try flaggedLink(seed: 26, flags: CYRINX_SESSION_BUNDLE)
        try #require(link.establish())
        let (air, reply) = (link.air, [UInt8](repeating: 3, count: 202))
        // The first segment is damaged until the reply has gone out; all others arrive.
        var answered = false
        air.tamper = { _, delivery in
            let size = Int(delivery.blockBytes)
            for block in 0..<delivery.valid.count where !answered {
                let bytes = delivery.bytes[(block * size)...].prefix(8)
                if wireType(Array(bytes)) == 9 && bytes.suffix(2).allSatisfy({ $0 == 0 }) {
                    delivery.valid[block] = 0
                }
            }
        }
        air.afterEvent = { node in
            guard node == 1, !answered, air.frames.filter({ $0.bulk != nil }).count >= 6 else { return }
            answered = true
            link.send(1, reply, reliable: true)
        }
        defer {
            air.afterEvent = { _ in }
            air.tamper = { _, _ in }
        }
        let message = messageBytes(60 * 248, seed: 26)
        let sent = link.send(0, message, reliable: true)
        link.run(until: air.now + 400_000) { answered && link.settled }
        #expect(link.transfer(0, sent.handle)?.outcome == confirmed)
        #expect(link.claimed == [[reply], [message]])
        let control = air.frames.filter { $0.bulk == nil }.map(\.bytes)
        #expect(control.contains { wireType($0) == 8 && $0.count == 64 }, "the long bitmap was used")
        #expect(control.allSatisfy { $0.count <= 248 })
    }

    @Test("An acknowledgement no longer due leaves no empty part in a bundle")
    func nothingLeftToAcknowledge() throws {
        let link = try flaggedLink(seed: 27, flags: CYRINX_SESSION_BUNDLE)
        try #require(link.establish())
        let (tag, direction) = link.peerAddress(of: 1)
        // A reliable message, begun and then given up for a best-effort one.
        let (first, second) = (messageBytes(496, seed: 1), messageBytes(496, seed: 2))
        link.inject(
            1,
            control: makeAnnounce(
                tag: tag, id: direction | 0x100, length: 496, digest: digestPrefix(first), reliable: true))
        link.inject(1, blocks: [makeBlocks(tag: tag, id: direction | 0x100, message: first)[0]])
        link.inject(
            1,
            control: makeAnnounce(tag: tag, id: direction | 0x101, length: 496, digest: digestPrefix(second)))
        let sent = link.send(1, [6], reliable: true)
        link.run(until: link.air.now + 60_000) { link.settled }
        #expect(link.transfer(1, sent.handle)?.outcome == confirmed)
        #expect(link.air.frames.flatMap { bundleParts($0.bytes) }.allSatisfy { !$0.isEmpty })
        #expect(link.nodes[0].snapshot().control_rejected == 0)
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
