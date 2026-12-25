import CCyrinx
import Foundation
import Testing

private let terminal = CYRINX_SESSION_TRANSFER_TERMINAL.rawValue
private let confirmed = CYRINX_SESSION_OUTCOME_RECEIPT_CONFIRMED
private let unconfirmed = CYRINX_SESSION_OUTCOME_UNCONFIRMED
private let failed = CYRINX_SESSION_OUTCOME_FAILED
private let partial = CYRINX_SESSION_OUTCOME_PARTIAL
private let ackType: UInt8 = 8
private let (grantType, returnType): (UInt8, UInt8) = (4, 6)
private let latency: UInt64 = 2000  // the default turn_latency_ticks

private let oneBlock = BulkGeometry(profile: 14, blockBytes: 256, blocks: 1)

private func received(_ link: MessageLink, _ node: Int) -> Bool {
    link.nodes[node].transfers().contains { $0.outcome == CYRINX_SESSION_OUTCOME_RECEIVED }
}

private func deliver(_ bytes: [UInt8], to node: Int, at tick: UInt64, _ link: MessageLink) {
    let epoch = link.nodes[node].snapshot().epoch
    link.air.schedule(at: tick, node: node, event: .deliver(bytes, epoch: epoch, airtime: 0))
}

/// "Failed" and "partial" need proof (#220): an acknowledgement the receiver
/// composed after every data frame must have been decoded, and that still
/// misses a segment. Anything less ends a message sent in full unconfirmed.
@Suite struct CyrinxSessionLossProofTests {
    /// What the sender reported, and whether the receiver admitted the message.
    private struct Ending {
        var outcome: UInt32?
        var reason: UInt32?
        var received: Bool
    }

    private static func isAck(_ frame: VirtualAir.Frame, from node: Int) -> Bool {
        frame.sender == node && frame.bulk == nil && wireType(frame.bytes) == ackType
    }

    /// One message, by default of one-block frames, from `sender`, run until it ends.
    private func send(
        from sender: Int, segments: Int = 1, geometry: BulkGeometry = oneBlock, rounds: UInt32,
        receiverTimeout: UInt64 = 90_000, seed: UInt64 = 190, speaking: Bool = false,
        _ setUp: (MessageLink) -> Void
    ) throws -> Ending {
        let link = try MessageLink(seed: seed) { node, config in
            config.max_rounds = rounds
            if speaking {
                withTexts(&config)
                config.association_flags |= CYRINX_SESSION_SPEAK_UP
            }
            if node != sender {
                config.link_timeout_ticks = receiverTimeout
                config.reassembly_timeout_ticks = receiverTimeout
            }
        }
        #expect(link.establish())
        link.run(until: link.air.now + 30_000)  // both know their timing; no acceptance is in the air
        setUp(link)
        defer {
            link.air.deliveryOverride = { _, _ in nil }
            link.air.dropFrame = { _, _, _ in false }
            link.air.holdBack = { _, _, _ in 0 }
            link.air.tamper = { _, _ in }
            link.air.afterEvent = { _ in }
        }
        let bytes = messageBytes(segments * geometry.segmentBytes, seed: seed)
        let sent = link.send(sender, bytes, geometry: geometry, reliable: true)
        #expect(sent.status == CYRINX_STATUS_OK)
        link.run(until: link.air.now + 600_000) { link.transfer(sender, sent.handle)?.state == terminal }
        let view = link.transfer(sender, sent.handle)
        link.run(until: link.air.now + 20_000)
        return Ending(outcome: view?.outcome, reason: view?.reason, received: received(link, 1 - sender))
    }

    /// Control bytes with their checksum made right again.
    private func resealed(_ bytes: [UInt8]) -> [UInt8] {
        let body = bytes.dropLast(2)
        let crc = sessionCRC16([0, 0] + body)
        return body + [UInt8(crc >> 8), UInt8(crc & 0xFF)]
    }

    // MARK: Really lost: still reported

