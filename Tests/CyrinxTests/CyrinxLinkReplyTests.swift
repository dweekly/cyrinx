import CCyrinx
import Testing

/// SIMULATED: an application that answers a picture, such as "it is good", within a moment of getting it.
@Suite("Live link: an answer goes along with the receipt")
struct CyrinxLinkReplyTests {
    private func connected() throws -> LinkVirtualChannel {
        let phone = { (config: inout cyrinx_link_config_t) in
            ControlSound.byDefault.apply(&config)
            config.max_message_bytes = 16_384
            (config.tx_profile_id, config.rx_profile_id) = (14, 14)
        }
        let pair = try makeLinkPair(seed: 5, configureA: phone, configureB: phone)
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 60) { pair.a.isConnected && pair.b.isConnected })
        return pair
    }

    private func ended(_ end: LinkEndpoint, _ direction: UInt32) -> Int {
        end.terminal(direction: direction).count
    }

    @Test(
        "Sent a tenth of a second after the message, it needs no turn of its own",
        arguments: [0, 1], [0, 0.8])
    func anAnswer(sender: Int, decoding: Double) throws {
        let pair = try connected()
        let (own, other) = sender == 0 ? (pair.a, pair.b) : (pair.b, pair.a)
        own.send((0..<2_500).map { UInt8(truncatingIfNeeded: $0) })
        try #require(pair.run(seconds: 30) { ended(other, CYRINX_LINK_DIRECTION_INBOUND) == 1 })
        let arrived = pair.position
        // A slow phone: when the message is handed over, its clock is behind by the time that decoding took.
        other.stalled = true
        pair.run(seconds: decoding) { false }
        other.stalled = false
        pair.run(seconds: 0.1) { false }
        other.send([1, 2, 3])
        try #require(pair.run(seconds: 30) { ended(own, CYRINX_LINK_DIRECTION_INBOUND) == 1 })
        #expect(ended(own, CYRINX_LINK_DIRECTION_OUTBOUND) == 1)
        let since = pair.sounds.filter { $0.from >= arrived }
        #expect(since.count == 1 && since.first?.end == 1 - sender, "\(since)")
    }

    @Test("An application that does not answer is soon not waited for", arguments: [0, 1])
    func noAnswer(sender: Int) throws {
        let pair = try connected()
        let own = sender == 0 ? pair.a : pair.b
        var waits: [Int] = []
        for message in 1...3 {
            own.send((0..<2_500).map { UInt8(truncatingIfNeeded: $0 &+ message) })
            try #require(pair.run(seconds: 30) { ended(own, CYRINX_LINK_DIRECTION_OUTBOUND) == message })
            pair.run(seconds: 3) { false }
            let data = try #require(pair.sounds.last { $0.end == sender && $0.to - $0.from > 57_600 })
            let receipt = try #require(pair.sounds.first { $0.end != sender && $0.from >= data.to })
            waits.append(receipt.from - data.to)
        }
        #expect(waits[2] < waits[0] && waits[2] < waits[1], "\(waits)")
        #expect(waits[0] < 24_000, "\(waits)")
    }

    /// Nothing followed the greeting, and the first picture got no answer. That is one miss of each kind, not two.
    @Test(
        "One picture without an answer after a greeting does not end the wait for answers", arguments: [0, 1])
    func missesOfEachKind(sender: Int) throws {
        let pair = try connected()
        let (own, other) = sender == 0 ? (pair.a, pair.b) : (pair.b, pair.a)
        other.send(Array(repeating: 1, count: 90))
        try #require(pair.run(seconds: 30) { ended(other, CYRINX_LINK_DIRECTION_OUTBOUND) == 1 })
        pair.run(seconds: 5) { false }
        for picture in 1...2 {
            own.send((0..<2_500).map { UInt8(truncatingIfNeeded: $0 &+ picture) })
            try #require(pair.run(seconds: 30) { ended(other, CYRINX_LINK_DIRECTION_INBOUND) == picture })
            if picture == 1 { pair.run(seconds: 8) { false } }
        }
        let arrived = pair.position
        pair.run(seconds: 0.1) { false }
        other.send([1, 2, 3])
        try #require(pair.run(seconds: 30) { ended(own, CYRINX_LINK_DIRECTION_INBOUND) == 2 })
        let since = pair.sounds.filter { $0.from >= arrived }
        #expect(since.count == 1 && since.first?.end == 1 - sender, "\(since)")
    }

    /// Each application sends a greeting as soon as it is connected, and one of them a picture once its greeting
    /// is confirmed.
    @Test(
        "A picture sent just after a greeting was confirmed goes out in that turn", arguments: [0, 1],
        [0.05, 0.18])
    func afterAGreeting(sender: Int, delay: Double) throws {
        let pair = try connected()
        let own = sender == 0 ? pair.a : pair.b
        pair.a.send(Array(repeating: 1, count: 90))
        pair.b.send(Array(repeating: 2, count: 90))
        try #require(pair.run(seconds: 30) { ended(own, CYRINX_LINK_DIRECTION_OUTBOUND) == 1 })
        let confirmed = pair.position
        pair.run(seconds: delay) { false }
        own.send((0..<2_500).map { UInt8(truncatingIfNeeded: $0) })
        try #require(pair.run(seconds: 30) { ended(own, CYRINX_LINK_DIRECTION_OUTBOUND) == 2 })
        let since = pair.sounds.filter { $0.from >= confirmed }
        let data = try #require(since.firstIndex { $0.to - $0.from > 57_600 })
        #expect(since[...data].allSatisfy { $0.end == sender }, "\(since)")
    }

    /// Reading the frame that opens a connection takes a slow phone a while, and its clock stands still meanwhile.
    @Test(
        "A text sent as soon as the phone is connected goes out in its first sound", arguments: [0, 1],
        [0, 0.3])
    func theFirstText(sender: Int, decoding: Double) throws {
        let phone = { (config: inout cyrinx_link_config_t) in
            ControlSound.byDefault.apply(&config)
            (config.tx_profile_id, config.rx_profile_id) = (14, 14)
        }
        let pair = try makeLinkPair(seed: 5, configureA: phone, configureB: phone)
        let own = sender == 0 ? pair.a : pair.b
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 60) { own.isConnected })
        let connected = pair.position
        own.stalled = true
        pair.run(seconds: decoding) { false }
        own.stalled = false
        pair.run(seconds: 0.08) { false }
        own.send(Array(repeating: 1, count: 30))
        try #require(pair.run(seconds: 30) { ended(own, CYRINX_LINK_DIRECTION_OUTBOUND) == 1 })
        let since = pair.sounds.filter { $0.from >= connected }
        #expect(since.filter { $0.end == sender }.count == 1, "\(since)")
    }

    /// The first greeting brings the turn along, in the same sound that opens the connection for the second phone.
    @Test("Two greetings sent as soon as each phone is connected need one sound each")
    func bothGreet() throws {
        let phone = { (config: inout cyrinx_link_config_t) in
            ControlSound.byDefault.apply(&config)
            (config.tx_profile_id, config.rx_profile_id) = (14, 14)
        }
        let pair = try makeLinkPair(seed: 5, configureA: phone, configureB: phone)
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 60) { pair.a.isConnected || pair.b.isConnected })
        let first = pair.position
        for own in pair.a.isConnected ? [pair.a, pair.b] : [pair.b, pair.a] {
            // A further step would let it read its clock before it falls behind.
            if !own.isConnected { try #require(pair.run(seconds: 30) { own.isConnected }) }
            own.stalled = true
            pair.run(seconds: 0.3) { false }
            own.stalled = false
            pair.run(seconds: 0.08) { false }
            own.send(Array(repeating: 1, count: 30))
        }
        try #require(
            pair.run(seconds: 30) {
                [pair.a, pair.b].allSatisfy { ended($0, CYRINX_LINK_DIRECTION_INBOUND) == 1 }
            })
        let since = pair.sounds.filter { $0.from >= first }
        #expect(since.count == 2 && since.first?.end != since.last?.end, "\(since)")
    }
}
