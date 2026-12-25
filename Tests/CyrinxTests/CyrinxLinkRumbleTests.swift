import CCyrinx
import Testing

/// A sound far below everything a link plays, as from a fan or an engine, must not hide its frames. The
/// receivers compare a chirp with all the sound in its time.
@Suite("Live link: rumble below the frames") struct CyrinxLinkRumbleTests {
    /// Two links connect and exchange a message. Returns the seconds that took, or nil.
    private static func exchange(
        _ sound: ControlSound, rumble: Float, breakSample: Bool = false
    ) throws -> Double? {
        var options = LinkVirtualChannel.Options()
        options.rumble = rumble
        let pair = try makeLinkPair(
            seed: 71, options: options, configureA: sound.apply, configureB: sound.apply)
        if breakSample { pair.injectIntoB = [.nan] }
        pair.a.start()
        pair.b.start()
        guard pair.run(seconds: 60, until: { pair.a.isConnected && pair.b.isConnected }) else { return nil }
        let bytes = messageBytes(300, seed: 1)
        pair.a.send(bytes)
        let inbound = UInt32(CYRINX_LINK_DIRECTION_INBOUND)
        let done = pair.run(seconds: 60) { !pair.b.terminal(direction: inbound).isEmpty }
        if let end = pair.b.terminal(direction: inbound).first {
            #expect(end.outcome == CYRINX_LINK_OUTCOME_RECEIVED && pair.b.claim(end.transfer) == bytes)
        }
        return done ? Double(pair.position) / 48_000 : nil
    }

    /// The tone is about 40 dB stronger than the frames.
    @Test(arguments: ControlSound.allCases)
    func linksConnectBesideAFan(sound: ControlSound) throws {
        let quiet = try #require(try Self.exchange(sound, rumble: 0))
        let loud = try #require(try Self.exchange(sound, rumble: 10))
        #expect(loud < quiet + 5)
    }

    /// One sample that is no number must not stay in the filter for ever.
    @Test func aBrokenSampleIsForgotten() throws {
        #expect(try Self.exchange(.byDefault, rumble: 0, breakSample: true) != nil)
    }
}
