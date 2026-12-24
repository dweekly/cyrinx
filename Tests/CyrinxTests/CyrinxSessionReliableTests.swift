import CCyrinx
import Foundation
import Testing

private let terminal = CYRINX_SESSION_TRANSFER_TERMINAL.rawValue
private let confirmed = CYRINX_SESSION_OUTCOME_RECEIPT_CONFIRMED

/// One reliable message and how it ended.
struct ReliableOutcome {
    var link: MessageLink
    var sender: cyrinx_session_transfer_view_t?
    var violations: [String]
    var receivedCount: Int
}

enum Reliable {
    /// Send one reliable message from `sender` and run until it is terminal.
    static func run(
        seed: UInt64, size: Int, geometry: BulkGeometry = .desk14, from sender: Int = 0,
        maxRounds: UInt32 = 16,
        setUp: (VirtualAir) -> Void = { _ in }
    ) throws -> ReliableOutcome {
        let link = try MessageLink(seed: seed) { _, config in config.max_rounds = maxRounds }
        #expect(link.establish())
        setUp(link.air)
        let accepted = link.send(sender, messageBytes(size, seed: seed), geometry: geometry, reliable: true)
        #expect(accepted.status == CYRINX_STATUS_OK)
        link.run(until: link.air.now + 1_500_000) {
            link.transfer(sender, accepted.handle)?.state == terminal
        }
        link.run(until: link.air.now + 30_000)
        let received = link.nodes[1 - sender].transfers().filter {
            $0.outcome == CYRINX_SESSION_OUTCOME_RECEIVED
        }
        return ReliableOutcome(
            link: link, sender: link.transfer(sender, accepted.handle),
            violations: link.falseDeliveries(to: 1 - sender) + link.falseReceipts(from: sender),
            receivedCount: received.count)
    }
}

/// Reliable delivery (C3-22): selective repeat with cumulative bitmap
/// acknowledgements, bounded rounds, and receipts only with evidence.
@Suite struct CyrinxSessionReliableDeliveryTests {
    @Test(arguments: [0, 1])
    func everySizeIsConfirmedAndDeliveredOnce(sender: Int) throws {
        for (index, (size, geometry)) in CyrinxSessionMessageDeliveryTests.sizes.enumerated() {
            let outcome = try Reliable.run(
                seed: UInt64(50 + index), size: size, geometry: geometry, from: sender)
            let view = try #require(outcome.sender)
            #expect(view.outcome == confirmed, "size \(size)")
            #expect(view.segments_done == view.segments_total)
            // A lossless channel needs one round per frames_per_turn (4) frames.
            let frames = (Int(view.segments_total) + Int(geometry.blocks) - 1) / Int(geometry.blocks)
            #expect(Int(view.rounds) == (frames + 3) / 4, "size \(size)")
            #expect(outcome.violations.isEmpty && outcome.receivedCount == 1)
            #expect(outcome.link.claimed[1 - sender] == [messageBytes(size, seed: UInt64(50 + index))])
        }
    }

    @Test func bothEndpointsSendingReliablyAtOnceAreEachConfirmed() throws {
        let link = try MessageLink(seed: 60)
        #expect(link.establish())
        link.air.blockFaults = BlockLoss.onePerFrame()
        for round in 0..<2 {
            for node in 0..<2 {
                link.send(
                    node, messageBytes(3000 + 4000 * round + node, seed: UInt64(round * 2 + node)),
                    reliable: true)
            }
        }
        link.run(until: link.air.now + 2_000_000) { link.settled }
        for node in 0..<2 {
            #expect(link.sent[node].allSatisfy { link.transfer(node, $0.id)?.outcome == confirmed })
            #expect(link.claimed[1 - node] == link.sent[node].map(\.bytes))
            #expect(link.falseReceipts(from: node).isEmpty)
        }
        #expect(link.air.overlappingFrames(from: link.establishedAt).isEmpty)
    }

