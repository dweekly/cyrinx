import CCyrinx
import Foundation
import Testing

/// The profiles one endpoint sends and listens for.
struct LinkProfiles: Equatable, CustomStringConvertible, Sendable {
    var tx: UInt32
    var rx: UInt32
    var secondRx: UInt32

    var listens: Set<UInt32> { Set([rx, secondRx]).subtracting([0]) }
    var description: String { "sends \(tx), listens for \(listens.sorted())" }

    /// What the endpoints used before issue #230: one receive profile each.
    static let oldMac = LinkProfiles(tx: 12, rx: 14, secondRx: 0)
    static let oldPhone = LinkProfiles(tx: 14, rx: 12, secondRx: 0)
}

/// The defaults the shipped endpoints really use, read from their sources. A pair built by
/// swapping one end's profiles always fits together, which is how two phones and two Macs came to
/// be unable to hear each other with every test passing (issue #230).
enum ShippedLinkEndpoint: String, CaseIterable, Sendable {
    case macChat, airLink, androidChat, androidLinkCommand

    var isPhone: Bool { self == .androidChat || self == .androidLinkCommand }

    /// Where the profiles are written, and the pattern that finds each.
    private struct Source {
        let path: String
        let tx: String
        let rx: String
        let second: String
    }

    private var source: Source {
        switch self {
        case .macChat:
            let line = #"static let mac = ChatLinkProfiles\(tx: (\d+), rx: (\d+), secondRx: (\d+)\)"#
            return Source(
                path: "Apps/Chat/apple/CyrinxChatLive/Sources/CyrinxChatLiveLink/CLinkPort.swift", tx: line,
                rx: line, second: line
            )
        case .airLink:
            return Source(
                path: "Examples/AirLink/AirLink.swift", tx: #"var txProfile: UInt32 = (\d+)"#,
                rx: #"var rxProfile: UInt32 = (\d+)"#, second: #"var secondRxProfile: UInt32 = (\d+)"#
            )
        case .androidChat:
            return Source(
                path:
                    "Apps/Chat/android/app/src/main/kotlin/com/dweekly/cyrinx/chat/app/live/LiveLinkPort.kt",
                tx: #"const val TX_PROFILE = (\d+)"#, rx: #"const val RX_PROFILE = (\d+)"#,
                second: #"const val SECOND_RX_PROFILE = (\d+)"#
            )
        case .androidLinkCommand:
            return Source(
                path: "Apps/HIL/android/app/src/main/java/com/dweekly/cyrinxhil/LinkCommands.kt",
                tx: #"const val TX_PROFILE = (\d+)"#, rx: #"const val RX_PROFILE = (\d+)"#,
                second: #"const val SECOND_RX_PROFILE = (\d+)"#
            )
        }
    }

