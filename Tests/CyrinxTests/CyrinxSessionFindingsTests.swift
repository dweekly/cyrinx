import CCyrinx
import Foundation
import Testing

private let terminal = CYRINX_SESSION_TRANSFER_TERMINAL.rawValue
private let confirmed = CYRINX_SESSION_OUTCOME_RECEIPT_CONFIRMED

/// Run `link` in steps of `step` ticks until `done` or `limit` ticks from now.
@discardableResult
private func runFinely(_ link: MessageLink, step: UInt64 = 10, for span: UInt64, _ done: () -> Bool) -> Bool {
    let limit = link.air.now + span
    while link.air.now < limit {
        link.air.run(until: link.air.now + step)
        link.drainMailboxes()
        if done() { return true }
    }
    return false
}

/// The ten findings of the landing review of the session engine (issue #220),
/// one deterministic regression each, named for what it shows. A finding the
/// engine still has is wrapped in `withKnownIssue`, so this file is the one
/// list of what is still open (none now); when a fix lands, the wrapper must
/// go (Swift Testing fails a known issue that no longer occurs).
@Suite struct CyrinxSessionFindingsTests {
    // MARK: Lease admission

    /// Finding 1. A 4,096-tick initiator lease leaves its responder 896 ticks
    /// after the return: a receipt never fits, whatever the retries. A
    /// reliable send in that direction must be refused up front or confirmed.
    @Test func aReliableSendThePeerCannotAnswerIsRefusedUpFront() throws {
        let link = try MessageLink(seed: 94) { node, config in
            if node == 0 { config.turn_lease_ticks = 4096 }
            config.max_rounds = 3
        }
        #expect(link.establish())
        let sent = link.send(0, [7], reliable: true)
        #expect(sent.status != CYRINX_STATUS_OK)
        #expect(sent.reason == CYRINX_SESSION_REASON_TIMING_INCOMPATIBLE.rawValue)
        // Best effort in the same direction is still carried.
        let plain = link.send(0, [8])
        link.run(until: link.air.now + 200_000) { link.transfer(0, plain.handle)?.state == terminal }
        #expect(link.claimed[1] == [[8]])
    }

