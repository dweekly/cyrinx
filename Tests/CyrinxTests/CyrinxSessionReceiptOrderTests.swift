import CCyrinx
import Foundation
import Testing

private let terminal = CYRINX_SESSION_TRANSFER_TERMINAL.rawValue
private let confirmed = CYRINX_SESSION_OUTCOME_RECEIPT_CONFIRMED
private let (beaconType, ackType): (UInt8, UInt8) = (1, 8)
private let (closeType, returnType): (UInt8, UInt8) = (5, 6)
private let latency: UInt64 = 2000  // the default turn_latency_ticks

/// What the review of #255 left open (#205, #220): a receipt owed at a
/// graceful close reaches its sender whatever the decode delays, and a repair
/// the receiver asked for is not forgotten.
@Suite struct CyrinxSessionReceiptOrderTests {
    /// Control frames of one wire type from `node`, in order.
    private func frames(_ link: MessageLink, _ node: Int, _ type: UInt8) -> [VirtualAir.Frame] {
        link.air.frames.filter { $0.sender == node && $0.bulk == nil && wireType($0.bytes) == type }
    }

    private func disconnect(_ link: MessageLink, _ node: Int) {
        link.air.command(node, CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = link.connection[node] }
    }

    /// When the receiver disconnects: while it owes the receipt, while the
    /// receipt is on the air, at the tick it ends, or after that.
    enum Moment: CaseIterable { case owed, onTheAir, ending, sent }

    // MARK: Closing

    /// The receipt takes the whole decode bound and CLOSE none. CLOSE waits
    /// until the receipt can have been decoded, so the sender is confirmed.
    @Test(arguments: [0, 1], Moment.allCases)
    func closeDoesNotOvertakeTheReceipt(sender: Int, moment: Moment) throws {
        let link = try MessageLink(seed: 170 + UInt64(sender))
        #expect(link.establish())
        let (air, receiver) = (link.air, 1 - sender)
        air.deliveryOverride = { index, _ in
            let frame = air.frames[index]
            let slow = frame.sender == receiver && frame.bulk == nil && wireType(frame.bytes) == ackType
            return (frame.end + (slow ? latency : 0), false)
        }
        var asked = false
        air.afterEvent = { node in
            guard !asked, node == receiver,
                link.nodes[receiver].transfers().contains(where: {
                    $0.outcome == CYRINX_SESSION_OUTCOME_RECEIVED
                })
            else { return }
            let receipt = frames(link, receiver, ackType).last
            switch moment {
            case .owed: break
            case .onTheAir: guard let receipt, receipt.start <= air.now, air.now < receipt.end else { return }
            case .ending: guard let receipt, receipt.end <= air.now else { return }
            case .sent: guard let receipt, receipt.end < air.now else { return }
            }
            asked = true
            disconnect(link, receiver)
        }
        defer {
            air.afterEvent = { _ in }
            air.deliveryOverride = { _, _ in nil }
        }
        let bytes = messageBytes(2000, seed: 170)
        let sent = link.send(sender, bytes, reliable: true)
        link.run(until: air.now + 200_000) { link.transfer(sender, sent.handle)?.state == terminal }
        link.run(until: air.now + 60_000)
        #expect(asked)
        #expect(link.claimed[receiver] == [bytes])
        #expect(link.transfer(sender, sent.handle)?.outcome == confirmed)
        let close = try #require(frames(link, receiver, closeType).first)
        let receipt = try #require(frames(link, receiver, ackType).last)
        #expect(close.start > receipt.end + latency)
        let ended = link.nodes[sender].snapshot().connection
        #expect(ended.reason == CYRINX_SESSION_REASON_REMOTE_CLOSE.rawValue)
    }