    static func text(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func profiles() throws -> LinkProfiles {
        let source = source
        let text = try Self.text(source.path)
        func number(_ pattern: String, group: Int) throws -> UInt32 {
            let matches = try NSRegularExpression(pattern: pattern)
                .matches(in: text, range: NSRange(text.startIndex..., in: text))
            try #require(matches.count == 1, "\(rawValue): \(pattern) must appear once in \(source.path)")
            let match = matches[0]
            let range = try #require(Range(match.range(at: min(group, match.numberOfRanges - 1)), in: text))
            return try #require(UInt32(text[range]))
        }
        return LinkProfiles(
            tx: try number(source.tx, group: 1), rx: try number(source.rx, group: 2),
            secondRx: try number(source.second, group: 3))
    }
}

/// Two links with the library's defaults, each on the given profiles. `wholeFrames` sends control
/// messages in whole frames, as every link did by default before December 2026.
private func pair(
    _ a: LinkProfiles, _ b: LinkProfiles, seed: UInt64, stereo: Bool = false, wholeFrames: Bool = false
) throws -> LinkVirtualChannel {
    func endpoint(_ name: String, _ profiles: LinkProfiles, seed: UInt64) throws -> LinkEndpoint {
        let end = try LinkEndpoint(name: name) {
            $0.random_seed = seed
            $0.tx_profile_id = profiles.tx
            $0.rx_profile_id = profiles.rx
            $0.second_rx_profile_id = profiles.secondRx
            $0.channel_count = stereo ? 2 : 1
            if wholeFrames { $0.bearer = CYRINX_LINK_BEARER_FRAME }
        }
        end.channelCount = stereo ? 2 : 1
        return end
    }
    var options = LinkVirtualChannel.Options()
    options.seed = seed
    return LinkVirtualChannel(
        a: try endpoint("A", a, seed: seed &* 2 &+ 1), b: try endpoint("B", b, seed: seed &* 2 &+ 2),
        options: options)
}

/// One message each way: exact bytes, one delivery, a receipt, in time, and no frame of the format
/// the other receiver could not read counted as damaged or unreadable.
private func expectExchange(_ pair: LinkVirtualChannel, seconds: Double = 120) throws {
    let fromA = linkTestPayload(300, seed: pair.options.seed)
    let fromB = linkTestPayload(700, seed: pair.options.seed &+ 100)
    try #require(exchange(pair, fromA: fromA, fromB: fromB, seconds: seconds), "in time")
    try expectComplementaryRoles(pair)
    try expectDelivered(fromA, from: pair.a, to: pair.b)
    try expectDelivered(fromB, from: pair.b, to: pair.a)
    for end in [pair.a, pair.b] {
        #expect(end.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).count == 1, "delivered once")
        let s = end.snapshot()
        #expect(s.frames_unparsed == 0 && s.fragments_damaged == 0, "\(end.name)")
        #expect(s.receiver_overflows == 0)
    }
}

@Suite("Live link: every pair of shipped endpoints")
struct CyrinxLinkShippedPairTests {
    @Test("Every shipped endpoint listens for both formats; Macs send 12, phones 14")
    func shippedSettings() throws {
        for endpoint in ShippedLinkEndpoint.allCases {
            let profiles = try endpoint.profiles()
            #expect(profiles.listens == [12, 14], "\(endpoint.rawValue): \(profiles)")
            #expect(profiles.tx == (endpoint.isPhone ? 14 : 12), "\(endpoint.rawValue): \(profiles)")
        }
        // Each app's simulated peer has the other kind's real settings.
        let phone = try ShippedLinkEndpoint.androidChat.profiles()
        let mac = try ShippedLinkEndpoint.macChat.profiles()
        func holds(_ path: String, _ line: String) throws {
            #expect(try ShippedLinkEndpoint.text(path).contains(line), "\(path): \(line)")
        }
        try holds(
            "Apps/Chat/apple/CyrinxChatLive/Sources/CyrinxChatLiveLink/CLinkPort.swift",
            "phone = ChatLinkProfiles(tx: \(phone.tx), rx: \(phone.rx), secondRx: \(phone.secondRx))")
        try holds("Examples/AirLink/AirLink.swift", "? (\(phone.tx), \(phone.rx), \(phone.secondRx)) :")
        try holds(
            "Apps/Chat/android/app/src/main/kotlin/com/dweekly/cyrinx/chat/app/live/LiveLinkPort.kt",
            "chatConfig(channels, seed, \(mac.tx), \(mac.rx), \(mac.secondRx))")
        try holds(
            "Apps/HIL/android/app/src/main/java/com/dweekly/cyrinxhil/LinkCommands.kt",
            "LinkConfig(\(mac.tx), \(mac.rx), 1, peerSeed, secondRxProfile = \(mac.secondRx))")
        // The bench script runs both ends on their own defaults.
        let script = try ShippedLinkEndpoint.text("scratch/garage/link_smoke.py")
        #expect(!script.contains("tx_profile") && !script.contains("rx_profile"))
        #expect(!script.contains("--tx-profile") && !script.contains("--rx-profile"))
    }