    /// Finding 6. The initiator polls every 35,000 ticks; its responder
    /// times out after 11,000. The pair must poll in time or be refused
    /// before either side reports active. A poll above the protocol's
    /// longest (30,000) is refused at create; at 30,000 the responder
    /// refuses the pairing.
    @Test func anIdlePollSlowerThanThePeersTimeoutIsRefusedBeforeActive() throws {
        #expect(throws: (any Error).self) { try SessionEngine { $0.idle_poll_ticks = 35_000 } }
        let link = try MessageLink(seed: 7) { node, config in
            if node == 0 {
                config.idle_poll_ticks = UInt64(CYRINX_SESSION_MAX_IDLE_POLL_TICKS)
            } else {
                (config.turn_lease_ticks, config.control_airtime_ticks, config.idle_poll_ticks) = (
                    2560, 1130, 100
                )
                // Its lease holds an acknowledgement and a return: only the slow poll refuses.
                config.link_timeout_ticks = 17_000
            }
        }
        let active = link.establish(limit: 200_000)
        let failed = link.nodes.map { $0.snapshot().connection.reason }
        if !active {
            // Refused: neither side may have reported active.
            #expect(
                !link.air.connectionLog.contains { $0.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue })
            #expect(failed.allSatisfy { $0 == CYRINX_SESSION_REASON_TIMING_INCOMPATIBLE.rawValue })
            return
        }
        Issue.record("the pairing was not refused")
    }

    /// Finding 4. Sixteen frames per turn under a short link timeout: the
    /// initiator must leave its peer time to answer before its own liveness
    /// deadline, or refuse the send. At the reviewer's 44,000 ticks the
    /// responder now refuses the pairing (the longest idle poll would
    /// outlast its timeout); at 50,000 the burst is bounded instead.
    @Test(arguments: [UInt64(44_000), 50_000])
    func anInitiatorBurstLeavesThePeerTimeToAnswer(timeout: UInt64) throws {
        let link = try MessageLink(seed: 7) { _, config in
            config.frames_per_turn = 16
            config.turn_lease_ticks = 11008
            config.link_timeout_ticks = timeout
        }
        guard link.establish() else {
            #expect(timeout == 44_000)
            #expect(
                link.nodes.allSatisfy {
                    $0.snapshot().connection.reason == CYRINX_SESSION_REASON_TIMING_INCOMPATIBLE.rawValue
                })
            return
        }
        let bytes = messageBytes(43_648, seed: 7)
        let sent = link.send(0, bytes, reliable: true)
        #expect(sent.status == CYRINX_STATUS_OK)
        link.run(until: link.air.now + 1_500_000) { link.transfer(0, sent.handle)?.state == terminal }
        #expect(link.transfer(0, sent.handle)?.outcome == confirmed)
        let delivered = link.claimed[1] == [bytes]
        #expect(delivered)
        // Each turn kept the reserve: at most six of the sixteen frames.
        #expect((link.transfer(0, sent.handle)?.rounds ?? 0) >= 3)
        #expect(
            link.nodes.allSatisfy {
                $0.snapshot().connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue
            })
    }

    // MARK: Airtime and retry-round accounting

    /// Finding 2. A responder that owes an acknowledgement has room for three
    /// of its four frames. Rounds are now counted at what a turn carries
    /// while it owes one, so with one round the four-frame reply is refused
    /// up front; with two it is admitted and confirmed, never cut short.
    @Test(arguments: [UInt32(1), 2])
    func aTurnShortenedByAnOwedAcknowledgementDoesNotSpendARound(rounds: UInt32) throws {
        let link = try MessageLink(seed: 7) { node, config in
            if node == 1 { config.max_rounds = rounds }
        }
        #expect(link.establish())
        link.send(0, [1], reliable: true)
        let reply = link.send(1, messageBytes(44 * 248, seed: 7), reliable: true)
        if rounds == 1 {
            #expect(reply.reason == CYRINX_SESSION_REASON_TOO_LARGE.rawValue)
            return
        }
        link.run(until: link.air.now + 800_000) { link.settled }
        #expect(link.transfer(1, reply.handle)?.outcome == confirmed)
        #expect(link.claimed[0] == [messageBytes(44 * 248, seed: 7)])
    }

    /// Finding 3. Cancelling a send frees its queue slot, not the air: the
    /// replacement must be planned once the frame on the air has ended.
    @Test func aReplacementIsPlannedAfterTheCancelledFrameLeavesTheAir() throws {
        let link = try MessageLink(seed: 108) { node, config in
            if node == 1 { config.max_rounds = 1 }
        }
        link.air.bulkAirtime = 4500
        link.air.faults.airtime = 3200
        #expect(link.establish())
        let first = link.send(1, messageBytes(3 * 11 * 248, seed: 1), reliable: true)
        let onAir = runFinely(link, for: 400_000) {
            let frames = link.air.frames.filter { $0.sender == 1 && $0.bulk != nil }
            return frames.count == 2 && frames[1].end > link.air.now
        }
        #expect(onAir)
        let cancel = link.air.command(1, CYRINX_SESSION_INPUT_CANCEL) { $0.handle = first.handle }
        try #require(cancel.status == CYRINX_STATUS_OK)
        #expect(link.transfer(1, first.handle)?.outcome == CYRINX_SESSION_OUTCOME_CANCELLED)
        let bytes = messageBytes(5456, seed: 2)
        let replacement = link.send(1, bytes, reliable: true)
        #expect(replacement.status == CYRINX_STATUS_OK)
        link.run(until: link.air.now + 600_000) { link.transfer(1, replacement.handle)?.state == terminal }
        #expect(link.transfer(1, replacement.handle)?.outcome == confirmed)
        let delivered = link.claimed[0] == [bytes]
        #expect(delivered)
    }

    /// Finding 5. The acknowledgement naming the one missing block arrives
    /// while the announcement-only retry is still on the air: the repair
    /// must still go out in that round.
    @Test func anAcknowledgementDuringAnAnnouncementOnlyRetryIsUsed() throws {
        let link = try MessageLink(seed: 6) { _, config in config.max_rounds = 2 }
        #expect(link.establish())
        link.air.faults.maxDelay = 2000
        var first = true
        link.air.tamper = { random, delivery in
            // Ten blocks in eleven places: the first one goes out twice, and both copies are lost.
            if first { BlockLoss.firstAndItsCopies(&random, &delivery) }
            first = false
        }
        let bytes = messageBytes(2480, seed: 6)
        let sent = link.send(0, bytes, reliable: true)
        try #require(sent.status == CYRINX_STATUS_OK)
        link.run(until: link.air.now + 400_000) { link.transfer(0, sent.handle)?.state == terminal }
        #expect(link.transfer(0, sent.handle)?.outcome == confirmed)
        let delivered = link.claimed[1] == [bytes]
        #expect(delivered)
        let frames = link.air.bulkLog.filter { $0.node == 1 }.map(\.delivery)
        #expect(frames.count == 2 && frames[0].valid.filter { $0 == 0 }.count == 2)
        #expect(frames[1].bytes.prefix(256) == frames[0].bytes.prefix(256))  // the repair of that block
    }

    // MARK: Playout time against enqueue time

    /// Finding 10. TX_DONE says the sink took the last sample, not that it
    /// played. The rule now (docs/SESSION_ENGINE.md, "Playout against
    /// enqueue time"): `turn_latency_ticks` bounds everything from TX_DONE to
    /// the peer's decoded message, sink buffering included. Here the grant
    /// plays 200 ticks after its TX_DONE. With decoding at 1,800 ticks the
    /// sum is the 2,000-tick bound and no return is ever discarded; at the
    /// reviewer's 2,000 ticks the sum exceeds the bound, a return answering
    /// at once is decoded 5,530 ticks after the grant's TX_DONE, past the
    /// reclaim at 5,281, and the turn is reclaimed: outside the stated bound,
    /// where the engine promises nothing (the negative control).
    @Test(arguments: [UInt64(1800), 2000])
    func aReturnDelayedBySinkBufferingIsNotDiscarded(decode: UInt64) throws {
        let link = try MessageLink(seed: 10) { _, config in config.control_airtime_ticks = 1130 }
        link.air.faults.airtime = 1130
        #expect(link.establish())
        link.air.outputLatency = 200
        link.air.faults.minDelay = decode
        link.air.faults.maxDelay = decode
        let before = link.nodes[0].snapshot()
        link.run(until: link.air.now + 100_000)
        let after = link.nodes[0].snapshot()
        let inside = link.air.outputLatency + decode <= 2000
        #expect((after.turns_reclaimed == before.turns_reclaimed) == inside)
        #expect((after.turn_rejected == before.turn_rejected) == inside)
    }

    // MARK: Observable receipt and liveness transitions

    /// Finding 7. When no retry remains, the last request's reply window
    /// ends the attempt; it is not a retry time.
    @Test func theFinalReplyDeadlineEndsTheAttemptInsteadOfRetrying() throws {
        let pair = try HandPair {
            $0.establish_retry_ticks = 300_000
            $0.lbt_guard_ticks = 0
            $0.peer_expiry_ticks = 900_000
        }
        _ = try #require(pair.connect())
        pair.done(at: pair.engine.now + 1130)
        // The reply window: one transmission already on the air, then the reply.
        let replyBy = pair.engine.now + 2 * (2000 + 24_576) + 1
        var requests = 1
        var failedAt: UInt64 = 0
        for _ in 0..<8 where pair.connection.state == CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue {
            if let effect = pair.inFlight {
                requests += withUnsafeBytes(of: effect.control) { $0[0] } == 0x12 ? 1 : 0
                pair.done(at: pair.engine.now + 1130)
            } else {
                pair.fire()
            }
            if pair.connection.state != CYRINX_SESSION_CONNECTION_ESTABLISHING.rawValue {
                failedAt = pair.engine.now
            }
        }
        #expect(requests == 1)
        #expect(pair.connection.reason == CYRINX_SESSION_REASON_ASSOCIATION_TIMEOUT.rawValue)
        #expect(failedAt == replyBy)
    }

    /// Finding 8. A receipt that arrives before the timer publishes
    /// awaitingReceipt must not skip it: rendered, awaitingReceipt,
    /// receiptConfirmed, in that order, all seen by the cursor.
    @Test func aReceiptBeforeTheAwaitingTimerStillPublishesAwaitingReceipt() throws {
        let link = try MessageLink(seed: 12)
        #expect(link.establish())
        let subscribed = link.nodes[0].subscribe().0
        try #require(subscribed.status == CYRINX_STATUS_OK)
        let cursor = subscribed.handle
        var states: [UInt32] = []
        var id: UInt64 = 0
        var injected = false
        let bytes = messageBytes(300, seed: 12)
        link.air.dropFrame = { _, frame, bulk in !bulk && wireType(frame) == 8 }  // only our receipt
        defer { link.air.afterEvent = { _ in } }  // the observer holds the link
        link.air.afterEvent = { node in
            guard node == 0 else { return }
            while case (CYRINX_STATUS_OK, let commit?) = link.nodes[0].peek(cursor) {
                states += commit.changes.filter {
                    $0.kind == CYRINX_SESSION_CHANGE_TRANSFER.rawValue && $0.handle == id
                }.map(\.state)
                link.nodes[0].acknowledge(cursor, epoch: commit.epoch, generation: commit.generation)
            }
            guard !injected, let view = link.transfer(0, id),
                view.state == CYRINX_SESSION_TRANSFER_RENDERED.rawValue
            else { return }
            injected = true
            let tag = link.nodes[0].snapshot().connection.tag
            link.inject(
                0,
                control: makeAck(tag: tag, id: UInt16(view.message_id), digest: digestPrefix(bytes), flags: 1)
            )
        }
        id = link.send(0, bytes, reliable: true).handle
        link.run(until: link.air.now + 100_000) { link.transfer(0, id)?.state == terminal }
        #expect(injected && link.transfer(0, id)?.outcome == confirmed)
        #expect(states.contains(3) && states.last == terminal)  // the cursor saw both ends
        #expect(states.suffix(3) == [3, 4, terminal])
    }

    /// Finding 9. Only accepted message traffic (or a recognized repeat)
    /// shows the peer is alive: a stale receipt, an oversized announcement
    /// and an unannounced block must not postpone the link timeout.
    @Test(arguments: ["staleReceipt", "oversizedAnnouncement", "unannouncedBlock"])
    func rejectedMessageTrafficDoesNotCreditLiveness(_ forgery: String) throws {
        func silentLink() throws -> (MessageLink, cyrinx_session_transfer_view_t) {
            let link = try MessageLink(seed: 13)
            #expect(link.establish())
            let bytes = messageBytes(200, seed: 13)
            let sent = link.send(0, bytes, reliable: true)
            link.run(until: link.air.now + 200_000) { link.transfer(0, sent.handle)?.state == terminal }
            link.air.dropFrame = { _, _, _ in true }  // from here on the peer is never heard
            return (link, try #require(link.transfer(0, sent.handle)))
        }
        /// The tick node 0's connection failed with LINK_TIMEOUT, as logged.
        func failedAt(_ link: MessageLink) throws -> UInt64 {
            link.run(until: link.air.now + 400_000) {
                link.nodes[0].snapshot().connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue
            }
            #expect(link.nodes[0].snapshot().connection.reason == CYRINX_SESSION_REASON_LINK_TIMEOUT.rawValue)
            let failure = link.air.connectionLog.last {
                $0.node == 0 && $0.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue
            }
            return try #require(failure).tick
        }
        let (baseline, _) = try silentLink()
        let timeout = try failedAt(baseline)
        let (link, view) = try silentLink()
        let bytes = messageBytes(200, seed: 13)
        link.run(until: timeout - 1000)
        let tag = link.nodes[0].snapshot().connection.tag
        let (peerTag, direction) = link.peerAddress(of: 0)
        switch forgery {
        case "staleReceipt":
            link.inject(
                0,
                control: makeAck(tag: tag, id: UInt16(view.message_id), digest: digestPrefix(bytes), flags: 1)
            )
        case "oversizedAnnouncement":
            link.inject(
                0,
                control: makeAnnounce(
                    tag: peerTag, id: direction | 900, length: 70_000, digest: [1, 2, 3, 4]))
        default:
            link.inject(0, blocks: [makeBlock(tag: peerTag, id: direction | 901, index: 0, segment: [9])])
        }
        let failed = try failedAt(link)
        #expect(failed == timeout)
    }
}

