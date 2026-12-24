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
        air.dropFrame = { sender, bytes, _ in sender == 0 && bytes.first == 0x12 }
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
            try #require(tick < asked + 310_000, "seed \(seed): the attempt never ended")
        }
        let reason = air.nodes[0].snapshot().connection.reason
        #expect(reason == CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT.rawValue, "seed \(seed)")
        return Attempt(asked: asked, ended: tick, air: air)
    }

    @Test("The attempt ends soon once another device is heard and the first stays silent")
    func yieldsToTheDeviceThatIsThere() throws {
        for seed in testSeeds(50) {
            let alone = try Self.attempt(seed: seed, targetStops: true, otherStarts: false)
            #expect(alone.ended - alone.asked > 90_000, "seed \(seed): nobody else to turn to")
            let ended = try Self.attempt(seed: seed, targetStops: true)
            #expect(ended.ended - ended.asked < 75_000, "seed \(seed): \(ended.ended - ended.asked)")
        }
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

    @Test("A request from the device being called counts as hearing it")
    func aRequestShowsThatTheDeviceIsThere() throws {
        for calledAlso in [true, false] {
            let pair = try HandPair(peerId: 1)  // our id is the larger: we never answer
            _ = pair.connect()
            var requests = 0
            while requests < 3 {
                if let effect = pair.inFlight {
                    requests += withUnsafeBytes(of: effect.control) { $0[0] } == 0x12 ? 1 : 0
                    pair.done(at: pair.engine.now + 3200)
                } else {
                    pair.engine.now = max(pair.engine.now, pair.engine.timerDeadline)
                    pair.fire()
                }
            }
            if calledAlso {
                pair.hear(makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: 0x690))
                while pair.inFlight == nil {
                    pair.engine.now = max(pair.engine.now, pair.engine.timerDeadline)
                    pair.fire()
                }
                pair.done(at: pair.engine.now + 3200)
            }
            pair.engine.now += 3_100  // the default establish_retry_ticks is 3,000
            pair.note(pair.engine.receive(makeBeacon(sender: 0x55, nonce: 1)))
            let state = pair.connection.state
            let expected =
                calledAlso ? CYRINX_SESSION_CONNECTION_ESTABLISHING : CYRINX_SESSION_CONNECTION_FAILED
            #expect(state == expected.rawValue, "called also: \(calledAlso)")
        }
    }
}
