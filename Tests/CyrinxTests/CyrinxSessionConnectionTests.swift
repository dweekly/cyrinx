import CCyrinx
import Foundation
import Testing

/// C3-18 (election, association and turns) over the seeded virtual air.
/// Simulation only: the air is a model, not a recording.
@Suite struct CyrinxSessionElectionTests {
    struct Summary {
        let median: UInt64
        let p90: UInt64
        let max: UInt64
    }

    private static func summarize(_ times: [UInt64]) -> Summary {
        let sorted = times.sorted()
        return Summary(
            median: sorted[sorted.count / 2], p90: sorted[sorted.count * 9 / 10], max: sorted.last!)
    }

    @Test(.tags(.manySeeds)) func symmetricPeersConvergeOnComplementaryRolesAndNeverOverlap() throws {
        var times: [UInt64] = []
        for seed in testSeeds(1000) {
            let outcome = try Election.run(seed: seed)
            let time = try #require(
                outcome.convergedAfter, "seed \(seed): \(outcome.states) \(outcome.reasons)")
            #expect(
                Set(outcome.roles) == [CYRINX_SESSION_ROLE_INITIATOR, CYRINX_SESSION_ROLE_RESPONDER],
                "seed \(seed)")
            #expect(outcome.overlaps == 0, "seed \(seed): both transmitted at once after the election")
            times.append(time)
        }
        // Measured on 2026-12-01 over 1000 seeds (10% loss, 5% duplication,
        // 5% corruption, a quarter started together, the rest up to 5000
        // ticks apart): median 9000, 90th percentile 20500, slowest 44250
        // ticks from both asking to both active.
        let summary = Self.summarize(times)
        // The percentile was measured over 1000 seeds; a capped run checks the slowest only.
        #expect((times.count < 1000 || summary.p90 <= 30_000) && summary.max <= 70_000, "\(summary)")
    }

    @Test(.tags(.manySeeds)) func oneSidedRequestsAndHeavyLossConvergeOrFailWithAReason() throws {
        var oneSided: [UInt64] = []
        var heavy: [UInt64] = []
        let harsh = AirFaults(lossPerMille: 300, duplicatePerMille: 100, corruptPerMille: 100, maxDelay: 50)
        for seed in testSeeds(300) {
            let single = try Election.run(seed: seed, symmetric: false)
            oneSided.append(try #require(single.convergedAfter, "seed \(seed)"))
            #expect(single.overlaps == 0 && Set(single.roles) == [1, 2], "seed \(seed)")
            let lossy = try Election.run(seed: seed, faults: harsh)
            #expect(lossy.overlaps == 0, "seed \(seed)")
            if let time = lossy.convergedAfter {
                heavy.append(time)
                #expect(Set(lossy.roles) == [1, 2], "seed \(seed)")
            } else {
                // A bounded failure must be terminal and say why.
                #expect(
                    lossy.states.allSatisfy { $0 == CYRINX_SESSION_CONNECTION_FAILED.rawValue },
                    "seed \(seed)")
                #expect(lossy.reasons.allSatisfy { $0 == CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT.rawValue })
            }
        }
        // Measured over 300 seeds: one-sided median 9000, slowest 40750; 30%
        // loss median 18500, 90th percentile 36250, slowest 62250, none failed.
        #expect(Self.summarize(oneSided).max <= 70_000)
        #expect(heavy.count >= testSeeds(300).count * 98 / 100 && Self.summarize(heavy).max <= 100_000)
    }

    @Test(.tags(.manySeeds)) func deliveryDelaysWithinTheLatencyBoundNeverOverlap() throws {
        let slow = AirFaults(lossPerMille: 100, duplicatePerMille: 50, corruptPerMille: 50, maxDelay: 1500)
        var failed = 0
        for seed in testSeeds(300) {
            let outcome = try Election.run(seed: seed, faults: slow)
            #expect(outcome.overlaps == 0, "seed \(seed)")
            if outcome.convergedAfter == nil {
                failed += 1
                #expect(
                    outcome.reasons.allSatisfy { $0 == CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT.rawValue })
            }
        }
        // Measured: 1 of 300 seeds ended in ASSOCIATION_TIMEOUT on both sides
        // (two crossed requesters kept colliding); the rest converged.
        #expect(failed <= 3)
    }

    /// Negative control: with a latency bound shorter than the air's delays,
    /// the initiator reclaims too early and the same check must see overlaps.
    @Test func aLatencyBoundShorterThanTheDelaysIsCaughtByTheSameCheck() throws {
        let slow = AirFaults(lossPerMille: 100, duplicatePerMille: 50, corruptPerMille: 50, maxDelay: 3000)
        var overlaps = 0
        for seed in UInt64(1)...30 {
            overlaps += try Election.run(seed: seed, faults: slow) { _, config in
                config.turn_latency_ticks = 1
            }.overlaps
        }
        #expect(overlaps > 0)
    }

    @Test func aGivenSeedGivesByteIdenticalTraces() throws {
        func traces(_ seed: UInt64) throws -> [[UInt8]] {
            try Election.run(seed: seed, settle: 30_000).air!.nodes.map(\.trace)
        }
        #expect(try traces(5) == traces(5))
        #expect(try traces(5) != traces(6))
    }

    @Test func aFacadeRebuiltFromCommitsMatchesTheConnectionSnapshot() throws {
        let air = try VirtualAir(count: 2, seed: 9, faults: Election.lossy)
        air.start(0, at: 0)
        air.start(1, at: 700)
        air.run(until: 1)
        let cursors = air.nodes.map { $0.subscribe().0.handle }
        var views = [[UInt64: (UInt32, UInt32, UInt32, UInt64)]](repeating: [:], count: 2)
        var asked = false
        for tick in stride(from: UInt64(250), through: 150_000, by: 250) {
            air.run(until: tick)
            if !asked, let peer = air.nodes[0].peers().first {
                asked = true
                air.command(0, CYRINX_SESSION_INPUT_CONNECT) { $0.handle = peer.handle }
            }
            for node in 0..<2 {
                while case (CYRINX_STATUS_OK, let commit?) = air.nodes[node].peek(cursors[node]) {
                    for change in commit.changes
                    where change.kind == CYRINX_SESSION_CHANGE_CONNECTION.rawValue {
                        views[node][change.handle] = (
                            change.state, change.reason, change.detail, change.value
                        )
                    }
                    air.nodes[node].acknowledge(
                        cursors[node], epoch: commit.epoch, generation: commit.generation)
                }
            }
        }
        for node in 0..<2 {
            let connection = air.nodes[node].snapshot().connection
            #expect(connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue)
            let rebuilt = try #require(views[node][connection.id])
            #expect(rebuilt.0 == connection.state && rebuilt.1 == connection.reason)
            #expect(rebuilt.2 == connection.role && rebuilt.3 == connection.peer_handle)
        }
    }
}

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
    var tag: UInt16 { UInt16(connection.tag) }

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
        #expect(pair.engine.timerDeadline == requestDone + 2000 + 3200)
        let grant = try #require(pair.fire().effects(CYRINX_SESSION_EFFECT_TX_CONTROL).first)
        let idleLease: UInt8 = 13  // 3200 / 256 + 1 units: room for a return only
        #expect(
            withUnsafeBytes(of: grant.control) { Array($0.prefix(8)) }
                == makeTurn(tag: pair.tag, sequence: 1, lease: idleLease))
        #expect(pair.connection.turn == CYRINX_SESSION_TURN_REMOTE)
        let grantDone = pair.engine.now + 890
        pair.done(at: grantDone)
        // The grant was lost: the turn comes back at lease + latency, not before.
        #expect(pair.engine.timerDeadline == grantDone + 13 * 256 + 2000)
        pair.engine.now = grantDone + 13 * 256 + 1999
        #expect(
            sentControl(
                pair.engine.step(CYRINX_SESSION_INPUT_TIMER_FIRED) { $0.token = pair.engine.timerToken })
                == nil)
        let reclaimed = pair.fire()
        #expect(pair.engine.snapshot().turns_reclaimed == 1)
        #expect(sentControl(reclaimed) == makeTurn(tag: pair.tag, sequence: 2, lease: idleLease))
        // A late return of grant 1 is stale; the return of grant 2 is taken.
        pair.done()
        pair.hear(makeTurn(tag: pair.tag, sequence: 1, lease: 0, close: false).returned())
        #expect(
            pair.connection.turn == CYRINX_SESSION_TURN_REMOTE && pair.engine.snapshot().turn_rejected == 1)
        pair.hear(makeTurn(tag: pair.tag, sequence: 2, lease: 0).returned())
        #expect(pair.connection.turn == CYRINX_SESSION_TURN_LOCAL)
    }

    @Test func theResponderAnswersTransmitsOnlyInsideItsLeaseAndNeverReclaims() throws {
        // Nothing heard first: the request itself is observed as the peer.
        let pair = try HandPair(heard: false)
        let tag: UInt16 = 0x5A5A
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
        let returned = pair.hear(makeTurn(tag: tag, sequence: 1, lease: 13))
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue)
        #expect(sentControl(returned) == makeTurn(tag: tag, sequence: 1, lease: 0).returned())
        pair.done()
        // A duplicate or older grant is not a new lease; a grant too short for a return is let lapse.
        pair.hear(makeTurn(tag: tag, sequence: 1, lease: 13))
        #expect(pair.engine.snapshot().turn_rejected == 1 && pair.inFlight == nil)
        pair.hear(makeTurn(tag: tag, sequence: 2, lease: 1))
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