    // swiftlint:disable trailing_comma
    static let pairs: [(ShippedLinkEndpoint, ShippedLinkEndpoint)] = [
        (.macChat, .macChat), (.airLink, .airLink), (.macChat, .androidChat),
        (.airLink, .androidLinkCommand), (.androidChat, .androidChat),
        (.androidLinkCommand, .androidLinkCommand),
    ]
    // swiftlint:enable trailing_comma

    @Test(
        "Each pair, started together, exchanges a message both ways",
        arguments: pairs, testCases([1, 2, 3] as [UInt64]) { $0 == 1 })
    func exchanges(endpoints: (ShippedLinkEndpoint, ShippedLinkEndpoint), seed: UInt64) throws {
        let channel = try pair(try endpoints.0.profiles(), try endpoints.1.profiles(), seed: seed)
        try expectExchange(channel)
        for end in [channel.a, channel.b] {
            #expect(end.snapshot().self_frames_gated > 0, "each hears its own frames, and drops them")
        }
    }

    @Test("Two phones that capture two channels exchange a message both ways")
    func stereoPhones() throws {
        let phone = try ShippedLinkEndpoint.androidChat.profiles()
        try expectExchange(try pair(phone, phone, seed: 4, stereo: true))
    }

    @Test(
        "An updated endpoint set to whole-frame control works with an old one of the other kind",
        arguments: [ShippedLinkEndpoint.macChat, .androidChat])
    func newWithOld(endpoint: ShippedLinkEndpoint) throws {
        let old = endpoint.isPhone ? LinkProfiles.oldMac : .oldPhone
        try expectExchange(try pair(try endpoint.profiles(), old, seed: 5, wholeFrames: true))
    }

    private static let newMac = LinkProfiles(tx: 12, rx: 14, secondRx: 12)
    private static let newPhone = LinkProfiles(tx: 14, rx: 12, secondRx: 14)
    private static let unconnectable: [(LinkProfiles, LinkProfiles)] =
        [(.oldMac, .oldMac), (.oldPhone, .oldPhone), (newMac, .oldMac), (newPhone, .oldPhone)]

    /// The fault in issue #230, and the pairs an update to one end alone does not fix.
    @Test(
        "Two of a kind cannot connect while one of them listens only for the other kind",
        arguments: unconnectable)
    func oldSameKind(a: LinkProfiles, b: LinkProfiles) throws {
        let channel = try pair(a, b, seed: 6, wholeFrames: true)
        #expect(!exchange(channel, fromA: [1], fromB: [2], seconds: 120))
        #expect(!channel.a.isConnected && !channel.b.isConnected)
        #expect(!channel.b.events.contains { $0.kind == CYRINX_LINK_EVENT_PEER_FOUND })
    }

    @Test("Listening for a second format changes no event and no sample of a Mac with an old phone")
    func sameAsOneReceiver() throws {
        let one = try pair(.oldMac, .oldPhone, seed: 7, wholeFrames: true)
        let two = try pair(LinkProfiles(tx: 12, rx: 14, secondRx: 12), .oldPhone, seed: 7, wholeFrames: true)
        let fromA = linkTestPayload(300, seed: 7)
        let fromB = linkTestPayload(700, seed: 8)
        try #require(exchange(one, fromA: fromA, fromB: fromB, seconds: 120))
        try #require(exchange(two, fromA: fromA, fromB: fromB, seconds: 120))
        for (x, y) in [(one.a, two.a), (one.b, two.b)] {
            #expect(x.events.map(describe) == y.events.map(describe), "\(x.name)")
            #expect(x.rendered == y.rendered, "\(x.name)")
        }
    }