    /// Every data frame is lost and the acknowledgements arrive. The last
    /// round only asks, and its answer says that nothing was held.
    @Test(arguments: [0, 1])
    func aMessageThatWasLostIsReportedFailed(sender: Int) throws {
        let ending = try send(from: sender, rounds: 3) { link in
            link.air.dropFrame = { _, _, bulk in bulk }
        }
        #expect(!ending.received)
        #expect(ending.outcome == failed)
        #expect(ending.reason == CYRINX_SESSION_REASON_RETRIES_EXHAUSTED.rawValue)
    }

    /// The same answers, marked as sent early, prove nothing.
    @Test(arguments: [0, 1])
    func earlyListsProveNoLoss(sender: Int) throws {
        let ending = try send(from: sender, rounds: 3) { link in
            link.air.dropFrame = { [unowned link] from, bytes, bulk in
                guard !bulk, from != sender, wireType(bytes) == ackType else { return bulk }
                var early = bytes
                early[8] |= 0x08
                let (node, air) = (link.air.nodes[sender], link.air)
                air.schedule(
                    at: air.now, node: sender,
                    event: .deliver(early.recrc(), epoch: node.snapshot().epoch, airtime: 1_130))
                return true
            }
        }
        #expect(!ending.received && ending.outcome == unconfirmed)
    }

    /// The same with the first of two segments always lost: partial.
    @Test(arguments: [0, 1])
    func aMessageHalfOfWhichWasLostIsReportedPartial(sender: Int) throws {
        let ending = try send(from: sender, segments: 2, rounds: 3) { link in
            link.air.dropFrame = { _, bytes, bulk in bulk && bytes[7] == 0 }
        }
        #expect(!ending.received)
        #expect(ending.outcome == partial)
    }

    /// The answer that proves the loss takes the whole decode bound, and the
    /// return after it none, so another grant goes out first. The proof
    /// rests on the earlier one and stands.
    @Test func aNewerGrantDoesNotDiscardTheProof() throws {
        var acks = 0
        let ending = try send(from: 0, rounds: 2) { link in
            let air = link.air
            air.dropFrame = { from, bytes, bulk in
                guard !bulk else { return true }
                guard from == 1, wireType(bytes) == ackType else { return false }
                acks += 1
                return acks != 2  // the answers to later grants would prove it too
            }
            air.deliveryOverride = { index, _ in
                let slow = Self.isAck(air.frames[index], from: 1)
                return (air.frames[index].end + (slow ? latency : 0), false)
            }
        }
        #expect(acks >= 2 && !ending.received)
        #expect(ending.outcome == failed)
    }

    // MARK: Delivered, or perhaps: unconfirmed

    /// The receiver acknowledges while the last frame is still in its
    /// decoder, then decodes it; its receipt is lost. The acknowledgement
    /// came after the frame and names it missing, but it is no evidence.
    @Test(arguments: [0, 1])
    func anAcknowledgementComposedBeforeTheDecodeIsNoEvidence(sender: Int) throws {
        var early = 0
        let ending = try send(from: sender, rounds: 1) { link in
            let air = link.air
            air.deliveryOverride = { index, _ in
                (air.frames[index].end + (air.frames[index].bulk != nil ? latency : 0), false)
            }
            air.dropFrame = { from, bytes, bulk in
                guard from != sender, !bulk, wireType(bytes) == ackType else { return false }
                if bytes[8] & 1 != 0 { return true }  // the receipt
                early += 1
                return false
            }
        }
        #expect(early > 0 && ending.received)
        #expect(ending.outcome == unconfirmed)
    }