    /// Rounds to confirm four frames' worth of message when every frame
    /// loses one block, as measured on the desk at 63 cm: 1 in 11 for
    /// profile 14's geometry, 1 in 42 for profile 12's.
    @Test(.tags(.manySeeds), arguments: [BulkGeometry.desk14, .desk12])
    func measuredBlockLossIsRepairedWithinABoundedRoundCount(geometry: BulkGeometry) throws {
        var rounds: [UInt32: Int] = [:]
        for seed in testSeeds(100) {
            let size = 4 * Int(geometry.blocks) * geometry.segmentBytes
            let outcome = try Reliable.run(seed: seed, size: size, geometry: geometry) {
                $0.blockFaults = BlockLoss.onePerFrame()
            }
            #expect(outcome.sender?.outcome == confirmed, "seed \(seed)")
            #expect(outcome.violations.isEmpty && outcome.receivedCount == 1, "seed \(seed)")
            rounds[outcome.sender?.rounds ?? 0, default: 0] += 1
        }
        print(
            "profile \(geometry.profile) one block lost per frame: rounds "
                + "\(rounds.sorted { $0.key < $1.key })"
        )
        #expect(rounds.keys.allSatisfy { $0 >= 2 && $0 <= roundBound(geometry) })
    }

    /// The largest round count measured over 100 seeds: 5 for profile 14, 3 for profile 12.
    private func roundBound(_ geometry: BulkGeometry) -> UInt32 { geometry.blocks == 11 ? 5 : 3 }

    @Test func lostAcknowledgementsAreAskedForAgain() throws {
        var dropped = 0
        let outcome = try Reliable.run(seed: 61, size: 9000) { air in
            air.dropFrame = { _, bytes, bulk in
                guard !bulk, wireType(bytes) == 8, dropped < 2 else { return false }
                dropped += 1
                return true
            }
        }
        #expect(dropped == 2)
        #expect(outcome.sender?.outcome == confirmed && outcome.receivedCount == 1)
        #expect((outcome.sender?.rounds ?? 0) >= 2)
        #expect(outcome.violations.isEmpty)
    }

    @Test func aLostFinalReceiptIsAskedForAgainNotReportedAsAFailure() throws {
        var receipts = 0
        let outcome = try Reliable.run(seed: 62, size: 2000) { air in
            air.dropFrame = { _, bytes, bulk in
                guard !bulk, wireType(bytes) == 8, bytes[8] & 1 != 0 else { return false }
                receipts += 1
                return receipts <= 2  // the first two receipts are lost
            }
        }
        #expect(receipts >= 3)
        #expect(outcome.sender?.outcome == confirmed && outcome.sender?.rounds == 3)
        // The receiver admitted the message once and repeated only its receipt.
        #expect(outcome.receivedCount == 1 && outcome.link.claimed[1].count == 1)
        #expect(outcome.link.nodes[1].transfers().count == 1)
    }

    @Test func theRoundLimitEndsAMessageWithAStatedReason() throws {
        let lost = try Reliable.run(seed: 63, size: 3000, maxRounds: 4) { air in
            air.dropFrame = { _, _, bulk in bulk }
        }
        // Every segment was handed to the sink and the last round's frames drew
        // no acknowledgement: the sender cannot tell whether they completed the
        // message, so it reports unconfirmed, not failed (#220).
        #expect(lost.sender?.outcome == CYRINX_SESSION_OUTCOME_UNCONFIRMED && lost.sender?.rounds == 4)
        #expect(lost.sender?.reason == CYRINX_SESSION_REASON_RETRIES_EXHAUSTED.rawValue)
        // Every frame loses its first block: the rest is acknowledged, so the outcome is partial.
        let stuck = try Reliable.run(seed: 64, size: 3000, maxRounds: 4) { air in
            air.blockFaults = { _, count in [false] + Array(repeating: true, count: count - 1) }
        }
        #expect(stuck.sender?.outcome == CYRINX_SESSION_OUTCOME_PARTIAL)
        #expect(stuck.sender?.reason == CYRINX_SESSION_REASON_RETRIES_EXHAUSTED.rawValue)
        #expect((stuck.sender?.segments_done ?? 0) > 0 && stuck.violations.isEmpty)
    }

