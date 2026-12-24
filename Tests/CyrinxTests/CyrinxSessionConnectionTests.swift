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
    func done(at tick: UInt64? = nil, status: cyrinx_abi_status_t = CYRINX_STATUS_OK) -> SessionStep {
        if let tick { engine.now = tick }
        let effect = inFlight!
        inFlight = nil
        let step = engine.step(CYRINX_SESSION_INPUT_TX_DONE) {
            $0.epoch = effect.epoch
            $0.token = effect.token
            $0.status = status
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

    /// Hand the engine a reliable message for profile 14.
    @discardableResult
    func send(_ bytes: [UInt8]) -> SessionStep {
        let step = bytes.withUnsafeBufferPointer { data in
            engine.step(CYRINX_SESSION_INPUT_SEND) {
                $0.handle = connection.id
                $0.data = UnsafeRawPointer(data.baseAddress)
                $0.data_len = UInt64(data.count)
                $0.arg0 = 14
                $0.arg1 = UInt32(CYRINX_SESSION_SEND_RELIABLE)
                $0.value = 256 << 32 | 11
            }
        }
        note(step)
        return step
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
        // One request draws one acceptance, so nothing else is due: the first
        // grant waits only a moment (300 ticks), for the application to send.
        #expect(sentControl(accepted) == nil)
        #expect(pair.engine.timerDeadline == requestDone + 400 + 300)
        let grant = try #require(pair.fire().effects(CYRINX_SESSION_EFFECT_TX_CONTROL).first)
        let idleLease: UInt8 = 13  // 3200 / 256 + 1 units: room for a return only
        #expect(
            withUnsafeBytes(of: grant.control) { Array($0.prefix(16)) }
                == pair.turnOut(1, lease: idleLease))
        #expect(pair.connection.turn == CYRINX_SESSION_TURN_REMOTE)
        let grantDone = pair.engine.now + 890
        pair.done(at: grantDone)
        // The grant was lost: the turn comes back at lease + two latency bounds
        // (the grant's delivery, then the return's), after their last tick.
        #expect(pair.engine.timerDeadline == grantDone + 13 * 256 + 4001)
        pair.engine.now = grantDone + 13 * 256 + 4000  // a return may still arrive at this tick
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

    @Test("After a retry the initiator is silent until an acceptance of the last request would be over")
    func aRetriedRequestKeepsTheHoldOff() throws {
        let pair = try HandPair()
        _ = pair.connect()
        pair.done()
        #expect(sentControl(pair.fire())?.first == 0x22, "the retry")
        let requestDone = pair.engine.now + 1130
        pair.done(at: requestDone)
        pair.engine.now += 400
        // This answers the first request; one to the second may be on the air.
        // (A third was never sent: nothing can answer it.)
        pair.hear(
            makeAssociation(request: false, sender: pair.peerId, target: pair.local, tag: pair.tag, number: 3)
        )
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue)
        pair.hear(makeAssociation(request: false, sender: pair.peerId, target: pair.local, tag: pair.tag))
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue)
        let send = pair.send([1, 2, 3])
        #expect(send.status == CYRINX_STATUS_OK && sentControl(send) == nil)
        // Delivery of a duplicate, then an acceptance as long as the stated return time (13 units)
        // that started 512 ticks late.
        #expect(pair.engine.timerDeadline == requestDone + 2000 + 13 * 256 + 512)
        #expect(sentControl(pair.fire())?.first == 0x27, "then the message goes first")
    }

    @Test("A first message that no longer fits the link timeout once the hold-off ends waits for a turn")
    func theHoldOffCountsAgainstTheFirstTurn() throws {
        // A grant's answer needs 7,691 ticks and the message 5,630. The hold-off leaves too few of 15,400.
        let pair = try HandPair {
            $0.control_airtime_ticks = 1130
            $0.turn_lease_ticks = 2560
            $0.idle_poll_ticks = 4000
            $0.link_timeout_ticks = 15_400
        }
        _ = pair.connect()
        pair.done()
        pair.fire()
        pair.done(at: pair.engine.now + 1130)
        pair.engine.now += 400
        pair.hear(
            makeAssociation(request: false, sender: pair.peerId, target: pair.local, tag: pair.tag, timing: 5)
        )
        let send = pair.send([1, 2, 3])
        #expect(send.status == CYRINX_STATUS_OK && sentControl(send) == nil)
        #expect(sentControl(pair.fire())?.first == 0x24, "the peer is heard from first")
        pair.done(at: pair.engine.now + 1130)
        pair.hear(pair.turnIn(1, lease: 1).returned())
        #expect(pair.inFlight.map { $0.control.0 } == 0x27, "then the message has the whole timeout")
    }

    @Test("An acceptance that answers the last request is the last one: the initiator may speak at once")
    func anAnswerToTheLastRequestNeedsNoHoldOff() throws {
        let pair = try HandPair()
        _ = pair.connect()
        pair.done()
        pair.fire()
        pair.done()
        pair.hear(
            makeAssociation(request: false, sender: pair.peerId, target: pair.local, tag: pair.tag, number: 2)
        )
        #expect(sentControl(pair.send([1, 2, 3]))?.first == 0x27)
    }

    @Test("A repeated acceptance held up by a busy channel cannot start once the initiator may speak")
    func aRepeatedAcceptanceHasALatestStart() throws {
        let pair = try HandPair(heard: false)
        func request(_ number: UInt8) -> [UInt8] {
            makeAssociation(
                request: true, sender: pair.peerId, target: pair.local, tag: 0x5A_5A5A, number: number)
        }
        func acceptance(_ step: SessionStep) throws -> cyrinx_session_effect_t {
            let effect = try #require(step.effects(CYRINX_SESSION_EFFECT_TX_CONTROL).first)
            #expect(sentControl(step)?.first == 0x23)
            return effect
        }
        // The first may wait for as long as the channel is busy: nobody else may speak yet.
        #expect(try acceptance(pair.hear(request(1))).deadline == 0)
        pair.done()
        // The initiator is silent for 2000 + 3328 + 512 ticks after its request, which took up to 2000
        // to arrive; an acceptance takes up to 3200. So 640 ticks are left to start in.
        #expect(try acceptance(pair.hear(request(2))).deadline == pair.engine.now + 640)
        // Dropped for lack of room, it is not tried again: a later request is answered.
        let dropped = pair.done(status: CYRINX_STATUS_ERR_STATE)
        #expect(sentControl(dropped) == nil && sentControl(pair.hear(request(2))) == nil)
        #expect(try acceptance(pair.hear(request(3))).deadline == pair.engine.now + 640)
        // One heard while that waits is still answered, from its own time, if that is dropped.
        pair.engine.now += 600
        #expect(sentControl(pair.hear(request(4))) == nil)
        let heard = pair.engine.now
        pair.engine.now += 100
        #expect(try acceptance(pair.done(status: CYRINX_STATUS_ERR_STATE)).deadline == heard + 640)
    }

    @Test("A message waiting through the hold-off goes as it ends, even if the first grant is due later")
    func aWaitingMessageWakesTheEngineWhenTheHoldOffEnds() throws {
        let pair = try HandPair { $0.lbt_guard_ticks = 7000 }
        _ = pair.connect()
        pair.done()
        while sentControl(pair.fire())?.first != 0x22 {}
        let requestDone = pair.engine.now + 1130
        pair.done(at: requestDone)
        pair.engine.now += 400
        pair.hear(makeAssociation(request: false, sender: pair.peerId, target: pair.local, tag: pair.tag))
        #expect(pair.engine.timerDeadline == requestDone + 400 + 7000, "nothing to send: the first grant")
        pair.send([1, 2, 3])
        #expect(pair.engine.timerDeadline == requestDone + 5840)
        #expect(sentControl(pair.fire())?.first == 0x27)
    }

    @Test("A request heard while an acceptance waits is answered even if that one is never played")
    func aFailedAcceptanceStillAnswersTheNewerRequest() throws {
        let pair = try HandPair(heard: false)
        func request(_ number: UInt8) -> [UInt8] {
            makeAssociation(
                request: true, sender: pair.peerId, target: pair.local, tag: 0x5A_5A5A, number: number)
        }
        #expect(sentControl(pair.hear(request(1))) != nil)
        #expect(sentControl(pair.hear(request(2))) == nil, "one is on its way")
        let again = pair.done(status: CYRINX_STATUS_ERR_STATE)
        let answer = makeAssociation(
            request: false, sender: pair.local, target: pair.peerId, tag: 0x5A_5A5A, number: 2)
        #expect(sentControl(again) == answer)
        #expect(sentControl(pair.done(status: CYRINX_STATUS_ERR_STATE)) == nil, "each is answered once")
    }

    /// Ticks from CONNECT, right after a 5,000-tick frame, to the first request.
    private func requestDelay(afterHearing frames: [[UInt8]], greetingAgo: UInt64? = nil) throws -> UInt64 {
        let engine = try SessionEngine {
            $0.beacon_interval_ticks = 60_000
            $0.beacon_jitter_ticks = 60_000
        }
        let open = engine.step(CYRINX_SESSION_INPUT_START).effects(CYRINX_SESSION_EFFECT_OPEN_BEARER)
        engine.complete(try #require(open.first))
        if let greetingAgo {
            let own = try #require(engine.fireTimer().effects(CYRINX_SESSION_EFFECT_TX_CONTROL).first)
            engine.step(CYRINX_SESSION_INPUT_TX_DONE) {
                $0.epoch = own.epoch
                $0.token = own.token
            }
            engine.now += greetingAgo
        }
        for frame in frames { engine.receive(frame, airtime: 5000) }
        let peer = try #require(engine.peers().last)
        let heard = engine.now
        var step = engine.step(CYRINX_SESSION_INPUT_CONNECT) { $0.handle = peer.handle }
        while sentControl(step)?.first != 0x22 { step = engine.fireTimer() }
        return engine.now - heard
    }

    @Test("A lone peer's greeting is answered at once; with anyone else about, the request waits its turn")
    func aGreetingIsAnsweredAtOnce() throws {
        let greeting = makeBeacon(sender: 0x55, nonce: 1, flags: 2)
        #expect(try requestDelay(afterHearing: [greeting]) <= 300)
        #expect(try requestDelay(afterHearing: [greeting, []]) >= 5000, "something was heard since")
        let knowsSomeone = makeBeacon(sender: 0x55, nonce: 1)
        #expect(try requestDelay(afterHearing: [knowsSomeone]) >= 5000, "the peer may be asking us")
        #expect(try requestDelay(afterHearing: [makeBeacon(sender: 0x66, nonce: 2), greeting]) >= 5000)
    }

    @Test("Of two greetings that crossed, only the smaller wire id's sender answers at once")
    func crossedGreetingsAreNotBothAnsweredAtOnce() throws {
        // Two latency bounds and an airtime after our own ended, theirs can still have crossed it.
        let (low, high) = (
            makeBeacon(sender: 1, nonce: 1, flags: 2), makeBeacon(sender: .max, nonce: 1, flags: 2)
        )
        #expect(try requestDelay(afterHearing: [high], greetingAgo: 7000) <= 300)
        #expect(try requestDelay(afterHearing: [low], greetingAgo: 7000) >= 5000)
        #expect(try requestDelay(afterHearing: [low], greetingAgo: 7200) <= 300)
    }

    @Test("A message sent as the acceptance arrives goes at once, before any grant")
    func theFirstMessageNeedsNoGrant() throws {
        let pair = try HandPair()
        pair.activeInitiator()
        #expect(sentControl(pair.send([1, 2, 3]))?.first == 0x27)
        #expect(pair.connection.turn == CYRINX_SESSION_TURN_LOCAL)
    }

    @Test("An announcement under the accepted association makes the responder active; no other does")
    func anAnnouncementConfirmsTheAssociation() throws {
        let pair = try HandPair(heard: false)
        let tag: UInt32 = 0x5A_5A5A
        pair.hear(makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: tag))
        pair.done()
        let digest: [UInt8] = [1, 2, 3, 4]
        // Another association, and a message id only a responder uses.
        pair.hear(makeAnnounce(tag: tag + 1, id: 0x8001, length: 3, digest: digest))
        pair.hear(makeAnnounce(tag: tag, id: 0x0001, length: 3, digest: digest))
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue)
        #expect(pair.engine.snapshot().messages_rejected == 2)
        // Nor does one that is refused: longer than any message we take, or numbered zero.
        pair.hear(makeAnnounce(tag: tag, id: 0x8001, length: 70_000, digest: digest))
        pair.hear(makeAnnounce(tag: tag, id: 0x8000, length: 3, digest: digest))
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue)
        #expect(pair.engine.snapshot().messages_rejected == 3 && pair.engine.snapshot().control_rejected == 1)
        pair.hear(makeAnnounce(tag: tag, id: 0x8001, length: 3, digest: digest))
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue)
        #expect(pair.engine.snapshot().messages_rejected == 3)
        // It confirms; it hands nothing over: the responder stays silent until a grant.
        #expect(pair.inFlight == nil && pair.connection.turn != CYRINX_SESSION_TURN_LOCAL)
        pair.engine.now += 10_000
        #expect(sentControl(pair.fire()) == nil)
    }
}

/// C3-18: commands, invalid transitions, the stop and failure cascades, and
/// security on every path that adopts a request.
@Suite struct CyrinxSessionConnectionRulesTests {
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
                    // A secure request from the live peer fails it in place (checked before any
                    // supersession or peer admission).
                    #expect(pair.connection.id == 1)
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
                        #expect(pair.connection.id == 1 && pair.tag == 0x10_0003)
                    }
                }
                #expect(
                    pair.connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue, "\(path) \(viaPeer)")
                #expect(pair.connection.reason == CYRINX_SESSION_REASON_UNSUPPORTED_SECURITY.rawValue)
                let answered = pair.inFlight.map { effect in withUnsafeBytes(of: effect.control) { $0[0] } }
                #expect(answered != 0x23, "\(path) \(viaPeer): no acceptance sent")
            }
        }
    }
}
