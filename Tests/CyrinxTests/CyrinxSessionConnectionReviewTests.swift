import CCyrinx
import Foundation
import Testing

/// C3-18: association rules and command refusals, hand-driven (moved here
/// from #166 to keep that pull request inside one review pass).
@Suite struct CyrinxSessionConnectionMoreRulesTests {
    @Test func theResponderAnswersTransmitsOnlyInsideItsLeaseAndNeverReclaims() throws {
        // Nothing heard first: the request itself is observed as the peer.
        let pair = try HandPair(heard: false)
        let tag: UInt32 = 0x5A_5A5A
        let request = makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: tag)
        let accept = try #require(pair.hear(request).effects(CYRINX_SESSION_EFFECT_TX_CONTROL).first)
        #expect(pair.engine.peers().map(\.wire_id) == [pair.peerId])
        #expect(
            withUnsafeBytes(of: accept.control) { Array($0.prefix(16)) }
                == makeAssociation(request: false, sender: pair.local, target: pair.peerId, tag: tag))
        #expect(pair.connection.role == CYRINX_SESSION_ROLE_RESPONDER)
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue)
        pair.done()
        // Another copy of the same request, however late: the peer may have
        // heard our answer and be speaking, so stay silent.
        for _ in 0..<3 {
            pair.engine.now += 1000
            #expect(sentControl(pair.hear(request)) == nil)
        }
        // The acceptance was lost and the peer asked again: answer that one.
        let second = makeAssociation(
            request: true, sender: pair.peerId, target: pair.local, tag: tag, number: 2)
        #expect(
            sentControl(pair.hear(second))
                == makeAssociation(
                    request: false, sender: pair.local, target: pair.peerId, tag: tag, number: 2))
        pair.done()
        // The first grant activates the responder, which returns the turn at once.
        let returned = pair.hear(pair.turnIn(1, lease: 13, tag: tag))
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue)
        #expect(sentControl(returned) == pair.turnOut(1, lease: 1).returned())
        pair.done()
        // A duplicate or older grant is not a new lease; a grant too short for a return is let lapse.
        pair.hear(pair.turnIn(1, lease: 13, tag: tag))
        #expect(pair.engine.snapshot().turn_rejected == 1 && pair.inFlight == nil)
        pair.hear(pair.turnIn(2, lease: 1, tag: tag))
        #expect(pair.inFlight == nil && pair.connection.turn == CYRINX_SESSION_TURN_REMOTE)
        // With the turn at the initiator, time passing never makes the responder
        // transmit: it stays silent until its link timeout ends the connection.
        for _ in 0..<5 {
            pair.engine.now += 30_000
            let step = pair.fire()
            guard pair.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue else { break }
            #expect(sentControl(step) == nil)
        }
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue)
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_LINK_TIMEOUT.rawValue)
    }

    @Test func crossedRequestsAreAnsweredOnlyByTheSmallerWireId() throws {
        // Wire id 1 is below any engine identity but 1 itself; 0xFFFF_FFF0 is above almost all.
        for peerId: UInt32 in [1, 0xFFFF_FFF0] {
            let pair = try HandPair(peerId: peerId)
            _ = pair.connect()
            pair.done()
            let ourTag = pair.tag
            let step = pair.hear(
                makeAssociation(request: true, sender: peerId, target: pair.local, tag: 0x1111))
            let answers = pair.local < peerId
            #expect(answers == (peerId != 1))
            #expect((sentControl(step) != nil) == answers)
            #expect(
                pair.connection.role == (answers ? CYRINX_SESSION_ROLE_RESPONDER : CYRINX_SESSION_ROLE_NONE))
            #expect(pair.tag == (answers ? 0x1111 : ourTag))
            // The answer is published as a role change of the establishing connection.
            #expect(step.commitCount == (answers ? 1 : 0))
        }
    }

    @Test func associationTimesOutAfterTheConfiguredAttempts() throws {
        let pair = try HandPair { $0.establish_attempts = 3 }
        var sent = [pair.connect()?.first]
        for _ in 0..<20 where pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue {
            if pair.inFlight != nil { pair.done(at: pair.engine.now + 1130) }
            sent.append(sentControl(pair.fire())?.first)
        }
        #expect(sent.filter { $0 == 0x22 }.count == 3)
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue)
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT.rawValue)
        // Discovery resumes once the connection is over (the overdue beacon goes in the failing step).
        #expect(sent.last == 0x11)
    }

    @Test func commandsAreRefusedOutsideTheirStates() throws {
        let stopped = try SessionEngine()
        let early = stopped.step(CYRINX_SESSION_INPUT_CONNECT) { $0.handle = 1 }
        #expect(
            early.status == CYRINX_STATUS_ERR_STATE
                && early.reason == CYRINX_SESSION_REASON_LIFECYCLE_STATE.rawValue)
        let pair = try HandPair()
        let unknown = pair.engine.step(CYRINX_SESSION_INPUT_CONNECT) { $0.handle = 99 }
        #expect(
            unknown.status == CYRINX_STATUS_ERR_NOT_FOUND
                && unknown.reason == CYRINX_SESSION_REASON_PEER_UNKNOWN.rawValue)
        let before = pair.engine.snapshot()
        let missing = pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = 1 }
        #expect(missing.status == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(
            withUnsafeBytes(of: before) { Array($0) }
                == withUnsafeBytes(of: pair.engine.snapshot()) { Array($0) })
        _ = pair.connect()
        let id = pair.connection.id
        let again = pair.engine.step(CYRINX_SESSION_INPUT_CONNECT) {
            $0.handle = pair.engine.peers()[0].handle
        }
        #expect(again.disposition == CYRINX_SESSION_DISPOSITION_JOINED.rawValue && again.handle == id)
        pair.engine.receive(makeBeacon(sender: 0x77, nonce: 1))
        let other = pair.engine.peers().first { $0.wire_id == 0x77 }!
        let busy = pair.engine.step(CYRINX_SESSION_INPUT_CONNECT) { $0.handle = other.handle }
        #expect(
            busy.status == CYRINX_STATUS_ERR_BUSY
                && busy.reason == CYRINX_SESSION_REASON_CONNECTION_BUSY.rawValue)
        let graceful = pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) {
            $0.handle = id
            $0.arg0 = 1
        }
        #expect(graceful.status == CYRINX_STATUS_ERR_UNSUPPORTED)
        // Closing while establishing: closing and closed in one commit, nothing sent.
        let close = pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = id }
        #expect(close.commitCount == 1 && sentControl(close) == nil)
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue)
        let repeated = pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = id }
        #expect(repeated.disposition == CYRINX_SESSION_DISPOSITION_NO_CHANGE.rawValue)
        // A new connection gets a new id; a security offer refuses CONNECT.
        pair.engine.receive(makeBeacon(sender: 0x88, nonce: 1, flags: 1 << 2))
        let secure = pair.engine.peers().first { $0.wire_id == 0x88 }!
        let refused = pair.engine.step(CYRINX_SESSION_INPUT_CONNECT) { $0.handle = secure.handle }
        #expect(refused.status == CYRINX_STATUS_ERR_UNSUPPORTED)
        #expect(refused.reason == CYRINX_SESSION_REASON_UNSUPPORTED_SECURITY.rawValue)
        #expect(pair.engine.step(CYRINX_SESSION_INPUT_CONNECT) { $0.handle = other.handle }.handle == id + 1)
    }

    @Test func stopClosesAndAFatalRouteLossFailsTheConnectionFirst() throws {
        let pair = try HandPair()
        pair.activeInitiator()
        let stop = pair.engine.step(CYRINX_SESSION_INPUT_STOP)
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue)
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_TRANSPORT_STOPPED.rawValue)
        #expect(stop.commitCount == 1)
        let failing = try HandPair()
        failing.activeInitiator()
        let cursor = failing.engine.subscribe().0.handle
        failing.engine.routeLost(fatal: true)
        let (_, commit) = failing.engine.peek(cursor)
        let kinds = try #require(commit).changes.map(\.kind)
        #expect(
            kinds == [CYRINX_SESSION_CHANGE_CONNECTION.rawValue, CYRINX_SESSION_CHANGE_LIFECYCLE.rawValue])
        #expect(failing.connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue)
        #expect(failing.connection.reason == CYRINX_SESSION_REASON_TRANSPORT_FATAL.rawValue)
        #expect(failing.connection.security_authentication == 0 && failing.connection.security_mechanism == 0)
    }
}

