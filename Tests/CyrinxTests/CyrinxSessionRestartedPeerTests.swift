import CCyrinx
import Testing

/// A connected device that dies without saying so comes back under a new wire id. The other one must stop
/// waiting for the old id well before the link timeout, and only then.
@Suite("A connected peer that restarts")
struct CyrinxSessionRestartedPeerTests {
    private static let active = CYRINX_SESSION_CONNECTION_ACTIVE.rawValue
    private static let failed = CYRINX_SESSION_CONNECTION_FAILED.rawValue
    /// The shortest silence with the default configuration: a full turn (24,576 ticks), two latency bounds
    /// (2,000), a control message (3,200) and an idle poll: ours (8,000) for an initiator, the longest allowed
    /// (30,000) for a responder, which is not told. The link timeout is 90,000.
    private static let initiatorSilence: UInt64 = 39_776
    private static let responderSilence: UInt64 = 61_776

    /// An active connection, and the tick its peer was last heard.
    private static func connected(initiator: Bool, knownBefore: Bool = false) throws -> (HandPair, UInt64) {
        let pair = try HandPair()
        if knownBefore { beacon(pair) }
        if initiator {
            pair.activeInitiator()
        } else {
            pair.hear(makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: 0x690))
            while pair.inFlight == nil { pair.fire() }
            pair.done(at: pair.engine.now + 3200)
            pair.engine.now += 1000
            pair.hear(pair.turnIn(1, lease: 13))
        }
        #expect(pair.connection.state == active)
        return (pair, pair.engine.now)
    }

    /// The third device's beacon.
    private static func beacon(_ pair: HandPair, accepting: Bool = true) {
        pair.note(pair.engine.receive(makeBeacon(sender: 0x55, nonce: 1, flags: accepting ? 1 : 0)))
    }

    /// Let time pass until `tick`; everything the engine sends goes unanswered.
    private static func pass(_ pair: HandPair, until tick: UInt64) {
        while true {
            if pair.inFlight != nil { pair.done(at: pair.engine.now + 3200) }
            guard pair.engine.timerDeadline > 0, pair.engine.timerDeadline <= tick else { break }
            pair.fire()
        }
        pair.engine.now = max(pair.engine.now, tick)
    }

    @Test("A new device heard after the silence began ends a responder's connection, not a tick early")
    func endsAfterTheSilence() throws {
        for (wait, ended) in [(Self.responderSilence - 1, false), (Self.responderSilence, true)] {
            let (pair, heard) = try Self.connected(initiator: false)
            Self.pass(pair, until: heard + 5000)
            Self.beacon(pair)
            Self.pass(pair, until: heard + wait)
            Self.beacon(pair)
            #expect(pair.connection.state == (ended ? Self.failed : Self.active), "after \(wait)")
            if ended { #expect(pair.connection.reason == CYRINX_SESSION_REASON_LINK_TIMEOUT.rawValue) }
        }
    }

    @Test("An initiator gives up only after two of its turns went unanswered")
    func anInitiatorCountsItsTurns() throws {
        let (pair, heard) = try Self.connected(initiator: true)
        Self.pass(pair, until: heard + 5000)
        while pair.connection.state == Self.active {
            Self.beacon(pair)
            Self.pass(pair, until: pair.engine.now + 1000)
        }
        #expect(pair.engine.snapshot().turns_reclaimed >= 2)
        #expect((heard + Self.initiatorSilence..<heard + 90_000).contains(pair.engine.now))
    }

    @Test("An initiator waits for the answer to its last grant before it gives up")
    func anAnswerUnderWayIsWaitedFor() throws {
        for answered in [false, true] {
            let (pair, heard) = try Self.connected(initiator: true)
            while pair.engine.snapshot().turns_reclaimed < 2 || pair.inFlight != nil {
                Self.pass(pair, until: pair.engine.now + 500)
            }
            #expect(pair.engine.now > heard + Self.initiatorSilence)
            Self.beacon(pair)  // the peer may hold the turn it was just given
            #expect(pair.connection.state == Self.active)
            if answered {
                pair.hear(pair.turnIn(UInt8(pair.connection.turn_sequence), lease: 0).returned())
                Self.pass(pair, until: pair.engine.now + 30_000)
                #expect(pair.connection.state == Self.active)
                continue
            }
            while pair.engine.snapshot().turns_reclaimed < 3 {
                try #require(pair.connection.state == Self.active)
                Self.pass(pair, until: pair.engine.now + 500)
            }
            #expect(pair.connection.state == Self.failed)
            #expect(pair.engine.now < heard + 90_000)
        }
    }

    @Test("A device that left the table and came back is not taken for a restarted one")
    func aReturningDeviceIsNotNew() throws {
        let pair = try HandPair { $0.peer_expiry_ticks = 40_000 }
        Self.beacon(pair)
        Self.pass(pair, until: pair.engine.now + 20_000)
        pair.hear(makeBeacon(sender: pair.peerId, nonce: 7))
        pair.hear(makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: 0x690))
        while pair.inFlight == nil { pair.fire() }
        pair.done(at: pair.engine.now + 3200)
        pair.engine.now += 1000
        pair.hear(pair.turnIn(1, lease: 13))
        let heard = pair.engine.now
        for tick in stride(from: UInt64(5000), to: 90_000, by: 5000) {
            Self.pass(pair, until: heard + tick)
            if tick >= 30_000 { Self.beacon(pair) }  // forgotten by now
            #expect(pair.connection.state == Self.active, "\(tick)")
        }
    }

    @Test("Without a new device, or with one that takes no connections, the link timeout still decides")
    func otherwiseTheLinkTimeoutDecides() throws {
        for (known, accepting) in [(true, true), (false, false)] {
            let (pair, heard) = try Self.connected(initiator: false, knownBefore: known)
            for tick in stride(from: UInt64(5000), to: 90_000, by: 5000) {
                Self.pass(pair, until: heard + tick)
                Self.beacon(pair, accepting: accepting)
                #expect(pair.connection.state == Self.active, "\(tick) known \(known)")
            }
            Self.pass(pair, until: heard + 90_000)
            #expect(pair.connection.state == Self.failed)
        }
    }

    @Test("A new device does not end a connection whose peer still talks")
    func aPeerThatTalksIsKept() throws {
        let (pair, _) = try Self.connected(initiator: false)
        for turn in UInt8(2)...12 {
            Self.pass(pair, until: pair.engine.now + 10_000)
            Self.beacon(pair)
            pair.hear(pair.turnIn(turn, lease: 13))
            #expect(pair.connection.state == Self.active, "turn \(turn)")
        }
    }
}
