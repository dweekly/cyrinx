import CCyrinx
import Foundation
import Testing

/// Carrier sense beside a control receiver: another device's control frame, then its bulk frame after
/// the default padding. The bulk receiver sometimes takes the control frame for a bulk frame, so the
/// link must neither miss the real one nor transmit over it.
@Suite(.serialized) struct CyrinxLinkBusyChannelTests {
    static let padding = 7_200

    /// What the peer sends its bulk frame in, and what the listener listens for.
    struct Formats {
        var peer: UInt32
        var second: UInt32 = 0
    }

    struct Trial {
        var talkedOver = false
        var heardBulk = false
    }

    /// The peer's two frames as the listener's microphone gets them.
    struct Peer {
        var samples: [Float]
        /// Where a capture gap falls when there is one: a second into the bulk frame.
        var gap: Int
    }

    /// The frames through a direct path and two echoes.
    static func peer(
        geometry: UInt32, bulkProfile: UInt32, seed: UInt64, random: inout Control.Random
    ) throws -> Peer {
        let messageClass = seed % 2 == 0 ? CYRINX_CONTROL_CLASS_BEACON : CYRINX_CONTROL_CLASS_CAPABILITY
        let control = try #require(
            Control.encode(geometry, messageClass, random.bytes(Control.slot(messageClass))))
        var profile = C3V2.emptyProfile()
        try #require(cyrinx_profile_v2_get_by_id_all(bulkProfile, &profile) == CYRINX_STATUS_OK)
        let sizes = try #require(C3V2.sizes(profile))
        let bulk = try #require(C3V2.encode(profile, payload: random.bytes(sizes.payloadBytes)))
        let sent = control + [Float](repeating: 0, count: padding) + bulk
        var samples = [Float](repeating: 0, count: sent.count + 4_800)
        for (delay, gain) in [(0, Float(0.3)), (1_500, 0.09), (4_799, 0.045)] {
            for n in sent.indices { samples[n + delay] += gain * sent[n] }
        }
        return Peer(samples: samples, gap: control.count + padding + 48_000)
    }

    /// One link that wants to send beacons often. The peer's control frame starts 0.3 to 0.6 s after the
    /// link's own first beacon, before it can want to send the next. With `cut`, the capture has a gap.
    /// With an odd seed the link is serviced only every half second, as by a busy device.
    static func trial(geometry: UInt32, formats: Formats, seed: UInt64, cut: Bool) throws -> Trial {
        var random = Control.Random(state: 0xCA11 + seed)
        let peer = try Self.peer(
            geometry: geometry, bulkProfile: formats.peer, seed: seed, random: &random)
        let wait = 14_400 + random.below(14_400)
        let link = try LinkEndpoint(name: "listener") {
            liveLinkConfig(&$0, seed: seed + 1, txProfile: 12, rxProfile: 14)
            $0.second_rx_profile_id = formats.second
            $0.bearer = CYRINX_LINK_BEARER_MFSK
            $0.control_geometry = geometry
            $0.beacon_interval_ticks = 2_000
            $0.beacon_jitter_ticks = 1_500
        }
        link.start()

        let chunk = 480
        /// Render and capture one chunk, hearing the peer from its sample `at` on when that is given.
        /// Returns whether the link transmitted.
        func step(peerAt at: Int?) -> Bool {
            let position = link.rendered.count
            link.render(chunk)
            let own = link.rendered[position...]
            var heard = own.map { 0.4 * $0 + Float(0.0006 * random.gaussian()) }
            if let at {
                for k in 0..<chunk where at + k < peer.samples.count { heard[k] += peer.samples[at + k] }
                if cut && (at..<(at + chunk)).contains(peer.gap) { _ = cyrinx_link_declare_gap(link.link, 0) }
            }
            let transmitted = own.contains { $0 != 0 }
            link.capture(heard)
            if seed % 2 == 0 || link.rendered.count % 24_000 == 0 { link.service() }
            return transmitted
        }

        var quiet: Int?
        while (quiet ?? 0) < wait && link.rendered.count < 10 * 48_000 {
            if step(peerAt: nil) { quiet = 0 } else { quiet = quiet.map { $0 + chunk } }
        }
        try #require((quiet ?? 0) >= wait, "the link sent no beacon")
        var result = Trial()
        for at in stride(from: 0, to: peer.samples.count + 96_000, by: chunk) {
            let transmitted = step(peerAt: at)
            if transmitted && at < peer.samples.count { result.talkedOver = true }
        }
        let snapshot = link.snapshot()
        let useless = snapshot.frames_ignored + snapshot.frames_unparsed + snapshot.fragments_damaged
        result.heardBulk = snapshot.frames_received > useless
        return result
    }

    static let controlGeometries =
        [CYRINX_CONTROL_GEOMETRY_S120_K45, CYRINX_CONTROL_GEOMETRY_S240_K165]
        + [CYRINX_CONTROL_GEOMETRY_COMPACT]

    @Test(
        "A bulk frame right after a control frame is heard and not talked over",
        arguments: Self.controlGeometries, [false, true])
    func bulkAfterControl(geometry: UInt32, cut: Bool) throws {
        for seed in 0..<6 {
            let result = try Self.trial(
                geometry: geometry, formats: Formats(peer: 14), seed: UInt64(seed), cut: cut)
            #expect(!result.talkedOver, "seed \(seed)")
            if !cut { #expect(result.heardBulk, "seed \(seed)") }
        }
    }

    @Test(
        "The same when the link listens for two bulk formats, whichever the peer sends",
        arguments: [UInt32(12), 14], [false, true])
    func bulkAfterControlTwoFormats(peer: UInt32, cut: Bool) throws {
        for seed in 0..<6 {
            let result = try Self.trial(
                geometry: CYRINX_CONTROL_GEOMETRY_S240_K165, formats: Formats(peer: peer, second: 12),
                seed: UInt64(seed), cut: cut)
            #expect(!result.talkedOver, "seed \(seed)")
            if !cut { #expect(result.heardBulk, "seed \(seed)") }
        }
    }
}
