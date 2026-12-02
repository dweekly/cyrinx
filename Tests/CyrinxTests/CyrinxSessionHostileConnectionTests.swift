import CCyrinx
import Foundation
import Testing

/// C3-18: what a hostile sender can do with each connection message type.
/// Hand-built messages (SessionConnectionSupport.swift); simulation only.
@Suite struct CyrinxSessionHostileConnectionTests {
    @Test func hostileAssociationMessagesAreIgnoredOrCounted() throws {
        let pair = try HandPair()
        let me = pair.local
        let ignored = { pair.engine.snapshot().associations_ignored }
        // Not for us; then an acceptance when nothing was requested.
        pair.hear(makeAssociation(request: true, sender: pair.peerId, target: me &+ 1, tag: 9))
        pair.hear(makeAssociation(request: false, sender: pair.peerId, target: me, tag: 9))
        #expect(ignored() == 2 && pair.connection.id == 0)
        var corrupt = makeAssociation(request: true, sender: pair.peerId, target: me, tag: 9)
        corrupt[5] ^= 1
        pair.hear(corrupt)
        #expect(pair.engine.snapshot().control_rejected == 1 && pair.connection.id == 0)
        // A request that requires security makes a connection that fails, visibly.
        let secure = pair.hear(
            makeAssociation(request: true, sender: pair.peerId, target: me, tag: 9, security: 1))
        #expect(secure.commitCount == 1 && sentControl(secure) == nil)
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue)
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_UNSUPPORTED_SECURITY.rawValue)
        // Inbound associations are rate-limited, and invented senders are admitted only at the peer rate.
        pair.hear(makeAssociation(request: true, sender: pair.peerId, target: me, tag: 10))
        #expect(pair.connection.id == 1)
        for sender in UInt32(0x100)..<0x110 {
            pair.hear(makeAssociation(request: true, sender: sender, target: me, tag: 11))
        }
        #expect(pair.engine.snapshot().peer_count <= 5)
        #expect(pair.connection.id == 1)
    }

    @Test func hostileTurnsAndAcceptancesCannotTakeOverAnAssociation() throws {
        let pair = try HandPair()
        _ = pair.connect()
        pair.done()
        // An acceptance with the wrong tag, from another sender, or for another target changes nothing.
        pair.hear(
            makeAssociation(request: false, sender: pair.peerId, target: pair.local, tag: pair.tag &+ 1))
        pair.hear(makeAssociation(request: false, sender: 0x99, target: pair.local, tag: pair.tag))
        pair.hear(
            makeAssociation(request: false, sender: pair.peerId, target: pair.local &+ 1, tag: pair.tag))
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue)
        #expect(pair.engine.snapshot().associations_ignored == 3)
        // Turn messages before the association exists, or with another tag, are counted.
        pair.hear(pair.turnIn(1, lease: 13))
        #expect(pair.engine.snapshot().turn_rejected == 1)
        // An acceptance that claims security fails the connection rather than continue unsecured.
        pair.hear(
            makeAssociation(
                request: false, sender: pair.peerId, target: pair.local, tag: pair.tag, security: 2))
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_UNSUPPORTED_SECURITY.rawValue)
        // A changed security offer in a beacon fails an active connection.
        let active = try HandPair()
        active.activeInitiator()
        active.hear(makeBeacon(sender: active.peerId, nonce: 7, flags: 1 << 2))
        #expect(active.connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue)
        #expect(active.connection.reason == CYRINX_SESSION_REASON_UNSUPPORTED_SECURITY.rawValue)
        // Grants to an initiator (its own echo, or forged) never hand it the turn twice.
        let initiator = try HandPair()
        initiator.activeInitiator()
        initiator.hear(initiator.turnIn(5, lease: 94))
        #expect(initiator.engine.snapshot().turn_rejected == 1)
        // A malformed turn (zero lease grant, unknown return flag) is not a turn message.
        initiator.hear(initiator.turnIn(5, lease: 0))
        var flagged = initiator.turnIn(1, lease: 1).returned()
        flagged[1] = 0x80
        initiator.hear(flagged.recrc())
        #expect(initiator.engine.snapshot().control_rejected == 2)
    }

    /// Security review, 2026-12-01: a turn message must come from the
    /// connection's peer, be addressed to us and carry the association id;
    /// a matching id alone does nothing, and a grant never lends more than
    /// our own configured lease.
    @Test func turnMessagesMustBeAddressedAndLeasesAreBounded() throws {
        let responder = try HandPair(heard: false)
        let tag: UInt32 = 0x5A_5A5A
        responder.hear(
            makeAssociation(request: true, sender: responder.peerId, target: responder.local, tag: tag))
        #expect(responder.inFlight != nil, "the acceptance stays on the air through the checks below")
        let me = responder.local
        let stranger: UInt32 = 0x0BAD_0BAD
        // Right id, wrong sender; right id, wrong target; right sender, wrong id.
        responder.hear(makeTurn(tag: tag, sequence: 1, lease: 13, from: stranger, to: me))
        responder.hear(makeTurn(tag: tag, sequence: 1, lease: 13, from: responder.peerId, to: stranger))
        responder.hear(makeTurn(tag: tag ^ 1, sequence: 1, lease: 13, from: responder.peerId, to: me))
        responder.hear(makeTurn(tag: tag, sequence: 0, lease: 0, close: true, from: stranger, to: me))
        #expect(responder.engine.snapshot().turn_rejected == 4)
        #expect(responder.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue)
        // A grant of 255 units (65280 ticks) lends only our 96-unit lease
        // (24576). It arrives while the acceptance is still on the air; once
        // that ends 30000 ticks later the bounded lease is over, so the
        // responder stays silent (with the full 65280 it would return).
        responder.hear(responder.turnIn(1, lease: 255, tag: tag))
        #expect(responder.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue)
        let later = responder.done(at: responder.engine.now + 30_000)
        #expect(sentControl(later) == nil)
        #expect(responder.connection.turn == CYRINX_SESSION_TURN_REMOTE)
        // An initiator rejects a forged return from a stranger with the right id and sequence.
        let initiator = try HandPair()
        initiator.activeInitiator()
        initiator.fire()
        initiator.done()
        let forged = makeTurn(tag: initiator.tag, sequence: 1, lease: 1, from: stranger, to: initiator.local)
        initiator.hear(forged.returned())
        #expect(initiator.connection.turn == CYRINX_SESSION_TURN_REMOTE)
        #expect(initiator.engine.snapshot().turn_rejected == 1)
        // Association ids are 24 bits wide and differ between connections.
        var ids = Set<UInt32>()
        for seed in UInt64(1)...20 {
            let pair = try HandPair { $0.random_seed = seed }
            _ = pair.connect()
            #expect(pair.tag != 0 && pair.tag <= 0xFF_FFFF)
            ids.insert(pair.tag)
        }
        #expect(ids.count == 20 && ids.contains { $0 > 0xFFFF })
    }
}