    /// The early acknowledgement takes the whole decode bound while the
    /// return after it takes none: it arrives after a second grant, itself
    /// sent once the data must have been decoded. It is still the old one.
    @Test func anOldAcknowledgementAfterANewerGrantIsNoEvidence() throws {
        var arrivals: [UInt64] = []
        var grants: [UInt64] = []
        let ending = try send(from: 0, rounds: 1) { link in
            let air = link.air
            air.deliveryOverride = { index, _ in
                let frame = air.frames[index]
                let slow = frame.bulk != nil || Self.isAck(frame, from: 1)
                if Self.isAck(frame, from: 1) { arrivals.append(frame.end + latency) }
                return (frame.end + (slow ? latency : 0), false)
            }
            air.dropFrame = { from, bytes, bulk in
                if from == 0, !bulk, wireType(bytes) == 4 { grants.append(air.now) }
                return from == 1 && !bulk && wireType(bytes) == ackType && bytes[8] & 1 != 0
            }
        }
        #expect(ending.received)
        let arrival = try #require(arrivals.first)
        #expect(grants.filter { $0 < arrival }.count >= 2, "a second grant went out before it arrived")
        #expect(ending.outcome == unconfirmed)
    }

    /// The link holds the acknowledgement back (it senses a carrier) until
    /// the initiator has reclaimed the turn and granted another. It plays
    /// in that later turn, with what the receiver knew in the first.
    @Test func anAcknowledgementHeldPastAReclaimIsNoEvidence() throws {
        var held = false
        var reclaimed: UInt64 = 0
        let ending = try send(from: 0, rounds: 1) { link in
            let air = link.air
            air.deliveryOverride = { index, _ in
                (air.frames[index].end + (air.frames[index].bulk != nil ? latency : 0), false)
            }
            air.holdBack = { from, bytes, bulk in
                guard from == 1, !bulk, wireType(bytes) == ackType, !held else { return 0 }
                held = true
                return 33_000  // more than the lease and two latency bounds
            }
            air.dropFrame = { from, bytes, bulk in
                reclaimed = link.nodes[0].snapshot().turns_reclaimed
                return from == 1 && !bulk && wireType(bytes) == ackType && bytes[8] & 1 != 0
            }
        }
        #expect(held && reclaimed > 0 && ending.received)
        #expect(ending.outcome == unconfirmed)
    }

    /// The connection times out while the only frame, held back by the
    /// link, is still playing. The receiver decodes it all the same.
    @Test func aFrameStillPlayingAtTheTimeoutMayArrive() throws {
        let ending = try send(from: 0, rounds: 3, receiverTimeout: 200_000) { link in
            link.air.holdBack = { _, _, bulk in bulk ? 86_000 : 0 }
        }
        #expect(ending.reason == CYRINX_SESSION_REASON_CONNECTION_ENDED.rawValue)
        #expect(ending.received)
        #expect(ending.outcome == unconfirmed)
    }

    /// Every segment was acknowledged at some time and the receipt never
    /// came: nothing is known to be missing, whether the claim for the last
    /// one came before the proof that it was missing or after it.
    @Test(arguments: [1, 2])
    func aFullyAcknowledgedMessageIsNotReportedLost(claimed: Int) throws {
        var acks = 0
        let ending = try send(from: 0, segments: 2, rounds: 3) { link in
            link.air.dropFrame = { from, bytes, bulk in
                if from == 0 { return bulk && bytes[7] == 1 }
                guard !bulk, wireType(bytes) == ackType else { return false }
                acks += 1
                guard acks == claimed else { return false }
                var other = bytes
                other[11] = 1  // the first missing segment, held
                deliver(resealed(other), to: 0, at: link.air.now + 1, link)
                return false
            }
        }
        #expect(acks >= 2)
        #expect(ending.outcome == unconfirmed)
    }

    /// Of an acknowledgement in fragments only the one that names no gap
    /// arrives. The other might have named one; what arrived does not.
    @Test func aFragmentWithoutAGapIsNoEvidence() throws {
        var acks = 0
        let ending = try send(from: 0, segments: 25, geometry: .desk14, rounds: 3) { link in
            link.air.tamper = { _, delivery in
                for block in 0..<delivery.valid.count where delivery.bytes[block * 256 + 7] == 24 {
                    delivery.valid[block] = 0
                }
            }
            link.air.dropFrame = { from, bytes, bulk in
                guard from == 1, !bulk, wireType(bytes) == ackType else { return false }
                acks += 1
                let fragment = Array(bytes[0..<8]) + [0, 0, 0, 0xFF, 0xFF, 0xFF, 0, 0]
                deliver(resealed(fragment), to: 0, at: link.air.now, link)
                return true
            }
        }
        #expect(acks >= 2 && !ending.received)
        #expect(ending.outcome == unconfirmed)
    }