    /// The shortest lease that still allows reliable messages. The responder
    /// has acknowledged once, and what is left of its lease holds one control
    /// frame, when it disconnects. If the message was decoded during that
    /// acknowledgement, its receipt is owed and takes the place; CLOSE
    /// follows in a later turn. With none owed (the control) it is CLOSE.
    @Test(arguments: [true, false])
    func oneControlFrameLeftCarriesTheReceipt(owed: Bool) throws {
        let link = try MessageLink(seed: 172) { _, config in config.turn_lease_ticks = 6656 }
        #expect(link.establish())
        let air = link.air
        air.deliveryOverride = { index, _ in
            let frame = air.frames[index]
            return (frame.end + (owed && frame.sender == 0 && frame.bulk != nil ? latency : 0), false)
        }
        var end: UInt64?
        air.afterEvent = { node in
            guard end == nil, node == 1, !link.nodes[1].transfers().isEmpty,
                link.nodes[1].transfers()[0].outcome == CYRINX_SESSION_OUTCOME_RECEIVED,
                let first = frames(link, 1, ackType).first, first.start <= air.now, air.now < first.end
            else { return }
            end = first.end
            disconnect(link, 1)
        }
        defer {
            air.afterEvent = { _ in }
            air.deliveryOverride = { _, _ in nil }
        }
        let sent = link.send(0, [9], reliable: true)
        #expect(sent.status == CYRINX_STATUS_OK)
        link.run(until: air.now + 200_000) {
            link.nodes[1].snapshot().connection.state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue
        }
        link.run(until: air.now + 20_000)
        let after = try #require(end)
        let types = air.frames.filter { $0.sender == 1 && $0.start >= after }.map { wireType($0.bytes) }
            .filter { $0 != beaconType }
        #expect(types == (owed ? [ackType, returnType, closeType] : [closeType]))
        let returned = frames(link, 1, returnType).filter { $0.start >= after }
        #expect(returned.allSatisfy { $0.bytes[1] & 1 == 1 }, "the return asks for another turn")
        #expect(link.claimed[1] == [[9]])
        #expect(link.transfer(0, sent.handle)?.outcome == confirmed)
        let ended = link.nodes[0].snapshot().connection
        #expect(ended.reason == CYRINX_SESSION_REASON_REMOTE_CLOSE.rawValue)
    }

    /// The initiator lends its own long lease, the responder caps it at its
    /// shorter one, and the receipt uses that up: not even a return fits. The
    /// close still waits for the turn the initiator must first reclaim, long
    /// after a plain close would have given up, and the peer is told.
    @Test func theCloseOutlastsAReclaimAfterTheReceipt() throws {
        let faults = AirFaults(airtime: 1800)
        let link = try MessageLink(seed: 173, faults: faults) { index, config in
            config.turn_lease_ticks = index == 0 ? 24_576 : 6656
        }
        #expect(link.establish())
        let air = link.air
        air.deliveryOverride = { index, _ in
            let frame = air.frames[index]
            return (frame.end + (frame.sender == 0 && frame.bulk != nil ? latency : 0), false)
        }
        var asked = false
        air.afterEvent = { node in
            guard !asked, node == 1,
                link.nodes[1].transfers().contains(where: { $0.outcome == CYRINX_SESSION_OUTCOME_RECEIVED })
            else { return }
            asked = true
            disconnect(link, 1)
        }
        defer {
            air.afterEvent = { _ in }
            air.deliveryOverride = { _, _ in nil }
        }
        let sent = link.send(0, [9], reliable: true)
        link.run(until: air.now + 80_000)
        #expect(asked)
        #expect(link.transfer(0, sent.handle)?.outcome == confirmed)
        #expect(frames(link, 1, closeType).count == 1)
        let ended = link.nodes[0].snapshot().connection
        #expect(ended.reason == CYRINX_SESSION_REASON_REMOTE_CLOSE.rawValue)
    }

