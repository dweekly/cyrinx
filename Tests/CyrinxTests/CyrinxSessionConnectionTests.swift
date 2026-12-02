import CCyrinx
import Foundation
import Testing

/// The TX_CONTROL bytes a step asked for, if any.
func sentControl(_ step: SessionStep) -> [UInt8]? {
    step.effects(CYRINX_SESSION_EFFECT_TX_CONTROL).first.map { effect in
        withUnsafeBytes(of: effect.control) { Array($0.prefix(Int(effect.length))) }
    }
}

/// A running engine that has heard one peer's beacon, driven by hand.
final class HandPair {
    let engine: SessionEngine
    let peerId: UInt32
    var inFlight: cyrinx_session_effect_t?

    init(
        heard: Bool = true, peerId: UInt32 = 0x0000_0042,
        configure: (inout cyrinx_session_config_t) -> Void = { _ in }
    ) throws {
        self.peerId = peerId
        engine = try SessionEngine(configure: configure)
        let open = engine.step(CYRINX_SESSION_INPUT_START).effects(CYRINX_SESSION_EFFECT_OPEN_BEARER)[0]
        note(engine.complete(open))
        if inFlight != nil { done() }  // a beacon due at once
        if heard {
            hear(makeBeacon(sender: peerId, nonce: 7))
            if inFlight != nil { done() }
        }
    }

    var local: UInt32 { engine.snapshot().local_wire_id }
    var connection: cyrinx_session_connection_view_t { engine.snapshot().connection }
    var tag: UInt32 { connection.tag }
    /// A turn message from the peer to this engine, or from it to the peer.
    func turnIn(_ sequence: UInt8, lease: UInt8, close: Bool = false, tag: UInt32? = nil) -> [UInt8] {
        makeTurn(
            tag: tag ?? self.tag, sequence: sequence, lease: lease, close: close, from: peerId, to: local)
    }
    func turnOut(_ sequence: UInt8, lease: UInt8, close: Bool = false) -> [UInt8] {
        makeTurn(tag: tag, sequence: sequence, lease: lease, close: close, from: local, to: peerId)
    }

    /// Remember a transmission a step asked for and return its bytes.
    @discardableResult
    func note(_ step: SessionStep) -> [UInt8]? {
        if let effect = step.effects(CYRINX_SESSION_EFFECT_TX_CONTROL).first { inFlight = effect }
        return sentControl(step)
    }

    /// Finish the transmission in flight at `at` (default now).
    @discardableResult
    func done(at tick: UInt64? = nil) -> SessionStep {
        if let tick { engine.now = tick }
        let effect = inFlight!
        inFlight = nil
        let step = engine.step(CYRINX_SESSION_INPUT_TX_DONE) {
            $0.epoch = effect.epoch
            $0.token = effect.token
        }
        note(step)
        return step
    }

    @discardableResult
    func hear(_ bytes: [UInt8]) -> SessionStep {
        let step = engine.receive(bytes)
        note(step)
        return step
    }

    /// Fire the armed timer and note any transmission it starts.
    @discardableResult
    func fire() -> SessionStep {
        let step = engine.fireTimer()
        note(step)
        return step
    }

    /// CONNECT to the heard peer and run until the first request is on the air.
    func connect() -> [UInt8]? {
        let peer = engine.peers().first!
        let step = engine.step(CYRINX_SESSION_INPUT_CONNECT) { $0.handle = peer.handle }
        if let bytes = note(step) { return bytes }
        // Listen before talk may defer the first request past the beacon just heard.
        for _ in 0..<4 {
            if let bytes = note(engine.fireTimer()) { return bytes }
        }
        return nil
    }

    /// Connect and be accepted: an active initiator holding the turn.
    func activeInitiator() {
        _ = connect()
        done()
        hear(makeAssociation(request: false, sender: peerId, target: local, tag: tag))
    }
}