/// C3-18 review, round 1 (2026-12-01): one regression test per finding.
@Suite struct CyrinxSessionAssociationReviewTests {
    private func request(
        _ pair: HandPair, _ tag: UInt32, security: UInt8 = 0, service: UInt16 = 0, number: UInt8 = 1
    ) -> [UInt8] {
        makeAssociation(
            request: true, sender: pair.peerId, target: pair.local, tag: tag, security: security,
            service: service, number: number)
    }

    private func firstByte(_ effect: cyrinx_session_effect_t?) -> UInt8? {
        effect.map { effect in withUnsafeBytes(of: effect.control) { $0[0] } }
    }

    /// Bit 5 asks about the dense data frame. This engine does not read it, and says so as earlier builds do
    /// without knowing it: they take the bit for part of the number and repeat it.
    @Test(arguments: [1, 0x21] as [UInt8])
    func anAcceptanceRepeatsTheBitForTheDenseFrame(number: UInt8) throws {
        let pair = try HandPair(heard: false)
        pair.hear(request(pair, 0x77, number: number))
        let accepted = try #require(pair.inFlight)
        withUnsafeBytes(of: accepted.control) { #expect($0[0] == 0x23 && $0[1] == number) }
    }

    @Test func aRepeatWhileTheAcceptanceIsOnTheAirIsNotAnsweredTwice() throws {
        let pair = try HandPair(heard: false)
        pair.hear(request(pair, 0x77))
        #expect(firstByte(pair.inFlight) == 0x23)
        // The host holds the acceptance back for a busy channel, past the peer's retry.
        pair.engine.now += 18_000
        pair.hear(request(pair, 0x77, number: 2))
        #expect(sentControl(pair.done()) == nil, "coalesced")
        #expect(sentControl(pair.hear(request(pair, 0x77, number: 2))) == nil, "a copy of that retry")
        #expect(sentControl(pair.hear(request(pair, 0x77))) == nil, "a late copy of the first")
        let third = sentControl(pair.hear(request(pair, 0x77, number: 3)))
        #expect(third?.first == 0x23 && third?[1] == 3, "the next retry is answered, by its number")
    }

    /// The low six bits count from 1 to 64, which is sent as 0. The bit above them says that the sender
    /// reads the short bulk frame; this engine was not told of one, so it never sets it.
    @Test func aRequestNumberHasSixBits() throws {
        for (byte, answer): (UInt8, UInt8) in [(1, 1), (63, 63), (0, 0), (64, 0), (65, 1), (127, 63)] {
            let pair = try HandPair(heard: false)
            #expect(sentControl(pair.hear(request(pair, 0x78, number: byte)))?[1] == answer)
            #expect(pair.engine.snapshot().control_rejected == 0)
        }
    }

    @Test func aRepeatCannotChangeTheTimingOfItsAttempt() throws {
        let pair = try HandPair(heard: false)
        func ask(_ timing: UInt8, _ number: UInt8) -> [UInt8] {
            makeAssociation(
                request: true, sender: pair.peerId, target: pair.local, tag: 0x79, timing: timing,
                number: number)
        }
        pair.hear(ask(12, 1))  // too short to hand a turn back in: refused once the answer is out
        pair.hear(ask(96, 2))
        pair.done()
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_TIMING_INCOMPATIBLE.rawValue)
    }

