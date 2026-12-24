import CCyrinx
import Testing

/// Counts the blocks of each bulk frame an endpoint reads, and can spoil the frames of the dense kind.
private final class FrameTally {
    private(set) var blocks: [Int] = []
    var spoilsDense = false

    init(_ endpoint: LinkEndpoint) {
        _ = cyrinx_link_set_rx_filter(
            endpoint.link,
            { context, _, validity, blocks, _ in
                guard let context, let validity else { return }
                let tally = Unmanaged<FrameTally>.fromOpaque(context).takeUnretainedValue()
                tally.blocks.append(Int(blocks))
                if tally.spoilsDense && blocks > 11 {
                    for i in 0..<Int(blocks) where i % 4 != 0 { validity[i] = 0 }
                }
            }, Unmanaged.passUnretained(self).toOpaque())
    }
}

/// `bulk_choice`: messages sent with profile 14 go in whichever of 14, 16, 17 and 18 is quickest for the
/// path (docs/LIVE_LINK.md, "Choosing the bulk sound").
@Suite struct CyrinxLinkBulkChoiceTests {
    /// Two phones with the library's defaults, which have exchanged a short text each way: both have
    /// heard the other, and each holds the other's wish.
    private func phones(_ choice: (UInt32, UInt32), seed: UInt64) throws -> LinkVirtualChannel {
        func phone(_ choice: UInt32) -> (inout cyrinx_link_config_t) -> Void {
            { config in
                let randomSeed = config.random_seed
                config = .defaults
                config.random_seed = randomSeed
                config.tx_profile_id = 14
                config.rx_profile_id = 12
                config.second_rx_profile_id = 14
                config.max_message_bytes = 32_768
                config.bulk_choice = choice
            }
        }
        let pair = try makeLinkPair(seed: seed, configureA: phone(choice.0), configureB: phone(choice.1))
        try #require(exchange(pair, fromA: [1], fromB: [2]))
        return pair
    }

    /// Sends from one end and returns how long the receipt took, in seconds.
    private func send(_ message: [UInt8], from sender: LinkEndpoint, in pair: LinkVirtualChannel) throws
        -> Double
    {
        let receiver = sender === pair.a ? pair.b : pair.a
        let before = sender.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count
        let start = pair.position
        sender.send(message)
        let arrived = pair.run(seconds: 200) {
            sender.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count > before
        }
        try #require(arrived)
        try expectDelivered(message, from: sender, to: receiver)
        return Double(pair.position - start) / 48_000
    }

    @Test("On a good path a picture goes in one dense frame, and a small message in a short one")
    func dense() throws {
        let picture = linkTestPayload(10_800, seed: 1)
        let small = linkTestPayload(2_000, seed: 2)
        var seconds: [Double] = []
        for choice: UInt32 in [1, 0] {
            let pair = try phones((choice, choice), seed: 71)
            let tally = FrameTally(pair.b)
            seconds.append(try send(picture, from: pair.a, in: pair))
            #expect(tally.blocks == (choice == 1 ? [47] : [11, 11, 11, 11]))
            seconds.append(try send(small, from: pair.a, in: pair))
            #expect(tally.blocks.last == (choice == 1 ? 12 : 11))
        }
        print("bulk choice: picture \(seconds[0]) s against \(seconds[2]), small \(seconds[1]) against \(seconds[3])")
        #expect(seconds[0] < 0.6 * seconds[2] && seconds[1] < seconds[3] - 2)
    }

    @Test("When dense frames fail, the listener asks for sturdy ones and the message arrives whole")
    func stepsDown() throws {
        let pair = try phones((1, 1), seed: 72)
        let tally = FrameTally(pair.b)
        tally.spoilsDense = true
        _ = try send(linkTestPayload(10_800, seed: 3), from: pair.a, in: pair)
        #expect(tally.blocks.first == 47 && tally.blocks.last.map { $0 <= 11 } == true)
    }

    @Test("With only one end choosing, both directions stay with the configured profile", arguments: [true, false])
    func onlyOneEnd(first: Bool) throws {
        let pair = try phones(first ? (1, 0) : (0, 1), seed: 73)
        let (atA, atB) = (FrameTally(pair.a), FrameTally(pair.b))
        _ = try send(linkTestPayload(5_000, seed: 4), from: pair.a, in: pair)
        _ = try send(linkTestPayload(5_000, seed: 5), from: pair.b, in: pair)
        #expect(atA.blocks == [11, 11] && atB.blocks == [11, 11])
    }

    @Test("A grant or return may carry a wish; a return with an impossible one is refused")
    func wire() throws {
        let link = try flaggedLink(seed: 74, flags: 0)
        try #require(link.establish())
        link.run(until: link.air.now + 60_000) { link.nodes[0].snapshot().connection.turn == 1 }
        let ids = link.nodes.map { $0.snapshot().local_wire_id }
        let tag = link.nodes[0].snapshot().connection.tag
        let before = link.nodes.map { $0.snapshot() }
        let grant = makeTurn(tag: tag, sequence: 100, lease: 90, from: ids[0], to: ids[1])
        for (type, flags) in [(UInt8(0x2D), UInt8(0x04)), (0x2E, 0x08)] {
            var wished = grant
            wished[0] = type
            wished[13] = type  // a sequence newer than the last
            link.inject(1, control: wished.recrc())
            var returned = grant.returned()
            returned[1] = flags
            link.inject(0, control: returned.recrc())
        }
        #expect(link.nodes.map { $0.snapshot().control_rejected } == before.map(\.control_rejected))
        #expect(link.nodes[1].snapshot().turn_rejected == before[1].turn_rejected)
        var impossible = grant.returned()
        impossible[1] = 0x0C
        link.inject(0, control: impossible.recrc())
        #expect(link.nodes[0].snapshot().control_rejected == before[0].control_rejected + 1)
    }

    @Test("bulk_choice is 0 or 1, and off by default")
    func configuration() throws {
        #expect(cyrinx_link_config_t.defaults.bulk_choice == 0)
        for (choice, expected) in [(UInt32(1), CYRINX_STATUS_OK), (2, CYRINX_STATUS_ERR_INVALID_ARGUMENT)] {
            var config = cyrinx_link_config_t.defaults
            config.random_seed = 9
            config.tx_profile_id = 14
            config.rx_profile_id = 14
            config.bulk_choice = choice
            var link: OpaquePointer?
            defer { cyrinx_link_destroy(link) }
            #expect(cyrinx_link_create(&config, &link) == expected)
        }
    }
}
