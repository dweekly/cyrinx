import CCyrinx
import Testing

private let confirmed = CYRINX_SESSION_OUTCOME_RECEIPT_CONFIRMED

/// An endpoint that speaks up decides what to send once the sound it hears is over.
@Suite struct CyrinxSessionListeningTests {
    private func parts(_ frame: VirtualAir.Frame) -> [UInt8] { bundleParts(frame.bytes).map(wireType) }

    /// A quiet connection, both ends idle.
    private struct Quiet {
        let link: MessageLink
        let opener: Int
        /// When the opener will next offer a turn, with nothing to say.
        let offer: UInt64
    }

    private func quietLink() throws -> Quiet {
        let link = try flaggedLink(seed: 20, flags: CYRINX_SESSION_SPEAK_UP | CYRINX_SESSION_BUNDLE)
        try #require(link.establish())
        let role = UInt32(CYRINX_SESSION_ROLE_INITIATOR)
        let opener = link.nodes[0].snapshot().connection.role == role ? 0 : 1
        let offers = { link.air.frames.filter { wireType($0.bytes) == 4 }.map(\.start) }
        let seen = offers().count
        link.run(until: link.air.now + 60_000) { offers().count >= seen + 3 }
        let last = Array(offers().suffix(2))
        try #require(last.count == 2)
        return Quiet(link: link, opener: opener, offer: last[1] + (last[1] - last[0]))
    }

    /// Sound that `node` hears from now on for `airtime`, and that never turns into a frame.
    private func noise(_ link: MessageLink, _ node: Int, at tick: UInt64, _ airtime: UInt64) {
        let epoch = link.nodes[node].snapshot().epoch
        link.air.schedule(at: tick, node: node, event: .deliver([], epoch: epoch, airtime: airtime))
    }

