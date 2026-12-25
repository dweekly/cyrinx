import CCyrinx
import Testing

/// A device heard for the first time while the connected peer is silent may be that peer, restarted. An
/// endpoint that speaks up asks the peer (docs/SESSION_ENGINE.md, "Asking a doubted peer").
@Suite("A new device is heard during a conversation")
struct CyrinxSessionDoubtedPeerTests {
    private static let active = CYRINX_SESSION_CONNECTION_ACTIVE.rawValue
    private static let stranger: UInt32 = 0x7777_7777
    /// Two of the longest beacon intervals of the default configuration, 6,000 ticks and as much jitter.
    private static let leastSilence: UInt64 = 24_000

    /// Without a new device neither side says anything for 30,000 ticks.
    private static func configure(_ config: inout cyrinx_session_config_t) {
        withTexts(&config)
        config.max_message_bytes = CYRINX_SESSION_MAX_MESSAGE
        config.text_airtime_ticks = 4_500
        config.idle_poll_ticks = 30_000
        config.association_flags |= CYRINX_SESSION_SPEAK_UP
    }

    /// An idle conversation, and which node has the role.
    private static func idle(
        initiator: Bool, seed: UInt64, poll: UInt64 = 30_000
    ) throws -> (MessageLink, Int) {
        let link = try MessageLink(seed: seed) { _, config in
            configure(&config)
            config.idle_poll_ticks = poll
        }
        try #require(link.establish())
        let role = UInt32(initiator ? CYRINX_SESSION_ROLE_INITIATOR : CYRINX_SESSION_ROLE_RESPONDER)
        let node = link.nodes[0].snapshot().connection.role == role ? 0 : 1
        func returned() -> Bool {
            guard let last = link.air.frames.last else { return false }
            return wireType(last.bytes) == 6 && last.end + 1_000 < link.air.now
        }
        link.run(until: link.air.now + 60_000, returned)
        try #require(returned())
        return (link, node)
    }

    /// `node` hears a beacon now and every `interval` after.
    private static func beacons(
        _ link: MessageLink, to node: Int, from sender: UInt32 = stranger, count: Int = 1,
        every interval: UInt64 = 9_000
    ) {
        let epoch = link.nodes[node].snapshot().epoch
        for index in 0..<count {
            link.air.schedule(
                at: link.air.now + 1 + UInt64(index) * interval, node: node,
                event: .deliver(
                    makeBeacon(sender: sender, nonce: 9, flags: 1), epoch: epoch, airtime: 1_100))
        }
    }

    /// The turn messages `node` sent since `tick`: grants, or returns.
    private static func questions(_ link: MessageLink, _ node: Int, since tick: UInt64) -> [VirtualAir.Frame]
    {
        link.air.frames.filter {
            $0.sender == node && $0.start > tick && [4, 6].contains(wireType($0.bytes))
        }
    }

    @Test(
        "A silent peer is asked again and then given up",
        arguments: [true, false], [stranger, nil])
    func aSilentPeer(initiator: Bool, device: UInt32?) throws {
        let (link, node) = try Self.idle(initiator: initiator, seed: 1)
        link.air.dropFrame = { sender, _, _ in sender != node }
        let from = link.air.now
        // Another device, or the peer itself, which no longer knows of the connection.
        let sender = device ?? link.nodes[node].snapshot().connection.peer_wire_id
        Self.beacons(link, to: node, from: sender, count: 10)
        link.run(until: from + 100_000) { link.nodes[node].snapshot().connection.state != Self.active }
        let asked = Self.questions(link, node, since: from).count
        let connection = link.nodes[node].snapshot().connection
        #expect(connection.reason == CYRINX_SESSION_REASON_LINK_TIMEOUT.rawValue)
        #expect(asked == 3 || (initiator && asked == 4), "asked \(asked) times")
        #expect(link.air.now - from > Self.leastSilence - 3_000)
        #expect(link.air.now - from < 40_000, "63,076 for a responder that does not ask")
    }

    @Test(
        "A peer that is there answers, and is not asked again", arguments: [true, false], [UInt64(1), 2, 3])
    func aLivePeer(initiator: Bool, seed: UInt64) throws {
        let (link, node) = try Self.idle(initiator: initiator, seed: seed)
        let from = link.air.now
        Self.beacons(link, to: node, count: 20)
        link.run(until: from + 20_000)
        // The answer to a responder's question is a turn.
        let frames = link.air.frames.filter { $0.start > from }
        #expect(frames.map(\.sender) == (initiator ? [node, 1 - node] : [node, 1 - node, node]))
        link.run(until: from + 100_000)
        #expect(link.nodes.allSatisfy { $0.snapshot().connection.state == Self.active })
        #expect(Self.questions(link, node, since: from).count <= 6, "one more for each idle poll")
    }