    /// A phone's microphone hears its own speaker late, and now a receiver of its own format is
    /// listening. That must not look like another device talking and hold the next transmission.
    /// Beacons are close together so that a hold of one frame's length would delay the next.
    @Test("Hearing its own sound 300 ms late holds nothing back")
    func lateOwnSoundKeepsTiming() throws {
        func beacons(secondRx: UInt32) throws -> [Float] {
            let end = try LinkEndpoint(name: "A") {
                $0.random_seed = 5
                $0.tx_profile_id = 14
                $0.rx_profile_id = 12
                $0.second_rx_profile_id = secondRx
                $0.beacon_interval_ticks = 2000
                $0.beacon_jitter_ticks = 500
            }
            end.start()
            for _ in 0..<3000 {  // 60 s
                let start = end.rendered.count
                end.render(960)
                end.capture(
                    (0..<960).map { start + $0 >= 14400 ? 0.4 * end.rendered[start + $0 - 14400] : 0 })
                end.service()
            }
            #expect(end.snapshot().transmissions >= 4)
            return end.rendered
        }
        #expect(try beacons(secondRx: 14) == beacons(secondRx: 0))
    }

    @Test("A late echo of an own frame is recognised by sender id, not taken for a peer or for damage")
    func lateOwnEcho() throws {
        for shipped in [ShippedLinkEndpoint.macChat, .androidChat] {
            let profiles = try shipped.profiles()
            let end = try LinkEndpoint(name: "A") {
                liveLinkConfig(&$0, seed: 5, txProfile: profiles.tx, rxProfile: profiles.rx)
                $0.second_rx_profile_id = profiles.secondRx
                $0.self_gate_margin_samples = 0
            }
            let late = linkProfileSizes(profiles.tx).frameSamples + 48000
            end.start()
            for _ in 0..<2000 {  // 40 s
                let start = end.rendered.count
                end.render(960)
                end.capture((0..<960).map { start + $0 >= late ? 0.4 * end.rendered[start + $0 - late] : 0 })
                end.service()
            }
            let s = end.snapshot()
            #expect(s.self_frames_by_id >= 1, "\(profiles)")
            #expect(s.frames_unparsed == 0 && s.fragments_damaged == 0, "\(profiles)")
            #expect(!end.events.contains { $0.kind == CYRINX_LINK_EVENT_PEER_FOUND }, "\(profiles)")
        }
    }
}

// MARK: - One listener, frames fed to it directly

/// What a link counted, and what reached the engine as bulk frames.
private struct Heard: Equatable, CustomStringConvertible {
    var frames: UInt64 = 0
    var damaged: UInt64 = 0
    var unparsed: UInt64 = 0
    var ignored: UInt64 = 0
    var control: UInt64 = 0
    /// Per bulk frame handed on: its block count and how many were valid.
    var bulk: [[Int]] = []

