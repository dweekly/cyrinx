import CCyrinx
import Testing

/// A device that restarts comes back under a new wire id. One that was just asking to connect to the old id
/// must turn to the new one, not go on asking for the whole association lifetime.
@Suite("Connecting to a peer that is gone")
struct CyrinxSessionGonePeerTests {
    private struct Attempt {
        var asked: UInt64
        var ended: UInt64
        var air: VirtualAir
    }

    /// Node 0 asks node 1 for a connection, but none of its requests arrives; node 2 starts then.
    private static func attempt(
        seed: UInt64, targetStops: Bool, otherStarts: Bool = true
    ) throws -> Attempt {
        let air = try VirtualAir(count: 3, seed: seed, faults: AirFaults())
        air.dropFrame = { sender, bytes, _ in sender == 0 && bytes[0] & 0x0F == 2 }  // requests
        air.start(0, at: 0)
        air.start(1, at: 0)
        var tick: UInt64 = 0
        while air.nodes[0].peers().isEmpty && tick < 120_000 {
            tick += 250
            air.run(until: tick)
        }
        let target = try #require(air.nodes[0].peers().first)
        let asked = tick
        air.command(0, CYRINX_SESSION_INPUT_CONNECT) { $0.handle = target.handle }
        if targetStops {
            let stop = SessionEngine.emptyInput(CYRINX_SESSION_INPUT_STOP)
            air.schedule(at: asked + 1, node: 1, event: .input(stop))
        }
        if otherStarts { air.start(2, at: asked + 1) }
        while air.nodes[0].snapshot().connection.state != CYRINX_SESSION_CONNECTION_FAILED.rawValue {
            tick += 250
            air.run(until: tick)
            try #require(tick < asked + 360_000, "seed \(seed): the attempt never ended")
        }
        let reason = air.nodes[0].snapshot().connection.reason
        #expect(reason == CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT.rawValue, "seed \(seed)")
        return Attempt(asked: asked, ended: tick, air: air)
    }

    @Test("The attempt ends soon once another device is heard and the first stays silent")
    func yieldsToTheDeviceThatIsThere() throws {
        var (toAnother, toNobody) = (UInt64(0), UInt64(0))
        for seed in testSeeds(50) {
            let alone = try Self.attempt(seed: seed, targetStops: true, otherStarts: false)
            #expect(alone.ended - alone.asked > 90_000, "seed \(seed): nobody else to turn to")
            let ended = try Self.attempt(seed: seed, targetStops: true)
            // Lost beacons can delay a single one; most end in half the time.
            #expect(ended.ended - ended.asked < alone.ended - alone.asked, "seed \(seed)")
            toAnother += ended.ended - ended.asked
            toNobody += alone.ended - alone.asked
        }
        #expect(toAnother * 2 < toNobody, "\(toAnother) of \(toNobody)")
    }

    @Test("It goes on while the first device is still heard")
    func keepsAskingADeviceThatIsStillHeard() throws {
        for seed in testSeeds(50) {
            let run = try Self.attempt(seed: seed, targetStops: false)
            let requests = run.air.frames.filter { $0.sender == 0 && $0.start > run.asked }.count
            guard requests < 8 else { continue }  // every request was made
            // Ended early: then node 0 had not heard node 1 for two of the longest beacon intervals.
            let heard = run.air.frames.enumerated().filter { index, frame in
                frame.sender == 1 && frame.end < run.ended
                    && !run.air.frames.enumerated().contains {
                        $0.offset != index && VirtualAir.overlap($0.element, frame)
                    }
            }
            let last = heard.map(\.element.end).max() ?? 0
            #expect(run.ended >= last + 24_000, "seed \(seed): heard at \(last), ended at \(run.ended)")
        }
    }

    /// Fire timers until a request of ours goes out, and finish it.
    private static func request(_ pair: HandPair) {
        while pair.inFlight == nil {
            pair.engine.now = max(pair.engine.now, pair.engine.timerDeadline)
            pair.fire()
        }
        pair.done(at: pair.engine.now + 3200)
    }

    /// Calling a peer whose request is never answered (our id is the larger). Two requests have gone out,
    /// the last just now.
    private static func calling(
        silentFor silence: UInt64 = 0, configure: @escaping (inout cyrinx_session_config_t) -> Void = { _ in }
    ) throws -> HandPair {
        let pair = try HandPair(peerId: 1, configure: configure)
        pair.engine.now += silence
        _ = pair.connect()
        for _ in 0..<2 { request(pair) }
        return pair
    }