    @Test func aFullMailboxIsARefusalNotAReceipt() throws {
        let link = try MessageLink(seed: 65) { node, config in
            if node == 1 { config.mailbox_capacity = 1 }
        }
        #expect(link.establish())
        let first = link.send(0, messageBytes(500, seed: 1), reliable: true)
        let second = link.send(0, messageBytes(600, seed: 2), reliable: true)
        link.run(until: link.air.now + 600_000, drain: false) { link.settled }
        #expect(link.transfer(0, first.handle)?.outcome == confirmed)
        #expect(link.transfer(0, second.handle)?.reason == CYRINX_SESSION_REASON_REMOTE_REFUSED.rawValue)
        #expect(link.transfer(0, second.handle)?.outcome != confirmed)
    }

    @Test func cancellingWhileAwaitingTheReceiptIsCancelledAfterRender() throws {
        let link = try MessageLink(seed: 66)
        #expect(link.establish())
        // No acknowledgement arrives.
        link.air.dropFrame = { _, bytes, bulk in !bulk && wireType(bytes) == 8 }
        let accepted = link.send(0, messageBytes(2000, seed: 3), reliable: true)
        link.run(until: link.air.now + 100_000) {
            link.transfer(0, accepted.handle)?.state == CYRINX_SESSION_TRANSFER_AWAITING_RECEIPT.rawValue
        }
        link.air.command(0, CYRINX_SESSION_INPUT_CANCEL) { $0.handle = accepted.handle }
        let view = try #require(link.transfer(0, accepted.handle))
        #expect(view.outcome == CYRINX_SESSION_OUTCOME_CANCELLED)
        #expect(view.reason == CYRINX_SESSION_REASON_CANCEL_AFTER_RENDER.rawValue)
    }
}

