import CCyrinx
import Testing

/// A device plays audio some time after it is handed over, so it hears its own frame late. The
/// link must not take that for another station's frame and hold the channel (#236), nor take
/// another station for itself.
@Suite("Live link: carrier sense against the device's own late playback")
struct CyrinxLinkCarrierTests {
    static func link(seed: UInt64, configure: (inout cyrinx_link_config_t) -> Void) throws -> LinkEndpoint {
        try LinkEndpoint(name: "\(seed)") {
            liveLinkConfig(&$0, seed: seed, txProfile: 12, rxProfile: 12)
            $0.beacon_interval_ticks = 1_000
            $0.beacon_jitter_ticks = 1_000
            configure(&$0)
        }
    }

    /// Runs one link for `seconds`. `heard(sample, starts)` is what its microphone hears at a sample
    /// of its render clock; `starts` are the first samples of its transmissions so far.
    static func run(_ end: LinkEndpoint, seconds: Int, heard: (Int, [Int]) -> Float) -> [Int] {
        end.start()
        var starts: [Int] = []
        var lastSound = -48_000
        for _ in 0..<(seconds * 50) {
            let start = end.rendered.count
            end.render(960)
            for index in start..<(start + 960) where end.rendered[index] != 0 {
                if index - lastSound > 4_800 { starts.append(index) }
                lastSound = index
            }
            end.capture((start..<(start + 960)).map { heard($0, starts) })
            end.service()
        }
        return starts
    }

    /// The longest time from one transmission's start to the next, in ms, once the link has heard
    /// itself twice. It hears only itself, `delayMs` late.
    static func longestGap(
        delayMs: Int, seconds: Int, configure: (inout cyrinx_link_config_t) -> Void = { _ in }
    ) throws -> Int {
        let end = try link(seed: 5, configure: configure)
        let starts = run(end, seconds: seconds) { index, _ in
            index >= delayMs * 48 ? 0.4 * end.rendered[index - delayMs * 48] : 0
        }
        try #require(starts.count >= 5)
        return zip(starts.dropFirst(3), starts.dropFirst(2)).map { ($0 - $1) / 48 }.max() ?? 0
    }

    static func control(_ geometry: UInt32) -> (inout cyrinx_link_config_t) -> Void {
        {
            $0.bearer = CYRINX_LINK_BEARER_MFSK
            $0.control_geometry = geometry
        }
    }

    /// The short control sound with beacons so frequent that a wrongly held channel delays the next one.
    static func busyCompact(_ config: inout cyrinx_link_config_t) {
        control(CYRINX_CONTROL_GEOMETRY_COMPACT)(&config)
        config.beacon_interval_ticks = 200
        config.beacon_jitter_ticks = 50
    }

    /// The longest gap with late playback may exceed the one with prompt playback by 100 ms at most.
    static func expectNoDelay(
        delaysMs: [Int], _ what: String, configure: (inout cyrinx_link_config_t) -> Void = { _ in }
    ) throws {
        let prompt = try longestGap(delayMs: 0, seconds: 45, configure: configure)
        for delayMs in delaysMs {
            let late = try longestGap(delayMs: delayMs, seconds: 45, configure: configure)
            #expect(late <= prompt + 100, "\(what), \(delayMs) ms late")
        }
    }

    @Test("A frame heard back up to half a second late does not delay the next one")
    func lateEchoDoesNotHoldTheChannel() throws {
        try Self.expectNoDelay(delaysMs: [250, 350, 490], "frame bearer")
    }

    @Test("The same holds for the control bearer, long and short")
    func lateControlEchoDoesNotHoldTheChannel() throws {
        try Self.expectNoDelay(
            delaysMs: [250, 490], "long", configure: Self.control(CYRINX_CONTROL_GEOMETRY_S240_K165))
        try Self.expectNoDelay(delaysMs: [250, 490], "short", configure: Self.busyCompact)
    }

    @Test("And for a device listening for a second format")
    func lateEchoWithTwoReceiversDoesNotHoldTheChannel() throws {
        for bearer in [CYRINX_LINK_BEARER_FRAME, CYRINX_LINK_BEARER_MFSK] {
            try Self.expectNoDelay(delaysMs: [490], "two formats, bearer \(bearer)") {
                $0.second_rx_profile_id = 14
                $0.bearer = bearer
            }
        }
    }

    @Test("Another device that starts soon after this one is not taken for its own late sound")
    func aPeerIsNotTakenForTheEcho() throws {
        // One beacon of another device.
        let peer = try Self.link(seed: 9, configure: Self.busyCompact)
        let first = try #require(Self.run(peer, seconds: 2) { _, _ in 0 }.first)
        let sound = Array(peer.rendered[first..<(first + 640 * 48)])
        // The link hears itself 200 ms late, except in its fifth transmission: there it hears only the
        // other device, whose beacon starts 480 ms after its own.
        let end = try Self.link(seed: 5, configure: Self.busyCompact)
        let starts = Self.run(end, seconds: 12) { index, starts in
            guard starts.count == 5 || starts.count == 6, index >= starts[4] else {
                return index >= 9_600 ? 0.4 * end.rendered[index - 9_600] : 0
            }
            let at = index - starts[4] - 480 * 48
            return at >= 0 && at < sound.count ? 0.4 * sound[at] : 0
        }
        try #require(starts.count >= 6)
        #expect(starts[5] - starts[4] >= (480 + 640) * 48)
    }
}
