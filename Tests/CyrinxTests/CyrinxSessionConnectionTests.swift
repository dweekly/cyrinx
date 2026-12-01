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

    /// Runs `seeds` elections; each either converges on complementary roles
    /// or ends with both connections failed for an allowed reason. Returns the
    /// convergence times and the number of bounded failures.
    private static func sweep(
        _ seeds: ClosedRange<UInt64>, symmetric: Bool = true, faults: AirFaults = Election.lossy,
        allowed: Set<UInt32> = [CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT.rawValue]
    ) throws -> (times: [UInt64], failed: Int) {
        var times: [UInt64] = []
        var failed = 0
        for seed in seeds {
            let outcome = try Election.run(seed: seed, faults: faults, symmetric: symmetric)
            #expect(outcome.overlaps == 0, "seed \(seed): both transmitted at once after the election")
            if let time = outcome.convergedAfter {
                times.append(time)
                #expect(Set(outcome.roles) == [CYRINX_SESSION_ROLE_INITIATOR, CYRINX_SESSION_ROLE_RESPONDER])
            } else {
                failed += 1
                #expect(
                    outcome.states.allSatisfy { $0 == CYRINX_SESSION_CONNECTION_FAILED.rawValue },
                    "seed \(seed)")
                #expect(
                    outcome.reasons.allSatisfy { allowed.contains($0) }, "seed \(seed): \(outcome.reasons)")
            }
        }
        return (times, failed)
    }

    @Test(.tags(.manySeeds)) func symmetricPeersConvergeOnComplementaryRolesAndNeverOverlap() throws {
        // Both endpoints send CONNECT in the same tick once each has heard
        // the other. Measured on 2026-12-01 over 1000 seeds (10% loss, 5%
        // duplication, 5% corruption, a quarter started together, the rest up
        // to 5000 ticks apart): 999 converged, median 13500, 90th percentile
        // 30250, slowest 94250 ticks from asking to both active; 1 ended in
        // ASSOCIATION_TIMEOUT on both sides.
        let (times, failed) = try Self.sweep(testSeeds(1000))
        let summary = Self.summarize(times)
        // The percentile was measured over 1000 seeds; a capped run checks the slowest only.
        #expect((times.count < 999 || summary.p90 <= 40_000) && summary.max <= 120_000, "\(summary)")
        #expect(failed <= 3)
    }

    @Test(.tags(.manySeeds)) func oneSidedRequestsAndHeavyLossConvergeOrFailWithAReason() throws {
        // Measured over 300 seeds: one side asking, all converged, median
        // 9250, slowest 89000; 30% loss, 10% duplication and corruption, 291
        // converged (median 23250, slowest 104250), 9 failed with association
        // or link timeouts.
        let (oneSided, oneFailed) = try Self.sweep(testSeeds(300), symmetric: false)
        #expect(oneFailed == 0 && Self.summarize(oneSided).max <= 120_000)
        let harsh = AirFaults(lossPerMille: 300, duplicatePerMille: 100, corruptPerMille: 100, maxDelay: 50)
        var timeouts: Set<UInt32> = [CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT.rawValue]
        timeouts.insert(CYRINX_SESSION_REASON_LINK_TIMEOUT.rawValue)
        let (heavy, heavyFailed) = try Self.sweep(testSeeds(300), faults: harsh, allowed: timeouts)
        #expect(heavyFailed <= testSeeds(300).count * 6 / 100 && Self.summarize(heavy).max <= 150_000)
    }

    @Test(.tags(.manySeeds)) func deliveryDelaysWithinTheLatencyBoundNeverOverlap() throws {
        // Measured: all 300 seeds converged with delays up to 1500 ticks.
        let slow = AirFaults(lossPerMille: 100, duplicatePerMille: 50, corruptPerMille: 50, maxDelay: 1500)
        #expect(try Self.sweep(testSeeds(300), faults: slow).failed <= 3)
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
        #expect(pair.engine.timerDeadline == requestDone + 2000 + 3200)
        let grant = try #require(pair.fire().effects(CYRINX_SESSION_EFFECT_TX_CONTROL).first)
        let idleLease: UInt8 = 13  // 3200 / 256 + 1 units: room for a return only
        #expect(
            withUnsafeBytes(of: grant.control) { Array($0.prefix(16)) }
                == pair.turnOut(1, lease: idleLease))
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

    /// Security review, 2026-12-01: every path that can adopt an association
    /// request (a new inbound connection, a repeated request, a responder
    /// following a newer attempt, and the crossed-request answer) refuses a
    /// nonzero security field, and a peer advertising security, alike.
    @Test func noPathAdoptsARequestThatRequiresSecurity() throws {
        enum Path: CaseIterable { case inbound, repeated, newerAttempt, crossed }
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
                switch path {
                case .inbound:
                    pair.hear(request(0x10_0001, security: security))
                case .repeated, .newerAttempt:
                    if viaPeer { continue }  // a beacon change fails a live connection before any request
                    pair.hear(request(0x10_0001, security: 0))
                    if pair.inFlight != nil { pair.done() }
                    #expect(pair.connection.role == CYRINX_SESSION_ROLE_RESPONDER)
                    pair.engine.now += 3000  // a newer attempt comes a retry later
                    pair.hear(request(path == .repeated ? 0x10_0001 : 0x10_0002, security: security))
                case .crossed:
                    if viaPeer { continue }  // CONNECT itself refuses a peer advertising security
                    _ = pair.connect()
                    pair.done()
                    pair.hear(request(0x10_0003, security: security))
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

/// C3-18 review, round 1 (2026-12-01): one regression test per finding.
@Suite struct CyrinxSessionAssociationReviewTests {
    private func request(_ pair: HandPair, _ tag: UInt32, security: UInt8 = 0, service: UInt16 = 0) -> [UInt8]
    {
        makeAssociation(
            request: true, sender: pair.peerId, target: pair.local, tag: tag, security: security,
            service: service)
    }

    private func firstByte(_ effect: cyrinx_session_effect_t?) -> UInt8? {
        effect.map { effect in withUnsafeBytes(of: effect.control) { $0[0] } }
    }

    @Test func aRepeatWhileTheAcceptanceIsOnTheAirIsNotAnsweredTwice() throws {
        let pair = try HandPair(heard: false)
        pair.hear(request(pair, 0x77))
        #expect(firstByte(pair.inFlight) == 0x13)
        pair.hear(request(pair, 0x77))
        #expect(sentControl(pair.done()) == nil, "coalesced")
        #expect(sentControl(pair.hear(request(pair, 0x77)))?.first == 0x13, "a later repeat is answered")
    }

    @Test func crossedRequestsWithEqualIdsStillElectOneResponder() throws {
        for peerId: UInt32 in [1, 0xFFFF_FFF0] {
            let pair = try HandPair(peerId: peerId)
            _ = pair.connect()
            pair.done()
            let step = pair.hear(request(pair, pair.tag))  // the peer drew the same id
            if pair.local < peerId {
                #expect(
                    sentControl(step)?.first == 0x13 && pair.connection.role == CYRINX_SESSION_ROLE_RESPONDER)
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
        pair.engine.now += 2500
        pair.hear(request(pair, 0x100))  // a retry later: a genuinely newer attempt
        #expect(pair.tag == 0x100)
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
        beacon[1] = 0x22  // versions 2 to 2 only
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

    @Test func aResponderWithALongerAirtimeBoundStillGetsALeaseItCanUse() throws {
        let outcome = try Election.run(seed: 1, faults: AirFaults(), symmetric: false) { node, config in
            if node == 1 { config.control_airtime_ticks = 3500 }
        }
        #expect(
            outcome.states.allSatisfy { $0 == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue },
            "\(outcome.reasons)")
        #expect(outcome.overlaps == 0)
    }
}