/// Acknowledgements from an unauthenticated peer, delivered straight to the
/// sender (endpoint 0) while its message awaits a receipt.
@Suite struct CyrinxSessionReliableHostileTests {
    /// Endpoint 0 sends `size` bytes reliably; every real acknowledgement is
    /// dropped, so it waits in awaitingReceipt (or renders, for large ones).
    private func awaiting(_ seed: UInt64, size: Int = 2000, geometry: BulkGeometry = .desk14) throws
        -> (MessageLink, cyrinx_session_transfer_view_t)
    {
        let link = try MessageLink(seed: seed)
        #expect(link.establish())
        link.air.dropFrame = { _, bytes, bulk in !bulk && wireType(bytes) == 8 }
        let accepted = link.send(0, messageBytes(size, seed: seed), geometry: geometry, reliable: true)
        link.run(until: link.air.now + 100_000) {
            (link.transfer(0, accepted.handle)?.state ?? 0) >= 2 && link.air.now > 30_000
        }
        return (link, try #require(link.transfer(0, accepted.handle)))
    }

    @Test func forgedReplayedAndImpossibleAcknowledgementsAreRejectedWhole() throws {
        let (link, view) = try awaiting(71)  // 2000 bytes: nine segments, one frame
        #expect(view.state == CYRINX_SESSION_TRANSFER_AWAITING_RECEIPT.rawValue)
        let tag = link.nodes[0].snapshot().connection.tag
        let id = UInt16(view.message_id)
        let digest = digestPrefix(messageBytes(2000, seed: 71))
        let rejected = { link.nodes[0].snapshot().acks_rejected }
        // Another message id, an earlier message, another digest, another
        // association, the peer's direction, a cumulative point past the
        // end, and a bitmap claiming segment 9 of a nine-segment message.
        var forgeries = [makeAck(tag: tag, id: id ^ 1, digest: digest, flags: 1)]
        forgeries.append(makeAck(tag: tag, id: id &- 1, digest: digest, flags: 4, start: 9))
        forgeries.append(makeAck(tag: tag, id: id, digest: [digest[0] ^ 1, digest[1]], flags: 1))
        forgeries.append(makeAck(tag: tag ^ 1, id: id, digest: digest, flags: 1))
        forgeries.append(makeAck(tag: tag, id: id & 0x7FFF, digest: digest, flags: 1))
        forgeries.append(makeAck(tag: tag, id: id, digest: digest, flags: 4, start: 10))
        forgeries.append(makeAck(tag: tag, id: id, digest: digest, flags: 0, start: 8, bitmap: [0x03]))
        for (index, forged) in forgeries.enumerated() {
            let before = rejected()
            link.inject(0, control: forged)
            #expect(rejected() == before + 1, "forgery \(index)")
        }
        #expect(link.transfer(0, view.id)?.segments_done == 0)
        #expect(link.transfer(0, view.id)?.state == CYRINX_SESSION_TRANSFER_AWAITING_RECEIPT.rawValue)
        // A valid partial claim counts; a later one withdrawing part of it is
        // counted as conflicting and the earlier claim stands.
        link.inject(0, control: makeAck(tag: tag, id: id, digest: digest, flags: 4, start: 4))
        #expect(link.transfer(0, view.id)?.segments_done == 4)
        link.inject(0, control: makeAck(tag: tag, id: id, digest: digest, flags: 0, start: 0, bitmap: [0x05]))
        #expect(link.nodes[0].snapshot().acks_conflicting == 1)
        #expect(link.transfer(0, view.id)?.segments_done == 4)
    }

    @Test func aReceiptForAMessageNotYetWhollySentIsRejected() throws {
        // Twelve frames of profile 14: three rounds of four; the first
        // round alone cannot have sent every segment.
        let (link, view) = try awaiting(72, size: 12 * 11 * 248)
        #expect(view.state == CYRINX_SESSION_TRANSFER_RENDERING.rawValue)
        let tag = link.nodes[0].snapshot().connection.tag
        let digest = digestPrefix(messageBytes(12 * 11 * 248, seed: 72))
        let before = link.nodes[0].snapshot().acks_rejected
        link.inject(0, control: makeAck(tag: tag, id: UInt16(view.message_id), digest: digest, flags: 1))
        link.inject(
            0, control: makeAck(tag: tag, id: UInt16(view.message_id), digest: digest, flags: 4, start: 132))
        #expect(link.nodes[0].snapshot().acks_rejected == before + 2)
        #expect(link.transfer(0, view.id)?.outcome == CYRINX_SESSION_OUTCOME_NONE)
    }
}

/// Reliable delivery under every fault at once, across seeds.
@Suite struct CyrinxSessionReliableInvariantTests {
    @Test(.tags(.manySeeds)) func everySeedEndsInAConfirmedDeliveryOrAStatedFailure() throws {
        var outcomes: [UInt32: Int] = [:]
        for seed in testSeeds(150) {
            let run = try MessageChaos.run(seed: seed, messages: 2, reliable: true)
            #expect(run.violations.isEmpty, "seed \(seed): \(run.violations)")
            run.outcomes.forEach { outcomes[$0.key, default: 0] += $0.value }
        }
        #expect((outcomes[CYRINX_SESSION_OUTCOME_RECEIPT_CONFIRMED] ?? 0) > 0)
        print("reliable chaos: outcomes \(outcomes.sorted { $0.key < $1.key })")
    }