    /// An acknowledgement that proved a gap is decoded once more while the
    /// repair it asked for is on the air. The repair arrives and its receipt
    /// is lost: the second copy proves nothing about the repair.
    @Test func aCopyDecodedDuringTheRepairIsNoEvidence() throws {
        var acks: [[UInt8]] = []
        var copied = false
        let ending = try send(from: 0, rounds: 3) { link in
            let air = link.air
            var frames = 0
            air.dropFrame = { from, bytes, bulk in
                if bulk {
                    frames += 1
                    return frames == 1
                }
                guard from == 1, wireType(bytes) == ackType else { return false }
                acks.append(bytes)
                return acks.count == 1 || bytes[8] & 1 != 0  // unheard, so round 2 asks; and the receipt
            }
            air.holdBack = { from, _, bulk in
                if from == 0, bulk, acks.count == 2 {
                    copied = true
                    deliver(acks[1], to: 0, at: air.now + 200, link)
                }
                return 0
            }
        }
        #expect(copied && ending.received)
        #expect(ending.outcome == unconfirmed)
    }

}

/// The same rule over many schedules, and the turn-number limit it rests on.
@Suite struct CyrinxSessionLossProofScheduleTests {
    /// Random loss, reordering inside the decode bound and channel waits long
    /// enough to outlast a lease: a message the receiver admitted is never
    /// reported failed or partial. Every outcome occurs, so none of this
    /// holds for want of cases.
    @Test(.tags(.manySeeds))
    func noDeliveredMessageIsReportedLost() throws {
        var counts: [UInt32: Int] = [:]
        var refused = 0
        for seed in testSeeds(2000) {
            let sender = Int(seed % 2)
            var random = TestRandom(state: seed &* 0x9E37_79B9_7F4A_7C15)
            let link = try MessageLink(
                seed: seed, faults: AirFaults(duplicatePerMille: 50, maxDelay: latency)
            ) { _, config in
                config.max_rounds = 1 + UInt32(seed / 2 % 4)
                config.frames_per_turn = 2
            }
            #expect(link.establish())
            link.air.faults.lossPerMille = 150 + 100 * (seed % 3)
            link.air.holdBack = { _, _, _ in
                switch random.below(20) {
                case 0: return random.below(40_000)
                case 1...4: return random.below(3000)
                default: return 0
                }
            }
            let bytes = messageBytes((1 + Int(seed % 3)) * oneBlock.segmentBytes, seed: seed)
            let sent = link.send(sender, bytes, geometry: oneBlock, reliable: true)
            guard sent.status == CYRINX_STATUS_OK else {
                refused += 1  // more segments than its rounds can carry
                continue
            }
            link.run(until: link.air.now + 600_000) {
                link.transfer(sender, sent.handle)?.state == terminal
            }
            let view = link.transfer(sender, sent.handle)
            #expect(view?.state == terminal, "seed \(seed) ended")
            let outcome = view?.outcome ?? 0
            link.run(until: link.air.now + 60_000)  // longer than any hold, airtime and delay
            counts[outcome, default: 0] += 1
            if outcome == failed || outcome == partial {
                #expect(!received(link, 1 - sender), "seed \(seed): outcome \(outcome), yet it arrived")
            }
        }
        print("loss proof outcomes: \(counts.sorted { $0.key < $1.key }), refused \(refused)")
        #expect(refused * 5 < counts.values.reduce(0, +))
        #expect([confirmed, partial, failed, unconfirmed].allSatisfy { counts[$0, default: 0] > 0 })
    }

    // MARK: The turn number