    var description: String {
        "frames \(frames) damaged \(damaged) unparsed \(unparsed) ignored \(ignored) "
            + "control \(control) bulk \(bulk)"
    }
}

private final class BulkTally {
    var bulk: [[Int]] = []
}

private func frame(_ profile: UInt32, seed: UInt64) -> [Float] {
    let sizes = linkProfileSizes(profile)
    var v2 = cyrinx_profile_v2_t()
    v2.struct_size = CYRINX_PROFILE_V2_SIZE
    v2.abi_version = CYRINX_PROFILE_V2_ABI_VERSION
    _ = cyrinx_profile_v2_get_by_id_all(profile, &v2)
    var payload = linkTestPayload(sizes.payloadBytes, seed: seed)
    payload[0] = 0x19  // an engine data block, not the control envelope
    var pcm = [Float](repeating: 0, count: sizes.frameSamples)
    var result = cyrinx_batch_result_t()
    result.struct_size = CYRINX_BATCH_RESULT_V1_SIZE
    result.abi_version = CYRINX_BATCH_RESULT_ABI_VERSION
    let status = cyrinx_batch_encode_v2(&v2, payload, payload.count, &pcm, pcm.count, &result)
    precondition(status == CYRINX_STATUS_OK, "encode: \(status)")
    return pcm.map { $0 * 0.5 }
}

/// A phone's settings with the compact control sound.
private func compactPhone(_ config: inout cyrinx_link_config_t) {
    let seed = config.random_seed
    config = .defaults
    config.random_seed = seed
    config.tx_profile_id = 14
    config.rx_profile_id = 12
    config.second_rx_profile_id = 14
    config.bearer = CYRINX_LINK_BEARER_MFSK
    config.control_geometry = CYRINX_CONTROL_GEOMETRY_COMPACT
}

/// Feed `audio` (then silence, so every frame completes) to a running link that never transmits. With a
/// `geometry` it also has a control receiver.
private func listen(
    rx: UInt32, second: UInt32, to audio: [Float], chunk: Int = 960, pushes: [Int] = [], gapAt: Int? = nil,
    geometry: UInt32? = nil
) throws -> Heard {
    let end = try LinkEndpoint(name: "listener") {
        $0.random_seed = 3
        $0.tx_profile_id = 12
        $0.rx_profile_id = rx
        $0.second_rx_profile_id = second
        if let geometry {
            $0.bearer = CYRINX_LINK_BEARER_MFSK
            $0.control_geometry = geometry
        }
        $0.beacon_interval_ticks = 3_600_000
        $0.beacon_jitter_ticks = 3_600_000
        $0.peer_expiry_ticks = 14_400_000
    }
    let tally = BulkTally()
    _ = cyrinx_link_set_rx_filter(
        end.link,
        { context, _, validity, blocks, _ in
            guard let context, let validity else { return }
            let valid = (0..<Int(blocks)).filter { validity[$0] != 0 }.count
            Unmanaged<BulkTally>.fromOpaque(context).takeUnretainedValue().bulk.append([Int(blocks), valid])
        }, Unmanaged.passUnretained(tally).toOpaque())
    end.start()
    end.service()
    var state: UInt64 = 9
    let noisy = (audio + [Float](repeating: 0, count: 5 * 48000)).map { sample -> Float in
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return sample + Float(Int64(bitPattern: state) >> 40) / Float(1 << 23) * 0.002
    }
    var position = 0
    var pushes = pushes[...]
    while position < noisy.count {
        let chunk = pushes.popFirst() ?? chunk
        if let gapAt, position <= gapAt, gapAt < position + chunk {
            _ = cyrinx_link_declare_gap(end.link, 480)
        }
        end.capture(Array(noisy[position..<min(position + chunk, noisy.count)]))
        end.service()
        position += chunk
    }
    let s = end.snapshot()
    withExtendedLifetime(tally) {}
    try #require(s.transmissions == 0 && s.self_frames_gated == 0 && s.receiver_overflows == 0)
    #expect(s.carrier_deferrals == 0)
    return Heard(
        frames: s.frames_received, damaged: s.fragments_damaged, unparsed: s.frames_unparsed,
        ignored: s.frames_ignored, control: s.control_received, bulk: tally.bulk
    )
}

private let pause = [Float](repeating: 0, count: 4800)

@Suite("Live link: one listener for two formats")
struct CyrinxLinkTwoProfileListenerTests {
    enum Damage: String, CaseIterable, Sendable { case none, part, body }

    /// The same audio to a link that listens for that format alone is the reference: a second
    /// receiver must not add, lose or relabel a frame.
    @Test(
        "Frames of either format are counted and handed on as by one receiver of that format",
        arguments: [UInt32(12), 14], Damage.allCases)
    func sameCounts(profile: UInt32, damage: Damage) throws {
        let good = frame(profile, seed: 1)
        var hit = frame(profile, seed: 2)
        switch damage {
        case .none: break
        case .part: for k in hit.count / 2..<(hit.count * 9 / 10) { hit[k] = 0 }
        case .body: for k in 6000..<hit.count { hit[k] = 0 }  // the chirp survives, no block does
        }
        // A readable frame first (the peer's format is then known), the damaged one, a readable one.
        let audio = pause + good + pause + hit + pause + frame(profile, seed: 3)
        let alone = try listen(rx: profile, second: 0, to: audio)
        #expect(alone.frames == 3 && alone.bulk.count + Int(alone.unparsed) == 3, "\(alone)")
        #expect((alone.damaged + alone.unparsed > 0) == (damage != .none), "\(alone)")
        for (first, second) in [(UInt32(12), UInt32(14)), (14, 12)] {
            for chunk in [160, 960, 48000] {
                let both = try listen(rx: first, second: second, to: audio, chunk: chunk)
                #expect(both == alone, "rx \(first), \(second), chunk \(chunk)")
            }
        }
    }