    /// The negative control: a third party that heard the association, the
    /// message id and the digest prefix forges a receipt once every segment
    /// was sent but before the receiver has them all. The engine accepts it
    /// (receipts are unauthenticated, contract section 6.4), and the
    /// invariant used above must report the false receipt.
    @Test func aForgedReceiptIsCaughtByTheInvariant() throws {
        let link = try MessageLink(seed: 81)
        #expect(link.establish())
        link.air.blockFaults = { _, count in [false] + Array(repeating: true, count: count - 1) }
        link.air.dropFrame = { _, bytes, bulk in !bulk && wireType(bytes) == 8 }
        let bytes = messageBytes(2000, seed: 81)
        let accepted = link.send(0, bytes, reliable: true)
        link.run(until: link.air.now + 100_000) {
            link.transfer(0, accepted.handle)?.state == CYRINX_SESSION_TRANSFER_AWAITING_RECEIPT.rawValue
        }
        #expect(link.falseReceipts(from: 0).isEmpty)
        let view = try #require(link.transfer(0, accepted.handle))
        let tag = link.nodes[0].snapshot().connection.tag
        link.inject(
            0, control: makeAck(tag: tag, id: UInt16(view.message_id), digest: digestPrefix(bytes), flags: 1))
        #expect(link.transfer(0, accepted.handle)?.outcome == confirmed)
        #expect(link.claimed[1].isEmpty)
        #expect(link.falseReceipts(from: 0).count == 1)
    }

    @Test func aGivenSeedGivesByteIdenticalTraces() throws {
        func traces(_ seed: UInt64) throws -> [[UInt8]] {
            try MessageChaos.run(seed: seed, messages: 2, reliable: true).link.nodes.map(\.trace)
        }
        #expect(try traces(12) == traces(12))
        #expect(try traces(12) != traces(13))
    }
}

/// Regressions for the first review of C3-22.
@Suite struct CyrinxSessionReliableReviewTests {
    @Test func aReceiptDecodedJustAfterTheTurnCameBackStillCounts() throws {
        let link = try MessageLink(seed: 6) { _, config in config.max_rounds = 1 }
        #expect(link.establish())
        link.air.faults.maxDelay = 2000  // within the 2,000-tick latency bound
        let sent = link.send(0, messageBytes(200, seed: 6), reliable: true)
        link.run(until: link.air.now + 200_000) { link.transfer(0, sent.handle)?.state == terminal }
        #expect(link.transfer(0, sent.handle)?.outcome == confirmed)
        #expect(link.falseReceipts(from: 0).isEmpty && link.claimed[1].count == 1)
    }

    @Test func owedAcknowledgementsAreBudgetedBeforeAResponderSpendsARound() throws {
        let link = try MessageLink(seed: 7) { node, config in
            config.turn_lease_ticks = 15360
            if node == 1 { config.max_rounds = 1 }
        }
        #expect(link.establish())
        var first = true
        link.air.blockFaults = { _, count in
            defer { first = false }
            return (0..<count).map { !(first && $0 == 0) }
        }
        link.send(0, messageBytes(44 * 248, seed: 7), reliable: true)
        let reply = link.send(1, [42], reliable: true)
        link.run(until: link.air.now + 800_000) { link.settled }
        #expect(link.transfer(1, reply.handle)?.outcome == confirmed)
        #expect(link.claimed[0] == [[42]])
    }

    /// A responder whose lease holds an announcement, a frame and a return
    /// (11,008 ticks: only when it owes no acknowledgement; 15,360: also
    /// when it owes one). `busy`: the initiator keeps reliable messages
    /// coming, so one is owed every turn.
    private func starvedReply(busy: Bool, lease: UInt64 = 15360) throws -> cyrinx_session_transfer_view_t? {
        let link = try MessageLink(seed: 11) { _, config in
            config.turn_lease_ticks = lease
            config.max_rounds = 3
        }
        #expect(link.establish())
        if lease == 11008 {
            // Its turns carry no frame while it owes an acknowledgement:
            // refused up front (#220), not accepted and then starved.
            #expect(
                link.send(1, [42], reliable: true).reason == CYRINX_SESSION_REASON_PROFILE_INVALID.rawValue)
            return nil
        }
        if busy {
            for index in 0..<4 {
                link.send(0, messageBytes(8 * 11 * 248, seed: UInt64(index)), reliable: true)
            }
        }
        let reply = link.send(1, [42], reliable: true)
        link.run(until: link.air.now + 600_000) { link.transfer(1, reply.handle)?.state == terminal }
        return link.transfer(1, reply.handle)
    }

