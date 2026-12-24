import CCyrinx
import Foundation
import Testing

private let terminal = CYRINX_SESSION_TRANSFER_TERMINAL.rawValue

/// Regressions for the second review of C3-19 messages: one test per item.
@Suite struct CyrinxSessionMessageRoundTwoTests {
    private typealias Configure = (Int, inout cyrinx_session_config_t) -> Void

    private func connected(
        _ seed: UInt64, faults: AirFaults = AirFaults(), _ configure: @escaping Configure = { _, _ in }
    ) throws -> MessageLink {
        let link = try MessageLink(seed: seed, faults: faults, configure: configure)
        #expect(link.establish())
        return link
    }

    /// The reviewer's case: deliveries delayed up to the latency bound, four
    /// one-byte messages queued at once. The next announcement waits until
    /// the previous message's last frame can have been decoded.
    @Test func aNextMessageIsNotAnnouncedBeforeTheLastFrameCanArrive() throws {
        let link = try connected(3, faults: AirFaults(maxDelay: 2000))
        for byte in 1...4 { link.send(0, [UInt8(byte)]) }
        link.run(until: link.air.now + 600_000) { link.claimed[1].count == 4 }
        #expect(link.claimed[1] == [[1], [2], [3], [4]])
    }

    /// A message that the frames left in a turn cannot finish within its
    /// rounds, but a fresh turn could, waits for that turn.
    @Test func aMessageThatTheRestOfATurnCannotFinishWaitsForTheNext() throws {
        let link = try connected(101) { _, config in (config.frames_per_turn, config.max_rounds) = (3, 1) }
        let first = link.send(0, messageBytes(2 * 11 * 248, seed: 1))
        link.run(until: link.air.now + 100_000) { (link.transfer(0, first.handle)?.segments_done ?? 0) > 0 }
        // Two of the turn's three frames are used; the next message needs two.
        link.air.command(0, CYRINX_SESSION_INPUT_CANCEL) { $0.handle = first.handle }
        let second = messageBytes(11 * 248 + 1, seed: 2)
        let sent = link.send(0, second)
        link.run(until: link.air.now + 300_000) { link.transfer(0, sent.handle)?.state == terminal }
        #expect(link.transfer(0, sent.handle)?.outcome == CYRINX_SESSION_OUTCOME_BEST_EFFORT_COMPLETE)
        // The cancelled message's frames were already on the air, so it may arrive too.
        link.run(until: link.air.now + 50_000) { link.claimed[1].last == second }
        #expect(link.claimed[1].last == second)
    }

    /// A responder's full turn is its own lease less an announcement and a
    /// return: one frame at 12,288 ticks, so a two-frame message cannot fit
    /// in one round and is refused at SEND.
    @Test func aResponderRefusesWhatItsOwnLeaseCannotCarryInItsRounds() throws {
        // 15,360 ticks hold an announcement, an acknowledgement owed, one
        // frame and a return: one frame per round (#220: rounds are counted
        // at what a turn carries while it owes an acknowledgement).
        let link = try connected(102) { _, config in
            config.turn_lease_ticks = 15360
            config.max_rounds = 1
        }
        let refused = link.send(1, messageBytes(11 * 248 + 1, seed: 3))
        #expect(refused.reason == CYRINX_SESSION_REASON_TOO_LARGE.rawValue)
        let fits = link.send(1, messageBytes(11 * 248, seed: 4))
        #expect(fits.status == CYRINX_STATUS_OK)
        link.run(until: link.air.now + 300_000) { link.claimed[0].count == 1 }
        #expect(link.claimed[0].count == 1)
    }

    /// Every return is lost: the initiator reclaims its turns, and a message
    /// it admitted from the responder proves the responder active, so its
    /// own message goes.
    @Test func anAdmittedMessageFromTheResponderLetsTheInitiatorSend() throws {
        let link = try MessageLink(seed: 103)
        link.air.dropFrame = { sender, bytes, bulk in sender == 1 && !bulk && wireType(bytes) == 6 }
        #expect(link.establish())
        link.send(1, [1])
        link.send(0, [9])
        link.run(until: link.air.now + 500_000) { link.claimed[1].count == 1 }
        #expect(link.claimed[0] == [[1]] && link.claimed[1] == [[9]])
    }