    /// The connection's state once another device's beacon has been heard, `ticks` from now.
    private static func other(_ pair: HandPair, after ticks: UInt64) -> UInt32 {
        pair.engine.now += ticks
        pair.note(pair.engine.receive(makeBeacon(sender: 0x55, nonce: 1, flags: 1)))
        return pair.connection.state
    }

    private static let waiting = CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue
    private static let failed = CYRINX_SESSION_CONNECTION_FAILED.rawValue

    @Test("A beacon or a request from the device being called counts as hearing it")
    func aRequestShowsThatTheDeviceIsThere() throws {
        // Silent for two of the longest beacon intervals (24,000 ticks), it is given up ...
        #expect(Self.other(try Self.calling(), after: 24_000) == Self.failed)
        // ... unless it was heard meanwhile, even if it is no longer in the peer table.
        for expiry in [UInt64(5000), 45_000] {
            for request in [false, true] {
                let pair = try Self.calling { $0.peer_expiry_ticks = expiry }
                pair.engine.now += 5000
                pair.hear(
                    request
                        ? makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: 0x690)
                        : makeBeacon(sender: pair.peerId, nonce: 7))
                if pair.inFlight != nil { pair.done(at: pair.engine.now + 3200) }
                Self.request(pair)
                #expect(Self.other(pair, after: 10_500) == Self.waiting, "expiry \(expiry), \(request)")
            }
        }
    }

    @Test("A call from another device is answered once the one being called has long been silent")
    func aCallFromAnotherDevice() throws {
        // Restarted under a new wire id and calling, a device sends no beacons.
        func call(_ pair: HandPair, after ticks: UInt64, target: UInt32? = nil, security: UInt8 = 0) {
            pair.engine.now += ticks
            pair.hear(
                makeAssociation(
                    request: true, sender: 0x55, target: target ?? pair.local, tag: 0x691, security: security)
            )
        }
        for seen in [false, true] {
            let pair = try Self.calling()
            if seen { pair.engine.receive(makeBeacon(sender: 0x55, nonce: 1, flags: 1)) }
            call(pair, after: 5000)  // its answer can still come
            #expect(pair.connection.state == Self.waiting && pair.connection.peer_wire_id == pair.peerId)
            call(pair, after: 19_000)
            #expect(pair.connection.state == Self.waiting && pair.connection.peer_wire_id == 0x55)
            #expect(pair.connection.role == CYRINX_SESSION_ROLE_RESPONDER)
            #expect(pair.inFlight != nil, "its acceptance goes out")
        }
        // Not for a call to someone else, nor for one that could not lead to a connection.
        let pair = try Self.calling()
        call(pair, after: 24_000, target: 0x77)
        call(pair, after: 1, security: 1)
        #expect(pair.connection.state == Self.waiting && pair.connection.peer_wire_id == pair.peerId)
    }

    @Test("With a subscriber the end is reported first, and the call answered once that is acknowledged")
    func aCallAfterTheEndWasReported() throws {
        // Later than a latency bound (2,000 ticks) after the call, only its next repeat is answered.
        for (wait, answered) in [(UInt64(0), true), (2000, true), (2001, false)] {
            let pair = try Self.calling()
            let cursor = pair.engine.subscribe().0.handle
            let call = makeAssociation(request: true, sender: 0x55, target: pair.local, tag: 0x691)
            pair.engine.now += 24_000
            pair.hear(call)
            #expect(pair.connection.state == Self.failed)
            #expect(pair.connection.reason == CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT.rawValue)
            pair.engine.now += wait
            while case (CYRINX_STATUS_OK, let commit?) = pair.engine.peek(cursor) {
                pair.engine.acknowledge(cursor, epoch: commit.epoch, generation: commit.generation)
            }
            #expect(pair.connection.state == Self.failed, "an acknowledgement changes nothing by itself")
            pair.fire()
            #expect((pair.connection.state == Self.waiting) == answered, "after \(wait)")
            if !answered {
                pair.engine.now += 5000
                pair.hear(call)
            }
            #expect(pair.connection.state == Self.waiting && pair.connection.peer_wire_id == 0x55)
        }
    }

    @Test("A request counts as hearing the device even when the peer table admits nobody")
    func aRequestCountsWithoutAPeerEntry() throws {
        let pair = try Self.calling { $0.peer_expiry_ticks = 5000 }
        pair.engine.now += 5000
        for sender in UInt32(0x60)..<0x64 { pair.engine.receive(makeBeacon(sender: sender, nonce: 1)) }
        let request = makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: 0x690)
        pair.hear(request)
        #expect(!pair.engine.peers().contains { $0.wire_id == pair.peerId })
        Self.request(pair)
        #expect(Self.other(pair, after: 10_500) == Self.waiting)
    }

    @Test("A device that takes no connections does not end the attempt")
    func aDeviceThatDoesNotAcceptIsNoAlternative() throws {
        let pair = try Self.calling()
        pair.engine.now += 24_000
        pair.engine.receive(makeBeacon(sender: 0x66, nonce: 1))
        #expect(pair.connection.state == Self.waiting)
        #expect(Self.other(pair, after: 1) == Self.failed)
    }

    @Test("A refused connection is not followed by a report of the peer that refused")
    func aRefusalIsNotRetriedAtBeaconRate() throws {
        let pair = try HandPair(peerId: 1)
        _ = pair.connect()
        Self.request(pair)
        // Security 1 in the acceptance: unsupported.
        pair.hear(
            makeAssociation(
                request: false, sender: pair.peerId, target: pair.local, tag: pair.tag, security: 1))
        #expect(pair.connection.state == Self.failed)
        let generation = pair.engine.snapshot().generation
        pair.engine.now += 100
        pair.engine.receive(makeBeacon(sender: pair.peerId, nonce: 7))
        #expect(pair.engine.snapshot().generation == generation)
    }

    @Test("An acceptance sent at once is still taken, a later one is ignored")
    func theAnswerHasTimeToArrive() throws {
        // Latency 2,000 and airtime 3,200: a message the peer had on the air, then its acceptance.
        for (wait, taken) in [(UInt64(10_400), true), (10_401, false)] {
            let pair = try Self.calling(silentFor: 24_000) { $0.establish_attempts = 2 }
            let tag = pair.tag
            #expect(Self.other(pair, after: wait) == (taken ? Self.waiting : Self.failed))
            pair.hear(makeAssociation(request: false, sender: pair.peerId, target: pair.local, tag: tag))
            let state = pair.connection.state
            #expect(state == (taken ? CYRINX_SESSION_CONNECTION_ACTIVE.rawValue : Self.failed))
        }
    }

    @Test("The device that was heard is reported after the attempt's end, so the host can turn to it")
    func theOtherDeviceIsReportedLast() throws {
        let pair = try Self.calling()
        pair.engine.receive(makeBeacon(sender: 0x55, nonce: 1, flags: 1))
        pair.engine.now += 10_000
        pair.engine.receive(makeBeacon(sender: 0x77, nonce: 1, flags: 1))
        #expect(pair.connection.state == Self.waiting)
        let cursor = pair.engine.subscribe().0.handle
        func changes() -> [(kind: UInt32, wire: UInt64)] {
            var changes: [cyrinx_session_change_t] = []
            while case (CYRINX_STATUS_OK, let commit?) = pair.engine.peek(cursor) {
                changes += commit.changes
                pair.engine.acknowledge(cursor, epoch: commit.epoch, generation: commit.generation)
            }
            return changes.map { ($0.kind, $0.value & 0xFFFF_FFFF) }
        }
        #expect(Self.other(pair, after: 14_000) == Self.failed)
        let last = changes().suffix(2)
        let updated = CYRINX_SESSION_CHANGE_PEER_UPDATED.rawValue
        #expect(last.map(\.kind) == [CYRINX_SESSION_CHANGE_CONNECTION.rawValue, updated])
        #expect(last.last?.wire == 0x55)
        // The third is reported when next heard, once, though its last liveness report is recent.
        for expected in [1, 0] {
            pair.engine.now += 100
            pair.engine.receive(makeBeacon(sender: 0x77, nonce: 1, flags: 1))
            pair.engine.receive(makeBeacon(sender: 0x55, nonce: 1, flags: 1))
            let reports = changes().filter { $0.kind == updated }
            #expect(reports.map(\.wire) == [UInt64](repeating: 0x77, count: expected))
        }
    }
}