/// Inputs the reviewers of the fixes found beyond the ten findings.
@Suite struct CyrinxSessionFindingsReviewTests {
    /// Review of #244: a send arriving after idle time has shortened the
    /// initiator's turn (it bounds each turn by its own link deadline) must
    /// not spend its only round on the frames that still fit: it is refused
    /// up front, or it waits for a full turn and is confirmed.
    @Test(arguments: [UInt64(0), 4000, 5000])
    func aLateSendInAShortenedTurnIsNotCutShort(after idle: UInt64) throws {
        let link = try MessageLink(seed: 7) { _, config in
            config.frames_per_turn = 16
            config.turn_lease_ticks = 11008
            config.link_timeout_ticks = 50_000
            config.max_rounds = 1
        }
        #expect(link.establish())
        link.run(until: link.air.now + idle)
        let bytes = messageBytes(16_368, seed: 7)
        let sent = link.send(0, bytes, reliable: true)
        guard sent.status == CYRINX_STATUS_OK else {
            #expect(sent.reason == CYRINX_SESSION_REASON_TOO_LARGE.rawValue)
            return
        }
        link.run(until: link.air.now + 600_000) { link.transfer(0, sent.handle)?.state == terminal }
        #expect(link.transfer(0, sent.handle)?.outcome == confirmed)
        let delivered = link.claimed[1] == [bytes]
        #expect(delivered)
    }

