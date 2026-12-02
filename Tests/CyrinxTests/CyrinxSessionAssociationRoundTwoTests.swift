import CCyrinx
import Foundation
import Testing

/// C3-18 review, round 2 (2026-12-01): strict timing and one regression test
/// per finding. Hand-driven engines; simulation only.
@Suite struct CyrinxSessionAssociationRoundTwoTests {
    private func request(_ pair: HandPair, _ tag: UInt32, timing: UInt8? = nil) -> [UInt8] {
        makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: tag, timing: timing)
    }

    private func connectionChanges(_ engine: SessionEngine, _ cursor: UInt64) -> [cyrinx_session_change_t] {
        var changes: [cyrinx_session_change_t] = []
        while case (CYRINX_STATUS_OK, let commit?) = engine.peek(cursor) {
            changes += commit.changes.filter { $0.kind == CYRINX_SESSION_CHANGE_CONNECTION.rawValue }
            engine.acknowledge(cursor, epoch: commit.epoch, generation: commit.generation)
        }
        return changes
    }

    @Test func eachSideAdvertisesItsTimingAndRefusesByHand() throws {
        let responder = try HandPair(heard: false)
        let accept = try #require(sentControl(responder.hear(request(responder, 0x600, timing: 12))))
        #expect(accept[0] == 0x13 && accept[13] == 13, "the acceptance carries the return time")
        #expect(responder.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue)
        responder.done()
        #expect(responder.connection.reason == CYRINX_SESSION_REASON_TIMING_INCOMPATIBLE.rawValue)
        let initiator = try HandPair()
        #expect(try #require(initiator.connect())[13] == 96, "the request carries the longest lease")
        initiator.done()
        initiator.hear(
            makeAssociation(
                request: false, sender: initiator.peerId, target: initiator.local, tag: initiator.tag,
                timing: 97))
        #expect(initiator.connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue)
        #expect(initiator.connection.reason == CYRINX_SESSION_REASON_TIMING_INCOMPATIBLE.rawValue)
        #expect(initiator.inFlight == nil, "no grant")
    }

    @Test func theConnectedPeersOfferIsCheckedWhenAdmissionIsRateLimited() throws {
        let pair = try HandPair()
        pair.activeInitiator()
        pair.engine.now += 46_000  // its observation has expired; the connection has not
        for sender: UInt32 in 0x100...0x103 { pair.hear(makeBeacon(sender: sender, nonce: 1)) }
        pair.hear(makeBeacon(sender: pair.peerId, nonce: 7, flags: 1 << 2))
        #expect(!pair.engine.peers().contains { $0.wire_id == pair.peerId }, "admission refused it")
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_UNSUPPORTED_SECURITY.rawValue)
    }

    @Test func aRetryOfAClosedAttemptStaysClosedAfterAnotherConnection() throws {
        let pair = try HandPair(heard: false)
        pair.hear(request(pair, 0x300))
        pair.done()
        pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = pair.connection.id }
        pair.hear(makeBeacon(sender: 0x99, nonce: 1))
        let other = try #require(pair.engine.peers().first { $0.wire_id == 0x99 })
        let step = pair.engine.step(CYRINX_SESSION_INPUT_CONNECT) { $0.handle = other.handle }
        pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = step.handle }
        pair.engine.now += 5000
        pair.hear(request(pair, 0x300))
        #expect(pair.connection.id == 2 && pair.connection.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue)
    }

    @Test func aCrossedRequestAfterTheFinalOneKeepsItsReplyWindow() throws {
        let pair = try HandPair(peerId: 1) { $0.establish_attempts = 1 }  // the local id is larger
        _ = pair.connect()
        let sent = pair.engine.now
        pair.done()
        pair.hear(request(pair, 0x10_0003))  // crossed: the smaller endpoint answers ours
        #expect(pair.engine.timerDeadline >= sent + 2 * 2000 + 3200)
        pair.engine.now = sent + 2960
        pair.hear(makeAssociation(request: false, sender: pair.peerId, target: pair.local, tag: pair.tag))
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue)
    }

    @Test func aNewerInboundAttemptGetsItsOwnConnectionAndEndsTheOldOne() throws {
        let pair = try HandPair(heard: false)
        let cursor = pair.engine.subscribe().0.handle
        pair.hear(request(pair, 123))
        pair.done()
        pair.engine.now += 3000
        pair.hear(request(pair, 456))
        // The abandoned attempt ends; the newer one opens once that outcome is
        // acknowledged (landing review: never replace an unseen outcome).
        #expect(pair.connection.id == 1 && pair.connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue)
        let ended = connectionChanges(pair.engine, cursor).last { $0.handle == 1 }
        #expect(ended?.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue)
        #expect(ended?.reason == CYRINX_SESSION_REASON_SUPERSEDED.rawValue)
        pair.engine.now += 3000
        pair.hear(request(pair, 456))  // its retry
        #expect(pair.connection.id == 2 && pair.tag == 456)
        let stale = pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = 1 }
        #expect(stale.reason == CYRINX_SESSION_REASON_CONNECTION_UNKNOWN.rawValue)
    }

    /// Supersession opens an inbound connection, so it passes the same
    /// admission as a fresh one (security review, 2026-12-02).
    @Test func aSupersedingAttemptPassesInboundAdmission() throws {
        // Inbound disabled: our own request, answered crossed, is not replaced.
        let closed = try HandPair(peerId: 0xFFFF_FFF0) { $0.association_flags = 0 }
        _ = closed.connect()
        closed.done()
        closed.hear(request(closed, 0x700))
        #expect(closed.connection.role == CYRINX_SESSION_ROLE_RESPONDER)
        closed.engine.now += 3000
        closed.hear(request(closed, 0x701))
        #expect(closed.connection.id == 1 && closed.tag == 0x700, "inbound disabled")
        // Rate-limited: past the latency bound but inside the retry interval.
        let limited = try HandPair(heard: false)
        limited.hear(request(limited, 0x800))
        limited.done()
        limited.engine.now += 2500
        limited.hear(request(limited, 0x801))
        #expect(limited.connection.id == 1 && limited.tag == 0x800, "window not yet over")
        limited.engine.now += 500
        limited.hear(request(limited, 0x801))
        #expect(limited.connection.id == 2 && limited.tag == 0x801)
        // A retired attempt replayed never supersedes the current one.
        let replay = try HandPair(heard: false)
        replay.hear(request(replay, 0x300))
        replay.done()
        replay.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = replay.connection.id }
        replay.engine.now += 3000
        replay.hear(request(replay, 0x301))
        if replay.inFlight != nil { replay.done() }
        replay.engine.now += 3000
        replay.hear(request(replay, 0x300))
        #expect(replay.connection.id == 2 && replay.tag == 0x301, "retired attempt replayed")
    }

    @Test func connectRefusesAnExpiredObservationAndAClosingConnection() throws {
        let expired = try HandPair()
        let handle = expired.engine.peers()[0].handle
        expired.engine.now += 46_000  // before the delayed timer
        let late = expired.engine.step(CYRINX_SESSION_INPUT_CONNECT) { $0.handle = handle }
        #expect(late.reason == CYRINX_SESSION_REASON_PEER_UNKNOWN.rawValue && expired.connection.id == 0)
        let closing = try HandPair()
        closing.activeInitiator()
        closing.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = closing.connection.id }
        let again = closing.engine.step(CYRINX_SESSION_INPUT_CONNECT) {
            $0.handle = closing.engine.peers()[0].handle
        }
        #expect(again.status == CYRINX_STATUS_ERR_BUSY)
        #expect(again.reason == CYRINX_SESSION_REASON_CONNECTION_BUSY.rawValue)
    }

    @Test func nothingIsSentPastTheLinkDeadline() throws {
        let pair = try HandPair()
        pair.activeInitiator()
        pair.engine.now += 90_001  // the timer is late; an observation command comes first
        #expect(sentControl(pair.engine.subscribe().0) == nil)
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue, "the timer ends it")
        pair.fire()
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_LINK_TIMEOUT.rawValue)
    }
}

