import CCyrinx
import Testing

/// What an initiator that speaks up hears while a turn it lent is lost
/// (docs/SESSION_ENGINE.md, "A lost grant or return").
@Suite("A turn that was lent and lost")
struct CyrinxSessionLostTurnTests {
    private struct Sound {
        let start: UInt64
        var airtime: UInt64 = 1_100
        /// What it is read as when it ends, or empty if it never is.
        var bytes: [UInt8] = []
        /// Or the data blocks it is read as.
        var blocks: [[UInt8]] = []
    }

    private static let beacon = makeBeacon(sender: 0x7777_7777, nonce: 9)

    private func role(_ link: MessageLink, _ role: some BinaryInteger) -> Int {
        link.nodes[0].snapshot().connection.role == UInt32(role) ? 0 : 1
    }

    /// How long after a lost grant, the first or the second in a row, the initiator takes the turn back, with
    /// these sounds. The host reports each 200 ticks after its start, and again when it is read.
    private func takenBackAfter(second: Bool = false, _ sounds: (MessageLink) -> [Sound]) throws -> UInt64 {
        let link = try flaggedLink(seed: 19, flags: CYRINX_SESSION_SPEAK_UP)
        try #require(link.establish())
        let node = role(link, CYRINX_SESSION_ROLE_INITIATOR)
        link.run(until: link.air.now + 60_000) { link.air.frames.contains { wireType($0.bytes) == 6 } }
        var lost = 0
        link.air.dropFrame = { sender, bytes, _ in
            lost += sender == node && wireType(bytes) == 4 ? 1 : 0
            return lost > 0
        }
        link.run(until: link.air.now + 60_000) { lost == (second ? 2 : 1) }
        let at = try #require(link.air.frames.last { $0.sender == node && wireType($0.bytes) == 4 }).end
        let before = link.nodes[node].snapshot().turns_reclaimed
        let epoch = link.nodes[node].snapshot().epoch
        for sound in sounds(link) {
            let noticed = VirtualAir.Event.deliver([], epoch: epoch, airtime: sound.airtime)
            link.air.schedule(at: at + sound.start + 200, node: node, event: noticed)
            guard !sound.bytes.isEmpty || !sound.blocks.isEmpty else { continue }
            let bulk = VirtualAir.BulkDelivery(
                bytes: sound.blocks.flatMap { $0 }, valid: sound.blocks.map { _ in 1 }, blockBytes: 256,
                profile: 14, epoch: epoch, airtime: sound.airtime)
            let read =
                sound.blocks.isEmpty
                ? VirtualAir.Event.deliver(sound.bytes, epoch: epoch, airtime: sound.airtime)
                : .deliverBulk(bulk)
            link.air.schedule(at: at + sound.start + sound.airtime, node: node, event: read)
        }
        var tick = at
        while link.nodes[node].snapshot().turns_reclaimed == before {
            tick += 50
            try #require(tick < at + 90_000)
            link.air.run(until: tick)
        }
        return tick - at
    }

    // An answer time is 5,200 here: a latency of 2,000 and a control message of 3,200.
    @Test("The beacons of a third device do not put off taking it back")
    func beaconsDoNotCount() throws {
        let silent = try takenBackAfter { _ in [] }
        for start in stride(from: UInt64(100), to: silent - 200, by: 300) {
            let after = try takenBackAfter { _ in [Sound(start: start, bytes: Self.beacon)] }
            // The peer may have waited for the beacon to end: it is left half a latency to begin.
            #expect(after <= max(silent, start + 1_100 + 1_000) + 50, "\(start): \(after), else \(silent)")
            let unread = try takenBackAfter { _ in [Sound(start: start)] }
            #expect(unread >= start + 200 + 1_100 + 5_200, "\(start): \(unread)")
        }
    }

    /// Taking back a second one can end the connection.
    @Test("They do for the second in a row")
    func beaconsCountForTheSecond() throws {
        let after = try takenBackAfter(second: true) { _ in [Sound(start: 1_500, bytes: Self.beacon)] }
        #expect(after >= 1_500 + 1_100 + 5_200, "\(after)")
    }

    @Test("A sound that nobody could read still does, also with a beacon right after it")
    func anUnreadSoundCounts() throws {
        for gap in [UInt64(0), 1, 400] {
            let after = try takenBackAfter { _ in
                [Sound(start: 500), Sound(start: 1_600 + gap, bytes: Self.beacon)]
            }
            #expect(after >= 700 + 1_100 + 5_200, "\(gap): \(after)")
        }
    }

