import CCyrinx
import Foundation
import Testing

private let ackType: UInt8 = 8

private let terminal = CYRINX_SESSION_TRANSFER_TERMINAL.rawValue

/// Announcements and blocks from an unauthenticated peer, delivered straight
/// to endpoint 1 (the responder) under its live association (C3-19).
@Suite struct CyrinxSessionMessageHostileTests {
    /// A connected pair, quiet, and the address endpoint 1 accepts.
    private func link(_ seed: UInt64) throws -> (MessageLink, (UInt32, UInt16)) {
        let link = try MessageLink(seed: seed)
        #expect(link.establish())
        return (link, link.peerAddress(of: 1))
    }

    private func inbound(_ link: MessageLink) -> [cyrinx_session_transfer_view_t] {
        link.nodes[1].transfers().filter { $0.direction == CYRINX_SESSION_DIRECTION_INBOUND }
    }

    @Test func blocksThatDoNotTileTheAnnouncedMessageAreNeverAdmitted() throws {
        let (link, (tag, dir)) = try link(31)
        let message = messageBytes(600, seed: 1)  // three segments: 248, 248, 104
        link.inject(
            1, control: makeAnnounce(tag: tag, id: dir | 1, length: 600, digest: digestPrefix(message)))
        let blocks = makeBlocks(tag: tag, id: dir | 1, message: message)
        let rejected = { link.nodes[1].snapshot().messages_rejected }
        var before = rejected()
        // Past the end of the message.
        link.inject(1, blocks: [makeBlock(tag: tag, id: dir | 1, index: 3, segment: [1, 2, 3])])
        #expect(rejected() == before + 1)
        before = rejected()
        let short = makeBlocks(tag: tag, id: dir | 1, message: message, blockBytes: 128)  // another geometry
        link.inject(1, blocks: short)
        #expect(rejected() == before + UInt64(short.count))
        before = rejected()
        link.inject(
            1, control: makeAnnounce(tag: tag, id: dir | 1, length: 601, digest: digestPrefix(message)))
        #expect(rejected() == before + 1)  // the same id may not change its length
        #expect(inbound(link).isEmpty)
        // A stray segment of an earlier message cannot fill a gap: only
        // blocks 0 and 2 of this one arrive, then id 0 is refused as stale.
        link.inject(1, blocks: [blocks[0], blocks[2]])
        link.inject(
            1, blocks: [makeBlock(tag: tag, id: dir | 0x7FFF, index: 1, segment: Array(message[248..<496]))])
        link.run(until: link.air.now + 70_000)
        let view = try #require(inbound(link).first)
        #expect(view.outcome == CYRINX_SESSION_OUTCOME_PARTIAL && view.segments_done == 2)
        #expect(view.reason == CYRINX_SESSION_REASON_REASSEMBLY_TIMEOUT.rawValue)
        #expect(link.claimed[1].isEmpty)
    }

    @Test func oversizeAndImpossibleAnnouncementsAreRefused() throws {
        let (link, (tag, dir)) = try link(32)
        let digest: [UInt8] = [1, 2, 3, 4]
        let oversize: [(Int, UInt8)] = [(Int(CYRINX_SESSION_MAX_MESSAGE) + 1, 248), (0x7F_FFFF, 248)]
        for (length, segment) in oversize + [(1025, 1)] {
            let before = link.nodes[1].snapshot().messages_rejected
            link.inject(
                1,
                control: makeAnnounce(tag: tag, id: dir | 5, length: length, segment: segment, digest: digest)
            )
            #expect(link.nodes[1].snapshot().messages_rejected == before + 1)
        }
        // Zero length or zero segment bytes do not even decode as announcements.
        let undecodable = link.nodes[1].snapshot().control_rejected
        link.inject(1, control: makeAnnounce(tag: tag, id: dir | 5, length: 0, digest: digest))
        link.inject(1, control: makeAnnounce(tag: tag, id: dir | 5, length: 10, segment: 0, digest: digest))
        #expect(link.nodes[1].snapshot().control_rejected == undecodable + 2)
        #expect(inbound(link).isEmpty)
    }

