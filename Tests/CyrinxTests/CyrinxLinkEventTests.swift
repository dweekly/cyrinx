import CCyrinx
import Testing

/// What the live link reports about a transfer must be about that transfer: its connection, its
/// samples, its end. And a command or a frame that no longer applies must change nothing (#225).
@Suite("Live link: events name the right connection and samples")
struct CyrinxLinkEventTests {
    static let outbound = CYRINX_LINK_DIRECTION_OUTBOUND
    static let inbound = CYRINX_LINK_DIRECTION_INBOUND

    static func largePair(seed: UInt64) throws -> LinkVirtualChannel {
        try makeLinkPair(
            seed: seed, configureA: { $0.max_message_bytes = 32768 },
            configureB: { $0.max_message_bytes = 32768 })
    }

    static func connect(_ pair: LinkVirtualChannel) -> Bool {
        pair.a.start()
        pair.b.start()
        return pair.run(seconds: 160) { pair.a.isConnected && pair.b.isConnected }
    }

    /// Samples of one played bulk frame of profile 12, tail included, without its lead-in.
    static var frameAndTail: UInt64 {
        UInt64(linkProfileSizes(12).frameSamples) + UInt64(cyrinx_link_config_t.defaults.tail_samples)
    }

    static var leadIn: UInt64 { UInt64(cyrinx_link_config_t.defaults.lead_in_samples) }