    @Test("A listener for one format counts every frame of the other as damaged (negative control)")
    func wrongListener() throws {
        let heard = try listen(rx: 12, second: 0, to: pause + frame(14, seed: 1))
        #expect(heard.frames == 1 && heard.damaged + heard.unparsed == 1, "\(heard)")
    }

    @Test("Frames of alternating formats, back to back, are each delivered once and in order")
    func alternating() throws {
        let order: [UInt32] = [12, 14, 14, 12, 12, 14]
        var audio = pause
        for (i, profile) in order.enumerated() {
            audio += frame(profile, seed: UInt64(i + 1)) + [Float](repeating: 0, count: 2400)
        }
        for chunk in [960, 48000] {
            let heard = try listen(rx: 14, second: 12, to: audio, chunk: chunk)
            let blocks = order.map { linkProfileSizes($0).payloadBytes / 256 }
            #expect(heard.bulk == blocks.map { [$0, $0] }, "\(heard)")
            #expect(heard.frames == UInt64(order.count) && heard.damaged == 0 && heard.unparsed == 0)
        }
    }

    @Test("A gap inside a frame loses that frame only", arguments: [UInt32(12), 14])
    func gapInsideFrame(profile: UInt32) throws {
        let one = frame(profile, seed: 1)
        let audio = pause + one + pause + frame(profile, seed: 2) + pause + frame(profile, seed: 3)
        let gapAt = 2 * pause.count + one.count + one.count / 2
        let blocks = linkProfileSizes(profile).payloadBytes / 256
        let heard = try listen(rx: 14, second: 12, to: audio, gapAt: gapAt)
        #expect(heard.bulk == [[blocks, blocks], [blocks, blocks]], "\(heard)")
        #expect(heard.damaged == 0 && heard.unparsed == 0, "\(heard)")
    }

    /// The shorter format's receiver has tried the frame of 14 and is waiting when the gap comes, and
    /// the longer one's has not finished it: with that receiver alone there is no frame at all.
    @Test("A gap after one receiver failed and before the other finished makes no frame of the failure")
    func gapWhileWaiting() throws {
        let hit = frame(14, seed: 2)
        let audio = pause + frame(14, seed: 1) + pause + hit + pause + frame(14, seed: 3)
        let gapAt = 2 * pause.count + hit.count + linkProfileSizes(12).frameSamples + 4000
        let alone = try listen(rx: 14, second: 0, to: audio, gapAt: gapAt)
        #expect(alone.frames == 2, "\(alone)")
        #expect(try listen(rx: 14, second: 12, to: audio, gapAt: gapAt) == alone)
        #expect(try listen(rx: 12, second: 14, to: audio, gapAt: gapAt) == alone)
    }

    /// Every push fits the ring of three seconds, but only when the pushes before it have left it, also
    /// for the receiver that waits at that moment.
    @Test("A receiver that waits for the other loses no audio")
    func waitingKeepsUp() throws {
        let audio = frame(14, seed: 1) + [Float](repeating: 0, count: 2400) + frame(12, seed: 2)
        // The second push ends after the shorter format's frame would have and before the longer one's.
        let sizes = [144_000, 54_000] + [Int](repeating: 144_000, count: 3)
        let heard = try listen(rx: 14, second: 12, to: audio, pushes: sizes)
        #expect(heard.bulk == [[11, 11], [42, 42]], "\(heard)")
    }