    /// The responder speaks up; before its text can be read, the opener gets a message of its own or is
    /// due to offer a turn. It listens to the end, so that what it sends then carries the receipt.
    @Test(arguments: [true, false])
    func theReceiptGoesAlong(message: Bool) throws {
        let quiet = try quietLink()
        let (link, opener) = (quiet.link, quiet.opener)
        link.run(until: quiet.offer - (message ? 4_000 : 500)) { false }
        let at = link.air.now
        let text = link.send(1 - opener, [7], reliable: true)
        link.run(until: at + 500) { false }
        let own = message ? link.send(opener, [8], reliable: true) : nil
        link.run(until: at + 60_000) { link.settled }
        let after = link.air.frames.filter { $0.start >= at }
        try #require(after.count > 1)
        #expect(after[0].sender != opener && parts(after[0]) == [11])
        #expect(after[1].sender == opener && after[1].start >= after[0].end)
        #expect(parts(after[1]) == (message ? [8, 11, 4] : [8, 4]))
        #expect(link.transfer(1 - opener, text.handle)?.outcome == confirmed)
        if let own { #expect(link.transfer(opener, own.handle)?.outcome == confirmed) }
    }

    /// What was heard is never read. The message goes when it is over, not at the next idle offer.
    @Test func aFalseAlarmDelaysNoMessage() throws {
        let quiet = try quietLink()
        let (link, opener) = (quiet.link, quiet.opener)
        link.run(until: quiet.offer - 8_000) { false }
        let at = link.air.now
        noise(link, opener, at: at + 10, 640)
        link.run(until: at + 250) { false }
        let text = link.send(opener, [8], reliable: true)
        noise(link, opener, at: at + 600, 500)
        noise(link, opener, at: at + 650, 100)  // over sooner: the wait stays
        link.run(until: at + 60_000) { link.settled }
        let first = try #require(link.air.frames.first { $0.start >= at })
        #expect(first.sender == opener && (at + 1_100...at + 1_102).contains(first.start))
        #expect(link.transfer(opener, text.handle)?.outcome == confirmed)
    }

    /// A message that cannot be sent yet spends no round, and one cancelled meanwhile no message id.
    @Test func nothingIsPlannedWhileListening() throws {
        let quiet = try quietLink()
        let (link, opener) = (quiet.link, quiet.opener)
        let first = link.send(opener, [1], reliable: true)
        link.run(until: link.air.now + 60_000) { link.settled }
        let id = try #require(link.transfer(opener, first.handle)).message_id
        noise(link, opener, at: link.air.now + 10, 3_000)
        link.run(until: link.air.now + 250) { false }
        let cancelled = link.send(opener, [2], reliable: true)
        #expect(link.transfer(opener, cancelled.handle)?.rounds == 0)
        link.air.command(opener, CYRINX_SESSION_INPUT_CANCEL) { $0.handle = cancelled.handle }
        let unsent = link.transfer(opener, cancelled.handle)?.reason
        #expect(unsent == CYRINX_SESSION_REASON_CANCEL_BEFORE_RENDER.rawValue)
        let kept = link.send(opener, [3], reliable: true)
        link.run(until: link.air.now + 60_000) { link.settled }
        let sent = try #require(link.transfer(opener, kept.handle))
        #expect(sent.outcome == confirmed && sent.rounds == 1 && sent.message_id == id + 1)
        #expect(link.claimed[1 - opener] == [[1], [3]])
    }

    /// The turn lent does not come back. Sound begins at the very tick at which it is taken back: the
    /// message waiting for the turn is not planned either.
    @Test func aTurnTakenBackIntoSoundPlansNothing() throws {
        let quiet = try quietLink()
        let (link, opener) = (quiet.link, quiet.opener)
        link.air.dropFrame = { from, _, _ in from == opener }
        defer { link.air.dropFrame = { _, _, _ in false } }
        link.air.run(until: quiet.offer + 1_500)
        let text = link.send(opener, [5], reliable: true)
        let due = link.nodes[opener].snapshot().turns_reclaimed
        // Told of the sound after the latest moment for that, before its timer has run.
        link.nodes[opener].now += 27_500
        link.nodes[opener].receive([], airtime: 3_000)
        #expect(link.nodes[opener].snapshot().turns_reclaimed == due + 1)
        #expect(link.transfer(opener, text.handle)?.rounds == 0)
    }

    /// An outdated callback just as the sound ends: the wake-up stays, with nothing else to bring one about.
    @Test func anOutdatedCallbackKeepsTheWakeUp() throws {
        let quiet = try quietLink()
        let (link, opener) = (quiet.link, quiet.opener)
        link.run(until: quiet.offer - 8_000) { false }
        let at = link.air.now
        noise(link, opener, at: at + 10, 640)
        var input = SessionEngine.emptyInput(CYRINX_SESSION_INPUT_TX_DONE)
        input.epoch = link.nodes[opener].snapshot().epoch
        input.token = 9999
        link.air.schedule(at: at + 650, node: opener, event: .input(input), first: true)
        link.run(until: at + 250) { false }
        let text = link.send(opener, [8], reliable: true)
        link.run(until: at + 60_000) { link.settled }
        let first = try #require(link.air.frames.first { $0.start >= at })
        #expect(first.sender == opener && (at + 650...at + 652).contains(first.start))
        #expect(link.transfer(opener, text.handle)?.outcome == confirmed)
    }

    /// Sound in the moment the responder keeps for its application's first message. The timer waits for the
    /// end of the sound, and an outdated callback at that very tick does not take the wake-up away.
    @Test(arguments: [false, true])
    func theFirstMomentPassesWhileListening(outdated: Bool) throws {
        let link = try flaggedLink(seed: 28, flags: CYRINX_SESSION_SPEAK_UP | CYRINX_SESSION_BUNDLE)
        let air = link.air
        var began: UInt64 = 0
        air.afterEvent = { [unowned link] node in
            let snapshot = link.nodes[node].snapshot()
            let active = snapshot.connection.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue
            guard active, node == 1, began == 0 else { return }
            began = link.air.now
            link.air.schedule(
                at: began + 100, node: node, event: .deliver([], epoch: snapshot.epoch, airtime: 640))
            guard outdated else { return }
            var input = SessionEngine.emptyInput(CYRINX_SESSION_INPUT_TX_DONE)
            input.epoch = snapshot.epoch
            input.token = 9999
            link.air.schedule(at: began + 740, node: node, event: .input(input), first: true)
        }
        defer { air.afterEvent = { _ in } }
        try #require(link.establish())
        link.run(until: air.now + 10_000) { false }
        let reply = try #require(air.frames.first { $0.sender == 1 && $0.start >= began && began > 0 })
        #expect((began + 740...began + 742).contains(reply.start))
        #expect((link.nodes[1].snapshot().stale_results > 0) == outdated)
    }

    /// The other side sends one text; `answer`, if any, is given to it `late` ticks after its receipt.
    /// Returns what the frames after that receipt carry and how long after it the first one starts.
    private func afterReceipt(_ answer: [UInt8]?, late: UInt64 = 0) throws -> (types: [[UInt8]], wait: UInt64)
    {
        let link = try flaggedLink(seed: 31, flags: CYRINX_SESSION_BUNDLE)
        try #require(link.establish())
        let first = link.send(1, [1], reliable: true).handle
        for _ in 0..<60_000 where link.transfer(1, first)?.outcome != confirmed {
            link.air.run(until: link.air.now + 1)
            link.drainMailboxes()
        }
        try #require(link.transfer(1, first)?.outcome == confirmed)
        let (told, before) = (link.air.now, link.air.frames.count)
        link.air.run(until: told + late)
        let second = answer.map { link.send(1, $0, reliable: true).handle }
        link.run(until: told + 60_000) { link.air.frames.count > before + 1 && link.settled }
        if let second { #expect(link.transfer(1, second)?.outcome == confirmed) }
        let next = try #require(link.air.frames.dropFirst(before).first)
        return (link.air.frames[before...].map(parts), next.start - told)
    }

    @Test("Where both speak up, a turn has room for a long message without asking for it")
    func theFullLease() throws {
        let quiet = try quietLink()
        let (link, other) = (quiet.link, 1 - quiet.opener)
        // It has just heard a sound, so it waits for the offer instead of sending at once.
        noise(link, other, at: quiet.offer - 500, 400)
        link.air.run(until: quiet.offer - 1)
        let before = link.air.frames.count
        let sent = link.send(other, [UInt8](repeating: 5, count: 2_000), reliable: true)
        link.run(until: link.air.now + 60_000) { link.settled }
        #expect(link.transfer(other, sent.handle)?.outcome == confirmed)
        let grant = try #require(link.air.frames[before...].first { wireType($0.bytes) == 4 })
        let answer = link.air.frames.first { $0.start > grant.start && $0.sender == other }
        #expect(grant.bytes[1] == 96 && answer.map { parts($0) } == [7], "the announcement, no return")
    }

    @Test("A turn that comes with a receipt is kept a moment for the application's next message")
    func theNextMessageGoesAlong() throws {
        let idle = try afterReceipt(nil)
        #expect(idle.types.first == [6] && idle.wait == 300)
        for late: UInt64 in [0, 299] {
            let next = try afterReceipt([2], late: late)
            #expect(next.types.first == [11, 6] && next.wait == late, "\(late) ticks after the receipt")
        }
    }
}