    /// The review of #248's schedules: a 7,936-tick lease, 1,130-tick control
    /// and 4,500-tick bulk airtimes, the initiator's link timeout `timeout`,
    /// and one bulk delivery from endpoint 0 (the `ordinal`th, from 1)
    /// delayed by `delay` ticks inside the latency bound `latency`.
    private func shortTurns(
        timeout: UInt64, latency: UInt64, rounds: [UInt32], ordinal: Int, delay: UInt64
    ) throws -> MessageLink {
        let link = try MessageLink(seed: 7) { node, config in
            (config.turn_lease_ticks, config.control_airtime_ticks) = (7936, 1130)
            config.turn_latency_ticks = latency
            config.max_rounds = rounds[node]
            if node == 0 { config.link_timeout_ticks = timeout }
        }
        link.air.faults.airtime = 1130
        link.air.bulkAirtime = 4500
        #expect(link.establish())
        let air = link.air
        air.deliveryOverride = { index, _ in
            let frame = air.frames[index]
            guard frame.sender == 0, frame.bulk != nil else { return nil }
            let seen = air.frames[...index].filter { $0.sender == 0 && $0.bulk != nil }.count
            return seen == ordinal ? (frame.end + delay, false) : nil
        }
        return link
    }

    /// Ends confirmed and delivered, or was refused up front.
    private func expectConfirmed(_ link: MessageLink, _ node: Int, _ sent: SessionStep, _ bytes: [UInt8]) {
        guard sent.status == CYRINX_STATUS_OK else {
            #expect(sent.reason != 0)
            return
        }
        link.run(until: link.air.now + 800_000) { link.settled }
        #expect(link.transfer(node, sent.handle)?.outcome == confirmed)
        let delivered = link.claimed[1 - node].contains(bytes)
        #expect(delivered)
    }