    @Test func aConflictingCopyOfAHeldBlockFailsTheMessageAndLeavesNoStaleBytes() throws {
        let (link, (tag, dir)) = try link(33)
        let message = messageBytes(700, seed: 2)
        link.inject(
            1, control: makeAnnounce(tag: tag, id: dir | 1, length: 700, digest: digestPrefix(message)))
        let blocks = makeBlocks(tag: tag, id: dir | 1, message: message)
        link.inject(1, blocks: [blocks[0]])
        link.inject(1, blocks: [blocks[0]])  // an identical copy is a duplicate
        #expect(link.nodes[1].snapshot().blocks_duplicate == 1)
        var forged = blocks[0]
        forged[20] ^= 0xFF
        link.inject(1, blocks: [forged])
        let view = try #require(inbound(link).first)
        #expect(view.state == terminal && view.outcome == CYRINX_SESSION_OUTCOME_FAILED)
        #expect(view.reason == CYRINX_SESSION_REASON_BLOCK_CONFLICT.rawValue)
        link.inject(1, blocks: Array(blocks[1...]))  // the rest of that message: never admitted
        #expect(inbound(link).count == 1)
        // A shorter next message is delivered exactly, with nothing of the first.
        let next = messageBytes(300, seed: 3)
        link.inject(1, control: makeAnnounce(tag: tag, id: dir | 2, length: 300, digest: digestPrefix(next)))
        link.inject(1, blocks: makeBlocks(tag: tag, id: dir | 2, message: next).reversed())  // reordered
        link.drainMailboxes()
        #expect(link.claimed[1] == [next])
    }

    @Test func aWrongDigestIsAnIntegrityFailureNotADelivery() throws {
        let (link, (tag, dir)) = try link(34)
        let message = messageBytes(500, seed: 4)
        var digest = digestPrefix(message)
        digest[0] ^= 1
        link.inject(1, control: makeAnnounce(tag: tag, id: dir | 1, length: 500, digest: digest))
        link.inject(1, blocks: makeBlocks(tag: tag, id: dir | 1, message: message))
        let view = try #require(inbound(link).first)
        #expect(view.outcome == CYRINX_SESSION_OUTCOME_FAILED)
        #expect(view.reason == CYRINX_SESSION_REASON_INTEGRITY.rawValue)
        #expect(link.nodes[1].snapshot().mailbox_count == 0)
    }

    @Test func blocksWithoutAnAnnouncementOrAddressAreRefused() throws {
        let (link, (tag, dir)) = try link(35)
        let message = messageBytes(300, seed: 5)
        let before = link.nodes[1].snapshot().messages_rejected
        // Never announced: kept, not reported.
        link.inject(1, blocks: makeBlocks(tag: tag, id: dir | 1, message: message))
        // Our own direction: what endpoint 1 itself would send, heard back.
        link.inject(
            1,
            control: makeAnnounce(
                tag: tag, id: (dir ^ 0x8000) | 1, length: 300, digest: digestPrefix(message)))
        link.inject(1, blocks: makeBlocks(tag: tag, id: (dir ^ 0x8000) | 1, message: message))
        #expect(link.nodes[1].snapshot().messages_rejected == before + 3)
        #expect(inbound(link).isEmpty)
        // Announced under the live association, the same blocks under another
        // association make no progress; under the live one they deliver.
        link.inject(
            1, control: makeAnnounce(tag: tag, id: dir | 2, length: 300, digest: digestPrefix(message)))
        link.inject(1, blocks: makeBlocks(tag: tag ^ 1, id: dir | 2, message: message))
        #expect(link.nodes[1].snapshot().messages_rejected == before + 5)
        #expect(inbound(link).isEmpty)
        link.inject(1, blocks: makeBlocks(tag: tag, id: dir | 2, message: message))
        link.drainMailboxes()
        #expect(link.claimed[1] == [message])
    }

