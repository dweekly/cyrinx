import CCyrinx
import Testing

/// SIMULATED: what a link reports about how clearly it hears the other device.
@Suite("Live link: how clearly the peer is heard")
struct CyrinxLinkClarityTests {
    private func heard(noise: Float) throws -> cyrinx_link_snapshot_t {
        let phone = { (config: inout cyrinx_link_config_t) in
            ControlSound.byDefault.apply(&config)
            (config.tx_profile_id, config.rx_profile_id) = (14, 14)
        }
        var options = LinkVirtualChannel.Options()
        options.noiseRMS = noise
        let pair = try makeLinkPair(seed: 7, options: options, configureA: phone, configureB: phone)
        #expect(pair.a.snapshot().heard_least_cdb == 0 && pair.a.snapshot().heard_most_cdb == 0)
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 60) { pair.a.isConnected && pair.b.isConnected })
        pair.run(seconds: 30) { false }
        return pair.a.snapshot()
    }

    @Test func itIsReportedAndFallsWithNoise() throws {
        let (quiet, noisy) = (try heard(noise: 0.001), try heard(noise: 0.02))
        #expect(quiet.heard_least_cdb > 1_400 && quiet.heard_most_cdb >= quiet.heard_least_cdb)
        #expect(noisy.heard_most_cdb < quiet.heard_least_cdb && noisy.heard_least_cdb > 0)
    }
}