extension Array where Element == UInt8 {
    /// A hand-built grant turned into the return of the same grant (type 6, flags 0).
    func returned() -> [UInt8] {
        var bytes = Array(prefix(6))
        bytes[0] = 0x16
        bytes[1] = 0
        let crc = sessionCRC16(bytes)
        return bytes + [UInt8(crc >> 8), UInt8(crc & 0xFF)]
    }
}

/// C3-18: commands, invalid transitions, the stop and failure cascades, and
/// what a hostile sender can do with each new message type.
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
        #expect(close == makeTurn(tag: pair.tag, sequence: 0, lease: 0, close: true))
        #expect(
            pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = id }.disposition
                == CYRINX_SESSION_DISPOSITION_JOINED.rawValue)
        #expect(pair.done().commitCount == 1)
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue)
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_LOCAL_CLOSE.rawValue)
        // The other side of the same exchange.
        let remote = try HandPair()
        remote.activeInitiator()
        remote.hear(makeTurn(tag: remote.tag &+ 1, sequence: 0, lease: 0, close: true))
        #expect(remote.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue)
        remote.hear(makeTurn(tag: remote.tag, sequence: 0, lease: 0, close: true))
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
        pair.hear(makeTurn(tag: pair.tag, sequence: 1, lease: 13))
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
        initiator.hear(makeTurn(tag: initiator.tag, sequence: 5, lease: 94))
        #expect(initiator.engine.snapshot().turn_rejected == 1)
        // A malformed turn (zero lease grant, unknown return flag) is not a turn message.
        initiator.hear(makeTurn(tag: initiator.tag, sequence: 5, lease: 0))
        var flagged = makeTurn(tag: initiator.tag, sequence: 1, lease: 0).returned()
        flagged[1] = 0x80
        let crc = sessionCRC16(Array(flagged.prefix(6)))
        flagged[6] = UInt8(crc >> 8)
        flagged[7] = UInt8(crc & 0xFF)
        initiator.hear(flagged)
        #expect(initiator.engine.snapshot().control_rejected == 2)
    }
}
