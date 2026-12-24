import CCyrinx
import Testing

/// C3-18 (discovery part): beacons, peer observations and their expiry over a
/// seeded virtual air with loss, duplication, delay, corruption and
/// collisions. Simulation only: the air is a model, not a recording.
@Suite struct CyrinxSessionDiscoveryTests {
    private static let lossy = AirFaults(
        lossPerMille: 100, duplicatePerMille: 50, corruptPerMille: 50, maxDelay: 50)

    /// Ticks until two peers have found each other, or nil within `limit`.
    static func mutualDiscovery(seed: UInt64, limit: UInt64) throws -> UInt64? {
        let air = try VirtualAir(count: 2, seed: seed, faults: Self.lossy)
        air.start(0, at: 0)
        air.start(1, at: seed % 4 == 0 ? 0 : (seed &* 2_654_435_761) % 5000)
        var tick: UInt64 = 0
        while tick < limit {
            tick += 250
            air.run(until: tick)
            let ids = air.nodes.map { $0.snapshot().local_wire_id }
            if air.nodes[0].peers().map(\.wire_id) == [ids[1]]
                && air.nodes[1].peers().map(\.wire_id) == [ids[0]]
            {
                return tick
            }
        }
        return nil
    }

    @Test(.tags(.manySeeds)) func twoPeersFindEachOtherAcrossAThousandSeedsIncludingSimultaneousStarts()
        throws
    {
        var times: [UInt64] = []
        for seed in testSeeds(1000) {
            let when = try #require(try Self.mutualDiscovery(seed: seed, limit: 120_000), "seed \(seed)")
            times.append(when)
        }
        times.sort()
        // Measured with the defaults on 2026-12-01: median 14750, 90th
        // percentile 34750, slowest 93750 ticks. The bounds leave some margin.
        // The percentile bound was measured over 1000 seeds; a capped run checks the deadline only.
        #expect(times.count < 1000 || times[899] <= 40_000)
    }

    @Test(.tags(.manySeeds)) func fiveAdvertisersAllFindOneAnother() throws {
        for seed in testSeeds(100) {
            let air = try VirtualAir(count: 5, seed: seed, faults: Self.lossy)
            for node in 0..<5 { air.start(node, at: 0) }
            // Five beaconing nodes collide often, so an observation can expire
            // and return; what must hold is that every pair is seen.
            var seen = Array(repeating: Set<UInt32>(), count: 5)
            var done: UInt64 = 0
            for tick in stride(from: UInt64(250), through: 300_000, by: 250) where done == 0 {
                air.run(until: tick)
                for node in 0..<5 { seen[node].formUnion(air.nodes[node].peers().map(\.wire_id)) }
                if seen.allSatisfy({ $0.count == 4 }) { done = tick }
            }
            // Measured: median 95750, slowest 234250 ticks over these 100 seeds.
            #expect(done != 0, "seed \(seed): some pair unseen within 300000 ticks")
            let ids = air.nodes.map { $0.snapshot().local_wire_id }
            for node in 0..<5 {
                #expect(seen[node] == Set(ids).subtracting([ids[node]]), "seed \(seed), node \(node)")
            }
        }
    }