    /// A responder tells newer turn numbers from older over 127. An initiator
    /// that reclaimed as many turns since the last return ends the connection. Acknowledgements and receipts still arrive; they do not count.
    @Test func aRunOfUnansweredTurnsEndsBeforeItsNumberRepeats() throws {
        let link = try MessageLink(seed: 195)
        #expect(link.establish())
        link.run(until: link.air.now + 30_000)
        let before = link.nodes[0].snapshot().turns_reclaimed
        link.air.dropFrame = { from, bytes, bulk in from == 1 && !bulk && wireType(bytes) == returnType }
        defer { link.air.dropFrame = { _, _, _ in false } }
        var waiting: UInt64?
        var receipts = 0
        link.run(until: link.air.now + 20_000_000) {
            if let id = waiting, link.transfer(0, id)?.state == terminal {
                receipts += link.transfer(0, id)?.outcome == confirmed ? 1 : 0
                waiting = nil
            }
            if waiting == nil {
                let sent = link.send(0, [7], geometry: oneBlock, reliable: true)
                waiting = sent.status == CYRINX_STATUS_OK ? sent.handle : nil
            }
            return link.nodes[0].snapshot().connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue
        }
        let end = link.nodes[0].snapshot()
        #expect(receipts > 50, "the peer was heard all along")
        #expect(end.connection.reason == CYRINX_SESSION_REASON_LINK_TIMEOUT.rawValue)
        #expect(end.turns_reclaimed - before == 127)
    }

    /// One-tick frames again. A return is held back while the initiator
    /// reclaims up to 253 turns, and is decoded, if its bound allows, just
    /// as the responder holds a later turn of the same number. It never
    /// passes for the return of that one.
    @Test(arguments: [60, 126, 253])
    func aHeldReturnNeverEndsALaterTurn(turns: UInt64) throws {
        let link = try MessageLink(seed: 197, faults: AirFaults(airtime: 1)) { _, config in
            config.control_airtime_ticks = 1
            config.idle_poll_ticks = 1
            config.turn_lease_ticks = 256
            config.link_timeout_ticks = 10_000_000
        }
        #expect(link.establish())
        let air = link.air
        // One unanswered turn: the grant, its lease, two bounds and a tick.
        let cycle: UInt64 = 1 + 256 + 2 * latency + 1
        var held: (bytes: [UInt8], end: UInt64)?
        air.holdBack = { from, bytes, bulk in
            guard from == 1, !bulk, wireType(bytes) == returnType else { return 0 }
            guard let first = held else {
                held = (bytes, air.now + turns * cycle + 11)
                return turns * cycle + 10
            }
            guard bytes[13] == first.bytes[13], air.now > first.end, air.now < first.end + latency else {
                return 0
            }
            deliver(first.bytes, to: 0, at: air.now + 1, link)
            return 100
        }
        var (granted, wrong) = (false, 0)
        var reclaimed = link.nodes[0].snapshot().turns_reclaimed
        air.afterEvent = { node in
            guard node == 0 else { return }
            let now = link.nodes[0].snapshot()
            let remote = now.connection.turn == CYRINX_SESSION_TURN_REMOTE
            if granted, now.connection.turn == CYRINX_SESSION_TURN_LOCAL, now.turns_reclaimed == reclaimed {
                let grant = air.frames.last { $0.sender == 0 && wireType($0.bytes) == grantType }
                let back = air.frames.last {
                    $0.sender == 1 && wireType($0.bytes) == returnType && $0.end <= air.now
                }
                wrong += (back?.start ?? 0) < (grant?.end ?? 0) ? 1 : 0
            }
            (granted, reclaimed) = (remote, now.turns_reclaimed)
        }
        defer {
            air.afterEvent = { _ in }
            air.holdBack = { _, _, _ in 0 }
        }
        link.run(until: air.now + (turns + 3) * cycle)
        #expect(held != nil && wrong == 0)
    }

