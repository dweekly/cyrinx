import CCyrinx
import Testing

/// C3-18 (discovery part): beacons, peer observations and their expiry over a
/// seeded virtual air with loss, duplication, delay, corruption and
/// collisions. Simulation only: the air is a model, not a recording.
@Suite struct CyrinxSessionDiscoveryTests {
    private static let lossy = AirFaults(
        lossPerMille: 100, duplicatePerMille: 50, corruptPerMille: 50, maxDelay: 50, airtime: 400)

    @Test func twoPeersFindEachOtherAcrossAThousandSeedsIncludingSimultaneousStarts() throws {
        var slowest: UInt64 = 0
        for seed in UInt64(1)...1000 {
            let air = try VirtualAir(count: 2, seed: seed, faults: Self.lossy)
            let offset = seed % 4 == 0 ? 0 : (seed &* 2_654_435_761) % 5000
            air.start(0, at: 0)
            air.start(1, at: offset)
            var found: UInt64?
            var tick: UInt64 = 0
            while found == nil && tick < 60_000 {
                tick += 250
                air.run(until: tick)
                let ids = air.nodes.map { $0.snapshot().local_wire_id }
                if air.nodes[0].peers().map(\.wire_id) == [ids[1]]
                    && air.nodes[1].peers().map(\.wire_id) == [ids[0]]
                {
                    found = tick
                }
            }
            let when = try #require(found, "seed \(seed): no mutual discovery within 60000 ticks")
            slowest = max(slowest, when)
        }
        #expect(slowest < 60_000)
    }

    @Test func fiveAdvertisersAllFindOneAnother() throws {
        for seed in UInt64(1)...100 {
            let air = try VirtualAir(count: 5, seed: seed, faults: Self.lossy)
            for node in 0..<5 { air.start(node, at: 0) }
            // Five beaconing nodes collide often, so an observation can expire
            // and return; what must hold is that every pair is seen. At 50% air
            // occupancy some pairs need over a minute, so the bound is 180000.
            var seen = Array(repeating: Set<UInt32>(), count: 5)
            for tick in stride(from: UInt64(250), through: 180_000, by: 250) {
                air.run(until: tick)
                for node in 0..<5 { seen[node].formUnion(air.nodes[node].peers().map(\.wire_id)) }
            }
            let ids = air.nodes.map { $0.snapshot().local_wire_id }
            for node in 0..<5 {
                #expect(seen[node] == Set(ids).subtracting([ids[node]]), "seed \(seed), node \(node)")
            }
        }
    }

    @Test func corruptedFramesNeverCreatePeers() throws {
        var faults = Self.lossy
        faults.corruptPerMille = 500
        let air = try VirtualAir(count: 2, seed: 7, faults: faults)
        air.start(0, at: 0)
        air.start(1, at: 0)
        air.run(until: 120_000)
        let ids = Set(air.nodes.map { $0.snapshot().local_wire_id })
        for node in air.nodes {
            #expect(Set(node.peers().map(\.wire_id)).isSubset(of: ids))
        }
        #expect(air.nodes.map { $0.snapshot().control_rejected }.reduce(0, +) > 0)
    }

    @Test func aStoppedPeerExpiresAndStopEndsEveryObservation() throws {
        let air = try VirtualAir(count: 2, seed: 3, faults: AirFaults())
        air.start(0, at: 0)
        air.start(1, at: 0)
        air.run(until: 20_000)
        #expect(air.nodes[0].peers().count == 1 && air.nodes[1].peers().count == 1)
        air.schedule(at: 20_001, node: 1, event: .input(SessionEngine.emptyInput(CYRINX_SESSION_INPUT_STOP)))
        let cursor = air.nodes[0].subscribe().0.handle
        air.run(until: 20_001 + 15_000 + 6_000)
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
            $0.beacon_jitter_ticks = 0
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
        #expect(bytes[12] == 0 && bytes[13] == 0, "not accepting, not seeking, no security")
        let crc = sessionCRC16(Array(bytes.prefix(14)))
        #expect(bytes[14] == UInt8(crc >> 8) && bytes[15] == UInt8(crc & 0xFF))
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
        #expect(engine.receive([]).status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(engine.peers().count == 1)
    }

    @Test func anIdentityCollisionDrawsANewIdentity() throws {
        let engine = try runningEngine()
        let before = engine.snapshot()
        let clash = makeBeacon(
            sender: before.local_wire_id, nonce: UInt16(truncatingIfNeeded: before.local_nonce &+ 1))
        let step = engine.receive(clash)
        let after = engine.snapshot()
        #expect(step.applied && after.identity_collisions == 1)
        #expect(after.local_wire_id != before.local_wire_id && engine.peers().isEmpty)
    }

    @Test func aFullPeerTableIgnoresNewcomers() throws {
        let engine = try runningEngine()
        for index in 0..<Int(CYRINX_SESSION_MAX_PEERS) + 1 {
            engine.receive(makeBeacon(sender: 0x1000 + UInt32(index), nonce: 1))
        }
        #expect(engine.peers().count == Int(CYRINX_SESSION_MAX_PEERS) && engine.snapshot().peers_ignored == 1)
    }

    @Test func listenBeforeTalkDefersADueBeacon() throws {
        let engine = try SessionEngine {
            $0.beacon_interval_ticks = 1000
            $0.beacon_jitter_ticks = 0
            $0.lbt_guard_ticks = 300
        }
        engine.startRunning()
        let due = engine.timerDeadline
        engine.now = due - 100
        engine.receive(makeBeacon(sender: 0x55, nonce: 1))
        engine.now = due
        let deferred = engine.fireTimer()
        #expect(deferred.effects(CYRINX_SESSION_EFFECT_TX_CONTROL).isEmpty)
        #expect(engine.timerDeadline >= due - 100 + 300)
    }

    @Test func txDoneForAnotherTokenOrEpochIsStale() throws {
        let engine = try SessionEngine {
            $0.beacon_interval_ticks = 1
            $0.beacon_jitter_ticks = 0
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