    /// A peer that has the turn sends something right behind its text.
    @Test("After a text of the peer's, silence soon ends the wait, a sound does not")
    func aTextFollowedByNothing() throws {
        func text(_ link: MessageLink, id: UInt16 = 1) -> [UInt8] {
            makeText(tag: link.nodes[0].snapshot().connection.tag, id: id, [5])
        }
        let start: UInt64 = 500
        let read = start + 1_100
        let silent = try takenBackAfter { [Sound(start: start, bytes: text($0))] }
        // The airtime given with it, which may be another sound's, and half the latency.
        #expect((read + 1_000...read + 1_100 + 1_000 + 50).contains(silent), "\(silent)")
        let followed = try takenBackAfter {
            [Sound(start: start, bytes: text($0)), Sound(start: read + 500)]
        }
        #expect(followed >= read + 500 + 200 + 1_100 + 5_200, "\(followed)")
        // Noticed before the text was read, and long.
        let bulk = try takenBackAfter {
            [Sound(start: read - 300, airtime: 4_000), Sound(start: start, bytes: text($0))]
        }
        #expect(bulk >= read + 3_900, "\(bulk)")
        // One that is refused, here as from the wrong side, counts as any sound.
        let refused = try takenBackAfter { [Sound(start: start, bytes: text($0, id: 0x8001))] }
        #expect(refused >= read + 5_200, "\(refused)")
    }

    /// Not after a sound with only its beginning: more is to come.
    @Test("The same after the end of a longer message")
    func aLongerMessageFollowedByNothing() throws {
        let message = [UInt8](repeating: 7, count: 600)
        for whole in [true, false] {
            let after = try takenBackAfter { link in
                let tag = link.nodes[0].snapshot().connection.tag
                let announce = makeAnnounce(tag: tag, id: 1, length: 600, digest: digestPrefix(message))
                let blocks = makeBlocks(tag: tag, id: 1, message: message).prefix(whole ? 3 : 2)
                let bulk = Sound(start: 1_700, airtime: 1_500, blocks: Array(blocks))
                return [Sound(start: 500, bytes: announce), bulk]
            }
            // It was read at 3,200, with an airtime of 1,500.
            #expect(
                whole ? after <= 3_200 + 1_500 + 1_000 + 50 : after >= 3_200 + 5_200, "\(whole): \(after)")
        }
    }

    /// Its return may have ended and still be on its way. If every wait were short, a peer that sends a text in
    /// each turn, and whose returns are always read late, would have none of them accepted.
    @Test("The second wait in a row is a full one, also after a text")
    func aTextDoesNotShortenTheSecond() throws {
        let start: UInt64 = 500
        let after = try takenBackAfter(second: true) { link in
            let text = makeText(tag: link.nodes[0].snapshot().connection.tag, id: 1, [5])
            return [Sound(start: start, bytes: text)]
        }
        #expect(after >= start + 1_100 + 5_200, "\(after)")
    }

    @Test("A refused text is not taken for one, also right after a message that was accepted")
    func aRefusedTextInTheSameTick() throws {
        let start: UInt64 = 500
        let after = try takenBackAfter { link in
            let tag = link.nodes[0].snapshot().connection.tag
            let announced = makeAnnounce(tag: tag, id: 1, length: 600, digest: [1, 2, 3, 4])
            let refused = makeText(tag: tag, id: 0x8001, [5])
            return [announced, refused].map { Sound(start: start, bytes: $0) }
        }
        #expect(after >= start + 1_100 + 5_200, "\(after)")
    }

    /// Texts both ways, with a beacon of a third device right after every turn lent.
    @Test("A peer that answers is not talked over")
    func aLivePeerKeepsItsTurn() throws {
        for seed in testSeeds(10) {
            let link = try flaggedLink(seed: seed, flags: CYRINX_SESSION_SPEAK_UP)
            try #require(link.establish())
            let node = role(link, CYRINX_SESSION_ROLE_INITIATOR)
            let epoch = link.nodes[node].snapshot().epoch
            let first = link.air.now
            for number: UInt8 in 0..<4 {
                link.send(node, [number], reliable: true)
                link.send(1 - node, [number], reliable: true)
            }
            var beacons = 0
            link.run(until: first + 200_000) {
                let grants = link.air.frames.filter {
                    $0.sender == node && $0.start >= first && wireType($0.bytes) == 4
                }
                if grants.count > beacons, let end = grants.last?.end {
                    beacons = grants.count
                    let heard = VirtualAir.Event.deliver([], epoch: epoch, airtime: 1_100)
                    link.air.schedule(at: max(end, link.air.now) + 300, node: node, event: heard)
                    let read = VirtualAir.Event.deliver(Self.beacon, epoch: epoch, airtime: 1_100)
                    link.air.schedule(at: max(end, link.air.now) + 1_200, node: node, event: read)
                }
                return link.settled
            }
            #expect(link.settled && beacons > 1, "seed \(seed): \(beacons)")
            #expect(link.nodes[node].snapshot().turns_reclaimed == 0, "seed \(seed)")
            #expect(link.claimed == [0, 1].map { _ in (0..<4).map { [$0] } }, "seed \(seed)")
        }
    }
}