    /// The grant arrives before the third frame is decoded, so the responder
    /// owes a second acknowledgement in that turn: it waits for the next.
    @Test func aSecondAcknowledgementInOneTurnWaitsForTheNext() throws {
        let link = try shortTurns(timeout: 32_000, latency: 2000, rounds: [2, 1], ordinal: 3, delay: 1900)
        defer { link.air.deliveryOverride = { _, _ in nil } }
        let bytes = messageBytes(4 * 11 * 248, seed: 1)
        let sent = link.send(0, bytes, reliable: true)
        let reply = link.send(1, [1], reliable: true)
        expectConfirmed(link, 0, sent, bytes)
        expectConfirmed(link, 1, reply, [1])
    }

    /// An early acknowledgement names a frame still decoding as missing:
    /// segments never sent go first, so the last round is not spent on it.
    @Test func neverSentSegmentsGoBeforeResends() throws {
        let link = try shortTurns(timeout: 34_000, latency: 3000, rounds: [2, 16], ordinal: 3, delay: 2500)
        defer { link.air.deliveryOverride = { _, _ in nil } }
        let bytes = messageBytes(6 * 11 * 248, seed: 2)
        expectConfirmed(link, 0, link.send(0, bytes, reliable: true), bytes)
    }

    /// The last frame is decoded after the responder returned the turn: the
    /// peer gets one more turn for its receipt before the message ends.
    @Test func aLateReceiptAfterTheLastRoundStillCounts() throws {
        let link = try shortTurns(timeout: 34_000, latency: 3000, rounds: [2, 16], ordinal: 4, delay: 2500)
        defer { link.air.deliveryOverride = { _, _ in nil } }
        let bytes = messageBytes(4 * 11 * 248, seed: 3)
        expectConfirmed(link, 0, link.send(0, bytes, reliable: true), bytes)
    }