    /// They may have been lost by chance, and were no reason for doubt when they were lent.
    @Test("Turns lent before the new device was heard are not questions", arguments: [1, 2])
    func turnsBeforeTheDoubt(turns: Int) throws {
        let (link, node) = try Self.idle(initiator: true, seed: 1, poll: 12_000)
        link.air.dropFrame = { sender, _, _ in sender != node }
        let from = link.air.now
        func lent() -> [VirtualAir.Frame] { Self.questions(link, node, since: from) }
        link.run(until: from + 60_000) { lent().count == turns && lent()[turns - 1].end < link.air.now }
        try #require(lent().count == turns)
        let heard = link.air.now
        Self.beacons(link, to: node, count: 10)
        link.run(until: heard + 100_000) { link.nodes[node].snapshot().connection.state != Self.active }
        let asked = Self.questions(link, node, since: heard).count
        #expect(asked == 3, "asked \(asked) times")
    }

    /// The peer did not read the last grants, so it asks under the number of an earlier one. The initiator
    /// threw that away before, and gave up a peer that it had heard.
    @Test("A question under an old number is answered", arguments: (4..<24).map { UInt64($0) * 1_000 })
    func anOldNumber(delay: UInt64) throws {
        let (link, node) = try Self.idle(initiator: true, seed: 1)
        var question = try #require(link.air.frames.last).bytes  // the return of the last grant it read
        question[1] = 1  // it asks for a turn
        link.air.dropFrame = { sender, _, _ in sender != node }  // nothing else of it is heard
        let asked = link.air.now + delay
        Self.beacons(link, to: node, count: 8)
        let epoch = link.nodes[node].snapshot().epoch
        link.air.schedule(
            at: asked, node: node, event: .deliver(question.recrc(), epoch: epoch, airtime: 1_130))
        link.run(until: asked + 1_000)
        let own = link.air.frames.filter { $0.sender == node }
        // Not when a grant is on the air or ended so late that the peer may not have read it before it asked.
        if !own.contains(where: { $0.start < asked && $0.end + 2_000 >= asked }) {
            #expect(own.last?.start == asked)
        }
        // Three questions without an answer would have ended it by now.
        link.run(until: asked - delay + 28_000)
        #expect(link.nodes[node].snapshot().connection.state == Self.active)
    }

    /// So long after the last sound of the peer that one more turn without an answer would end the
    /// connection, even without further questions. The question's own turn must not be that one.
    /// `beacon` is when the new device is first heard after that, `question` when the question is, and
    /// `request` when another device asks to connect to the new one, which ends the doubt.
    @Test(
        "A question late in a long silence saves the connection",
        arguments: [
            (beacon: 0, question: 1_000, request: nil), (0, 4_000, nil), (0, 6_000, nil), (0, 9_000, nil),
            (0, 4_300, 1_000), (0, 6_000, 4_000), (2_000, 0, nil), (4_000, 0, nil),
        ] as [(beacon: UInt64, question: UInt64, request: UInt64?)])
    func aLateQuestion(beacon: UInt64, question at: UInt64, request: UInt64?) throws {
        let (link, node) = try Self.idle(initiator: true, seed: 1)
        var question = try #require(link.air.frames.last).bytes
        question[1] = 1
        link.air.dropFrame = { sender, _, _ in sender != node }
        link.run(until: link.air.now + 64_000)  // past lease, answer, poll and airtime
        #expect(link.nodes[node].snapshot().connection.state == Self.active)
        let from = link.air.now
        let epoch = link.nodes[node].snapshot().epoch
        func hear(_ bytes: [UInt8], at tick: UInt64) {
            link.air.schedule(
                at: from + 1 + tick, node: node, event: .deliver(bytes, epoch: epoch, airtime: 1_100))
        }
        hear(question.recrc(), at: at)
        for index in 0..<3 {
            hear(makeBeacon(sender: Self.stranger, nonce: 9, flags: 1), at: beacon + UInt64(index) * 5_000)
        }
        if let request {
            hear(makeAssociation(request: true, sender: 0x55, target: Self.stranger, tag: 9), at: request)
        }
        link.run(until: from + at + 14_000)
        #expect(link.nodes[node].snapshot().connection.state == Self.active)
        #expect(Self.questions(link, node, since: from + at).count >= 1)
    }

    @Test("When both hear the device, only the initiator asks")
    func bothHearIt() throws {
        let (link, node) = try Self.idle(initiator: true, seed: 1)
        let from = link.air.now
        Self.beacons(link, to: 0)
        Self.beacons(link, to: 1)
        link.run(until: from + 20_000)
        #expect(link.air.frames.filter { $0.start > from }.map(\.sender) == [node, 1 - node])
    }