    /// Frames so short that hundreds of turns fit in one decode bound: a
    /// grant and the 127th after it, which the responder could no longer
    /// tell apart from an older one, are still further apart than that.
    @Test func turnNumbersDoNotRepeatWithinTheDecodeBound() throws {
        let link = try MessageLink(seed: 196, faults: AirFaults(airtime: 1)) { _, config in
            config.control_airtime_ticks = 1
            config.idle_poll_ticks = 1
        }
        #expect(link.establish())
        link.run(until: link.air.now + 60_000)
        let grants = link.air.frames.filter { $0.sender == 0 && wireType($0.bytes) == grantType }
        #expect(grants.count > 600)
        let spans = zip(grants, grants.dropFirst(127)).map { $1.start - $0.end }
        #expect(spans.allSatisfy { $0 > latency }, "shortest \(spans.min() ?? 0)")
    }
}

/// What an early take-back (`CYRINX_SESSION_SPEAK_UP`) must leave as it was.
extension CyrinxSessionLossProofTests {
    /// The initiator took its turn back early, just before the responder's
    /// announcement, held up, arrives. A list of what is missing could name
    /// parts on their way, and seem to answer a later handover if it was
    /// held up itself: so it is marked early.
    @Test func anEarlyTakeBackMarksItsList() throws {
        var (held, own): (Bool, UInt64?) = (false, nil)
        var types: [UInt8] = []
        var lists: [UInt8] = []
        let ending = try send(from: 1, segments: 2, rounds: 3, speaking: true) { link in
            let before = link.nodes[0].snapshot().turns_reclaimed
            link.air.afterEvent = { [unowned link] _ in
                guard own == nil, held else { return }
                own = 0
                own = link.send(0, messageBytes(900, seed: 5), geometry: oneBlock, reliable: true).handle
            }
            link.air.holdBack = { from, bytes, bulk in
                if from == 0, held, link.nodes[0].snapshot().turns_reclaimed > before {
                    types.append(bulk ? 0 : wireType(bytes))
                    if !bulk, wireType(bytes) == ackType { lists.append(bytes[8]) }
                    return types.count == 1 ? 4_500 : 0
                }
                guard from == 1, !bulk, wireType(bytes) != returnType, !held else { return 0 }
                held = true
                return 4_500
            }
        }
        #expect(types.prefix(2) == [7, ackType], "\(types.prefix(8))")
        #expect(lists.first.map { $0 & 0x08 } == 0x08, "\(lists)")
        #expect(ending.received && ending.outcome == confirmed)
    }

