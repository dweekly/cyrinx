import CCyrinx
import Testing

/// A device that listens for the data sound phones send (profile 14) also listens for the same sound a third
/// as long (profile 17), and gets the last few blocks of a message in it.
@Suite("Live link: the short data sound")
struct CyrinxLinkShortFrameTests {
    private struct Sent {
        /// Lengths of the data sounds the sender played for the message, in ms.
        let data: [Int]
        let first: PlayedSound?
        let arrived: Bool
        /// From sending to the receipt.
        let seconds: Double
    }

    /// `bytes` from one end of a new pair to the other, each with the default control sound. `lost` is silence
    /// for the receiver.
    private func send(
        _ bytes: Int, from sender: Int, toMac: Bool = false, secondRx: UInt32 = 0, lost: Range<Int>? = nil
    ) throws -> Sent {
        let pair = try makeLinkPair(
            seed: 5,
            configureA: {
                ControlSound.byDefault.apply(&$0)
                $0.max_message_bytes = 16_384
                if !toMac { ($0.tx_profile_id, $0.rx_profile_id) = (14, 14) }
            },
            configureB: {
                ControlSound.byDefault.apply(&$0)
                $0.max_message_bytes = 16_384
                if !toMac { $0.rx_profile_id = 14 }
                $0.second_rx_profile_id = secondRx
            })
        if let lost {
            if sender == 0 { pair.lostSpansFromA = [lost] } else { pair.lostSpansFromB = [lost] }
        }
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 40) { pair.a.isConnected && pair.b.isConnected })
        let from = pair.position
        let (end, other) = sender == 0 ? (pair.a, pair.b) : (pair.b, pair.a)
        let message = (0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) }
        end.send(message)
        pair.run(seconds: 60) { !end.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).isEmpty }
        let seconds = Double(pair.position - from) / 48_000
        let outcome = end.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).first?.outcome
        #expect(outcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED)
        let received = other.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).first
        let sounds = pair.sounds.filter {
            $0.end == sender && $0.from >= from && $0.to - $0.from > 1_200 * 48
        }
        return Sent(
            data: sounds.map { ($0.to - $0.from) / 48 }, first: sounds.first,
            arrived: received.flatMap { other.claim($0.transfer) } == message,
            seconds: seconds)
    }

    private static let short = 1_200..<1_500
    private static let long = 4_000..<4_300

    @Test("A few sentences go in one short sound from either end", arguments: [0, 1])
    func aFewSentences(sender: Int) throws {
        let sent = try send(700, from: sender)
        #expect(sent.arrived && sent.data.count == 1 && Self.short.contains(sent.data[0]), "\(sent.data)")
    }

    @Test("Up to twice as much goes in two of them; what is left of a photo goes in one")
    func howManySounds() throws {
        let two = try send(1_400, from: 0).data
        #expect(two.count == 2 && two.allSatisfy(Self.short.contains), "\(two)")
        let photo = try send(3_000, from: 0).data
        #expect(photo.count == 2 && Self.long.contains(photo[0]) && Self.short.contains(photo[1]), "\(photo)")
        let more = try send(1_700, from: 0).data
        #expect(more.count == 1 && more.allSatisfy(Self.long.contains), "\(more)")
    }

    @Test("After a short sound was lost, the repeat is a long one")
    func aRepeatIsLong() throws {
        let first = try #require(try send(700, from: 0).first)
        let sent = try send(700, from: 0, lost: first.from..<(first.to + 1))
        #expect(sent.arrived && sent.data.count == 2, "\(sent.data)")
        #expect(Self.short.contains(sent.data[0]) && sent.data.dropFirst().allSatisfy(Self.long.contains))
    }

    /// Nobody asked for the repeat, so nothing says that the short sound was at fault. Asking first would have
    /// taken as long as the sound.
    @Test(
        "When its announcement was lost too, both go again at once, and the sound stays short",
        arguments: [0, 1])
    func aRepeatWithoutAsking(sender: Int) throws {
        let first = try #require(try send(700, from: sender).first)
        let sent = try send(700, from: sender, lost: (first.from - 48_000)..<(first.to + 1))
        #expect(
            sent.arrived && sent.data.count == 2 && sent.data.allSatisfy(Self.short.contains), "\(sent.data)")
        #expect(sent.seconds < 11, "\(sent.seconds)")
    }

    /// B listens for the Mac's sound only: it neither reads the short one nor sends it.
    @Test("A device that does not listen for it gets the long sound, and sends it")
    func aPeerWithoutIt() throws {
        for sender in [0, 1] {
            let sent = try send(700, from: sender, toMac: true)
            #expect(sent.arrived && sent.data.count == 1 && sent.data[0] > 3_900, "\(sent.data)")
        }
    }

    /// A Mac's own data sound (profile 12) and the one phones send, by their lengths.
    private static let dense = 3_900..<4_100
    private static let sturdy = 4_150..<4_300

    @Test("A Mac sends in the phones' sound what fits in one, to a device that listens for both")
    func aMacsSmallMessage() throws {
        let small = try send(2_500, from: 0, toMac: true, secondRx: 14)
        #expect(
            small.arrived && small.data.count == 1 && Self.sturdy.contains(small.data[0]), "\(small.data)")
        let photo = try send(5_000, from: 0, toMac: true, secondRx: 14)
        #expect(
            photo.arrived && photo.data.count == 1 && Self.dense.contains(photo.data[0]), "\(photo.data)")
    }

    /// 53 blocks: 42 in the Mac's sound, which is lost, and 11 in the phones', which is not.
    @Test("What the phones' sound brought does not speak for the Mac's")
    func onlyItsOwnSoundIsJudged() throws {
        let first = try #require(try send(13_000, from: 0, toMac: true, secondRx: 14).first)
        let sent = try send(
            13_000, from: 0, toMac: true, secondRx: 14, lost: first.from..<(first.to + 1))
        #expect(sent.arrived && Self.dense.contains(sent.data[0]), "\(sent.data)")
        #expect(
            sent.data.count == 6 && sent.data.dropFirst().allSatisfy(Self.sturdy.contains), "\(sent.data)")
    }

    @Test("A Mac's sound that brought nothing is followed by the phones' sound, to such a device only")
    func aMacsRepeat() throws {
        for secondRx: UInt32 in [14, 0] {
            let first = try #require(try send(5_000, from: 0, toMac: true, secondRx: secondRx).first)
            let sent = try send(
                5_000, from: 0, toMac: true, secondRx: secondRx, lost: first.from..<(first.to + 1))
            #expect(sent.arrived && Self.dense.contains(sent.data[0]), "\(sent.data)")
            let after = secondRx == 14 ? Self.sturdy : Self.dense
            #expect(sent.data.count == (secondRx == 14 ? 3 : 2), "\(sent.data)")
            #expect(sent.data.dropFirst().allSatisfy(after.contains), "\(sent.data)")
        }
    }
}
