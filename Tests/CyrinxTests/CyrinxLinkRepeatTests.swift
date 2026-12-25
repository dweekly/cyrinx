import CCyrinx
import Testing

/// SIMULATED: two phones, and one sound that is lost or can't be read. Only what did not arrive goes again.
@Suite("Live link: what is sent again")
struct CyrinxLinkRepeatTests {
    /// All sounds from sending `bytes` until they are confirmed, and which end sent them. Of what `end` plays,
    /// `lost` is silence for the other one.
    private func sounds(
        _ bytes: Int, from sender: Int, end: Int = 0, lost: Range<Int>? = nil
    ) throws -> [PlayedSound] {
        let phone = { (config: inout cyrinx_link_config_t) in
            ControlSound.byDefault.apply(&config)
            config.max_message_bytes = 16_384
            (config.tx_profile_id, config.rx_profile_id) = (14, 14)
        }
        let pair = try makeLinkPair(seed: 5, configureA: phone, configureB: phone)
        if let lost {
            if end == 0 { pair.lostSpansFromA = [lost] } else { pair.lostSpansFromB = [lost] }
        }
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 60) { pair.a.isConnected && pair.b.isConnected })
        let from = pair.position
        let (own, other) = sender == 0 ? (pair.a, pair.b) : (pair.b, pair.a)
        let message = (0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) }
        own.send(message)
        let done = pair.run(seconds: 90) { !own.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).isEmpty }
        try #require(done)
        let outcome = own.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).first?.outcome
        #expect(outcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED)
        let received = other.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND)
        #expect(received.count == 1)
        #expect(received.first.flatMap { other.claim($0.transfer) } == message)
        return pair.sounds.filter { $0.from >= from }
    }

    private func data(_ sounds: [PlayedSound], from sender: Int) -> [PlayedSound] {
        sounds.filter { $0.end == sender && $0.to - $0.from > 1_200 * 48 }
    }

    /// A phone that lends its turn with a receipt, and hears nothing, repeats both. A turn without the receipt
    /// says that the message did not arrive. (The one that opened the connection asks by repeating a short sound,
    /// which takes no longer than a question.)
    @Test("After a lost receipt the message does not go again", arguments: [0, 1], [700, 2_500, 10_800])
    func aLostReceipt(sender: Int, bytes: Int) throws {
        let whole = try sounds(bytes, from: sender)
        let receipt = try #require(whole.last)
        try #require(receipt.end != sender)
        let again = try sounds(bytes, from: sender, end: receipt.end, lost: receipt.from..<(receipt.to + 1))
        #expect(data(again, from: sender).count == (bytes == 700 && sender == 0 ? 2 : 1), "\(again)")
        let later = Double(try #require(again.last).to - receipt.to) / 48_000
        #expect(later < 6.5, "\(later) s")
    }

    /// 61 blocks in two dense sounds. The second holds 14, which fit in two of the sturdier ones.
    @Test("When the last of two sounds can't be read, the first does not go again", arguments: [0, 1])
    func aBrokenLastSound(sender: Int) throws {
        let whole = data(try sounds(15_000, from: sender), from: sender)
        try #require(whole.count == 2)
        let content = (whole[1].from + 14_400)..<(whole[1].to + 1)
        let again = data(try sounds(15_000, from: sender, end: sender, lost: content), from: sender)
        #expect(again.count <= 4, "\(again)")
    }

    /// The half second that announces a message of several sounds. The sounds themselves arrive.
    @Test("When only the announcement is lost, no data goes again", arguments: [0, 1])
    func aLostAnnouncement(sender: Int) throws {
        let whole = try sounds(15_000, from: sender)
        let first = try #require(data(whole, from: sender).first)
        let announcement = try #require(whole.last { $0.end == sender && $0.to <= first.from })
        let span = announcement.from..<(announcement.to + 1)
        let again = try sounds(15_000, from: sender, end: sender, lost: span)
        #expect(data(again, from: sender).count == 2, "\(again)")
    }
}