    /// After a message ended here, only a block it can have had shows that the peer is alive or asks for
    /// its receipt again: not one of an older message nobody announced, nor one past its end.
    @Test(arguments: [("copy", true), ("older", false), ("past the end", false), ("other size", false)])
    func onlyACopyOfTheEndedMessageCreditsLiveness(_ block: String, credited: Bool) throws {
        func ended() throws -> (MessageLink, UInt16) {
            let link = try MessageLink(seed: 38)
            #expect(link.establish())
            let sent = link.send(1, messageBytes(200, seed: 38), reliable: true)
            link.run(until: link.air.now + 200_000) { link.transfer(1, sent.handle)?.state == terminal }
            link.air.dropFrame = { _, _, _ in true }  // from here on neither hears the other
            return (link, UInt16(try #require(link.transfer(1, sent.handle)).message_id))
        }
        func failedAt(_ link: MessageLink) throws -> UInt64 {
            let failed = CYRINX_SESSION_CONNECTION_FAILED.rawValue
            link.run(until: link.air.now + 400_000) { link.nodes[0].snapshot().connection.state == failed }
            return try #require(link.air.connectionLog.last { $0.node == 0 && $0.state == failed }).tick
        }
        func receipts(_ link: MessageLink) -> Int {
            link.air.frames.filter { $0.sender == 0 && $0.bulk == nil && wireType($0.bytes) == ackType }.count
        }
        let timeout = try failedAt(ended().0)
        let (link, id) = try ended()
        link.run(until: timeout - 1000)
        let (tag, direction) = link.peerAddress(of: 0)
        let segment = messageBytes(200, seed: 38)
        let forged =
            switch block {
            case "copy": makeBlock(tag: tag, id: id, index: 0, segment: segment)
            case "older":
                makeBlock(tag: tag, id: direction | ((id &- 2) & 0x7FFF), index: 0, segment: segment)
            case "past the end": makeBlock(tag: tag, id: id, index: 1, segment: segment)
            default: makeBlock(tag: tag, id: id, index: 0, segment: segment) + [0]
            }
        let before = receipts(link)
        link.inject(0, blocks: [forged])
        #expect(try (failedAt(link) > timeout) == credited)
        #expect((receipts(link) > before) == credited)
    }

    @Test func anAnnouncementFloodCannotExhaustTheTransferTable() throws {
        let (link, (tag, dir)) = try link(36)
        // Two messages wait unclaimed in the mailbox.
        for id in UInt16(1)...2 {
            let message = messageBytes(100, seed: UInt64(id))
            link.inject(
                1, control: makeAnnounce(tag: tag, id: dir | id, length: 100, digest: digestPrefix(message)))
            link.inject(1, blocks: makeBlocks(tag: tag, id: dir | id, message: message))
        }
        // Then 200 announcements, each with one block of a two-block message.
        for id in UInt16(3)...202 {
            let message = messageBytes(400, seed: UInt64(id))
            link.inject(
                1, control: makeAnnounce(tag: tag, id: dir | id, length: 400, digest: digestPrefix(message)))
            link.inject(1, blocks: [makeBlocks(tag: tag, id: dir | id, message: message)[0]])
        }
        let views = link.nodes[1].transfers()
        #expect(views.count <= Int(CYRINX_SESSION_MAX_TRANSFERS))
        #expect(views.filter { $0.flags & CYRINX_SESSION_TRANSFER_IN_MAILBOX != 0 }.count == 2)
        #expect(views.filter { $0.state != terminal }.count == 1)
        #expect(views.filter { $0.reason == CYRINX_SESSION_REASON_SUPERSEDED.rawValue }.count >= 10)
        // The endpoint can still send, and the mailbox entries are intact.
        #expect(link.send(1, [1, 2, 3]).status == CYRINX_STATUS_OK)
        link.drainMailboxes()
        #expect(link.claimed[1] == [messageBytes(100, seed: 1), messageBytes(100, seed: 2)])
    }

    @Test func bulkInputLengthsAreBoundedBeforeAnyByteIsRead() throws {
        let (link, _) = try link(37)
        let generation = link.nodes[1].snapshot().generation
        // A buffer large enough for every case, so each one fails only on the
        // bound it names: the block count, the block size, or the product.
        let backing = [UInt8](repeating: 0x29, count: 65 * 264)
        func bulk(_ edit: (inout cyrinx_session_input_t) -> Void) -> SessionStep {
            backing.withUnsafeBytes { data in
                [UInt8](repeating: 1, count: 65).withUnsafeBytes { valid in
                    link.nodes[1].step(CYRINX_SESSION_INPUT_BULK_RECEIVED) {
                        $0.epoch = link.nodes[1].snapshot().epoch
                        $0.data = data.baseAddress
                        $0.data_len = 256
                        $0.aux = valid.baseAddress
                        $0.aux_len = 1
                        $0.arg1 = 256
                        edit(&$0)
                    }
                }
            }
        }
        // Bounds with a consistent product: zero or 65 blocks, 8- or 264-byte blocks.
        var cases: [(inout cyrinx_session_input_t) -> Void] = [{ ($0.aux_len, $0.data_len) = (0, 0) }]
        cases += [{ ($0.aux_len, $0.data_len) = (65, 65 * 256) }, { ($0.arg1, $0.data_len) = (8, 8) }]
        cases += [{ ($0.arg1, $0.data_len) = (264, 264) }]
        // Products that do not match, missing pointers, a product that would wrap.
        cases += [{ $0.data_len = 255 }, { $0.data_len = 0 }, { $0.data = nil }, { $0.aux = nil }]
        cases += [{ $0.aux_len = UInt64.max / 128 }]
        for edit in cases {
            let outcome = bulk(edit)
            #expect(outcome.status == CYRINX_STATUS_ERR_INVALID_ARGUMENT && outcome.commitCount == 0)
        }
        // The largest legal frame is accepted.
        #expect(bulk { ($0.aux_len, $0.arg1, $0.data_len) = (64, 263, 64 * 263) }.status == CYRINX_STATUS_OK)
        #expect(bulk { _ in }.status == CYRINX_STATUS_OK)
        #expect(bulk { $0.epoch = 99 }.stale)
        #expect(link.nodes[1].snapshot().generation == generation)
    }
}