/// Review of the landing head (2026-12-02): one regression test per finding
/// not covered by an updated expectation in the association tests.
@Suite struct CyrinxSessionAssociationLandingTests {
    private func request(_ pair: HandPair, _ tag: UInt32, timing: UInt8? = nil) -> [UInt8] {
        makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: tag, timing: timing)
    }

    @Test func aTimingRefusedResponderNeverTakesAGrant() throws {
        let pair = try HandPair(heard: false)
        pair.hear(request(pair, 0x610, timing: 12))
        pair.hear(pair.turnIn(1, lease: 13))  // a grant before the acceptance's TX_DONE
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue)
        pair.done()
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_TIMING_INCOMPATIBLE.rawValue)
    }

    @Test func aCrossedRetryOfAnEndedAttemptIsNotAdopted() throws {
        let pair = try HandPair(peerId: 0xFFFF_FFF0)  // our id is the smaller: we answer crossed requests
        try #require(pair.local < pair.peerId)
        pair.hear(request(pair, 0x64))
        pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = pair.connection.id }
        if pair.inFlight != nil { pair.done() }
        _ = pair.connect()
        pair.done()
        pair.hear(request(pair, 0x64))
        #expect(pair.connection.role == CYRINX_SESSION_ROLE_NONE && pair.tag != 0x64)
    }

    @Test func endedAttemptsAreRememberedThroughTheirRetries() throws {
        let pair = try HandPair(heard: false)
        for tag: UInt32 in 0x700...0x703 {  // a sender's last four (SESSION_RETIRED_PER_PEER)
            pair.hear(request(pair, tag))
            pair.done()
            pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = pair.connection.id }
            pair.engine.now += 4000
        }
        pair.hear(request(pair, 0x700))
        #expect(pair.connection.id == 4, "the first ended attempt is still remembered")
    }

    /// Security review, 2026-12-02: one sender that burns through attempts
    /// evicts only its own entries and never locks another peer out.
    @Test func aSenderExhaustingItsAttemptsDoesNotLockOthersOut() throws {
        let pair = try HandPair(heard: false)
        for tag: UInt32 in 0x800..<0x814 {
            pair.hear(request(pair, tag))
            while pair.inFlight != nil { pair.done() }  // the acceptance, and any beacon queued with it
            pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = pair.connection.id }
            pair.engine.now += 3000
        }
        #expect(pair.connection.id == 20)
        pair.hear(request(pair, 0x813))  // its latest ended attempt, replayed
        #expect(
            pair.connection.id == 20 && pair.connection.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue)
        pair.hear(makeBeacon(sender: 0x99, nonce: 1))
        pair.hear(makeAssociation(request: true, sender: 0x99, target: pair.local, tag: 0x900))
        #expect(pair.connection.id == 21 && pair.connection.peer_wire_id == 0x99)
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue)
    }

    @Test func anAttemptRefusedForTimingIsRememberedToo() throws {
        let pair = try HandPair(heard: false)
        pair.hear(request(pair, 0x620, timing: 12))
        pair.done()
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_TIMING_INCOMPATIBLE.rawValue)
        pair.engine.now += 3000
        pair.hear(request(pair, 0x620, timing: 12))  // replayed
        #expect(pair.connection.id == 1 && pair.inFlight == nil)
    }

    /// Security review, 2026-12-02: forged senders admitted at the highest
    /// rate admission allows (one per establish_retry_ticks) for three entry
    /// lifetimes never fill the table, and an honest newcomer is admitted in
    /// its window.
    @Test func forgedSendersAtTheAdmittedRateNeverFillTheTable() throws {
        let pair = try HandPair(heard: false)
        let lifetime: UInt64 = 8 * (9 * 3000 + 3200 + 2000)
        var opened: UInt64 = 0
        for forged in UInt32(0x1000)..<UInt32(0x1000 + 3 * lifetime / 3000) {
            pair.hear(makeAssociation(request: true, sender: forged, target: pair.local, tag: 0x10))
            while pair.inFlight != nil { pair.done() }
            if pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue {
                opened += 1
                pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = pair.connection.id }
            }
            pair.engine.now += 3000
        }
        #expect(opened == 3 * lifetime / 3000, "every forged attempt was admitted and remembered")
        #expect(pair.engine.snapshot().retired_table_full == 0)
        pair.hear(makeAssociation(request: true, sender: 0x2000, target: pair.local, tag: 0x50))
        #expect(pair.connection.peer_wire_id == 0x2000)
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue)
    }

    /// The table is sized from the configuration: a retry span the table
    /// cannot outlast at the admission rate is refused at create.
    @Test func aRetrySpanTheTableCannotOutlastIsRefused() throws {
        #expect(throws: (any Error).self) { try SessionEngine { $0.establish_attempts = 64 } }
        #expect(throws: Never.self) { try SessionEngine { $0.establish_attempts = 11 } }
    }

    @Test func theLastRequestsReplyWindowIncludesItsLastTick() throws {
        let pair = try HandPair {
            $0.establish_attempts = 1
            $0.peer_expiry_ticks = 120_000  // so the request's deadline is the next timer
        }
        _ = pair.connect()
        pair.done()
        // One transmission already in flight, then the reply.
        let deadline = pair.engine.now + 2 * (2000 + 24_576) + 1
        #expect(pair.engine.timerDeadline == deadline)
        pair.engine.now = deadline - 1
        pair.hear(makeAssociation(request: false, sender: pair.peerId, target: pair.local, tag: pair.tag))
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue)
    }

    /// Landing review, round 2 (the escalation): an ended connection is not
    /// replaced while the live cursor has not acknowledged how it ended.
    @Test func anUnacknowledgedOutcomeIsNotReplaced() throws {
        let pair = try HandPair { $0.event_queue_capacity = 1 }
        let cursor = pair.engine.subscribe().0.handle
        let peer = pair.engine.peers()[0].handle
        _ = pair.connect()
        pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = pair.connection.id }
        let again = pair.engine.step(CYRINX_SESSION_INPUT_CONNECT) { $0.handle = peer }
        #expect(again.reason == CYRINX_SESSION_REASON_CONNECTION_BUSY.rawValue && pair.connection.id == 1)
        let (_, snapshot) = pair.engine.rebase(cursor)
        #expect(
            snapshot.connection.id == 1
                && snapshot.connection.reason == CYRINX_SESSION_REASON_LOCAL_CLOSE.rawValue)
        while case (CYRINX_STATUS_OK, let commit?) = pair.engine.peek(cursor) {
            pair.engine.acknowledge(cursor, epoch: commit.epoch, generation: commit.generation)
        }
        #expect(
            pair.engine.step(CYRINX_SESSION_INPUT_CONNECT) { $0.handle = peer }.status == CYRINX_STATUS_OK)
        #expect(pair.connection.id == 2)
    }

    @Test func aReturnTimeOfWholeUnitsIsNotRoundedUp() throws {
        let pair = try HandPair(heard: false) { $0.control_airtime_ticks = 3328 }  // exactly 13 units
        let accept = try #require(sentControl(pair.hear(request(pair, 0x630, timing: 13))))
        #expect(accept[13] == 13)
        pair.done()
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue)
    }
}