    /// A responder waits inside its lease to send CLOSE. A late duplicate
    /// callback at the very tick it is due must not cancel the wakeup.
    @Test func aStaleCallbackDoesNotCancelTheWaitingClose() throws {
        let link = try MessageLink(seed: 174)
        #expect(link.establish())
        let air = link.air
        var due: UInt64?
        air.afterEvent = { node in
            guard due == nil, node == 1,
                link.nodes[1].transfers().contains(where: { $0.outcome == CYRINX_SESSION_OUTCOME_RECEIVED }),
                let receipt = frames(link, 1, ackType).last, air.now < receipt.end
            else { return }
            due = receipt.end + latency + 1
            var stale = SessionEngine.emptyInput(CYRINX_SESSION_INPUT_TX_DONE)
            stale.epoch = link.nodes[1].snapshot().epoch
            stale.token = 1  // a transmission long over
            air.schedule(at: receipt.end + latency + 1, node: 1, event: .input(stale), first: true)
            disconnect(link, 1)
        }
        defer { air.afterEvent = { _ in } }
        _ = link.send(0, [9], reliable: true)
        link.run(until: air.now + 80_000)
        #expect(try frames(link, 1, closeType).map(\.start) == [#require(due)])
    }

    // MARK: Repairs

    /// One block per frame and one frame per turn, so every round carries
    /// exactly one segment and the order of repairs shows on the air.
    private func oneSegmentRounds(
        _ rounds: UInt32, segments count: Int = 2, dropData: Set<Int>, dropAcks: Set<Int>,
        slowAcks: Set<Int> = [], slowData: Int? = nil, owingReceipts: Bool = false
    ) throws -> (outcome: UInt32?, segments: [Int]) {
        let link = try MessageLink(seed: 180) { node, config in
            config.frames_per_turn = 1
            config.max_rounds = rounds
            if owingReceipts {
                config.text_max_bytes = UInt32(CYRINX_SESSION_TEXT_MAX)
                config.text_airtime_ticks = 1500
                if node == 0 { config.association_flags |= CYRINX_SESSION_BUNDLE }
            }
        }
        #expect(link.establish())
        let air = link.air
        func isAck(_ frame: VirtualAir.Frame) -> Bool {
            frame.sender == 1 && frame.bulk == nil && wireType(frame.bytes) == ackType
        }
        air.deliveryOverride = { index, _ in
            let slow = isAck(air.frames[index]) && slowAcks.contains(air.frames[...index].filter(isAck).count)
            let late =
                air.frames[index].bulk != nil
                && air.frames[...index].filter { $0.bulk != nil }.count == slowData
            return (air.frames[index].end + (slow || late ? latency : 0), false)
        }
        var (data, acks) = (0, 0)
        air.dropFrame = { sender, bytes, bulk in
            if sender == 0 && bulk {
                data += 1
                return dropData.contains(data)
            }
            guard sender == 1, !bulk, wireType(bytes) == ackType else { return false }
            acks += 1
            return dropAcks.contains(acks)
        }
        // A text decoded during each announcement: its receipt is owed when that has played.
        let peer = link.peerAddress(of: 0)
        var texts: UInt16 = 0
        air.afterEvent = { node in
            guard owingReceipts, node == 0, frames(link, 0, 7).count > Int(texts) else { return }
            texts += 1
            link.inject(0, control: makeText(tag: peer.tag, id: peer.direction | (0x100 + texts), [1]))
        }
        defer {
            air.afterEvent = { _ in }
            air.deliveryOverride = { _, _ in nil }
            air.dropFrame = { _, _, _ in false }
        }
        let oneBlock = BulkGeometry(profile: 14, blockBytes: 256, blocks: 1)
        let sent = link.send(0, messageBytes(count * 248, seed: 181), geometry: oneBlock, reliable: true)
        #expect(sent.status == CYRINX_STATUS_OK)
        link.run(until: air.now + 400_000) { link.transfer(0, sent.handle)?.state == terminal }
        // Bytes 6 and 7 of a data block are its segment index.
        let segments = air.frames.filter { $0.sender == 0 && $0.bulk != nil }
            .map { Int($0.bytes[6]) << 8 | Int($0.bytes[7]) }
        return (link.transfer(0, sent.handle)?.outcome, segments)
    }

