import CCyrinx
import Testing

/// A bulk frame with room to spare carries its blocks again (transmit_frame), and the receiver takes the
/// copies inside one frame as one.
@Suite struct CyrinxSessionRepeatedBlocksTests {
    static let blockBytes = 256
    static let confirmed = CYRINX_SESSION_OUTCOME_RECEIPT_CONFIRMED

    static func link(_ seed: UInt64) throws -> MessageLink {
        let link = try MessageLink(seed: seed)
        #expect(link.establish())
        return link
    }

    static func blocks(_ bytes: [UInt8]) -> [[UInt8]] {
        stride(from: 0, to: bytes.count, by: blockBytes).map { Array(bytes[$0..<$0 + blockBytes]) }
    }

    /// One to eleven blocks in an eleven-block frame, the last block of each message a short one: every
    /// block is there, in order, over and over, and each copy is exact to its padding.
    @Test func theRestOfAFrameRepeatsItsBlocks() throws {
        for needed in 1...11 {
            let link = try Self.link(UInt64(700 + needed))
            let message = messageBytes(248 * needed - 100, seed: UInt64(needed))
            link.send(0, message, reliable: true)
            link.run(until: link.air.now + 200_000) { link.settled }
            #expect(link.claimed[1] == [message])
            let frames = link.air.bulkLog.filter { $0.node == 1 }.map { Self.blocks($0.delivery.bytes) }
            #expect(frames.count == 1)
            let sent = try #require(frames.first)
            #expect(sent.count == 11)
            #expect(Set(sent.prefix(needed)).count == needed)
            for index in needed..<11 {
                #expect(sent[index] == sent[index - needed], "\(needed) blocks, copy \(index)")
            }
        }
    }

    /// Three blocks in eleven places. Whichever copies are lost, one good copy of each is enough: one
    /// frame, one round, one receipt and no counted duplicates.
    @Test(arguments: [[0, 1, 2], [3, 4, 5, 6, 7, 8, 9, 10], [0, 4, 8, 3, 7, 2], []])
    func oneGoodCopyOfEachBlockIsEnough(lost: [Int]) throws {
        let link = try Self.link(720)
        link.air.blockFaults = { _, count in (0..<count).map { !lost.contains($0) } }
        let message = messageBytes(600, seed: 9)
        let id = link.send(0, message, reliable: true).handle
        link.run(until: link.air.now + 400_000) { link.settled }
        #expect(link.claimed[1] == [message])
        let view = try #require(link.transfer(0, id))
        #expect(view.outcome == Self.confirmed && view.rounds == 1 && view.segments_done == 3)
        #expect(link.air.bulkLog.count == 1)
        let receipts = link.air.frames.filter { $0.sender == 1 && $0.bulk == nil && wireType($0.bytes) == 8 }
        #expect(receipts.count == 1)
        let receiver = link.nodes[1].snapshot()
        #expect(receiver.blocks_duplicate == 0 && receiver.messages_rejected == 0)
    }

    /// Every copy of one block lost: only then does the message need another round, and the repair frame
    /// is that block eleven times.
    @Test func aBlockWithoutAGoodCopyIsSentAgain() throws {
        let link = try Self.link(721)
        var frames = 0
        link.air.blockFaults = { _, count in
            frames += 1
            return (0..<count).map { frames > 1 || $0 % 3 != 1 }
        }
        let message = messageBytes(700, seed: 10)
        let id = link.send(0, message, reliable: true).handle
        link.run(until: link.air.now + 400_000) { link.settled }
        #expect(link.claimed[1] == [message])
        #expect(link.transfer(0, id)?.outcome == Self.confirmed && link.transfer(0, id)?.rounds == 2)
        let sent = link.air.bulkLog.map { Self.blocks($0.delivery.bytes) }
        #expect(sent.count == 2)
        #expect(Set(sent[1]) == [sent[0][1]])
        #expect(link.nodes[1].snapshot().blocks_duplicate == 0)
    }

    /// The same frame heard twice still counts its blocks as duplicates, once each.
    @Test func aRepeatedFrameCountsEachBlockOnce() throws {
        let link = try Self.link(722)
        let (tag, direction) = link.peerAddress(of: 1)
        let message = messageBytes(900, seed: 11)
        link.inject(
            1,
            control: makeAnnounce(tag: tag, id: direction | 1, length: 900, digest: digestPrefix(message)))
        let two = Array(makeBlocks(tag: tag, id: direction | 1, message: message).prefix(2))
        link.inject(1, blocks: two + two + two)
        #expect(link.nodes[1].snapshot().blocks_duplicate == 0)
        link.inject(1, blocks: two + two + two)
        #expect(link.nodes[1].snapshot().blocks_duplicate == 2)
        // A copy whose bytes differ is no copy: it still ends the message.
        var forged = two[1]
        forged[100] ^= 1
        link.inject(1, blocks: [two[0], two[1], forged])
        let inbound = link.nodes[1].transfers().filter { $0.direction == CYRINX_SESSION_DIRECTION_INBOUND }
        #expect(inbound.first?.reason == CYRINX_SESSION_REASON_BLOCK_CONFLICT.rawValue)
    }

    /// The bytes after a short block's end carry nothing, so copies that differ only there are copies. A
    /// block that fails validation counts each time.
    @Test func paddingDoesNotMakeADuplicateAndEveryBadBlockCounts() throws {
        let link = try Self.link(724)
        let (tag, direction) = link.peerAddress(of: 1)
        let message = messageBytes(300, seed: 13)
        link.inject(
            1,
            control: makeAnnounce(tag: tag, id: direction | 1, length: 300, digest: digestPrefix(message)))
        let blocks = makeBlocks(tag: tag, id: direction | 1, message: message)
        var padded = blocks[1]
        padded[200] ^= 1
        link.inject(1, blocks: [blocks[1], padded])
        #expect(link.nodes[1].snapshot().blocks_duplicate == 0)
        let other = makeBlocks(tag: tag, id: direction | 2, message: message)[0]  // never announced
        link.inject(1, blocks: [other, other, other])
        #expect(link.nodes[1].snapshot().messages_rejected == 3)
    }

    /// Fill blocks, which earlier builds sent, are still passed over.
    @Test func fillBlocksOfEarlierBuildsAreIgnored() throws {
        let link = try Self.link(723)
        let (tag, direction) = link.peerAddress(of: 1)
        let message = messageBytes(300, seed: 12)
        link.inject(
            1,
            control: makeAnnounce(tag: tag, id: direction | 1, length: 300, digest: digestPrefix(message)))
        let fill = [0x1A] + [UInt8](repeating: 0x33, count: Self.blockBytes - 1)
        link.inject(1, blocks: makeBlocks(tag: tag, id: direction | 1, message: message) + [fill, fill])
        link.drainMailboxes()
        #expect(link.claimed[1] == [message])
        #expect(link.nodes[1].snapshot().messages_rejected == 0)
    }
}