    @Test("Destroyed frames close together are each counted once", arguments: [UInt32(12), 14])
    func destroyedRun(profile: UInt32) throws {
        var hit = frame(profile, seed: 2)
        // Under noise, so that it is still seen where the sound's guard intervals are. Silence could be the start
        // of a longer sound, and the next chirp an echo inside that.
        var noise = TestRandom(state: 5)
        for k in 6000..<hit.count { hit[k] += Float.random(in: -0.3...0.3, using: &noise) }
        let gap = [Float](repeating: 0, count: 2400)
        let audio = pause + frame(profile, seed: 1) + gap + hit + gap + hit + gap + frame(profile, seed: 3)
        let alone = try listen(rx: profile, second: 0, to: audio)
        #expect(alone.frames == 4, "\(alone)")
        #expect(try listen(rx: 14, second: 12, to: audio) == alone)
        #expect(try listen(rx: 12, second: 14, to: audio) == alone)
    }

    /// Both receivers fail on a lone chirp at the same time; which is listed first must not matter.
    @Test("The order of the two formats does not change what is counted")
    func orderDoesNotMatter() throws {
        let strong = frame(14, seed: 2)[..<4096].map { $0 * 1.6 }
        let audio =
            pause + frame(14, seed: 1) + pause + strong + [Float](repeating: 0, count: 15904)
            + frame(12, seed: 3).map { $0 * 0.5 }
        let one = try listen(rx: 12, second: 14, to: audio, chunk: 48000)
        #expect(try listen(rx: 14, second: 12, to: audio, chunk: 48000) == one)
        #expect(one.bulk.contains([42, 42]), "\(one)")
    }

    /// A bulk frame that broke off, then a control frame inside the time it would have taken. One receiver
    /// alone takes the failed decode for the control frame; so must two, also when the failure waits for
    /// the other receiver while the control frame ends.
    @Test(
        "A broken-off frame with a control frame behind it is counted as by one receiver",
        arguments: [960, 9600, 48000])
    func controlBehindBrokenFrame(chunk: Int) throws {
        var random = Control.Random(state: 0xB0F)
        for start in stride(from: 70_000, through: 180_000, by: 10_000) {
            let geometry = CYRINX_CONTROL_GEOMETRY_S120_K45
            let control = try #require(
                Control.encode(geometry, CYRINX_CONTROL_CLASS_BEACON, random.bytes(16)))
            var audio = pause + frame(12, seed: 1) + pause
            let broken = audio.count
            audio += frame(12, seed: 2)[..<60_000]
            audio += [Float](repeating: 0, count: start - 60_000) + control
            #expect(audio.count == broken + start + control.count)
            let alone = try listen(rx: 12, second: 0, to: audio, chunk: chunk, geometry: geometry)
            #expect(alone.control == 1, "\(alone)")
            let both = try listen(rx: 12, second: 14, to: audio, chunk: chunk, geometry: geometry)
            #expect(both == alone, "control \(start) samples after the chirp")
        }
    }