    @Test func corruptedFramesNeverCreateOrUpdateAPeer() throws {
        let faults = AirFaults(corruptPerMille: 1000)  // every delivered frame has one bit flipped
        let air = try VirtualAir(count: 2, seed: 7, faults: faults)
        let cursors = air.nodes.map { $0.subscribe().0.handle }
        air.start(0, at: 0)
        air.start(1, at: 0)
        var peerChanges = 0
        for tick in stride(from: UInt64(1000), through: 120_000, by: 1000) {
            air.run(until: tick)
            for (node, cursor) in zip(air.nodes, cursors) {
                while case (CYRINX_STATUS_OK, let commit?) = node.peek(cursor) {
                    peerChanges +=
                        commit.changes.filter {
                            $0.kind == CYRINX_SESSION_CHANGE_PEER_FOUND.rawValue
                                || $0.kind == CYRINX_SESSION_CHANGE_PEER_UPDATED.rawValue
                        }.count
                    node.acknowledge(cursor, epoch: commit.epoch, generation: commit.generation)
                }
            }
        }
        #expect(peerChanges == 0)
        #expect(
            air.nodes.allSatisfy { $0.snapshot().control_rejected > 5 }, "frames were delivered and refused")
    }

    @Test func aStoppedPeerExpiresAndStopEndsEveryObservation() throws {
        let air = try VirtualAir(count: 2, seed: 3, faults: AirFaults())
        air.start(0, at: 0)
        air.start(1, at: 0)
        air.run(until: 120_000)
        #expect(air.nodes[0].peers().count == 1 && air.nodes[1].peers().count == 1)
        air.schedule(at: 120_001, node: 1, event: .input(SessionEngine.emptyInput(CYRINX_SESSION_INPUT_STOP)))
        let cursor = air.nodes[0].subscribe().0.handle
        air.run(until: 120_001 + 45_000 + 13_000)
        #expect(air.nodes[0].peers().isEmpty)
        #expect(air.nodes[1].peers().isEmpty)
        var lost: [UInt32] = []
        while case (CYRINX_STATUS_OK, let commit?) = air.nodes[0].peek(cursor) {
            lost += commit.changes.filter { $0.kind == CYRINX_SESSION_CHANGE_PEER_LOST.rawValue }.map(
                \.reason)
            air.nodes[0].acknowledge(cursor, epoch: commit.epoch, generation: commit.generation)
        }
        #expect(lost == [CYRINX_SESSION_REASON_PEER_EXPIRED.rawValue])
    }

    @Test func aBeaconCutOffByStopIsNotHeard() throws {
        let air = try VirtualAir(count: 2, seed: 1, faults: AirFaults())
        air.start(0, at: 0)
        air.start(1, at: 0)
        var tick: UInt64 = 0
        while !air.frames.contains(where: { $0.sender == 1 && $0.end > tick }) && tick < 60_000 {
            tick += 1
            air.run(until: tick)
        }
        try #require(air.nodes[0].peers().isEmpty, "node 0 must not have heard node 1 yet")
        air.schedule(
            at: tick + 1, node: 1, event: .input(SessionEngine.emptyInput(CYRINX_SESSION_INPUT_STOP)))
        air.run(until: tick + 5000)
        #expect(air.nodes[0].peers().isEmpty)
        #expect(
            air.nodes[0].snapshot().stale_results == 0, "the virtual host replaced and disarmed its timers")
    }

    @Test func aFrameCutToNothingDoesNotCollide() {
        let heard = VirtualAir.Frame(sender: 0, start: 2243, end: 3373, bytes: [], listeners: [:])
        let cut = VirtualAir.Frame(sender: 1, start: 3192, end: 3192, cut: true, bytes: [], listeners: [:])
        #expect(!VirtualAir.overlap(heard, cut))
        #expect(
            VirtualAir.overlap(
                heard, VirtualAir.Frame(sender: 1, start: 3192, end: 3200, bytes: [], listeners: [:])))
    }

    @Test func aGivenSeedGivesByteIdenticalTraces() throws {
        func trace(_ seed: UInt64) throws -> [[UInt8]] {
            let air = try VirtualAir(count: 3, seed: seed, faults: Self.lossy)
            for node in 0..<3 { air.start(node, at: UInt64(node) * 700) }
            air.run(until: 30_000)
            return air.nodes.map(\.trace)
        }
        #expect(try trace(11) == trace(11))
        #expect(try trace(11) != trace(12))
    }
}

/// Start an engine and return its first beacon request, firing the timer if
/// the beacon was not due at once.
private func firstBeacon(_ engine: SessionEngine) -> cyrinx_session_effect_t? {
    let open = engine.step(CYRINX_SESSION_INPUT_START).effects[0]
    if let beacon = engine.complete(open).effects(CYRINX_SESSION_EFFECT_TX_CONTROL).first {
        return beacon
    }
    return engine.fireTimer().effects(CYRINX_SESSION_EFFECT_TX_CONTROL).first
}

/// C3-18 (discovery part): the beacon format and the receive rules, driven by
/// hand-built frames.
@Suite struct CyrinxSessionBeaconTests {
    private func runningEngine(service: UInt32 = 0) throws -> SessionEngine {
        let engine = try SessionEngine { $0.service_id = service }
        engine.startRunning()
        return engine
    }

