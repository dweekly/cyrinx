import CCyrinx
import Testing

@Suite("Live link: a device that restarts")
struct CyrinxLinkRestartTests {
    @Test("One that restarts while the other is calling it is connected to under its new id")
    func restartWhileTheOtherIsCalling() throws {
        for seed in testCases([UInt64](1...6), reduced: { $0 == 1 }) {
            let pair = try makeLinkPair(seed: seed)
            pair.a.start()
            pair.b.start()
            func calling(_ end: LinkEndpoint) -> Bool {
                let now = end.snapshot()
                return now.connection_state == CYRINX_LINK_CONNECTION_ESTABLISHING && now.role == 0
            }
            try #require(pair.run(seconds: 120) { calling(pair.a) || calling(pair.b) }, "seed \(seed)")
            let other = calling(pair.a) ? pair.b : pair.a
            other.stop()
            pair.run(seconds: 8)
            other.start()
            let connected = pair.run(seconds: 120) {
                [pair.a, pair.b].allSatisfy {
                    $0.snapshot().connection_state == CYRINX_LINK_CONNECTION_ACTIVE
                }
            }
            #expect(connected, "seed \(seed)")
        }
    }

    /// Seconds from the restart until both are connected again.
    private static func reconnection(seed: UInt64, restartsInitiator: Bool) throws -> Double {
        let pair = try makeLinkPair(seed: seed)
        pair.a.start()
        pair.b.start()
        let active = {
            [pair.a, pair.b].allSatisfy { $0.snapshot().connection_state == CYRINX_LINK_CONNECTION_ACTIVE }
        }
        try #require(pair.run(seconds: 180, until: active), "seed \(seed)")
        pair.run(seconds: Double(seed % 5) * 5)
        let initiates = pair.a.snapshot().role == CYRINX_LINK_ROLE_INITIATOR
        let gone = initiates == restartsInitiator ? pair.a : pair.b
        // Its goodbye is not heard, as when the app is ended by the system.
        let silent = pair.position..<(pair.position + 48_000 * 8)
        if gone === pair.a { pair.lostSpansFromA.append(silent) } else { pair.lostSpansFromB.append(silent) }
        gone.stop()
        pair.run(seconds: 8)
        gone.start()
        let from = pair.position
        #expect(pair.run(seconds: 240, until: active), "seed \(seed)")
        return Double(pair.position - from) / 48_000
    }

    @Test("One that dies in a conversation is connected to again soon")
    func restartInAConversation() throws {
        for initiator in [true, false] {
            let seeds = testCases([UInt64](1...6), reduced: { $0 == 1 })
            let waits = try seeds.map { try Self.reconnection(seed: $0, restartsInitiator: initiator) }
            // The link timeout alone is 150 seconds: the old wait was 149 to 173.
            #expect(waits.allSatisfy { $0 < 145 }, "\(initiator): \(waits)")
            #expect(waits.reduce(0, +) / Double(waits.count) < 110, "\(initiator): \(waits)")
        }
    }
}