    /// Round 1 loses segment 0 and the receiver says so; round 2 sends
    /// segment 1, never sent before, and its acknowledgement is lost. Round 3
    /// still knows that segment 0 is missing.
    @Test func aKnownRepairOutlivesALostAcknowledgement() throws {
        let run = try oneSegmentRounds(3, dropData: [1], dropAcks: [2])
        #expect(run.segments == [0, 1, 0])
        #expect(run.outcome == confirmed)
    }

    /// The control: with no acknowledgement at all nothing is known to be
    /// missing, and round 3 only asks again.
    @Test func withoutFeedbackNothingIsRepaired() throws {
        let run = try oneSegmentRounds(3, dropData: [1], dropAcks: [1, 2])
        #expect(run.segments == [0, 1])
        #expect(run.outcome == CYRINX_SESSION_OUTCOME_PARTIAL)
    }

    /// Both segments are missing and the turn has room for one: the refill
    /// sends segment 0. The next round sends the one that did not fit, not
    /// segment 0 again.
    @Test func aRepairThatDidNotFitGoesNext() throws {
        let run = try oneSegmentRounds(4, dropData: [1, 2], dropAcks: [1, 3], slowAcks: [2])
        #expect(run.segments == [0, 1, 0, 1])
        #expect(run.outcome == confirmed)
    }

    /// The same while a receipt is owed: a bundle of it and the turn does not
    /// hand the turn over before the refill.
    @Test func aReceiptOwedDoesNotDisplaceTheRefill() throws {
        let run = try oneSegmentRounds(
            4, dropData: [1, 2], dropAcks: [1, 3], slowAcks: [2], owingReceipts: true)
        #expect(run.segments == [0, 1, 0, 1])
        #expect(run.outcome == confirmed)
    }

    /// One acknowledgement asks for each repair once. Segment 0 is sent again
    /// only if a newer one still misses it, so round 5 only asks.
    @Test func anOldAcknowledgementDoesNotAskTwice() throws {
        let run = try oneSegmentRounds(5, dropData: [1, 2], dropAcks: [1, 3, 4], slowAcks: [2])
        #expect(run.segments == [0, 1, 0, 1])
        #expect(run.outcome == confirmed)
    }

    /// Segment 0 arrives just after round 1 was acknowledged without it, and
    /// round 2 loses segment 1. The acknowledgement of segment 0 arrives
    /// during round 3's announcement: the last round sends segment 1, not
    /// the repair it had planned.
    @Test func aLateAcknowledgementReplacesTheRepairItConfirms() throws {
        let run = try oneSegmentRounds(3, dropData: [2], dropAcks: [], slowAcks: [2], slowData: 1)
        #expect(run.segments == [0, 1, 1])
        #expect(run.outcome == confirmed)
    }

    /// Repairs take turns: with room for one per round and the repairs of 0,
    /// 1 and 2 lost, segment 3 does not wait while those are sent again.
    @Test func repairsTakeTurns() throws {
        let run = try oneSegmentRounds(12, segments: 4, dropData: Set(1...7), dropAcks: [])
        #expect(run.segments == [0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2])
        #expect(run.outcome == confirmed)
    }

    /// The same when every acknowledgement arrives during the next round's
    /// announcement: the plan it replaces does not use up a turn.
    @Test func aReplacedPlanDoesNotSkipARepair() throws {
        let run = try oneSegmentRounds(
            8, segments: 4, dropData: Set(1...7), dropAcks: [1, 2, 3], slowAcks: Set(4...8))
        #expect(run.segments == [0, 1, 2, 3, 0, 1, 2, 3])
    }

    /// Must keep working: an acknowledgement for round 1 arrives while round
    /// 2 is under way, and round 2's segment and acknowledgement are lost.
    /// Nothing is listed as displaced, yet round 3 sends the segment that
    /// was never acknowledged.
    @Test func anUnacknowledgedSegmentIsStillSentWhenNothingWasDisplaced() throws {
        let run = try oneSegmentRounds(3, dropData: [2], dropAcks: [2], slowAcks: [1])
        #expect(run.segments == [0, 1, 1])
        #expect(run.outcome == confirmed)
    }
}