    @Test func theBeaconMatchesItsDocumentedLayout() throws {
        let engine = try SessionEngine {
            $0.service_id = 0xBEEF
            $0.beacon_interval_ticks = 1
            $0.beacon_jitter_ticks = 250
        }
        let effect = try #require(firstBeacon(engine))
        #expect(effect.length == 16 && effect.control_class == CYRINX_CONTROL_CLASS_BEACON)
        let bytes = withUnsafeBytes(of: effect.control) { Array($0.prefix(16)) }
        let snapshot = engine.snapshot()
        let id = snapshot.local_wire_id
        let nonce = UInt16(snapshot.local_nonce)
        var expected: [UInt8] = [0x11, 0x11, 0xBE, 0xEF, UInt8(id >> 24), UInt8((id >> 16) & 0xFF)]
        expected += [UInt8((id >> 8) & 0xFF), UInt8(id & 0xFF), UInt8(nonce >> 8), UInt8(nonce & 0xFF)]
        #expect(Array(bytes.prefix(10)) == expected)
        #expect(
            bytes[12] == 0x03 && bytes[13] == 0, "accepting inbound (the default), knows nobody, no security")
        let crc = sessionCRC16(Array(bytes.prefix(14)))
        #expect(bytes[14] == UInt8(crc >> 8) && bytes[15] == UInt8(crc & 0xFF))
        // Not accepting inbound: the flag is clear (landing review of #166, round 6).
        let closed = try SessionEngine {
            $0.beacon_interval_ticks = 1
            $0.beacon_jitter_ticks = 250
            $0.association_flags = 0
        }
        let quiet = try #require(firstBeacon(closed))
        #expect(withUnsafeBytes(of: quiet.control) { $0[12] } == 0x02)
    }

    @Test func foundUpdatedEchoForeignServiceAndCorruptFrames() throws {
        let engine = try runningEngine(service: 7)
        let mine = engine.snapshot()
        #expect(engine.receive(makeBeacon(sender: 0x1234_5678, nonce: 9, service: 7)).applied)
        #expect(engine.receive(makeBeacon(sender: 0x1234_5678, nonce: 10, service: 7)).applied)
        #expect(engine.peers().count == 1 && engine.peers()[0].nonce == 10)
        #expect(engine.receive(makeBeacon(sender: 0x0BAD_0BAD, nonce: 1, service: 8)).commitCount == 0)
        let echo = makeBeacon(sender: mine.local_wire_id, nonce: UInt16(mine.local_nonce), service: 7)
        #expect(engine.receive(echo).commitCount == 0)
        var corrupt = makeBeacon(sender: 0x0102_0304, nonce: 1, service: 7)
        corrupt[5] ^= 0x10
        #expect(engine.receive(corrupt).commitCount == 0 && engine.snapshot().control_rejected == 1)
        #expect(engine.receive([]).commitCount == 0, "an empty frame only marks the channel busy")
        #expect(engine.peers().count == 1)
    }

    @Test func listenBeforeTalkDefersADueBeacon() throws {
        let engine = try SessionEngine {
            $0.beacon_interval_ticks = 1000
            $0.beacon_jitter_ticks = 250
            $0.lbt_guard_ticks = 300
        }
        let first = try #require(firstBeacon(engine))
        engine.now += 500
        engine.step(CYRINX_SESSION_INPUT_TX_DONE) {
            $0.epoch = first.epoch
            $0.token = first.token
        }
        let due = engine.timerDeadline
        engine.now = due - 100
        engine.receive(makeBeacon(sender: 0x55, nonce: 1))
        engine.now = due
        #expect(engine.fireTimer().effects(CYRINX_SESSION_EFFECT_TX_CONTROL).isEmpty)
        #expect(engine.timerDeadline >= due - 100 + 300)
    }

    @Test func txDoneForAnotherTokenOrEpochIsStale() throws {
        let engine = try SessionEngine {
            $0.beacon_interval_ticks = 1
            $0.beacon_jitter_ticks = 250
        }
        let beacon = try #require(firstBeacon(engine))
        let wrongEpoch = engine.step(CYRINX_SESSION_INPUT_TX_DONE) {
            $0.epoch = beacon.epoch + 1
            $0.token = beacon.token
        }
        #expect(wrongEpoch.stale)
        let done = engine.step(CYRINX_SESSION_INPUT_TX_DONE) {
            $0.epoch = beacon.epoch
            $0.token = beacon.token
        }
        #expect(!done.stale && done.commitCount == 0)
    }
}

/// The limits on what an unauthenticated sender can do to discovery
/// (docs/SESSION_ENGINE.md, "What an unauthenticated peer can still do").
@Suite struct CyrinxSessionDiscoveryAbuseTests {
    private func engine(_ configure: (inout cyrinx_session_config_t) -> Void = { _ in }) throws
        -> SessionEngine
    {
        let engine = try SessionEngine {
            $0.beacon_interval_ticks = 1000
            $0.beacon_jitter_ticks = 250
            $0.peer_expiry_ticks = 100_000
            configure(&$0)
        }
        engine.startRunning()
        return engine
    }