    /// The initiator holds half a message when the turn does not come back.
    /// It takes the turn back early and says what is missing at once, so that
    /// the sender does not spend round after round on asking.
    @Test func halfAMessageIsListedSoon() throws {
        var (blocks, lost): (Int, UInt64?) = (0, nil)
        var first: (at: UInt64, type: UInt8)?
        let ending = try send(from: 1, segments: 2, rounds: 2, speaking: true) { link in
            link.air.dropFrame = { from, bytes, bulk in
                if from == 0, lost != nil, first == nil { first = (link.air.now, wireType(bytes)) }
                if bulk { blocks += 1 }
                if bulk { return blocks == 2 }
                guard from == 1, blocks == 2, wireType(bytes) == returnType, lost == nil else { return false }
                lost = link.air.now
                return true
            }
        }
        let (at, next) = (try #require(lost), try #require(first))
        #expect(next.at < at + 8_000 && next.type == ackType, "\(at) \(next)")
        #expect(ending.received && ending.outcome == confirmed)
    }

    /// The same, but the responder's return gets through before the initiator speaks: nothing more of
    /// that turn can follow, so the list of what is missing goes out at once, not a turn later.
    @Test func aLateReturnReleasesTheList() throws {
        var (held, blocks) = (false, 0)
        var own: UInt64?
        var types: [UInt8] = []
        let ending = try send(from: 1, segments: 2, rounds: 2, speaking: true) { link in
            let before = link.nodes[0].snapshot().turns_reclaimed
            link.air.afterEvent = { [unowned link] _ in
                guard own == nil, held else { return }
                own = 0
                own = link.send(0, messageBytes(900, seed: 5), geometry: oneBlock, reliable: true).handle
            }
            link.air.dropFrame = { from, _, bulk in
                if from == 1, bulk { blocks += 1 }
                return from == 1 && bulk && blocks == 2
            }
            link.air.holdBack = { from, bytes, bulk in
                if from == 0, held, link.nodes[0].snapshot().turns_reclaimed > before {
                    types.append(bulk ? 0 : wireType(bytes))
                    return types.count == 1 ? 16_000 : 0
                }
                guard from == 1, !bulk, wireType(bytes) != returnType, !held else { return 0 }
                held = true
                return 4_500
            }
        }
        #expect(types.prefix(2) == [7, ackType], "\(types.prefix(8))")
        #expect(ending.received && ending.outcome == confirmed)
    }

    /// The rounds are spent, and the responder has one more turn for its
    /// receipt, which waits for a quiet channel. It is not taken back early:
    /// the message would be given up although its receipt comes.
    @Test func theTurnForAReceiptIsNotCutShort() throws {
        var answers = 0
        let ending = try send(from: 0, rounds: 1, speaking: true) { link in
            let air = link.air
            // Read only after the responder has handed back its first turn.
            air.deliveryOverride = { index, _ in
                (air.frames[index].end + (air.frames[index].bulk != nil ? 3_000 : 0), false)
            }
            air.holdBack = { from, bytes, bulk in
                guard from == 1, !bulk, wireType(bytes) == ackType else { return 0 }
                answers += 1
                return answers == 2 ? 7_000 : 0
            }
        }
        #expect(answers > 1 && ending.received && ending.outcome == confirmed)
    }

    /// The responder's announcement waits for a quiet channel. Hearing
    /// nothing, the initiator takes the turn back and lends it again. The
    /// message still goes out in the only round it has.
    @Test func aTurnLentAgainKeepsItsPlan() throws {
        var (held, grants): (Bool, Int) = (false, 0)
        let ending = try send(from: 1, segments: 2, rounds: 1, speaking: true) { link in
            link.air.holdBack = { from, bytes, bulk in
                if from == 0, !bulk, wireType(bytes) == grantType, held { grants += 1 }
                guard from == 1, !bulk, wireType(bytes) != returnType, !held else { return 0 }
                held = true
                return 6_500
            }
        }
        #expect(held && grants > 0 && ending.received)
        #expect(ending.outcome == confirmed)
    }

    /// Nothing but announcements gets through for longer than the receiver waits for a new block. They
    /// show that the sender is still trying, so the message is not given up.
    @Test func repeatedAnnouncementsKeepAMessageAlive() throws {
        let link = try MessageLink(seed: 191) { _, config in
            config.reassembly_timeout_ticks = 30_000
        }
        #expect(link.establish())
        let until = link.air.now + 50_000
        link.air.dropFrame = { from, bytes, bulk in
            link.air.now < until && (bulk || (from == 1 && wireType(bytes) == ackType))
        }
        defer { link.air.dropFrame = { _, _, _ in false } }
        let sent = link.send(0, messageBytes(200, seed: 3), geometry: oneBlock, reliable: true)
        link.run(until: link.air.now + 300_000) { link.transfer(0, sent.handle)?.state == terminal }
        #expect(link.air.now > until && received(link, 1))
        #expect(link.transfer(0, sent.handle)?.outcome == confirmed)
    }

    /// They do not keep the receiver's one buffer without end: it counts
    /// them against its own rounds, here fewer than the sender's.
    @Test func repeatedAnnouncementsRunOut() throws {
        let link = try MessageLink(seed: 193) { node, config in
            config.reassembly_timeout_ticks = 15_000
            config.max_rounds = node == 0 ? 16 : 3
        }
        #expect(link.establish())
        link.air.dropFrame = { _, _, bulk in bulk }
        defer { link.air.dropFrame = { _, _, _ in false } }
        let sent = link.send(0, messageBytes(200, seed: 3), geometry: oneBlock, reliable: true)
        link.run(until: link.air.now + 300_000) { link.transfer(0, sent.handle)?.state == terminal }
        #expect(link.transfer(0, sent.handle)?.reason == CYRINX_SESSION_REASON_REMOTE_REFUSED.rawValue)
    }
}