    @Test("A disconnect refused before any connection leaves the link connecting as usual")
    func refusedDisconnectChangesNothing() throws {
        let pair = try makeLinkPair(seed: 11)
        pair.a.start()
        pair.b.start()
        let refused = [pair.a.disconnectCommand(), pair.b.disconnectCommand()]
        let connected = pair.run(seconds: 160) { pair.a.isConnected && pair.b.isConnected }
        for (end, command) in zip([pair.a, pair.b], refused) {
            #expect(
                end.events.contains {
                    $0.kind == CYRINX_LINK_EVENT_COMMAND_REJECTED && $0.command == command
                        && $0.reason == CYRINX_LINK_REASON_NOT_CONNECTED
                })
        }
        #expect(connected)
    }

    @Test("A new run's snapshot does not show the last run's connection")
    func restartClearsConnection() throws {
        let pair = try makeLinkPair(seed: 11)
        try #require(Self.connect(pair))
        let end = pair.a
        end.stop()
        try #require(
            pair.run(seconds: 10) { end.snapshot().lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue })
        end.start()
        try #require(
            pair.run(seconds: 1) { end.snapshot().lifecycle == CYRINX_SESSION_LIFECYCLE_RUNNING.rawValue })
        let snapshot = end.snapshot()
        #expect(snapshot.connection_state == 0)
        #expect(snapshot.role == CYRINX_LINK_ROLE_NONE && snapshot.peer_wire_id == 0)
    }

    @Test("A rendered message's sample range covers its frame and tail")
    func renderedRangeIncludesTail() throws {
        let pair = try makeLinkPair(seed: 11)
        try #require(Self.connect(pair))
        pair.a.send([1])
        #expect(pair.run(seconds: 100) { !pair.a.terminal(direction: Self.outbound).isEmpty })
        let states = pair.a.transfers(direction: Self.outbound)
        let scheduled = try #require(states.first { $0.state == CYRINX_LINK_TRANSFER_RENDERING })
        #expect(scheduled.sample_first == 0 && scheduled.sample_end == 0)
        let rendered = try #require(states.first { $0.state == CYRINX_LINK_TRANSFER_RENDERED })
        let length = rendered.sample_end - rendered.sample_first
        #expect(length == Self.frameAndTail || length == Self.frameAndTail + Self.leadIn)
    }

    private struct CancelledRun {
        let cancelled: cyrinx_link_event_t
        let small: cyrinx_link_event_t
        let position: Int
    }

    /// Send a three-frame message and a one-byte message from A, and cancel the first `offset`
    /// samples after its `frame`-th bulk frame was handed to the transmitter (0: in its lead-in).
    private func cancelLarge(
        frame: UInt64, offset: Int
    ) throws -> CancelledRun {
        let pair = try Self.largePair(seed: 11)
        try #require(Self.connect(pair))
        let large = pair.a.send(linkTestPayload(3 * linkFragmentCapacity(12), seed: 3))
        let small = pair.a.send([7])
        func planned() -> cyrinx_link_event_t? {
            pair.a.transfers(direction: Self.outbound).first {
                $0.command == large && $0.state == CYRINX_LINK_TRANSFER_RENDERING
            }
        }
        // The announcement goes first; it may still wait for the channel when the message is planned.
        var sent = pair.a.snapshot().transmissions
        try #require(
            pair.run(seconds: 100) {
                guard planned() == nil else { return true }
                sent = pair.a.snapshot().transmissions
                return false
            })
        try #require(
            pair.run(seconds: 100) { pair.a.snapshot().transmissions == sent + 1 + frame })
        pair.run(seconds: Double(offset) / 48000)
        pair.a.cancel(try #require(planned()).transfer)
        let cancelledAt = pair.position
        try #require(
            pair.run(seconds: 200) { pair.a.terminal(direction: Self.outbound).count == 2 })
        let ends = pair.a.terminal(direction: Self.outbound)
        return CancelledRun(
            cancelled: try #require(ends.first { $0.command == large }),
            small: try #require(ends.first { $0.command == small }), position: cancelledAt)
    }

    @Test("Cancelling a message does not hand its frame's samples to the next one")
    func cancelledFrameIsNotTheNextMessage() throws {
        let run = try cancelLarge(frame: 1, offset: 0)
        #expect(run.cancelled.outcome == CYRINX_LINK_OUTCOME_CANCELLED)
        #expect(run.small.outcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED)
        #expect(run.small.sample_first > UInt64(run.position) + Self.frameAndTail / 2)
        #expect(run.small.sample_end - run.small.sample_first <= Self.frameAndTail + Self.leadIn)
    }

    @Test("Cancelling during the second frame reports the samples played so far")
    func cancelCountsTheFrameOnTheAir() throws {
        let run = try cancelLarge(frame: 2, offset: 96_000)
        #expect(run.cancelled.outcome == CYRINX_LINK_OUTCOME_CANCELLED)
        #expect(run.cancelled.sample_end >= UInt64(run.position))
        #expect(run.cancelled.sample_end - run.cancelled.sample_first > Self.frameAndTail)
    }

    @Test("A message claimed after a reconnection is reported on the connection that carried it")
    func lateClaimNamesItsConnection() throws {
        let pair = try makeLinkPair(seed: 11, configureB: { $0.mailbox_capacity = 1 })
        try #require(Self.connect(pair))
        pair.a.send([1])
        pair.a.send([2])
        try #require(pair.run(seconds: 200) { pair.a.terminal(direction: Self.outbound).count == 2 })
        let first = try #require(pair.b.terminal(direction: Self.inbound).first)
        #expect(pair.b.terminal(direction: Self.inbound).count == 1, "the second waits for the mailbox")
        // A restarts under a new identity, so B's next connection is with another wire id.
        pair.a.stop()
        pair.run(seconds: 2)
        pair.a.start()
        try #require(
            pair.run(seconds: 400) {
                pair.b.events.contains {
                    $0.kind == CYRINX_LINK_EVENT_CONNECTION && $0.state == CYRINX_LINK_CONNECTION_ACTIVE
                        && $0.connection != first.connection
                }
            })
        // The mailbox entry too names the ended connection, not the one that is active now.
        func expectEntry(_ event: cyrinx_link_event_t) {
            let (status, entry) = CyrinxLinkConnectionTests.peekEntry(pair.b)
            #expect(status == CYRINX_STATUS_OK && entry.transfer == event.transfer && entry.length == 1)
            #expect(entry.connection == event.connection && entry.peer == event.peer)
            #expect(entry.peer_wire_id == event.peer_wire_id)
            #expect(
                withUnsafeBytes(of: entry.sha256) { Array($0) }
                    == withUnsafeBytes(of: event.sha256) { Array($0) })
        }
        expectEntry(first)
        #expect(pair.b.claim(first.transfer) == [1])
        pair.run(seconds: 1)
        let ends = pair.b.terminal(direction: Self.inbound)
        try #require(ends.count == 2)
        #expect(ends[1].outcome == CYRINX_LINK_OUTCOME_RECEIVED)
        #expect(ends[1].connection == first.connection && ends[1].peer_wire_id == first.peer_wire_id)
        expectEntry(ends[1])
        #expect(pair.b.claim(ends[1].transfer) == [2])
        // The slot is used again for the new connection.
        try #require(pair.run(seconds: 160) { pair.a.isConnected && pair.b.isConnected })
        pair.a.send([3])
        try #require(pair.run(seconds: 200) { pair.b.terminal(direction: Self.inbound).count == 3 })
        let third = pair.b.terminal(direction: Self.inbound)[2]
        #expect(third.connection != first.connection && third.peer_wire_id != first.peer_wire_id)
        expectEntry(third)
        #expect(pair.b.claim(third.transfer) == [3])
    }

    /// One end as the test tools run it: once its own message and the peer's are done it waits
    /// `linger`, then disconnects, and stops once the connection has closed.
    private final class Tool {
        let end: LinkEndpoint
        let linger: Int
        private var sent = false
        private var doneAt: Int?
        private var closing = false
        private(set) var stopped = false
        init(_ end: LinkEndpoint, linger: Int) {
            self.end = end
            self.linger = linger
        }

        func step(_ position: Int) {
            if !sent && end.isConnected {
                end.send([UInt8(end.name.utf8.first ?? 0)])
                sent = true
            }
            if doneAt == nil, !end.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).isEmpty,
                !end.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).isEmpty
            {
                doneAt = position
            }
            guard let doneAt, position >= doneAt + linger, !stopped else { return }
            if !closing {
                _ = end.disconnectCommand()
                closing = true
            }
            if end.connection(CYRINX_LINK_CONNECTION_CLOSED) != nil {
                end.stop()
                stopped = true
            }
        }
    }

    @Test(
        "Disconnecting before stopping sends the receipt the peer still waits for",
        arguments: [3, 4] as [UInt64])
    func disconnectSendsTheLastReceipt(seed: UInt64) throws {
        let pair = try makeLinkPair(seed: seed)
        pair.a.start()
        pair.b.start()
        let tools = [Tool(pair.a, linger: 48_000), Tool(pair.b, linger: 48_000)]
        let ended = pair.run(seconds: 240) {
            for tool in tools { tool.step(pair.position) }
            return tools.allSatisfy(\.stopped)
        }
        #expect(ended)
        for end in [pair.a, pair.b] {
            let out = end.terminal(direction: Self.outbound)
            #expect(out.map(\.outcome) == [CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED], "\(end.name)")
        }
    }
}

