import CCyrinx
import Testing

/// A device heard for the first time while the connected peer is silent may be that peer, restarted. An
/// endpoint that speaks up asks the peer (docs/SESSION_ENGINE.md, "Asking a doubted peer").
@Suite("A new device is heard during a conversation")
struct CyrinxSessionDoubtedPeerTests {
    private static let active = CYRINX_SESSION_CONNECTION_ACTIVE.rawValue

    /// An idle conversation, and which node has the role.
    private static func idle(initiator: Bool, seed: UInt64) throws -> (MessageLink, Int) {
        let link = try flaggedLink(seed: seed, flags: CYRINX_SESSION_SPEAK_UP)
        try #require(link.establish())
        let node =
            link.nodes[0].snapshot().connection.role
                == UInt32(initiator ? CYRINX_SESSION_ROLE_INITIATOR : CYRINX_SESSION_ROLE_RESPONDER) ? 0 : 1
        link.run(until: link.air.now + 60_000) {
            guard let last = link.air.frames.last else { return false }
            return wireType(last.bytes) == 6 && last.end + 1_000 < link.air.now  // a return
        }
        return (link, node)
    }

    /// `node` hears the beacon of a device it did not know, now and every `interval` after.
    private static func beacons(_ link: MessageLink, to node: Int, count: Int, every interval: UInt64 = 9_000)
    {
        let epoch = link.nodes[node].snapshot().epoch
        for index in 0..<count {
            let bytes = makeBeacon(sender: 0x7777_7777, nonce: 9, flags: 1)
            link.air.schedule(
                at: link.air.now + 1 + UInt64(index) * interval, node: node,
                event: .deliver(bytes, epoch: epoch, airtime: 1_100))
        }
    }

    @Test(
        "A silent peer is asked again and then given up",
        arguments: [true, false], [UInt64(1), 2, 3])
    func aSilentPeer(initiator: Bool, seed: UInt64) throws {
        let (link, node) = try Self.idle(initiator: initiator, seed: seed)
        link.air.dropFrame = { sender, _, _ in sender != node }
        let from = link.air.now
        Self.beacons(link, to: node, count: 20)
        link.run(until: from + 100_000) { link.nodes[node].snapshot().connection.state != Self.active }
        let asked = link.air.frames.filter { $0.sender == node && $0.start > from }.count
        #expect(link.nodes[node].snapshot().connection.reason == CYRINX_SESSION_REASON_LINK_TIMEOUT.rawValue)
        // The connection must also have been silent for 20,000 ticks: time for one more, for an initiator.
        #expect(asked == 3 || (initiator && asked == 4), "asked \(asked) times")
        #expect(link.air.now - from < 30_000, "61,776 for a responder that does not ask")
    }

    @Test(
        "A peer that is there answers, and is not asked again about the same device",
        arguments: [true, false], [UInt64(1), 2, 3])
    func aLivePeer(initiator: Bool, seed: UInt64) throws {
        let (link, node) = try Self.idle(initiator: initiator, seed: seed)
        let from = link.air.now
        Self.beacons(link, to: node, count: 20)
        link.run(until: from + 9_800)
        let frames = link.air.frames.filter { $0.start > from }
        // A responder leaves the initiator time to ask first; the answer to its question is a turn.
        #expect(frames.map(\.sender) == (initiator ? [node, 1 - node] : [node, 1 - node, node]))
        link.run(until: from + 100_000)
        #expect(link.nodes.allSatisfy { $0.snapshot().connection.state == Self.active })
        #expect(link.nodes[node].snapshot().turns_reclaimed == 0)
    }

    @Test("When both hear the device, only the initiator asks")
    func bothHearIt() throws {
        let (link, node) = try Self.idle(initiator: true, seed: 1)
        let from = link.air.now
        Self.beacons(link, to: 0, count: 1)
        Self.beacons(link, to: 1, count: 1)
        link.run(until: from + 6_500)
        let frames = link.air.frames.filter { $0.start > from }
        #expect(frames.map(\.sender) == [node, 1 - node])
    }

    @Test("A question that was never played does not count", arguments: [true, false])
    func aQuestionThatWasNotPlayed(played: Bool) throws {
        let pair = try HandPair {
            withTexts(&$0)
            $0.text_airtime_ticks = 4_500
            $0.association_flags |= CYRINX_SESSION_SPEAK_UP
        }
        pair.hear(makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: 0x690))
        while pair.inFlight == nil { pair.fire() }
        pair.done(at: pair.engine.now + 3_200)
        pair.engine.now += 1_000
        pair.hear(pair.turnIn(1, lease: 13))
        let heard = pair.engine.now
        pair.done(at: heard + 3_200)  // its return
        pair.note(pair.engine.receive(makeBeacon(sender: 0x55, nonce: 1, flags: 1)))
        while pair.engine.now < heard + 40_000, pair.connection.state == Self.active {
            if pair.inFlight != nil {
                let status = played ? CYRINX_STATUS_OK : CYRINX_STATUS_ERR_INTERNAL
                pair.done(at: pair.engine.now + 3_200, status: status)
            } else {
                pair.fire()
            }
        }
        #expect((pair.connection.state == Self.active) == !played, "after \(pair.engine.now - heard)")
    }
}
