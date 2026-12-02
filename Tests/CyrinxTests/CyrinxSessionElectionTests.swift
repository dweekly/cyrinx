import CCyrinx
import Foundation
import Testing

/// How one election run ended.
struct ElectionOutcome {
    /// Ticks from both endpoints having asked to connect (or the one asking)
    /// until both connections were active, or nil if they never were.
    var convergedAfter: UInt64?
    /// The tick the initiator's connection became active.
    var electedAt: UInt64?
    var roles: [UInt32] = []
    var states: [UInt32] = []
    var reasons: [UInt32] = []
    /// Frames from the two that overlapped after the election.
    var overlaps = 0
    var reclaimed: UInt64 = 0
    var air: VirtualAir?
}

enum Election {
    static let lossy = AirFaults(lossPerMille: 100, duplicatePerMille: 50, corruptPerMille: 50, maxDelay: 50)

    /// Two endpoints start `offset` ticks apart, discover each other and ask
    /// to connect (both, or only endpoint 0 with endpoint 1 accepting). The
    /// run continues `settle` ticks after both are active so the turn rule is
    /// exercised; every frame after the election is checked for overlap.
    static func run(
        seed: UInt64, faults: AirFaults = lossy, symmetric: Bool = true, offset: UInt64? = nil,
        limit: UInt64 = 400_000, settle: UInt64 = 120_000,
        configure: @escaping (Int, inout cyrinx_session_config_t) -> Void = { _, _ in }
    ) throws -> ElectionOutcome {
        let air = try VirtualAir(count: 2, seed: seed, faults: faults, configure: configure)
        air.start(0, at: 0)
        air.start(1, at: offset ?? (seed % 4 == 0 ? 0 : (seed &* 2_654_435_761) % 5000))
        var asked: [UInt64?] = [nil, nil]
        var outcome = ElectionOutcome()
        var tick: UInt64 = 0
        var settleUntil: UInt64?
        while tick < (settleUntil ?? limit) {
            tick += 250
            air.run(until: tick)
            // Symmetric: both ask in the same tick, once each has heard the
            // other. One-sided: endpoint 0 asks once it has heard endpoint 1.
            let heard = air.nodes.map { !$0.peers().isEmpty }
            if asked[0] == nil && (symmetric ? heard[0] && heard[1] : heard[0]) {
                for node in (symmetric ? [0, 1] : [0]) {
                    let peer = air.nodes[node].peers()[0]
                    asked[node] = tick
                    air.command(node, CYRINX_SESSION_INPUT_CONNECT) { $0.handle = peer.handle }
                }
            }
            let connections = air.nodes.map { $0.snapshot().connection }
            let active = connections.allSatisfy { $0.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue }
            if active && settleUntil == nil, let first = asked.compactMap({ $0 }).max() {
                outcome.convergedAfter = tick - min(first, tick)
                settleUntil = tick + settle
            }
            let terminal = connections.allSatisfy { $0.id != 0 && $0.state >= 6 }
            if terminal && settleUntil == nil && asked.allSatisfy({ $0 != nil || !symmetric }) { break }
        }
        let connections = air.nodes.map { $0.snapshot().connection }
        outcome.roles = connections.map(\.role)
        outcome.states = connections.map(\.state)
        outcome.reasons = connections.map(\.reason)
        outcome.reclaimed = air.nodes.map { $0.snapshot().turns_reclaimed }.reduce(0, +)
        outcome.electedAt =
            air.connectionLog.first {
                $0.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue
                    && $0.role == CYRINX_SESSION_ROLE_INITIATOR
            }?.tick
        if let elected = outcome.electedAt {
            // The rule holds while the connection lasts: up to the first tick
            // at which either side's connection ended.
            let ended = air.connectionLog.first { $0.tick >= elected && $0.state >= 6 }?.tick ?? .max
            outcome.overlaps = air.overlappingFrames(from: elected, until: ended).count
        }
        outcome.air = air
        return outcome
    }
}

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

    // Review regressions that run over the virtual air (round 1, then round 2).
    @Test func aResponderWithALongerAirtimeBoundStillGetsALeaseItCanUse() throws {
        let outcome = try Election.run(seed: 1, faults: AirFaults(), symmetric: false) { node, config in
            if node == 1 { config.control_airtime_ticks = 3500 }
        }
        #expect(
            outcome.states.allSatisfy { $0 == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue },
            "\(outcome.reasons)")
        #expect(outcome.overlaps == 0)
    }

    /// The reviewer's pairing: a 3,328-tick initiator lease, a 3,500-tick
    /// responder airtime. Both refuse with the same reason; neither is active.
    @Test func aLeaseTooShortForTheResponderToReturnIsRefusedOnBothSides() throws {
        let outcome = try Election.run(seed: 1, faults: AirFaults(), symmetric: false) { node, config in
            if node == 0 { config.turn_lease_ticks = 3328 } else { config.control_airtime_ticks = 3500 }
        }
        let refused = CYRINX_SESSION_REASON_TIMING_INCOMPATIBLE.rawValue
        #expect(outcome.states.allSatisfy { $0 == CYRINX_SESSION_CONNECTION_FAILED.rawValue })
        #expect(outcome.reasons == [refused, refused], "\(outcome.reasons)")
        let air = try #require(outcome.air)
        #expect(!air.connectionLog.contains { $0.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue })
        // Equal lease and return time is compatible.
        let fits = try Election.run(seed: 1, faults: AirFaults(), symmetric: false) { node, config in
            if node == 0 { config.turn_lease_ticks = 3584 } else { config.control_airtime_ticks = 3500 }
        }
        #expect(fits.states.allSatisfy { $0 == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue }, "\(fits.reasons)")
    }
}