/// C3-18: association, turns and their wire format, driven by hand-built
/// messages (independent encoder in SessionConnectionSupport.swift).
@Suite struct CyrinxSessionAssociationTests {
    @Test func theInitiatorRequestsHoldsOffGrantsAndAloneReclaims() throws {
        let pair = try HandPair()
        let request = try #require(pair.connect())
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue)
        #expect(
            request == makeAssociation(request: true, sender: pair.local, target: pair.peerId, tag: pair.tag))
        let requestDone = pair.engine.now + 1130
        pair.done(at: requestDone)
        pair.engine.now += 400
        let accepted = pair.hear(
            makeAssociation(request: false, sender: pair.peerId, target: pair.local, tag: pair.tag))
        #expect(accepted.commitCount == 1)
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue)
        #expect(pair.connection.role == CYRINX_SESSION_ROLE_INITIATOR)
        #expect(pair.connection.turn == CYRINX_SESSION_TURN_LOCAL)
        // Nothing before the hold-off: a duplicate request's acceptance could still be on the air.
        #expect(sentControl(accepted) == nil)
        // Delivery of a duplicate, then an acceptance as long as the stated return time (13 units).
        #expect(pair.engine.timerDeadline == requestDone + 2000 + 13 * 256)
        let grant = try #require(pair.fire().effects(CYRINX_SESSION_EFFECT_TX_CONTROL).first)
        let idleLease: UInt8 = 13  // 3200 / 256 + 1 units: room for a return only
        #expect(
            withUnsafeBytes(of: grant.control) { Array($0.prefix(16)) }
                == pair.turnOut(1, lease: idleLease))
        #expect(pair.connection.turn == CYRINX_SESSION_TURN_REMOTE)
        let grantDone = pair.engine.now + 890
        pair.done(at: grantDone)
        // The grant was lost: the turn comes back at lease + two latency bounds
        // (the grant's delivery, then the return's), not before.
        #expect(pair.engine.timerDeadline == grantDone + 13 * 256 + 4000)
        pair.engine.now = grantDone + 13 * 256 + 3999
        #expect(
            sentControl(
                pair.engine.step(CYRINX_SESSION_INPUT_TIMER_FIRED) { $0.token = pair.engine.timerToken })
                == nil)
        let reclaimed = pair.fire()
        #expect(pair.engine.snapshot().turns_reclaimed == 1)
        // An unanswered idle grant may have been too short for the responder: the next lends the full lease.
        #expect(sentControl(reclaimed) == pair.turnOut(2, lease: 96))
        // A late return of grant 1 is stale; the return of grant 2 is taken.
        pair.done()
        pair.hear(pair.turnIn(1, lease: 1).returned())
        #expect(
            pair.connection.turn == CYRINX_SESSION_TURN_REMOTE && pair.engine.snapshot().turn_rejected == 1)
        pair.hear(pair.turnIn(2, lease: 1).returned())
        #expect(pair.connection.turn == CYRINX_SESSION_TURN_LOCAL)
    }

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
        // The acceptance was lost and the request repeated: answer again.
        #expect(pair.hear(request).effects(CYRINX_SESSION_EFFECT_TX_CONTROL).count == 1)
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
        #expect(sent.filter { $0 == 0x12 }.count == 3)
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue)
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT.rawValue)
        // Discovery resumes once the connection is over (the overdue beacon goes in the failing step).
        #expect(sent.last == 0x11)
    }
}

/// C3-18: commands, invalid transitions, the stop and failure cascades, and
/// security on every path that adopts a request.
@Suite struct CyrinxSessionConnectionRulesTests {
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