/// A responder may only start a frame while its turn lasts.
extension CyrinxLinkEventTests {
    @Test("A responder whose worker stalled does not speak in the initiator's turn")
    func staleReturnIsDropped() throws {
        let pair = try makeLinkPair(seed: 11)
        try #require(Self.connect(pair))
        let a = try #require(pair.a.connection(CYRINX_LINK_CONNECTION_ACTIVE))
        let responder = a.role == CYRINX_LINK_ROLE_RESPONDER ? pair.a : pair.b
        pair.run(seconds: 5)
        // The responder has just decoded a grant: its return waits out the guard after that frame.
        let heard = responder.snapshot().frames_received
        let sent = responder.snapshot().transmissions
        try #require(
            pair.run(seconds: 60) {
                responder.snapshot().frames_received > heard && responder.snapshot().transmissions == sent
            })
        responder.stalled = true
        pair.run(seconds: 45)
        let start = responder.rendered.count
        responder.stalled = false
        responder.service()
        pair.run(seconds: 0.4)
        #expect(!responder.rendered[start...].contains { $0 != 0 })
        #expect(responder.snapshot().transmissions == sent)
    }

    @Test("Nothing heard is lost while the worker is held up for almost three seconds")
    func heldUpWorkerLosesNoSound() throws {
        let pair = try makeLinkPair(seed: 11)
        try #require(Self.connect(pair))
        pair.b.stalled = true
        pair.run(seconds: 2.9)
        pair.b.stalled = false
        pair.run(seconds: 1)
        #expect(pair.b.snapshot().receiver_overflows == 0)
    }

    @Test(
        "A frame handed to the transmitter in time does not start after the turn is over",
        arguments: [CYRINX_LINK_BEARER_FRAME, CYRINX_LINK_BEARER_MFSK], [false, true])
    func lateStartIsDropped(bearer: UInt32, silenceBegan: Bool) throws {
        let pair = try makeLinkPair(
            seed: 11, configureA: { $0.bearer = bearer }, configureB: { $0.bearer = bearer })
        try #require(Self.connect(pair))
        let a = try #require(pair.a.connection(CYRINX_LINK_CONNECTION_ACTIVE))
        let responder = a.role == CYRINX_LINK_ROLE_RESPONDER ? pair.a : pair.b
        pair.run(seconds: 5)
        // The responder's worker has just handed over a return; the speaker has not begun it.
        let sent = responder.snapshot().transmissions
        try #require(pair.run(seconds: 60) { responder.snapshot().transmissions > sent })
        if silenceBegan { pair.step() }  // 20 ms of the 100 ms of silence before the frame
        responder.stalled = true
        responder.speakerStalled = true
        pair.run(seconds: 45)
        let start = responder.rendered.count
        responder.speakerStalled = false
        pair.run(seconds: 5)
        #expect(!responder.rendered[start...].contains { $0 != 0 })
        // The engine is told, and its answer to a later grant is played.
        responder.stalled = false
        let resumed = responder.rendered.count
        #expect(pair.run(seconds: 60) { responder.rendered[resumed...].suffix(960).contains { $0 != 0 } })
    }

    @Test("A responder whose worker stalled sends its close in the next turn, not in the initiator's")
    func staleCloseWaitsForAnotherTurn() throws {
        let pair = try makeLinkPair(seed: 11)
        try #require(Self.connect(pair))
        let a = try #require(pair.a.connection(CYRINX_LINK_CONNECTION_ACTIVE))
        let (responder, initiator) =
            a.role == CYRINX_LINK_ROLE_RESPONDER ? (pair.a, pair.b) : (pair.b, pair.a)
        pair.run(seconds: 5)
        _ = responder.disconnectCommand()
        // The responder has just decoded a grant: its close waits out the guard after that frame.
        let heard = responder.snapshot().frames_received
        let sent = responder.snapshot().transmissions
        try #require(
            pair.run(seconds: 60) {
                responder.snapshot().frames_received > heard && responder.snapshot().transmissions == sent
            })
        responder.stalled = true
        pair.run(seconds: 7)
        let start = responder.rendered.count
        responder.stalled = false
        responder.service()
        pair.run(seconds: 0.4)
        #expect(!responder.rendered[start...].contains { $0 != 0 })
        #expect(responder.connection(CYRINX_LINK_CONNECTION_CLOSED) == nil)
        pair.run(seconds: 60) { initiator.connection(CYRINX_LINK_CONNECTION_CLOSED) != nil }
        let told = try #require(initiator.connection(CYRINX_LINK_CONNECTION_CLOSED))
        #expect(told.reason == CYRINX_LINK_REASON_REMOTE_CLOSE)
    }
}