    /// A CLOSE received after the last frame's TX_DONE but before the
    /// completion timer: the close is applied first, so the rendered message
    /// ends partial with the connection, not complete.
    @Test func aCloseBeforeTheCompletionTimerEndsARenderedMessagePartial() throws {
        let link = try connected(104)
        let local = link.nodes[0].snapshot().connection
        let remote = link.nodes[1].snapshot().connection
        let close = makeTurn(
            tag: local.tag, sequence: 0, lease: 0, close: true, from: local.peer_wire_id,
            to: remote.peer_wire_id)
        let epoch = link.nodes[0].snapshot().epoch
        var armed = true
        link.air.dropFrame = { [unowned air = link.air] sender, _, bulk in
            if sender == 0 && bulk && armed {
                // Queued after this frame's TX_DONE, before the timer that TX_DONE arms.
                armed = false
                air.schedule(at: air.now, node: 0, event: .deliver(close, epoch: epoch, airtime: 3200))
            }
            return false
        }
        let sent = link.send(0, messageBytes(400, seed: 5))
        link.run(until: link.air.now + 100_000) { !armed }
        #expect(link.nodes[0].snapshot().connection.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue)
        let view = try #require(link.transfer(0, sent.handle))
        #expect(view.state == terminal && view.outcome == CYRINX_SESSION_OUTCOME_PARTIAL)
        #expect(view.reason == CYRINX_SESSION_REASON_CONNECTION_ENDED.rawValue)
    }

    /// Rounds spent on a message travel in bits 24-31 of its change detail,
    /// published whenever they change: here a one-frame message whose frame
    /// the sink refuses twice, so rounds 2 and 3 are planned with no
    /// progress to publish. Starved turns are counted apart from rounds
    /// (C3-22), so they do not appear here.
    @Test func roundCountsArePublishedWhenTheyChange() throws {
        let link = try connected(105) { _, config in (config.frames_per_turn, config.max_rounds) = (1, 3) }
        var refusals = 2
        link.air.sinkRefuses = { node, bulk in
            guard node == 0, bulk, refusals > 0 else { return false }
            refusals -= 1
            return true
        }
        let cursor = link.nodes[0].subscribe().0.handle
        let sent = link.send(0, messageBytes(11 * 248, seed: 9))
        var rounds: [UInt32] = []
        link.run(until: link.air.now + 400_000) {
            while case (CYRINX_STATUS_OK, let commit?) = link.nodes[0].peek(cursor) {
                rounds += commit.changes.filter {
                    $0.kind == CYRINX_SESSION_CHANGE_TRANSFER.rawValue && $0.handle == sent.handle
                }.map { $0.detail >> 24 }
                link.nodes[0].acknowledge(cursor, epoch: commit.epoch, generation: commit.generation)
            }
            return link.transfer(0, sent.handle)?.state == terminal
        }
        let view = try #require(link.transfer(0, sent.handle))
        #expect(refusals == 0 && view.outcome == CYRINX_SESSION_OUTCOME_BEST_EFFORT_COMPLETE)
        #expect(view.rounds == 3 && rounds.last == 3)
        #expect(Set(rounds).isSuperset(of: [1, 2, 3]))
    }

    /// A cursor whose lease has run out at this input's `now` pins no
    /// terminal record, even before the timer has released it.
    @Test func anExpiredCursorPinsNoRecord() throws {
        let link = try connected(106) { _, config in config.cursor_lease_ticks = 1000 }
        _ = link.nodes[0].subscribe()
        for index in 0..<16 {
            let sent = link.send(0, [UInt8(index)])
            #expect(sent.status == CYRINX_STATUS_OK)
            link.air.command(0, CYRINX_SESSION_INPUT_CANCEL) { $0.handle = sent.handle }
        }
        #expect(link.send(0, [16]).reason == CYRINX_SESSION_REASON_QUEUE_FULL.rawValue)
        link.nodes[0].now += 1001  // no timer has fired
        #expect(link.send(0, [17]).status == CYRINX_STATUS_OK)
    }

    /// A fatal route loss fails the connection with TRANSPORT_FATAL, and its
    /// transfers keep that reason.
    @Test func aFatalRouteLossKeepsItsReasonOnTransfers() throws {
        let link = try connected(107)
        let sent = link.send(0, messageBytes(3000, seed: 6))
        let epoch = link.nodes[0].snapshot().epoch
        link.air.command(0, CYRINX_SESSION_INPUT_ROUTE_LOST) {
            $0.epoch = epoch
            $0.arg0 = 1
        }
        #expect(link.nodes[0].snapshot().connection.reason == CYRINX_SESSION_REASON_TRANSPORT_FATAL.rawValue)
        let view = try #require(link.transfer(0, sent.handle))
        #expect(view.state == terminal && view.reason == CYRINX_SESSION_REASON_TRANSPORT_FATAL.rawValue)
    }
}