    /// Heard in the garage: what a phone took for the start of a long frame was the end of its own last
    /// sound, just after the time in which it ignores that. It then kept quiet for the whole frame.
    /// Or the end of a greeting, and what the peer said came later than a short frame would have ended.
    @Test(
        "A false start is given up once the peer is heard to say something else",
        arguments: [0.3, 1.4, 2.0])
    func peerSpeaksAfterAFalseStart(later: Double) throws {
        func receiptSeconds(falseStart: Bool) throws -> Double {
            let pair = try makeLinkPair(seed: 81, configureA: compactPhone, configureB: compactPhone)
            try #require(exchange(pair, fromA: [1], fromB: [2]))
            pair.run(seconds: 2.5)  // clear of B's own last sound, which it ignores
            if falseStart { pair.injectIntoB = frame(14, seed: 7)[..<4096].map { $0 * 0.5 } }
            pair.run(seconds: later)
            let start = pair.position
            let before = pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count
            pair.a.send([3])
            #expect(
                pair.run(seconds: 30) {
                    pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count > before
                })
            return Double(pair.position - start) / 48_000
        }
        let (clean, disturbed) = (try receiptSeconds(falseStart: false), try receiptSeconds(falseStart: true))
        print("false start: receipt after \(disturbed) s, \(clean) s without it")
        #expect(disturbed < clean + 0.5)
    }

    @Test("The opener sends a lost text again after three seconds without any sound of an answer")
    func aLostTextGoesAgainSoon() throws {
        func receiptSeconds(lost: Bool) throws -> Double {
            let pair = try makeLinkPair(seed: 81, configureA: compactPhone, configureB: compactPhone)
            try #require(exchange(pair, fromA: [1], fromB: [2]))
            pair.run(seconds: 2.8)
            let start = pair.position
            #expect(pair.b.snapshot().role == CYRINX_LINK_ROLE_INITIATOR)
            let before = pair.b.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count
            if lost { pair.lostSpansFromB = [start..<start + 48_000] }  // its first sound
            pair.b.send([3])
            #expect(
                pair.run(seconds: 30) {
                    pair.b.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count > before
                })
            let last = pair.b.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).last
            #expect(last?.outcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED)
            return Double(pair.position - start) / 48_000
        }
        let (clean, repeated) = (try receiptSeconds(lost: false), try receiptSeconds(lost: true))
        print("lost text: receipt after \(repeated) s, \(clean) s without the loss")
        #expect(repeated > clean + 3 && repeated < clean + 4.5)
    }

    @Test("Create refuses the same format twice, an unknown one, and what was reserved")
    func validation() {
        func status(_ edit: (inout cyrinx_link_config_t) -> Void) -> Int32 {
            var config = cyrinx_link_config_t.defaults
            config.random_seed = 9
            config.tx_profile_id = 12
            config.rx_profile_id = 14
            edit(&config)
            var link: OpaquePointer?
            defer { cyrinx_link_destroy(link) }
            return cyrinx_link_create(&config, &link)
        }
        #expect(cyrinx_link_config_t.defaults.second_rx_profile_id == 0)
        #expect(status { $0.second_rx_profile_id = 12 } == CYRINX_STATUS_OK)
        #expect(status { $0.second_rx_profile_id = 14 } == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(status { $0.second_rx_profile_id = 999 } == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(status { $0.reserved0 = 1 } == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        // Profile 1's frame holds more blocks than the engine takes, as a first or second profile.
        #expect(status { $0.second_rx_profile_id = 1 } == status { $0.rx_profile_id = 1 })
        #expect(status { $0.second_rx_profile_id = 1 } == CYRINX_STATUS_ERR_UNSUPPORTED)
    }

    @Test("A link with two receivers allocates only in create")
    func allocations() throws {
        let allocator = CountingAllocator()
        var link: OpaquePointer?
        try withUnsafePointer(to: &allocator.table) { table in
            var config = cyrinx_link_config_t.defaults
            config.random_seed = 9
            config.tx_profile_id = 12
            config.rx_profile_id = 14
            config.second_rx_profile_id = 12
            config.allocator = table
            try #require(cyrinx_link_create(&config, &link) == CYRINX_STATUS_OK)
        }
        let afterCreate = allocator.allocations
        let audio = pause + frame(14, seed: 1) + pause + frame(12, seed: 2)
        for start in stride(from: 0, to: audio.count - 960, by: 960) {
            audio.withUnsafeBufferPointer {
                _ = cyrinx_link_push_capture(link, $0.baseAddress! + start, 960)
            }
            _ = cyrinx_link_service(link)
        }
        #expect(allocator.allocations == afterCreate)
        cyrinx_link_destroy(link)
        #expect(allocator.releases == allocator.allocations)
    }
}