    /// The one that was heard first is answered, so it is not the peer.
    @Test("Two others that connect to each other end the doubt", arguments: [true, false])
    func twoOthersConnect(initiator: Bool) throws {
        let (link, node) = try Self.idle(initiator: initiator, seed: 1, poll: 12_000)
        link.air.dropFrame = { sender, _, _ in sender != node }
        let from = link.air.now
        Self.beacons(link, to: node)
        let request = makeAssociation(request: true, sender: 0x55, target: Self.stranger, tag: 9)
        let epoch = link.nodes[node].snapshot().epoch
        // Reported as a sound first, as a host does where the flag is used, and read when it ends.
        link.air.schedule(at: from + 500, node: node, event: .deliver([], epoch: epoch, airtime: 1_000))
        link.air.schedule(
            at: from + 1_400, node: node, event: .deliver(request, epoch: epoch, airtime: 1_100))
        link.run(until: from + 8_000)
        #expect(Self.questions(link, node, since: from).isEmpty)
        // Its ordinary turns that go unanswered do not end the connection sooner either.
        link.run(until: from + 100_000) { link.nodes[node].snapshot().connection.state != Self.active }
        #expect(link.air.now - from > 50_000, "33,500 for an initiator that still doubted")
    }

    /// The timer must not be set again and again for a question that has to wait: the air would report it.
    @Test("A question waits for a sound that cannot be read yet", arguments: [0, 1, 2, 3])
    func aSoundWhenAQuestionIsDue(question: Int) throws {
        let (quiet, node) = try Self.idle(initiator: false, seed: 1)
        quiet.air.dropFrame = { sender, _, _ in sender != node }
        let start = quiet.air.now
        Self.beacons(quiet, to: node)
        quiet.run(until: start + 100_000) { quiet.nodes[node].snapshot().connection.state != Self.active }
        let asked = Self.questions(quiet, node, since: start)
        try #require(asked.count == 3)
        let due = question < 3 ? asked[question].start : quiet.air.now

        let (link, same) = try Self.idle(initiator: false, seed: 1)
        try #require(link.air.now == start && same == node)
        link.air.dropFrame = { sender, _, _ in sender != node }
        Self.beacons(link, to: node)
        let epoch = link.nodes[node].snapshot().epoch
        link.air.schedule(at: due - 200, node: node, event: .deliver([], epoch: epoch, airtime: 1_000))
        link.run(until: start + 100_000) { link.nodes[node].snapshot().connection.state != Self.active }
        let after = Self.questions(link, node, since: start)
        #expect(after.count == 3)
        if question < 3 { #expect(after[question].start >= due + 800) }
        #expect(link.air.now >= quiet.air.now && link.air.now <= quiet.air.now + 1_000)
    }

    /// A responder's connection, and what becomes of it once a new device is heard; `status` is what the host
    /// says of each transmission.
    private static func alone(
        granted: Bool = true, status: cyrinx_abi_status_t = CYRINX_STATUS_OK, expiry: UInt64? = nil
    ) throws -> (ended: UInt64, sent: Int) {
        let pair = try HandPair { config in
            Self.configure(&config)
            config.peer_expiry_ticks = expiry ?? config.peer_expiry_ticks
        }
        pair.hear(makeAssociation(request: true, sender: pair.peerId, target: pair.local, tag: 0x690))
        while pair.inFlight == nil { pair.fire() }
        pair.done(at: pair.engine.now + 3_200)
        pair.engine.now += 1_000
        if granted {
            pair.hear(pair.turnIn(1, lease: 13))
        } else {
            // A message shows, as a grant would, that it heard our acceptance.
            pair.hear(makeText(tag: pair.tag, id: 0x8001, [5], reliable: false))
        }
        #expect(pair.connection.state == Self.active)
        let heard = pair.engine.now
        if pair.inFlight != nil { pair.done(at: heard + 3_200) }  // its return
        pair.engine.now = heard + 3_300
        pair.note(pair.engine.receive(makeBeacon(sender: 0x55, nonce: 1, flags: 1)))
        var sent = 0
        var steps = 0
        while pair.connection.state == Self.active, pair.engine.now < heard + 100_000 {
            steps += 1
            try #require(steps < 1_000, "the timer is set again and again at \(pair.engine.now - heard)")
            if pair.inFlight != nil {
                sent += 1
                pair.done(at: pair.engine.now + 3_200, status: status)
            } else {
                pair.fire()
            }
        }
        return (pair.engine.now - heard, sent)
    }

    @Test("A responder that was never lent a turn has none to return, and does not ask")
    func neverLentATurn() throws {
        let alone = try Self.alone(granted: false)
        #expect(alone.sent == 0 && alone.ended > 63_000, "\(alone)")
    }

    @Test("When the new device is gone before the questions are over, the connection stays")
    func theDeviceIsGone() throws {
        let alone = try Self.alone(expiry: 20_000)
        #expect(alone.sent == 3 && alone.ended > 63_000, "\(alone)")
    }

    @Test("A question that was never played does not count, and is asked again")
    func aQuestionThatWasNotPlayed() throws {
        let played = try Self.alone()
        #expect(played.sent == 3 && played.ended < 40_000)
        let failed = try Self.alone(status: CYRINX_STATUS_ERR_INTERNAL)
        #expect(failed.sent > 5 && failed.ended > 63_000)
    }
}
