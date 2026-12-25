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
        /// Everything the sender played until then.
        let sounds: Int
    }

    /// `bytes` from one end of a new pair to the other, each with the default control sound. `lost` is silence
    /// for the receiver.
    private func send(
        _ bytes: Int, from sender: Int, toMac: Bool = false, secondRx: UInt32 = 0, lost: Range<Int>? = nil,
        noise: Float = 0.002, control: UInt32 = CYRINX_CONTROL_GEOMETRY_COMPACT
    ) throws -> Sent {
        var options = LinkVirtualChannel.Options()
        options.noiseRMS = noise
        let pair = try makeLinkPair(
            seed: 5, options: options,
            configureA: {
                ControlSound.byDefault.apply(&$0)
                $0.control_geometry = control
                $0.max_message_bytes = 16_384
                if !toMac { ($0.tx_profile_id, $0.rx_profile_id) = (14, 14) }
            },
            configureB: {
                ControlSound.byDefault.apply(&$0)
                $0.control_geometry = control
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
            seconds: seconds, sounds: pair.sounds.filter { $0.end == sender && $0.from >= from }.count)
    }

    /// The start and the first two symbols of a data sound: enough to know that it is one.
    private static let beginning = 48_000
    private static let short = 1_200..<1_500
    private static let long = 4_000..<4_300
    /// The dense sound phones send (profile 16): 47 blocks where the long one has 11.
    private static let fast = 4_400..<4_600

    @Test("A few sentences go in one short sound from either end", arguments: [0, 1])
    func aFewSentences(sender: Int) throws {
        let sent = try send(700, from: sender)
        #expect(sent.arrived && sent.data.count == 1 && Self.short.contains(sent.data[0]), "\(sent.data)")
    }

    @Test("Up to twice as much goes in two of them, and what does not fit in a long sound in a dense one")
    func howManySounds() throws {
        let two = try send(1_400, from: 0).data
        #expect(two.count == 2 && two.allSatisfy(Self.short.contains), "\(two)")
        let photo = try send(3_000, from: 0).data
        #expect(photo.count == 1 && photo.allSatisfy(Self.fast.contains), "\(photo)")
        let more = try send(1_700, from: 0).data
        #expect(more.count == 1 && more.allSatisfy(Self.long.contains), "\(more)")
    }

    @Test("After a short sound that could not be read, the repeat is a long one", arguments: [0, 1])
    func aRepeatIsLong(sender: Int) throws {
        let first = try #require(try send(700, from: sender).first)
        let sent = try send(700, from: sender, lost: (first.from + Self.beginning)..<(first.to + 1))
        #expect(sent.arrived && sent.data.count == 2, "\(sent.data)")
        #expect(Self.short.contains(sent.data[0]) && Self.long.contains(sent.data[1]), "\(sent.data)")
    }

    /// The announcement and the change of turn are in the sound, so nobody knows of the message.
    @Test("When nothing of the sound was heard, all of it goes again at once", arguments: [0, 1])
    func aRepeatWithoutAsking(sender: Int) throws {
        let first = try #require(try send(700, from: sender).first)
        let sent = try send(700, from: sender, lost: first.from..<(first.to + 1))
        #expect(sent.arrived && sent.data.count == 2 && Self.short.contains(sent.data[0]), "\(sent.data)")
        #expect(sent.seconds < 12, "\(sent.seconds)")
    }

    /// The only other sound is the receipt. An announcement of its own would take 0.8 s.
    @Test(
        "A message that fits in one sound goes without one before or after it", arguments: [0, 1],
        [700, 2_500])
    func oneSoundSaysAll(sender: Int, bytes: Int) throws {
        let sent = try send(bytes, from: sender)
        #expect(sent.arrived && sent.data.count == 1, "\(sent.data)")
        #expect(sent.sounds == 1, "\(sent.sounds)")
    }

    /// 744 bytes fill the last block: there is no room for the announcement in it, nor for the turn.
    @Test("A message that leaves no room in its last block is announced as before")
    func noRoomInTheLastBlock() throws {
        let full = try send(744, from: 0)
        #expect(full.arrived && full.data.count == 1 && full.sounds > 1, "\(full.sounds)")
        // Room for one of the two, 18 bytes.
        let one = try send(744 - 18, from: 0)
        #expect(one.arrived && one.data.count == 1 && one.sounds == 2, "\(one.sounds)")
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

    @Test("A Mac that hears a phone poorly sends in the phones' sound from the start, to such a phone only")
    func aMacOnAPoorPath() throws {
        for secondRx: UInt32 in [14, 0] {
            let sent = try send(5_000, from: 0, toMac: true, secondRx: secondRx, noise: 0.05)
            let first = try #require(sent.data.first)
            #expect((secondRx == 14 ? Self.sturdy : Self.dense).contains(first), "\(sent.data)")
        }
    }

    /// Only the compact control sound is measured. The older ones say nothing about the path.
    @Test(
        "A Mac that hears a phone well sends in its own sound, whatever the control sound",
        arguments: [CYRINX_CONTROL_GEOMETRY_COMPACT, CYRINX_CONTROL_GEOMETRY_S120_K45])
    func aMacOnAGoodPath(control: UInt32) throws {
        let sent = try send(5_000, from: 0, toMac: true, secondRx: 14, control: control)
        let first = try #require(sent.data.first)
        #expect(sent.arrived && Self.dense.contains(first), "\(sent.data)")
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

extension CyrinxLinkShortFrameTests {
    /// Two phones and photos of 5,000 bytes, one after the other: the data sounds of each. `before` is called
    /// with the number of the next photo.
    private func photos(
        _ count: Int, from sender: Int = 0, options: LinkVirtualChannel.Options = .init(),
        lost: [Range<Int>] = [], before: (LinkVirtualChannel, Int) -> Void = { _, _ in }
    ) throws -> [[PlayedSound]] {
        let phone = { (config: inout cyrinx_link_config_t) in
            ControlSound.byDefault.apply(&config)
            config.max_message_bytes = 16_384
            (config.tx_profile_id, config.rx_profile_id) = (14, 14)
        }
        let pair = try makeLinkPair(seed: 5, options: options, configureA: phone, configureB: phone)
        if sender == 0 { pair.lostSpansFromA = lost } else { pair.lostSpansFromB = lost }
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 60) { pair.a.isConnected && pair.b.isConnected })
        let end = sender == 0 ? pair.a : pair.b
        return try (0..<count).map { index in
            before(pair, index)
            let from = pair.position
            end.send([UInt8](repeating: UInt8(index + 1), count: 5_000))
            let done = pair.run(seconds: 90) {
                end.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count > index
            }
            try #require(done)
            let outcome = end.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).last?.outcome
            #expect(outcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED)
            return pair.sounds.filter { $0.end == sender && $0.from >= from && $0.to - $0.from > 1_200 * 48 }
        }
    }

    private func lengths(_ sounds: [PlayedSound]) -> [Int] { sounds.map { ($0.to - $0.from) / 48 } }

    @Test("A photo between two phones goes in one dense sound, from either end", arguments: [0, 1])
    func aPhotoInOneSound(sender: Int) throws {
        let sent = try photos(1, from: sender).map(lengths)
        #expect(sent[0].count == 1 && Self.fast.contains(sent[0][0]), "\(sent)")
    }

    @Test("When the dense sound breaks, the rest and the whole next photo go in long ones")
    func aBrokenDenseSound() throws {
        let first = try #require(try photos(1).first?.first)
        let sent = try photos(3, lost: [first.from..<(first.to + 1)]).map(lengths)
        #expect(sent[0].count == 3 && Self.fast.contains(sent[0][0]), "\(sent)")
        #expect(sent[0].dropFirst().allSatisfy(Self.long.contains), "\(sent)")
        #expect(sent[1].count == 2 && sent[1].allSatisfy(Self.long.contains), "\(sent)")
        #expect(sent[2].count == 1 && sent[2].allSatisfy(Self.fast.contains), "\(sent)")
    }

    /// The sound's start is heard, so the listener knows when it ends.
    @Test("Once a sound that could not be read is over, the listener asks at once", arguments: [0, 1])
    func aBrokenSoundIsAnsweredAtOnce(sender: Int) throws {
        let first = try #require(try photos(1, from: sender).first?.first)
        let content = (first.from + Self.beginning)..<(first.to + 1)
        let sent = try photos(1, from: sender, lost: [content])[0]
        try #require(sent.count == 3)
        let pause = Double(sent[1].from - sent[0].to) / 48_000
        #expect(pause < 2.9, "\(pause) s")  // the question, and the announcement of the repeat
    }

    @Test("A phone that hears the other one poorly does not try the dense sound")
    func aPoorPath() throws {
        var options = LinkVirtualChannel.Options()
        options.noiseRMS = 0.05
        let sent = try photos(1, options: options).map(lengths)
        #expect(!sent[0].isEmpty && !sent[0].contains(where: Self.fast.contains), "\(sent)")
    }
    /// The clarity falls from 25 to 18 dB: more than two phones lying still waver, and above the limit of 14.
    private static let moved: Float = 0.03
    /// The phones still hear each other clearly afterwards, but fainter and with more echo: what stops the
    /// dense sound is the change. One signal before it is among the last four heard for three photos more, each answered by one signal.
    /// The first photo after the change isn't judged: its sender has heard nothing since.
    @Test("After a phone was moved, photos avoid the dense sound until it has lain still for a while")
    func aMovedPhone() throws {
        let sent = try photos(6) { pair, next in
            if next == 1 { pair.options.gain = Self.moved }
        }.map(lengths)
        try #require(sent.count == 6)
        #expect(sent[0].count == 1 && Self.fast.contains(sent[0][0]), "\(sent)")
        for photo in sent[2...4] {
            #expect(photo.count == 2 && photo.allSatisfy(Self.long.contains), "\(sent)")
        }
        #expect(sent[5].count == 1 && Self.fast.contains(sent[5][0]), "\(sent)")
    }
    /// As lying phones do in a real room: heard at 23.8 dB instead of 25, and still far above the limit.
    @Test("A small change in how the other phone is heard does not end the dense sound")
    func aSmallChange() throws {
        let sent = try photos(4) { pair, next in
            if next == 1 { pair.options.gain = 0.2 }
        }.map(lengths)
        #expect(sent.allSatisfy { $0.count == 1 && Self.fast.contains($0[0]) }, "\(sent)")
    }
    /// The first photo of the new conversation is judged by what was heard since the old one ended.
    @Test("What was heard before the connection ended does not count in the next one")
    func movedBetweenConnections() throws {
        let sent = try photos(2) { pair, next in
            guard next == 1 else { return }
            _ = pair.b.disconnectCommand()
            #expect(pair.run(seconds: 30) { !pair.a.isConnected && !pair.b.isConnected })
            pair.options.gain = Self.moved
            #expect(pair.run(seconds: 60) { pair.a.isConnected && pair.b.isConnected })
        }.map(lengths)
        #expect(sent.allSatisfy { $0.count == 1 && Self.fast.contains($0[0]) }, "\(sent)")
    }
}
