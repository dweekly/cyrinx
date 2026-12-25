import CCyrinx
import Testing

/// A connected device that dies without saying so comes back under a new wire id. The other one must stop
/// waiting for the old id well before the link timeout, and only then.
@Suite("A connected peer that restarts")
struct CyrinxSessionRestartedPeerTests {
    private static let active = CYRINX_SESSION_CONNECTION_ACTIVE.rawValue
    private static let failed = CYRINX_SESSION_CONNECTION_FAILED.rawValue
    /// The longest silence that is waited out with the default configuration: a full turn (24,576 ticks), two latency bounds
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

    @Test("So does the peer's own beacon: in a connection it would send none")
    func endsWhenThePeerBeaconsAgain() throws {
        for (wait, ended) in [(Self.responderSilence, false), (Self.responderSilence + 1, true)] {
            let (pair, heard) = try Self.connected(initiator: false)
            func beacon() {
                pair.note(pair.engine.receive(makeBeacon(sender: pair.peerId, nonce: 7, flags: 1)))
            }
            Self.pass(pair, until: heard + 5000)
            beacon()
            Self.pass(pair, until: heard + wait)
            beacon()
            #expect(pair.connection.state == (ended ? Self.failed : Self.active), "after \(wait)")
        }
        // An initiator goes by its unanswered turns too.
        let (pair, heard) = try Self.connected(initiator: true)
        Self.pass(pair, until: heard + 5000)
        pair.note(pair.engine.receive(makeBeacon(sender: pair.peerId, nonce: 7, flags: 1)))
        Self.pass(pair, until: heard + Self.initiatorSilence + 30_000)
        #expect(pair.connection.state == Self.failed)
    }

    @Test("So does one that was only answered: its caller may restart before the first turn")
    func endsAfterAnUnusedAnswer() throws {
        for (wait, ended) in [(Self.responderSilence, false), (Self.responderSilence + 1, true)] {
            let pair = try HandPair()
            pair.hear(makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: 0x690))
            let heard = pair.engine.now
            Self.pass(pair, until: heard + 5000)
            #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue)
            Self.beacon(pair)
            Self.pass(pair, until: heard + wait)
            Self.beacon(pair)
            #expect((pair.connection.state == Self.failed) == ended, "after \(wait)")
            if ended {
                #expect(pair.connection.reason == CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT.rawValue)
            }
        }
    }

    @Test("A new device heard after the silence began ends a responder's connection, not a tick early")
    func endsAfterTheSilence() throws {
        for (wait, ended) in [(Self.responderSilence, false), (Self.responderSilence + 1, true)] {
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

    @Test("After two restarts the host is told of the latest wire id, not of the first new one")
    func theLatestOfTwoRestartsIsReported() throws {
        let (pair, heard) = try Self.connected(initiator: true)
        Self.pass(pair, until: heard + 5000)
        Self.beacon(pair)  // 0x55
        Self.pass(pair, until: heard + 10_000)
        pair.note(pair.engine.receive(makeBeacon(sender: 0x56, nonce: 1, flags: 1)))
        let cursor = pair.engine.subscribe().0.handle
        Self.pass(pair, until: heard + 89_000)
        #expect(pair.connection.state == Self.failed)
        var reported: [UInt64] = []
        while case (CYRINX_STATUS_OK, let commit?) = pair.engine.peek(cursor) {
            reported += commit.changes.filter { $0.kind == CYRINX_SESSION_CHANGE_PEER_UPDATED.rawValue }
                .map { $0.value & 0xFFFF_FFFF }
            pair.engine.acknowledge(cursor, epoch: commit.epoch, generation: commit.generation)
        }
        #expect(reported == [0x56])
    }

    @Test("A disconnect under way ends as one, also when a new device was heard")
    func aDisconnectIsStillCarriedOut() throws {
        let (pair, _) = try Self.connected(initiator: true)
        while pair.engine.snapshot().turns_reclaimed < 2 || pair.inFlight != nil {
            Self.pass(pair, until: pair.engine.now + 500)
        }
        Self.beacon(pair)
        pair.note(pair.engine.step(CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = pair.connection.id })
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_CLOSING.rawValue)
        for _ in 0..<120 where pair.connection.state != CYRINX_SESSION_CONNECTION_CLOSED.rawValue {
            Self.pass(pair, until: pair.engine.now + 500)
            #expect(pair.connection.state != Self.failed)
        }
        #expect(pair.connection.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue)
    }

    @Test("A text that starts the peer's turn lengthens the wait")
    func aTextMayComeFirst() throws {
        let pair = try HandPair {
            $0.text_max_bytes = UInt32(CYRINX_SESSION_TEXT_MAX)
            $0.text_airtime_ticks = 3700  // 500 more than a control message
        }
        pair.hear(makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: 0x690))
        while pair.inFlight == nil { pair.fire() }
        pair.done(at: pair.engine.now + 3200)
        pair.engine.now += 1000
        pair.hear(pair.turnIn(1, lease: 13))
        let heard = pair.engine.now
        Self.pass(pair, until: heard + 5000)
        Self.beacon(pair)
        for (wait, ended) in [(Self.responderSilence + 500, false), (Self.responderSilence + 501, true)] {
            Self.pass(pair, until: heard + wait)
            Self.beacon(pair)
            #expect(pair.connection.state == (ended ? Self.failed : Self.active), "after \(wait)")
        }
    }

    @Test("The last eight devices to leave are the ones remembered")
    func theLatestToLeaveIsRemembered() throws {
        let pair = try HandPair { $0.peer_expiry_ticks = 20_000 }
        // 0x55 leaves first and again after seven others; then one more leaves.
        for sender in [0x55, 1, 2, 3, 4, 5, 6, 7, 0x55, 8] as [UInt32] {
            pair.note(pair.engine.receive(makeBeacon(sender: sender, nonce: 1)))
            Self.pass(pair, until: pair.engine.now + 21_000)
        }
        pair.hear(makeBeacon(sender: pair.peerId, nonce: 7))
        pair.hear(makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: 0x690))
        while pair.inFlight == nil { pair.fire() }
        pair.done(at: pair.engine.now + 3200)
        pair.engine.now += 1000
        pair.hear(pair.turnIn(1, lease: 13))
        let heard = pair.engine.now
        for tick in stride(from: UInt64(5000), to: 90_000, by: 5000) {
            Self.pass(pair, until: heard + tick)
            Self.beacon(pair)
            #expect(pair.connection.state == Self.active, "\(tick)")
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