    @Test func aFloodOfInventedIdsIsAdmittedOnlyAtTheRateLimit() throws {
        let engine = try engine()
        for index in 0..<20 { engine.receive(makeBeacon(sender: 0x1000 + UInt32(index), nonce: 1)) }
        #expect(engine.peers().count == 4 && engine.snapshot().peers_ignored == 16)
        engine.now = 1000
        #expect(engine.receive(makeBeacon(sender: 0xFEED, nonce: 1)).applied, "a new window admits again")
    }

    @Test func aFullTableEvictsTheLongestSilentOnceHeardPeer() throws {
        let engine = try engine()
        let cursor = engine.subscribe().0.handle
        for index in 0..<4 { engine.receive(makeBeacon(sender: 0x100 + UInt32(index), nonce: 1)) }
        engine.now = 1000
        for index in 0..<4 { engine.receive(makeBeacon(sender: 0x200 + UInt32(index), nonce: 1)) }
        engine.receive(makeBeacon(sender: 0x100, nonce: 1))  // heard twice: not the first choice
        engine.now = 2000
        engine.receive(makeBeacon(sender: 0x300, nonce: 1))
        let ids = Set(engine.peers().map(\.wire_id))
        #expect(engine.peers().count == 8 && engine.snapshot().peers_evicted == 1)
        #expect(ids.contains(0x100) && !ids.contains(0x101) && ids.contains(0x300))
        var lost: [UInt32] = []
        while case (CYRINX_STATUS_OK, let commit?) = engine.peek(cursor) {
            lost += commit.changes.filter { $0.kind == CYRINX_SESSION_CHANGE_PEER_LOST.rawValue }.map(
                \.reason)
            engine.acknowledge(cursor, epoch: commit.epoch, generation: commit.generation)
        }
        #expect(lost == [CYRINX_SESSION_REASON_PEER_EVICTED.rawValue])
    }

