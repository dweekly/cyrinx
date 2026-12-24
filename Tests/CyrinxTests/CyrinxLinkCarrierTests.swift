import CCyrinx
import Testing

/// A device plays audio some time after it is handed over, so it hears its own frame late. The
/// link must not take that for another station's frame and hold the channel (#236).
@Suite("Live link: carrier sense against the device's own late playback")
struct CyrinxLinkCarrierTests {
    /// Starts of one link's transmissions, in ms of its render clock. It hears only itself, `delayMs`
    /// late, and has a beacon due a second or two after each one.
    static func beaconStarts(
        delayMs: Int, seconds: Int, configure: (inout cyrinx_link_config_t) -> Void = { _ in }
    ) throws -> [Int] {
        let end = try LinkEndpoint(name: "A") {
            liveLinkConfig(&$0, seed: 5, txProfile: 12, rxProfile: 12)
            $0.beacon_interval_ticks = 1_000
            $0.beacon_jitter_ticks = 1_000
            configure(&$0)
        }
        end.start()
        var starts: [Int] = []
        var lastSound = -48_000
        for _ in 0..<(seconds * 50) {
            let start = end.rendered.count
            end.render(960)
            for index in start..<(start + 960) where end.rendered[index] != 0 {
                if index - lastSound > 24_000 { starts.append(index / 48) }
                lastSound = index
            }
            let heard = (start..<(start + 960)).map { index in
                index >= delayMs * 48 ? 0.4 * end.rendered[index - delayMs * 48] : 0
            }
            end.capture(heard)
            end.service()
        }
        return starts
    }

    @Test("A frame heard back up to half a second late does not delay the next one")
    func lateEchoDoesNotHoldTheChannel() throws {
        let prompt = try Self.beaconStarts(delayMs: 0, seconds: 30)
        #expect(prompt.count >= 4)
        for delayMs in [250, 350, 490] {
            #expect(try Self.beaconStarts(delayMs: delayMs, seconds: 30) == prompt, "\(delayMs) ms")
        }
    }

    @Test("The same holds for the control bearer, long and short")
    func lateControlEchoDoesNotHoldTheChannel() throws {
        for geometry in [CYRINX_CONTROL_GEOMETRY_S240_K165, CYRINX_CONTROL_GEOMETRY_COMPACT] {
            let control: (inout cyrinx_link_config_t) -> Void = {
                $0.bearer = CYRINX_LINK_BEARER_MFSK
                $0.control_geometry = geometry
            }
            let prompt = try Self.beaconStarts(delayMs: 0, seconds: 30, configure: control)
            #expect(prompt.count >= 4)
            for delayMs in [250, 490] {
                let late = try Self.beaconStarts(delayMs: delayMs, seconds: 30, configure: control)
                #expect(late == prompt, "\(delayMs) ms, geometry \(geometry)")
            }
        }
    }

    @Test("And for a device listening for a second format")
    func lateEchoWithTwoReceiversDoesNotHoldTheChannel() throws {
        for bearer in [CYRINX_LINK_BEARER_FRAME, CYRINX_LINK_BEARER_MFSK] {
            let two: (inout cyrinx_link_config_t) -> Void = {
                $0.second_rx_profile_id = 14
                $0.bearer = bearer
            }
            let prompt = try Self.beaconStarts(delayMs: 0, seconds: 30, configure: two)
            #expect(prompt.count >= 4)
            let late = try Self.beaconStarts(delayMs: 490, seconds: 30, configure: two)
            #expect(late == prompt, "bearer \(bearer)")
        }
    }
}
