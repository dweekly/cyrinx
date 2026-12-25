import CCyrinx
import Testing

/// Blocks that arrive before the announcement of their message, whose first copy was lost. Endpoint 1 receives.
@Suite("Session: blocks that come before their announcement")
struct CyrinxSessionEarlyBlocksTests {
    private struct Receiver {
        let link: MessageLink
        let tag: UInt32
        let dir: UInt16

        func blocks(_ id: UInt16, _ message: [UInt8]) -> [[UInt8]] {
            makeBlocks(tag: tag, id: dir | id, message: message)
        }
        func hear(_ blocks: [[UInt8]]) { link.inject(1, blocks: blocks) }
        func announce(_ id: UInt16, _ message: [UInt8]) {
            link.inject(
                1,
                control: makeAnnounce(
                    tag: tag, id: dir | id, length: message.count, digest: digestPrefix(message)))
        }
        var claimed: [[UInt8]] {
            link.drainMailboxes()
            return link.claimed[1]
        }
        var inbound: [cyrinx_session_transfer_view_t] {
            link.nodes[1].transfers().filter { $0.direction == CYRINX_SESSION_DIRECTION_INBOUND }
        }
        var rejected: UInt64 { link.nodes[1].snapshot().messages_rejected }
    }

    private func receiver(_ seed: UInt64) throws -> Receiver {
        let link = try MessageLink(seed: seed)
        try #require(link.establish())
        let (tag, dir) = link.peerAddress(of: 1)
        return Receiver(link: link, tag: tag, dir: dir)
    }

    @Test("They complete the message once it is announced")
    func announcedAfterwards() throws {
        let end = try receiver(41)
        let message = messageBytes(700, seed: 1)
        end.hear(end.blocks(1, message))
        #expect(end.inbound.isEmpty && end.claimed.isEmpty)
        end.announce(1, message)
        #expect(end.claimed == [message])
        end.announce(1, message)  // once more: it is not delivered again
        #expect(end.claimed == [message] && end.inbound.count == 1)
    }

    @Test("What is missing comes after the announcement")
    func theRestFollows() throws {
        let end = try receiver(42)
        let message = messageBytes(700, seed: 2)
        let blocks = end.blocks(1, message)
        end.hear([blocks[2], blocks[0], blocks[2]])
        end.announce(1, message)
        #expect(end.inbound.first?.segments_done == 2 && end.claimed.isEmpty)
        end.hear([blocks[1]])
        #expect(end.claimed == [message])
    }

    @Test("Those of a newer message take the place of an older one's, never the other way round")
    func onlyTheNewestIsKept() throws {
        let end = try receiver(43)
        let (old, new) = (messageBytes(700, seed: 3), messageBytes(700, seed: 4))
        end.hear(end.blocks(1, old))
        end.hear(end.blocks(2, new))
        end.hear(end.blocks(1, old))
        end.announce(2, new)
        #expect(end.claimed == [new])
    }

    @Test("Those of another message are not taken for the announced one's, nor left in its place")
    func anotherMessageIsAnnounced() throws {
        let end = try receiver(44)
        let (other, message) = (messageBytes(700, seed: 5), messageBytes(300, seed: 6))
        end.hear(end.blocks(1, other))
        end.announce(2, message)
        #expect(end.inbound.isEmpty)
        end.hear(end.blocks(2, message))
        #expect(end.claimed == [message])
    }

    @Test("Two different ones for one place are both forgotten")
    func aContradiction() throws {
        let end = try receiver(45)
        let message = messageBytes(700, seed: 7)
        let blocks = end.blocks(1, message)
        var forged = blocks[0]
        forged[20] ^= 0xFF
        end.hear(blocks)
        end.hear([forged])
        end.announce(1, message)
        #expect(end.inbound.isEmpty)
        end.hear(blocks)
        #expect(end.claimed == [message])
    }

    @Test("One past the end of the announced message does not count")
    func pastTheEnd() throws {
        let end = try receiver(46)
        let message = messageBytes(300, seed: 8)
        end.hear(end.blocks(1, messageBytes(2_000, seed: 9)).suffix(1))
        end.announce(1, message)
        #expect(end.inbound.isEmpty)
        end.hear(end.blocks(1, message))
        #expect(end.claimed == [message])
    }

    @Test("While another message is being received they are refused")
    func anotherIsInProgress() throws {
        let end = try receiver(47)
        let (first, second) = (messageBytes(700, seed: 10), messageBytes(300, seed: 11))
        let blocks = end.blocks(1, first)
        end.announce(1, first)
        end.hear([blocks[0]])
        let before = end.rejected
        end.hear(end.blocks(2, second))
        #expect(end.rejected > before)
        end.hear(Array(blocks[1...]))
        #expect(end.claimed == [first])
    }

    @Test("Without the announcement they are forgotten after the reassembly timeout")
    func neverAnnounced() throws {
        let end = try receiver(48)
        let message = messageBytes(700, seed: 12)
        end.hear(end.blocks(1, message))
        end.link.run(until: end.link.air.now + 70_000)
        end.announce(1, message)
        #expect(end.inbound.isEmpty)
        end.hear(end.blocks(1, message))
        #expect(end.claimed == [message])
    }
}
