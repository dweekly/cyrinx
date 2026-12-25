import CCyrinx
import Testing

/// What a longer message sent without a turn must not do (docs/SESSION_ENGINE.md, "Speaking up").
@Suite("Session: a longer message without a turn")
struct CyrinxSessionUnaskedTests {
    private struct Quiet {
        let link: MessageLink
        let responder: Int
    }

    /// Connected, and nothing said for a while; the next idle grant is most of a poll away.
    private func quiet(seed: UInt64) throws -> Quiet {
        let link = try flaggedLink(seed: seed, flags: CYRINX_SESSION_SPEAK_UP)
        try #require(link.establish())
        let role = UInt32(CYRINX_SESSION_ROLE_RESPONDER)
        let responder = link.nodes[0].snapshot().connection.role == role ? 0 : 1
        let returns = { link.air.frames.filter { wireType($0.bytes) == 6 }.count }
        let before = returns()
        link.run(until: link.air.now + 60_000) { returns() > before + 1 }
        link.run(until: link.air.now + 6_000) { false }
        return Quiet(link: link, responder: responder)
    }

    /// The message arrives, its receipts do not. After it asked for a turn, an old list of what is missing
    /// comes in, put together before the message had been read.
    @Test("Asking for a turn does not make an old list proof of a loss")
    func anOldListIsNoProof() throws {
        let quiet = try quiet(seed: 30)
        let (link, node) = (quiet.link, quiet.responder)
        var receipt: [UInt8]?
        let at = link.air.now
        let asked = {
            link.air.frames.contains { $0.start >= at && $0.sender == node && wireType($0.bytes) == 6 }
        }
        link.air.dropFrame = { from, bytes, bulk in
            if from != node, !bulk, wireType(bytes) == 8 { receipt = bytes }
            return from != node || (receipt != nil && !bulk)
        }
        let sent = link.send(node, [UInt8](repeating: 9, count: 2_000), reliable: true).handle
        link.run(until: link.air.now + 30_000, asked)
        try #require(asked())
        link.run(until: link.air.now + 1_500) { false }
        // Not final, from segment 0, two bytes that say none is held; then room for the checksum.
        let list = try #require(receipt).prefix(8) + [UInt8](repeating: 0, count: 3 + 2 + 2)
        let epoch = link.nodes[node].snapshot().epoch
        link.air.schedule(
            at: link.air.now + 1, node: node,
            event: .deliver(Array(list).recrc(), epoch: epoch, airtime: 1_130))
        link.run(until: link.air.now + 200_000) { link.settled }
        #expect(link.claimed[1 - node].count == 1)
        #expect(link.transfer(node, sent)?.outcome == CYRINX_SESSION_OUTCOME_UNCONFIRMED)
    }

    @Test("Long sounds that carry nothing of the message do not keep the opener silent")
    func strangersDoNotHoldTheAnswer() throws {
        let quiet = try quiet(seed: 31)
        let (link, node) = (quiet.link, quiet.responder)
        link.air.dropFrame = { from, _, bulk in from == node && bulk }
        let at = link.air.now
        link.send(node, [UInt8](repeating: 9, count: 2_000), reliable: true)
        link.run(until: at + 6_000) { false }
        let lost = try #require(link.air.frames.last { $0.start >= at && $0.bulk != nil })
        let format = try #require(lost.bulk)
        let sound = VirtualAir.BulkDelivery(
            bytes: lost.bytes.map { $0 ^ 0x5A },
            valid: [UInt8](repeating: 1, count: lost.bytes.count / Int(format.blockBytes)),
            blockBytes: format.blockBytes, profile: format.profile,
            epoch: link.nodes[1 - node].snapshot().epoch, airtime: 4_000)
        for later in stride(from: UInt64(6_500), to: 40_000, by: 4_000) {
            link.air.schedule(at: at + later, node: 1 - node, event: .deliverBulk(sound))
        }
        link.run(until: at + 40_000) { link.air.frames.contains { $0.start > at && $0.sender != node } }
        let answer = link.air.frames.first { $0.start > at && $0.sender != node }
        #expect(answer?.start ?? .max <= at + 8_000)
    }

    /// The same, as announcements of another pair's message that happens to have the same number.
    @Test("Nor do another pair's announcements")
    func strangersAnnounceNothing() throws {
        let quiet = try quiet(seed: 33)
        let (link, node) = (quiet.link, quiet.responder)
        link.air.dropFrame = { from, _, bulk in from == node && bulk }
        let at = link.air.now
        link.send(node, [UInt8](repeating: 9, count: 2_000), reliable: true)
        link.run(until: at + 2_000) { false }
        var other = try #require(link.air.frames.first { $0.start >= at }).bytes
        try #require(wireType(other) == 7)
        other[1] ^= 0x5A  // the association
        let epoch = link.nodes[1 - node].snapshot().epoch
        for later in stride(from: UInt64(6_500), to: 40_000, by: 4_000) {
            link.air.schedule(
                at: at + later, node: 1 - node, event: .deliver(other.recrc(), epoch: epoch, airtime: 1_130))
        }
        link.run(until: at + 40_000) { link.air.frames.contains { $0.start > at && $0.sender != node } }
        let answer = link.air.frames.first { $0.start > at && $0.sender != node }
        #expect(answer?.start ?? .max <= at + 9_000)
    }

    @Test("One turn without asking carries one message, also when that is cancelled")
    func aCancelledMessageEndsTheTurn() throws {
        let quiet = try quiet(seed: 32)
        let (link, node) = (quiet.link, quiet.responder)
        let first = link.send(node, [UInt8](repeating: 9, count: 2_000), reliable: true).handle
        link.send(node, [8], reliable: true)
        let at = link.air.now
        link.run(until: at + 500) { false }
        link.air.command(node, CYRINX_SESSION_INPUT_CANCEL) { $0.handle = first }
        link.run(until: at + 60_000) { link.settled }
        let own = link.air.frames.filter { $0.start >= at }.filter { $0.sender == node }
        #expect(own.count > 1 && own[1].start >= own[0].end + 5_000, "the announcement, then silence")
        #expect(link.claimed[1 - node] == [[8]])
    }
}