    @Test func crossedRequestsWithEqualIdsStillElectOneResponder() throws {
        for peerId: UInt32 in [1, 0xFFFF_FFF0] {
            let pair = try HandPair(peerId: peerId)
            _ = pair.connect()
            pair.done()
            let step = pair.hear(request(pair, pair.tag))  // the peer drew the same id
            if pair.local < peerId {
                #expect(
                    sentControl(step)?.first == 0x23 && pair.connection.role == CYRINX_SESSION_ROLE_RESPONDER)
            } else {
                // The larger asks again at once, while the smaller listens.
                #expect(pair.connection.role == CYRINX_SESSION_ROLE_NONE)
                #expect(pair.engine.timerDeadline <= pair.engine.now + 300)
            }
        }
    }

    @Test func aLateOlderRequestNeverDisplacesANewerAttempt() throws {
        let pair = try HandPair(heard: false)
        pair.hear(request(pair, 0x200))
        pair.done()
        pair.engine.now += 250
        pair.hear(request(pair, 0x100))  // delivered late, within the latency bound
        #expect(pair.tag == 0x200)
        // A retry later (past the inbound rate window, which a replacement
        // passes too): a genuinely newer attempt, on a new connection.
        pair.engine.now += 2750
        pair.hear(request(pair, 0x100))
        #expect(pair.tag == 0x100 && pair.connection.id == 2)
    }

    @Test func aRetryOfAClosedAttemptDoesNotReopenIt() throws {
        let pair = try HandPair(heard: false)
        pair.hear(request(pair, 0x300))
        pair.done()
        pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = pair.connection.id }
        pair.engine.now += 5000
        pair.hear(request(pair, 0x300))
        #expect(pair.connection.id == 1 && pair.connection.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue)
        pair.hear(request(pair, 0x301))
        #expect(
            pair.connection.id == 2
                && pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue)
    }

    @Test func requestsAreCheckedAgainstTheFullServiceAndSecurityAndRefreshThePeer() throws {
        let pair = try HandPair(heard: false)
        pair.hear(request(pair, 0x400, service: 0x0100))  // another service: its CRC fails here
        #expect(pair.engine.snapshot().control_rejected == 1 && pair.engine.peers().isEmpty)
        pair.hear(request(pair, 0x400, security: 8))  // never observed as an unsecured peer
        #expect(pair.engine.peers().isEmpty && pair.connection.id == 0)
        // A heard peer accepted late in its observation stays observed.
        let heard = try HandPair()
        heard.engine.now = 44_000
        heard.hear(request(heard, 0x401))
        heard.done()
        heard.engine.now = 46_000
        heard.engine.step(CYRINX_SESSION_INPUT_TIMER_FIRED) { $0.token = heard.engine.timerToken }
        #expect(heard.engine.peers().map(\.wire_id) == [heard.peerId])
    }

    @Test func securityAndVersionAreRecheckedOnEveryBeaconFromTheConnectedPeer() throws {
        let expired = try HandPair()
        expired.activeInitiator()
        expired.engine.now += 46_000  // its observation has expired; the connection has not
        expired.hear(makeBeacon(sender: expired.peerId, nonce: 7, flags: 1 << 2))
        #expect(expired.connection.reason == CYRINX_SESSION_REASON_UNSUPPORTED_SECURITY.rawValue)
        let upgraded = try HandPair()
        _ = upgraded.connect()
        var beacon = makeBeacon(sender: upgraded.peerId, nonce: 7)
        beacon[1] = 0x33  // versions 3 to 3 only
        let crc = sessionCRC16(Array(beacon.prefix(14)))
        beacon[14] = UInt8(crc >> 8)
        beacon[15] = UInt8(crc & 0xFF)
        upgraded.hear(beacon)
        #expect(upgraded.connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue)
        #expect(upgraded.connection.reason == CYRINX_SESSION_REASON_VERSION_MISMATCH.rawValue)
    }

    @Test func handlesFromAnEarlierRunNameNothingInTheNextOne() throws {
        let pair = try HandPair()
        let oldPeer = pair.engine.peers()[0].handle
        _ = pair.connect()
        let oldConnection = pair.connection.id
        let close = pair.engine.step(CYRINX_SESSION_INPUT_STOP).effects(CYRINX_SESSION_EFFECT_CLOSE_BEARER)[0]
        pair.engine.complete(close)
        pair.engine.startRunning()
        pair.engine.receive(makeBeacon(sender: 0x99, nonce: 1))
        let stale = pair.engine.step(CYRINX_SESSION_INPUT_CONNECT) { $0.handle = oldPeer }
        #expect(stale.reason == CYRINX_SESSION_REASON_PEER_UNKNOWN.rawValue)
        let fresh = pair.engine.step(CYRINX_SESSION_INPUT_CONNECT) {
            $0.handle = pair.engine.peers()[0].handle
        }
        #expect(fresh.handle != oldConnection)
        let wrong = pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = oldConnection }
        #expect(wrong.reason == CYRINX_SESSION_REASON_CONNECTION_UNKNOWN.rawValue)
    }

    @Test func aFrameAfterAnOverdueTimeoutFindsTheConnectionAlreadyFailed() throws {
        let pair = try HandPair(heard: false)
        pair.hear(request(pair, 0x500))
        pair.done()
        pair.engine.now += 90_001  // the timer is late; the grant arrives first
        pair.hear(pair.turnIn(1, lease: 13))
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue)
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT.rawValue)
    }
}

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
        #expect(accept[0] == 0x23 && accept[13] == 13, "the acceptance carries the return time")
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

