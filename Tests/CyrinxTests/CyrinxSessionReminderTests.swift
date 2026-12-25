import CCyrinx
import Testing

/// A receiver that hears a turn, but not the data before it, says again what is missing.
@Suite struct CyrinxSessionReminderTests {
    private let acknowledgement: UInt8 = 8

    /// The same data sound is lost twice in a row. Before, the receiver handed the second turn back
    /// without a word, and the sender announced the message once more to ask.
    @Test(arguments: [0, 1], [UInt64](1...6))
    func dataLostTwiceIsSentAgainWithoutAsking(sender: Int, seed: UInt64) throws {
        let link = try MessageLink(seed: seed)
        #expect(link.establish())
        var lost = 0
        link.air.dropFrame = { _, _, bulk in
            guard bulk, lost < 2 else { return false }
            lost += 1
            return true
        }
        let first = link.air.frames.count
        let bytes = messageBytes(900, seed: seed)
        let sent = link.send(sender, bytes, reliable: true)
        link.run(until: link.air.now + 100_000) { link.transfer(sender, sent.handle)?.outcome != 0 }
        #expect(link.transfer(sender, sent.handle)?.outcome == CYRINX_SESSION_OUTCOME_RECEIPT_CONFIRMED)
        #expect(lost == 2 && link.claimed[1 - sender] == [bytes])
        let own = link.air.frames[first...].filter { $0.sender == sender }
        #expect(own.filter { $0.bulk != nil }.count == 3)
        #expect(own.filter { $0.bulk == nil && wireType($0.bytes) == 7 }.count == 1)
    }

    /// The first ten data sounds are lost. The reminders spare the sender its announcements, and must
    /// keep the message as those did: this takes longer than the 60 s for which a receiver waits.
    @Test(arguments: [0, 1])
    func remindersKeepTheMessage(sender: Int) throws {
        let link = try MessageLink(seed: 3)
        #expect(link.establish())
        var lost = 0
        link.air.dropFrame = { _, _, bulk in
            guard bulk, lost < 10 else { return false }
            lost += 1
            return true
        }
        let start = link.air.now
        let bytes = messageBytes(3000, seed: 3)
        let sent = link.send(sender, bytes, reliable: true)
        link.run(until: start + 300_000) { link.transfer(sender, sent.handle)?.outcome != 0 }
        #expect(link.transfer(sender, sent.handle)?.outcome == CYRINX_SESSION_OUTCOME_RECEIPT_CONFIRMED)
        #expect(lost == 10 && link.claimed[1 - sender] == [bytes])
    }

    /// The sender drops its message halfway: the receiver acknowledges what it heard, says four times
    /// what is missing, then hands its turns back without a word.
    @Test(arguments: [0, 1])
    func aDroppedMessageIsNotAskedForWithoutEnd(sender: Int) throws {
        let link = try MessageLink(seed: 9)
        #expect(link.establish())
        let receiver = 1 - sender
        let sent = link.send(sender, messageBytes(12_000, seed: 9), reliable: true)
        link.run(until: link.air.now + 100_000) {
            link.nodes[receiver].transfers().contains { $0.segments_done > 0 }
        }
        link.air.command(sender, CYRINX_SESSION_INPUT_CANCEL) { $0.handle = sent.handle }
        let first = link.air.frames.count
        link.run(until: link.air.now + 130_000)
        let answers = link.air.frames[first...].filter { $0.sender == receiver }.map(\.bytes)
        let spoken = answers.map { wireType($0) == acknowledgement && $0[8] & 2 == 0 }  // no refusal
        let last = try #require(spoken.lastIndex(of: true))
        #expect(spoken.filter { $0 }.count == 5)
        #expect(spoken.count >= last + 4)  // it had more turns
        let active = CYRINX_SESSION_CONNECTION_ACTIVE.rawValue
        #expect(link.nodes.allSatisfy { $0.snapshot().connection.state == active })
    }
}