    @Test func activeCloseIsSentInTurnAndRemoteCloseEndsTheConnection() throws {
        let pair = try HandPair()
        pair.activeInitiator()
        let id = pair.connection.id
        let closing = pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = id }
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_CLOSING.rawValue)
        pair.note(closing)
        let close = pair.inFlight == nil ? sentControl(pair.fire()) : sentControl(closing)
        #expect(close == pair.turnOut(0, lease: 0, close: true))
        #expect(
            pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = id }.disposition
                == CYRINX_SESSION_DISPOSITION_JOINED.rawValue)
        #expect(pair.done().commitCount == 1)
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue)
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_LOCAL_CLOSE.rawValue)
        // The other side of the same exchange.
        let remote = try HandPair()
        remote.activeInitiator()
        remote.hear(remote.turnIn(0, lease: 0, close: true, tag: remote.tag &+ 1))
        #expect(remote.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue)
        remote.hear(remote.turnIn(0, lease: 0, close: true))
        #expect(remote.connection.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue)
        #expect(remote.connection.reason == CYRINX_SESSION_REASON_REMOTE_CLOSE.rawValue)
        // A terminal connection ignores everything after.
        remote.hear(
            makeAssociation(request: false, sender: remote.peerId, target: remote.local, tag: remote.tag))
        #expect(remote.connection.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue)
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

    /// Security review, 2026-12-01: every path that can adopt an association
    /// request (a new inbound connection, a repeated request, a responder
    /// following a newer attempt, the crossed-request answer, and a newer
    /// attempt superseding that answer) refuses a nonzero security field, and a
    /// peer advertising security, alike.
    @Test func noPathAdoptsARequestThatRequiresSecurity() throws {
        enum Path: CaseIterable { case inbound, repeated, newerAttempt, crossed, supersedingCrossed }
        for path in Path.allCases {
            for viaPeer in [false, true] {
                // The crossed case needs our wire id below the peer's.
                let pair = try HandPair(heard: !viaPeer, peerId: 0xFFFF_FFF0)
                if viaPeer {
                    // The peer advertises a mechanism in its beacon; requests carry none.
                    pair.hear(makeBeacon(sender: pair.peerId, nonce: 7, flags: 1 << 2))
                    if pair.inFlight != nil { pair.done() }
                }
                let me = pair.local
                let security: UInt8 = viaPeer ? 0 : 1
                func request(_ tag: UInt32, security: UInt8) -> [UInt8] {
                    makeAssociation(
                        request: true, sender: pair.peerId, target: me, tag: tag, security: security)
                }
                // Only a new inbound request can meet a peer advertising security: a
                // beacon change fails a live connection first, and CONNECT refuses it.
                if viaPeer && path != .inbound { continue }
                switch path {
                case .inbound:
                    pair.hear(request(0x10_0001, security: security))
                case .repeated, .newerAttempt:
                    pair.hear(request(0x10_0001, security: 0))
                    if pair.inFlight != nil { pair.done() }
                    #expect(pair.connection.role == CYRINX_SESSION_ROLE_RESPONDER)
                    pair.engine.now += 3000  // a newer attempt comes a retry later
                    pair.hear(request(path == .repeated ? 0x10_0001 : 0x10_0002, security: security))
                    #expect(pair.connection.id == (path == .repeated ? 1 : 2), "a newer attempt supersedes")
                case .crossed, .supersedingCrossed:
                    _ = pair.connect()
                    pair.done()
                    // Superseding: our request was answered crossed, then a newer attempt replaces it.
                    let superseding = path == .supersedingCrossed
                    pair.hear(request(0x10_0003, security: superseding ? 0 : security))
                    if superseding {
                        pair.done()  // our acceptance of the crossed request
                        pair.engine.now += 3000
                        pair.hear(request(0x10_0004, security: security))
                        #expect(pair.connection.id == 2 && pair.tag == 0x10_0004)
                    }
                }
                #expect(
                    pair.connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue, "\(path) \(viaPeer)")
                #expect(pair.connection.reason == CYRINX_SESSION_REASON_UNSUPPORTED_SECURITY.rawValue)
                let answered = pair.inFlight.map { effect in withUnsafeBytes(of: effect.control) { $0[0] } }
                #expect(answered != 0x13, "\(path) \(viaPeer): no acceptance sent")
            }
        }
    }
}
