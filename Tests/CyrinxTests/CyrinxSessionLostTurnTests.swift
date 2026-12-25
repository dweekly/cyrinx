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
    }

    private static let beacon = makeBeacon(sender: 0x7777_7777, nonce: 9)

    private func role(_ link: MessageLink, _ role: some BinaryInteger) -> Int {
        link.nodes[0].snapshot().connection.role == UInt32(role) ? 0 : 1
    }

    /// How long after a lost grant the initiator takes the turn back, with these sounds. The host reports each
    /// 200 ticks after its start, and again when it is read.
    private func takenBackAfter(_ sounds: (MessageLink) -> [Sound]) throws -> UInt64 {
        let link = try flaggedLink(seed: 19, flags: CYRINX_SESSION_SPEAK_UP)
        try #require(link.establish())
        let node = role(link, CYRINX_SESSION_ROLE_INITIATOR)
        link.run(until: link.air.now + 60_000) { link.air.frames.contains { wireType($0.bytes) == 6 } }
        var lost: UInt64?
        link.air.dropFrame = { _, _, _ in true }
        link.run(until: link.air.now + 60_000) {
            lost = link.air.frames.last { $0.sender == node && wireType($0.bytes) == 4 }?.end
            return (lost ?? .max) >= link.air.now && lost != nil
        }
        let at = try #require(lost)
        let before = link.nodes[node].snapshot().turns_reclaimed
        let epoch = link.nodes[node].snapshot().epoch
        for sound in sounds(link) {
            let noticed = VirtualAir.Event.deliver([], epoch: epoch, airtime: sound.airtime)
            link.air.schedule(at: at + sound.start + 200, node: node, event: noticed)
            guard !sound.bytes.isEmpty else { continue }
            let read = VirtualAir.Event.deliver(sound.bytes, epoch: epoch, airtime: sound.airtime)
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

    @Test("The beacons of a third device do not put off taking it back")
    func beaconsDoNotCount() throws {
        let silent = try takenBackAfter { _ in [] }
        for start in stride(from: UInt64(500), to: silent, by: 700) {
            let after = try takenBackAfter { _ in [Sound(start: start, bytes: Self.beacon)] }
            // The peer may have waited for the beacon to end: it is left the time to begin.
            #expect(after < max(silent, start + 1_100) + 2_100, "\(start): \(after), else \(silent)")
            let unread = try takenBackAfter { _ in [Sound(start: start)] }
            #expect(unread >= start + 200 + 1_100 + 5_200, "\(start): \(unread)")
        }
    }

    @Test("A sound that nobody could read still does, also with a beacon right after it")
    func anUnreadSoundCounts() throws {
        for gap in [UInt64(0), 1, 400] {
            let after = try takenBackAfter { _ in
                [Sound(start: 1_500), Sound(start: 2_600 + gap, bytes: Self.beacon)]
            }
            #expect(after >= 1_700 + 1_100 + 5_200, "\(gap): \(after)")
        }
    }

    /// Whoever sends a text without a turn has not read the grant.
    @Test("A text sent without a turn ends the wait, one sent in a turn does not")
    func aTextWithoutATurn() throws {
        func text(_ link: MessageLink, flags: UInt8) -> [UInt8] {
            var bytes = makeText(tag: link.nodes[0].snapshot().connection.tag, id: 1, [5])
            bytes[6] = flags
            return bytes.recrc()
        }
        let start: UInt64 = 2_500
        let read = start + 4_500
        func after(_ start: UInt64, airtime: UInt64 = 4_500, flags: UInt8) throws -> UInt64 {
            try takenBackAfter { [Sound(start: start, airtime: airtime, bytes: text($0, flags: flags))] }
        }
        #expect(try (read...read + 100).contains(after(start, flags: 3)))
        #expect(try after(start, flags: 1) >= read + 5_200)
        // It may have begun before the grant could be read: then its sender goes on at once.
        let crossed = try after(100, airtime: 1_000, flags: 3)
        #expect((1_500...3_400).contains(crossed), "\(crossed)")
    }

    @Test("A text says whether it was sent without a turn")
    func saysSo() throws {
        let link = try flaggedLink(seed: 12, flags: CYRINX_SESSION_SPEAK_UP)
        try #require(link.establish())
        let node = role(link, CYRINX_SESSION_ROLE_RESPONDER)
        let returns = { link.air.frames.filter { wireType($0.bytes) == 6 }.count }
        let before = returns()
        link.run(until: link.air.now + 60_000) { returns() > before + 1 }
        link.run(until: link.air.now + 6_000) { false }
        link.send(node, [1], reliable: true)
        link.run(until: link.air.now + 60_000) { link.settled }
        link.send(1 - node, [2], reliable: true)
        link.run(until: link.air.now + 60_000) { link.settled }
        let texts = link.air.frames.filter { wireType($0.bytes) == 11 }
        #expect(texts.map(\.sender) == [node, 1 - node])
        #expect(texts.map { $0.bytes[6] } == [3, 1])
        #expect(link.claimed[node] == [[2]] && link.claimed[1 - node] == [[1]])
    }
}