/// Landing review of #166, round 6 (2026-12-02): the five local items, fixed
/// here because #166 was at its size limit.
@Suite struct CyrinxSessionLandingRoundSixTests {
    /// Drive a requester until it fails; returns the last request's TX_DONE
    /// tick and the failure tick. `crossed`: the peer's own request follows
    /// each of ours, so retries are moved earlier (and may be deferred).
    private func runOut(crossed: Bool, configure: @escaping (inout cyrinx_session_config_t) -> Void) throws
        -> (lastDone: UInt64, failedAt: UInt64)
    {
        let pair = try HandPair(peerId: 1) {  // our id is the larger: we never answer
            $0.establish_attempts = 64
            $0.peer_expiry_ticks = 900_000
            configure(&$0)
        }
        _ = pair.connect()
        var lastDone: UInt64 = 0
        var busied = false
        while pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue {
            if let effect = pair.inFlight {
                let request = withUnsafeBytes(of: effect.control) { $0[0] } == 0x22
                pair.done(at: pair.engine.now + 3200)
                if request {
                    lastDone = pair.engine.now
                    if crossed && pair.engine.now > 250_000 {  // earlier, retries keep their backoff
                        pair.engine.now += 10
                        pair.hear(
                            makeAssociation(
                                request: true, sender: pair.peerId, target: pair.local, tag: 0x690))
                        if (285_000...291_000).contains(pair.engine.now) && !busied {
                            // The channel stays busy past the last tick a request could still
                            // be sent (294,800), so the moved retry is deferred past it.
                            busied = true
                            let busy = 295_000 - pair.engine.now
                            pair.note(pair.engine.receive(makeBeacon(sender: 0x55, nonce: 1), airtime: busy))
                        }
                    }
                }
                continue
            }
            if crossed && pair.engine.now > 270_000 && pair.engine.timerDeadline > pair.engine.now + 500 {
                // Two others' traffic every 500 ticks: each frame applies overdue timeouts first.
                // (Not beacons: on those an attempt gives up a peer that has fallen silent.)
                pair.engine.now += 500
                pair.note(pair.engine.receive(makeTurn(tag: 1, sequence: 1, lease: 13, from: 0x56, to: 0x57)))
                continue
            }
            pair.engine.now = max(pair.engine.now, pair.engine.timerDeadline)
            pair.fire()
        }
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT.rawValue)
        return (lastDone, pair.engine.now)
    }

    @Test func failureComesExactlyAtTheLastRequestsReplyWindow() throws {
        let window: UInt64 = 2 * (2000 + 24_576) + 1
        // A deferred retry never cuts the window of the request already sent.
        let crossed = try runOut(crossed: true) { _ in }
        #expect(
            crossed.failedAt >= crossed.lastDone + window
                && crossed.failedAt < crossed.lastDone + window + 500)
        // With no retry left, an unused backoff does not keep the attempt alive.
        let slow = try runOut(crossed: false) { $0.establish_retry_ticks = 40_000 }
        #expect(slow.failedAt == slow.lastDone + window)
    }

    @Test func theFirstGrantBoundIncludesARetrysAirtime() throws {
        func make(_ link: UInt64) throws -> SessionEngine {
            try SessionEngine {
                ($0.turn_lease_ticks, $0.control_airtime_ticks, $0.idle_poll_ticks) = (1280, 1130, 100)
                $0.link_timeout_ticks = link
            }
        }
        #expect(throws: (any Error).self) { try make(9841) }
        #expect(throws: Never.self) { try make(11_000) }
    }

    @Test func stopPassesAnActiveConnectionThroughClosing() throws {
        let pair = try HandPair()
        let cursor = pair.engine.subscribe().0.handle
        pair.activeInitiator()
        pair.engine.step(CYRINX_SESSION_INPUT_STOP)
        var states: [UInt32] = []
        while case (CYRINX_STATUS_OK, let commit?) = pair.engine.peek(cursor) {
            states += commit.changes.filter { $0.kind == CYRINX_SESSION_CHANGE_CONNECTION.rawValue }.map(
                \.state)
            pair.engine.acknowledge(cursor, epoch: commit.epoch, generation: commit.generation)
        }
        #expect(
            states.suffix(2)
                == [CYRINX_SESSION_CONNECTION_CLOSING.rawValue, CYRINX_SESSION_CONNECTION_CLOSED.rawValue])
    }
}