    @Test func owedAcknowledgementsEveryTurnStillEndTheMessageWithinTheRoundLimit() throws {
        #expect(try starvedReply(busy: true, lease: 11008) == nil)
        // Rounds are counted at what a turn carries while it owes an
        // acknowledgement, so an admitted reply is not starved by a busy peer.
        let busy = try #require(try starvedReply(busy: true))
        #expect(busy.outcome == confirmed && busy.rounds <= 3)
        #expect(try starvedReply(busy: false)?.outcome == confirmed)
    }

    @Test func aRefusalBeforeEverySegmentWasSentEndsTheMessage() throws {
        let link = try MessageLink(seed: 8)
        #expect(link.establish())
        link.air.dropFrame = { _, bytes, bulk in !bulk && wireType(bytes) == 8 }
        let bytes = messageBytes(12 * 11 * 248, seed: 8)
        let sent = link.send(0, bytes, reliable: true)
        link.run(until: link.air.now + 30_000) { (link.transfer(0, sent.handle)?.state ?? 0) >= 2 }
        let view = try #require(link.transfer(0, sent.handle))
        let tag = link.nodes[0].snapshot().connection.tag
        link.inject(
            0, control: makeAck(tag: tag, id: UInt16(view.message_id), digest: digestPrefix(bytes), flags: 2))
        #expect(link.transfer(0, sent.handle)?.reason == CYRINX_SESSION_REASON_REMOTE_REFUSED.rawValue)
    }

    @Test func aReusedIdAfterOtherMessagesIsANewMessageNotACachedReceipt() throws {
        let link = try MessageLink(seed: 9)
        #expect(link.establish())
        let (tag, dir) = link.peerAddress(of: 1)
        let payload = messageBytes(300, seed: 9)
        for (id, reliable) in [(UInt16(1), true), (10000, false), (20000, false), (32767, false), (1, true)] {
            let announce = makeAnnounce(
                tag: tag, id: dir | id, length: 300, digest: digestPrefix(payload), reliable: reliable)
            link.inject(1, control: announce)
            link.inject(1, blocks: makeBlocks(tag: tag, id: dir | id, message: payload))
            link.drainMailboxes()
        }
        #expect(link.claimed[1].count == 5)
    }

    @Test func twoConfirmedSendsOfTheSameBytesNeedTwoDeliveries() throws {
        let link = try MessageLink(seed: 10)
        #expect(link.establish())
        let bytes = messageBytes(400, seed: 10)
        let genuine = link.send(0, bytes, reliable: true)
        link.run(until: link.air.now + 200_000) { link.transfer(0, genuine.handle)?.state == terminal }
        #expect(link.transfer(0, genuine.handle)?.outcome == confirmed && link.claimed[1] == [bytes])
        // The same bytes again; this time the receiver never completes it and
        // a third party forges the receipt.
        link.air.blockFaults = { _, count in [false] + Array(repeating: true, count: count - 1) }
        link.air.dropFrame = { _, frame, bulk in !bulk && wireType(frame) == 8 }
        let forged = link.send(0, bytes, reliable: true)
        link.run(until: link.air.now + 100_000) {
            link.transfer(0, forged.handle)?.state == CYRINX_SESSION_TRANSFER_AWAITING_RECEIPT.rawValue
        }
        let view = try #require(link.transfer(0, forged.handle))
        let tag = link.nodes[0].snapshot().connection.tag
        link.inject(
            0, control: makeAck(tag: tag, id: UInt16(view.message_id), digest: digestPrefix(bytes), flags: 1))
        #expect(link.transfer(0, forged.handle)?.outcome == confirmed && link.claimed[1].count == 1)
        #expect(link.falseReceipts(from: 0).count == 1)
    }
}