    /// Review of #253: the grace turn is granted before the only frame can
    /// decode; it does not count, so the receipt owed after decoding still
    /// gets its turn.
    @Test func anEarlyGraceTurnDoesNotCount() throws {
        let link = try shortTurns(timeout: 90_000, latency: 5500, rounds: [1, 16], ordinal: 1, delay: 5000)
        defer { link.air.deliveryOverride = { _, _ in nil } }
        expectConfirmed(link, 0, link.send(0, [9], reliable: true), [9])
    }

    /// An acknowledgement arriving while round two's data frame is on the
    /// air is kept for round three (no slot was left to use it in round two).
    @Test func aLateAcknowledgementWithNoSlotLeftIsKept() throws {
        let link = try MessageLink(seed: 7) { _, config in
            config.frames_per_turn = 1
            config.max_rounds = 3
            config.turn_latency_ticks = 4000
        }
        #expect(link.establish())
        var firstFrame = true
        link.air.blockFaults = { _, count in
            defer { firstFrame = false }
            return (0..<count).map { !(firstFrame && $0 == 0) }
        }
        var acks = 0
        let air = link.air
        air.deliveryOverride = { index, _ in
            let frame = air.frames[index]
            guard frame.sender == 1, frame.bulk == nil, wireType(frame.bytes) == 8 else { return nil }
            return air.frames[...index].filter { $0.sender == 1 && $0.bulk == nil && wireType($0.bytes) == 8 }
                .count == 1 ? (frame.end + 3750, false) : nil
        }
        link.air.dropFrame = { sender, bytes, bulk in
            guard sender == 1, !bulk, wireType(bytes) == 8 else { return false }
            acks += 1
            return acks == 2
        }
        defer { link.air.deliveryOverride = { _, _ in nil } }
        let bytes = messageBytes(12 * 248, seed: 4)
        expectConfirmed(link, 0, link.send(0, bytes, reliable: true), bytes)
    }
}
