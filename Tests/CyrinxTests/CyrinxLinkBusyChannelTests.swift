import CCyrinx
import Foundation
import Testing

/// Carrier sense beside a control receiver: another device's control frame, then its bulk frame after
/// the default padding. The bulk receiver sometimes takes the control frame for a bulk frame, so the
/// link must neither miss the real one nor transmit over it.
@Suite(.serialized) struct CyrinxLinkBusyChannelTests {
    static let padding = 7_200
    static let bulkProfile: UInt32 = 14

    struct Trial {
        /// The link was already transmitting when the control frame came, so the trial shows nothing.
        var alreadyTalking = false
        var talkedOver = false
        var heardBulk = false
    }

    /// One link that wants to send beacons often, hearing the two frames through a direct path and two
    /// echoes. With `cut`, the capture reports a gap one second into the bulk frame.
    static func trial(geometry: UInt32, seed: UInt64, cut: Bool) throws -> Trial {
        var random = Control.Random(state: 0xCA11 + seed)
        let messageClass = seed % 2 == 0 ? CYRINX_CONTROL_CLASS_BEACON : CYRINX_CONTROL_CLASS_CAPABILITY
        let control = try #require(
            Control.encode(geometry, messageClass, random.bytes(Control.slot(messageClass))))
        var profile = C3V2.emptyProfile()
        try #require(cyrinx_profile_v2_get_by_id_all(bulkProfile, &profile) == CYRINX_STATUS_OK)
        let sizes = try #require(C3V2.sizes(profile))
        let bulk = try #require(C3V2.encode(profile, payload: random.bytes(sizes.payloadBytes)))

        let start = 48_000 + random.below(200_000)
        let bulkStart = start + control.count + padding
        let bulkEnd = bulkStart + bulk.count
        var sent = [Float](repeating: 0, count: bulkEnd + 96_000)
        sent.replaceSubrange(start..<(start + control.count), with: control)
        sent.replaceSubrange(bulkStart..<bulkEnd, with: bulk)

        let link = try LinkEndpoint(name: "listener") {
            liveLinkConfig(&$0, seed: seed + 1, txProfile: 12, rxProfile: bulkProfile)
            $0.bearer = CYRINX_LINK_BEARER_MFSK
            $0.control_geometry = geometry
            $0.beacon_interval_ticks = 2_000
            $0.beacon_jitter_ticks = 1_500
        }
        link.start()
        var result = Trial()
        let chunk = 480
        for at in stride(from: 0, to: sent.count - chunk, by: chunk) {
            link.render(chunk)
            let own = Array(link.rendered[at..<(at + chunk)])
            if own.contains(where: { $0 != 0 }) {
                if at < bulkStart && at + chunk > start { result.alreadyTalking = true }
                if at < bulkEnd && at + chunk > bulkStart { result.talkedOver = true }
            }
            var heard = own.map { 0.4 * $0 }
            for k in 0..<chunk {
                var value = 0.3 * sent[at + k]
                if at + k >= 1_500 { value += 0.09 * sent[at + k - 1_500] }
                if at + k >= 4_799 { value += 0.045 * sent[at + k - 4_799] }
                heard[k] += value + Float(0.0006 * random.gaussian())
            }
            if cut && (at..<(at + chunk)).contains(bulkStart + 48_000) {
                _ = cyrinx_link_declare_gap(link.link, 0)
            }
            link.capture(heard)
            link.service()
        }
        let snapshot = link.snapshot()
        let useless = snapshot.frames_ignored + snapshot.frames_unparsed + snapshot.fragments_damaged
        result.heardBulk = snapshot.frames_received > useless
        return result
    }

    @Test(
        "A bulk frame right after a control frame is heard and not talked over",
        arguments: [CYRINX_CONTROL_GEOMETRY_S120_K45, CYRINX_CONTROL_GEOMETRY_S240_K165], [false, true])
    func bulkAfterControl(geometry: UInt32, cut: Bool) throws {
        var counted = 0
        for seed in 0..<10 {
            let result = try Self.trial(geometry: geometry, seed: UInt64(seed), cut: cut)
            if result.alreadyTalking { continue }
            counted += 1
            #expect(!result.talkedOver, "seed \(seed)")
            if !cut { #expect(result.heardBulk, "seed \(seed)") }
        }
        #expect(counted >= 4)
    }
}
