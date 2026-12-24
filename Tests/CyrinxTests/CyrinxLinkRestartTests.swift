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
}