    @Test func identityRenewalNeedsRepeatedReportsAndIsRateLimited() throws {
        let engine = try engine()
        let original = engine.snapshot()
        let clash = makeBeacon(
            sender: original.local_wire_id, nonce: UInt16(truncatingIfNeeded: original.local_nonce &+ 1))
        engine.receive(clash)
        #expect(
            engine.snapshot().local_wire_id == original.local_wire_id
                && engine.snapshot().identity_suppressed == 1)
        engine.now = 10
        #expect(engine.receive(clash).applied, "a second report within the window renews")
        let renewed = engine.snapshot()
        #expect(renewed.local_wire_id != original.local_wire_id)
        let newClash = makeBeacon(
            sender: renewed.local_wire_id, nonce: UInt16(truncatingIfNeeded: renewed.local_nonce &+ 1))
        engine.receive(newClash)
        engine.receive(newClash)
        #expect(engine.snapshot().local_wire_id == renewed.local_wire_id, "at most one renewal per interval")
        #expect(engine.snapshot().identity_suppressed == 3)
        let echo = makeBeacon(sender: original.local_wire_id, nonce: UInt16(original.local_nonce))
        #expect(engine.receive(echo).commitCount == 0 && engine.peers().isEmpty, "the old identity's echo")
    }

    @Test func onlyChangedObservationsAndRateLimitedLivenessAreCommitted() throws {
        let engine = try engine { $0.peer_expiry_ticks = 10_000 }
        let beacon = makeBeacon(sender: 0xABCD, nonce: 1)
        #expect(engine.receive(beacon).applied)
        #expect(engine.receive(beacon).commitCount == 0, "a duplicate is not a new observation")
        engine.now = 4999
        #expect(engine.receive(beacon).commitCount == 0, "liveness refreshed silently")
        engine.now = 5000
        let liveness = engine.receive(beacon)
        #expect(liveness.applied)
        let updated = try #require(engine.peers().first)
        #expect(updated.observed_at == 5000 && updated.observed_generation == liveness.firstGeneration)
        #expect(engine.receive(makeBeacon(sender: 0xABCD, nonce: 2)).applied, "a changed nonce is published")
    }

    @Test func foreignTrafficCannotDeferABeaconForever() throws {
        let engine = try engine { $0.lbt_guard_ticks = 300 }
        var sent = false
        for _ in 0..<40 where !sent {
            engine.now += 100
            // Not a beacon, but the channel was busy.
            var steps = [engine.receive([0x01, 0x02, 0x03], airtime: 0)]
            if engine.now >= engine.timerDeadline && engine.timerDeadline != 0 {
                steps.append(engine.fireTimer())
            }
            sent = steps.contains { !$0.effects(CYRINX_SESSION_EFFECT_TX_CONTROL).isEmpty }
        }
        #expect(sent, "after three deferrals the beacon goes anyway")
    }

    @Test func staleCallbacksAndOtherRunsCannotDriveDiscovery() throws {
        let engine = try engine()
        engine.now = engine.timerDeadline
        let stale = engine.step(CYRINX_SESSION_INPUT_TX_DONE) { $0.token = 9999 }
        #expect(stale.stale && stale.effects.isEmpty, "a stale callback starts no transmission")
        let otherRun = engine.receive(makeBeacon(sender: 0x77, nonce: 1), epoch: 99)
        #expect(otherRun.stale && engine.peers().isEmpty)
    }

    @Test func aRenewedIdentityStartsItsOwnCollisionWindow() throws {
        let engine = try engine { $0.peer_expiry_ticks = 45_000 }
        let first = engine.snapshot()
        let clash = makeBeacon(
            sender: first.local_wire_id, nonce: UInt16(truncatingIfNeeded: first.local_nonce &+ 1))
        engine.now = 100
        engine.receive(clash)
        engine.now = 8100
        engine.receive(clash)
        let second = engine.snapshot()
        let next = makeBeacon(
            sender: second.local_wire_id, nonce: UInt16(truncatingIfNeeded: second.local_nonce &+ 1))
        engine.now = 40_100
        engine.receive(next)
        engine.now = 49_100
        engine.receive(next)
        #expect(engine.snapshot().local_wire_id != second.local_wire_id)
    }

    @Test func collisionEvidenceSpansAFullTransmitCycle() throws {
        let engine = try engine { $0.peer_expiry_ticks = 20_000 }
        let mine = engine.snapshot()
        let clash = makeBeacon(
            sender: mine.local_wire_id, nonce: UInt16(truncatingIfNeeded: mine.local_nonce &+ 1))
        engine.receive(clash)
        engine.now = 6050  // a genuine twin's next beacon, one long cycle later
        engine.receive(clash)
        #expect(engine.snapshot().local_wire_id != mine.local_wire_id)
    }

    @Test func anOutstandingBeaconIsRecognizedAfterRenewals() throws {
        let engine = try SessionEngine {
            $0.beacon_interval_ticks = 1000
            $0.beacon_jitter_ticks = 250
            $0.peer_expiry_ticks = 100_000
        }
        let sent = try #require(firstBeacon(engine))
        let echo = withUnsafeBytes(of: sent.control) { Array($0.prefix(Int(sent.length))) }
        for step in 1...2 {
            let now = engine.snapshot()
            let clash = makeBeacon(
                sender: now.local_wire_id, nonce: UInt16(truncatingIfNeeded: now.local_nonce &+ 1))
            engine.now += 2000 * UInt64(step)
            engine.receive(clash)
            engine.receive(clash)
        }
        #expect(
            engine.receive(echo).commitCount == 0 && engine.peers().isEmpty,
            "our in-flight beacon, not a peer")
    }

    @Test func anEmptyFrameMarksTheChannelBusyAndCommitsCarryTheirTick() throws {
        let engine = try engine { $0.lbt_guard_ticks = 300 }
        let cursor = engine.subscribe().0.handle
        engine.now = 1234
        engine.receive(makeBeacon(sender: 0x99, nonce: 1))
        var ticks: [UInt64] = []
        while case (CYRINX_STATUS_OK, let commit?) = engine.peek(cursor) {
            ticks.append(commit.tick)
            engine.acknowledge(cursor, epoch: commit.epoch, generation: commit.generation)
        }
        #expect(ticks.last == 1234)
        let due = engine.timerDeadline
        engine.now = max(engine.now, due - 10)
        #expect(engine.receive([]).status == CYRINX_STATUS_OK)
        engine.now = due
        #expect(
            engine.fireTimer().effects(CYRINX_SESSION_EFFECT_TX_CONTROL).isEmpty,
            "deferred by the empty frame")
    }

    @Test func anOverduePeerIsLostBeforeItCanBeRefreshed() throws {
        let engine = try engine { $0.peer_expiry_ticks = 10 }
        engine.receive(makeBeacon(sender: 0x42, nonce: 1))
        let first = engine.peers()[0].handle
        engine.now = 11
        engine.receive(makeBeacon(sender: 0x42, nonce: 1))
        #expect(engine.peers().count == 1 && engine.peers()[0].handle != first)
    }
}
