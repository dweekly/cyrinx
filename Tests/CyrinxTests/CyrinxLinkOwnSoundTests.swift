import CCyrinx
import Testing

/// Which blocks were good in each data frame that a link hands to its engine, without those that it could only
/// read by adding up copies.
private final class HandedFrames {
    private(set) var valid: [[Bool]] = []
    private let endpoint: LinkEndpoint

    init(by endpoint: LinkEndpoint) {
        self.endpoint = endpoint
        _ = cyrinx_link_set_rx_filter(
            endpoint.link,
            { context, _, validity, blocks, _ in
                guard let context, let validity else { return }
                Unmanaged<HandedFrames>.fromOpaque(context).takeUnretainedValue().valid.append(
                    (0..<Int(blocks)).map { validity[$0] == 1 })
            }, Unmanaged.passUnretained(self).toOpaque())
    }

    deinit { _ = cyrinx_link_set_rx_filter(endpoint.link, nil, nil) }
}

/// The link hears its own sounds and must not take them for a peer's, nor a peer's for its own. Where they
/// should lie in the capture is only right while the samples captured and rendered are all counted.
@Suite("Live link: its own sounds, also after audio was lost for an unknown time")
struct CyrinxLinkOwnSoundTests {
    enum Lost: CaseIterable, Sendable { case recording, playback }

    /// Seconds from sending to the receipt of six messages, by turns from each end, after A lost
    /// `milliseconds` of audio in a conversation; 60 for one with no receipt by then.
    private static func waits(
        _ lost: Lost, milliseconds: Int, control: ControlSound, selfGain: Float
    ) throws -> [Double] {
        var options = LinkVirtualChannel.Options()
        options.selfDelay = 12_000  // what a phone's playback and recording take
        options.selfGain = selfGain
        let pair = try makeLinkPair(
            seed: 7, options: options,
            configureA: {
                control.apply(&$0)
                $0.second_rx_profile_id = 12  // each end can read its own frames, as in the apps
            },
            configureB: {
                control.apply(&$0)
                $0.second_rx_profile_id = 14
            })
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 180) { pair.a.isConnected && pair.b.isConnected })
        pair.run(seconds: 2)
        pair.a.microphoneStalled = lost == .recording
        pair.a.speakerStalled = lost == .playback
        pair.run(seconds: Double(milliseconds) / 1000)
        pair.a.microphoneStalled = false
        pair.a.speakerStalled = false
        return (0..<6).map { index in
            let sender = index % 2 == 0 ? pair.a : pair.b
            let before = sender.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count
            let from = pair.position
            // The last two are too long for a control sound, with the default one.
            let length = index >= 4 && control == .byDefault ? 600 : 40
            sender.send([UInt8](repeating: UInt8(index), count: length))
            pair.run(seconds: 60) {
                sender.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count > before
            }
            let last = sender.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).last
            let seconds = Double(pair.position - from) / 48_000
            pair.run(seconds: 1)
            return last?.outcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED ? seconds : 60
        }
    }

    @Test("Both ends still hear each other, and as fast", arguments: Lost.allCases, ControlSound.allCases)
    func stillHeard(lost: Lost, control: ControlSound) throws {
        // Whole frames take ten times as long, and the rule is the same.
        let lengths = control == .byDefault ? [300, 800, 2_000] : [800]
        for selfGain in [Float(0.4), 0] {  // 0: a device that takes its own sound out of its capture
            let before = try Self.waits(lost, milliseconds: 0, control: control, selfGain: selfGain)
            for milliseconds in testCases(lengths, reduced: { $0 == 800 }) {
                let after = try Self.waits(
                    lost, milliseconds: milliseconds, control: control, selfGain: selfGain)
                #expect(
                    after.reduce(0, +) < 1.3 * before.reduce(0, +),
                    "\(milliseconds) ms, own sound \(selfGain): \(before) became \(after)")
            }
        }
    }

    /// Decoding one takes a phone up to half a second, just when its next sound is due.
    @Test("The data sounds a device plays are not decoded by itself", arguments: [0, 1], [480, 12_000])
    func ownDataIsSkipped(sender: Int, delay: Int) throws {
        var options = LinkVirtualChannel.Options()
        // What is late out of the speaker is late for the peer too, and so is its answer.
        (options.delay, options.selfDelay) = (delay, delay)
        let phone = { (config: inout cyrinx_link_config_t) in
            ControlSound.byDefault.apply(&config)
            (config.tx_profile_id, config.rx_profile_id) = (14, 14)
        }
        let pair = try makeLinkPair(seed: 7, options: options, configureA: phone, configureB: phone)
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 60) { pair.a.isConnected && pair.b.isConnected })
        let (end, other) = sender == 0 ? (pair.a, pair.b) : (pair.b, pair.a)
        for bytes in [600, 2_700, 4_000] {
            let sent = end.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count
            end.send([UInt8](repeating: 3, count: bytes))
            pair.run(seconds: 60) { end.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count > sent }
        }
        #expect(end.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 3)
        #expect(other.snapshot().frames_received >= 3)
        #expect(end.snapshot().frames_received == 0, "it decoded its own")
    }

    /// The room can make the start of a data sound out of the end of our own short one. The one that gave the
    /// turn back idle used to keep silent for 14 seconds then.
    @Test(
        "What sounds like a start right after our own short sound does not keep us quiet",
        arguments: [1, 3, 5, 6], [7_200, 19_200])
    func aFalseStartBehindOurOwn(seed: UInt64, later: Int) throws {
        var waits: [Double] = []
        for falseStart in [false, true] {
            var options = LinkVirtualChannel.Options()
            (options.delay, options.selfDelay) = (7_200, 7_200)
            let phone = { (config: inout cyrinx_link_config_t) in
                ControlSound.byDefault.apply(&config)
                (config.tx_profile_id, config.rx_profile_id) = (14, 14)
            }
            let pair = try makeLinkPair(seed: seed, options: options, configureA: phone, configureB: phone)
            pair.a.start()
            pair.b.start()
            try #require(pair.run(seconds: 60) { pair.a.isConnected && pair.b.isConnected })
            let role = pair.b.connection(CYRINX_LINK_CONNECTION_ACTIVE)?.role
            try #require(role == CYRINX_LINK_ROLE_RESPONDER)  // gives turns back, with these seeds
            pair.b.send([UInt8](repeating: 1, count: 600))
            pair.run(seconds: 60) { !pair.b.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).isEmpty }
            let data = try #require(pair.sounds.last { $0.end == 1 && $0.to - $0.from > 48_000 })
            // Its idle return, and then 0.15 or 0.4 s after the end of that was heard here.
            let received = pair.position
            let over = pair.run(seconds: 5) {
                guard let last = pair.sounds.last, last.end == 1, last.from > received else { return false }
                return pair.position >= last.to + options.selfDelay + later
            }
            try #require(over)
            if falseStart {
                pair.injectIntoB = pair.b.rendered[data.from..<data.from + 4_096].map { $0 * 0.2 }
            }
            pair.run(seconds: 0.2)
            let from = pair.position
            pair.b.send([UInt8](repeating: 2, count: 600))
            pair.run(seconds: 60) { pair.b.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 2 }
            waits.append(Double(pair.position - from) / 48_000)
        }
        #expect(waits[1] < waits[0] + 0.5, "\(waits)")
    }

    @Test("A data sound that follows our own is read, also right after recording was lost")
    func dataBehindAnOwnSound() throws {
        let pair = try makeLinkPair(
            seed: 7, configureA: ControlSound.byDefault.apply, configureB: ControlSound.byDefault.apply)
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 60) { pair.a.isConnected && pair.b.isConnected })
        pair.a.send([UInt8](repeating: 1, count: 600))
        try #require(
            pair.run(seconds: 60) { !pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).isEmpty })
        let data = try #require(pair.sounds.filter { $0.end == 0 }.max { $0.to - $0.from < $1.to - $1.from })
        let sound = Array(pair.a.rendered[data.from...data.to]) + [Float](repeating: 0, count: 9600)

        // The recording is lost while the device plays, so its sound seems to be where the data is.
        for lost in testCases([0, 400, 600, 800], reduced: { $0 == 800 }) {
            let alone = try makeLinkPair(
                seed: 9, options: .init(selfGain: 0), configureB: ControlSound.byDefault.apply)
            alone.b.start()
            try #require(alone.run(seconds: 60) { alone.sounds.contains { $0.end == 1 } })
            alone.b.microphoneStalled = true
            alone.run(seconds: Double(lost) / 1000)
            alone.b.microphoneStalled = false
            alone.run(seconds: 5) { alone.b.rendered.suffix(12_000).allSatisfy { $0 == 0 } }  // for 250 ms
            let handed = HandedFrames(by: alone.b)
            alone.injectIntoB = sound
            alone.run(seconds: 8)
            #expect(handed.valid.count == 1 && handed.valid.allSatisfy { !$0.contains(false) }, "\(lost) ms")
        }
    }

    /// A noisy sound that starts so soon after the device's own that by its place it could be that one. Its
    /// first block is damaged, and the others still say who sent it.
    @Test("The good blocks behind a damaged first one are kept")
    func firstBlockDamaged() throws {
        var firstLost = 0
        for level in [Float(0.044), 0.045, 0.046] {
            let pair = try makeLinkPair(
                seed: 7, options: .init(selfGain: 0), configureA: ControlSound.byDefault.apply,
                configureB: {
                    ControlSound.byDefault.apply(&$0)
                    $0.self_gate_margin_samples = 96_000
                })
            let handed = HandedFrames(by: pair.b)
            pair.a.start()
            pair.b.start()
            try #require(pair.run(seconds: 60) { pair.a.isConnected && pair.b.isConnected })
            var state = UInt64(5)
            pair.injectIntoB = (0..<48_000 * 12).map { _ in
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Float(Int64(bitPattern: state) >> 40) / Float(1 << 23) * level
            }
            pair.a.send([UInt8](repeating: 1, count: 4_000))
            pair.run(seconds: 12)
            print("noise \(level): of each data sound, good blocks", handed.valid.map { $0.count { $0 } })
            firstLost += handed.valid.count { !$0[0] && $0.contains(true) }
        }
        #expect(firstLost > 0)
    }

    /// The start of a sound where the device's own was: it is not the peer's, but what begins behind it is.
    @Test("A peer's sound behind a false start keeps the device quiet", arguments: [0.8, 1.2, 1.6])
    func peerBehindAFalseStart(later: Double) throws {
        let peers = Array(
            frameAudio(profile: 14, payload: [0x19] + linkTestPayload(2_000, seed: 3)).dropLast(48_000))
        for seed in testCases(Array(UInt64(1)...6), reduced: { $0 <= 2 }) {
            let pair = try makeLinkPair(
                seed: seed, options: .init(selfGain: 0),
                configureB: {
                    let seed = $0.random_seed
                    $0 = .defaults
                    $0.random_seed = seed
                    $0.tx_profile_id = 14
                    $0.rx_profile_id = 12
                    $0.second_rx_profile_id = 14
                    $0.beacon_interval_ticks = 1_000
                    $0.beacon_jitter_ticks = 500
                })
            pair.b.start()
            try #require(pair.run(seconds: 60) { pair.b.rendered.last != 0 })
            let start = pair.position
            let gap = Int(later * 48_000) - 4096
            pair.injectIntoB = peers[..<4096] + [Float](repeating: 0, count: gap) + peers
            pair.run(seconds: 0.5) { pair.b.rendered.last == 0 }  // its own greeting ends
            pair.run(seconds: 10) { !pair.injectionPending }
            let from = start + 4096 + gap
            // The start of a sound takes a moment to be found.
            let spoke = pair.b.rendered[(from + 24_000)..<(from + peers.count)].contains { $0 != 0 }
            #expect(!spoke, "seed \(seed)")
            let silent = pair.b.snapshot().transmissions
            #expect(pair.run(seconds: 6) { pair.b.snapshot().transmissions > silent }, "it greets again")
        }
    }

    @Test("A beacon heard after 16 other sounds, whose bytes are forgotten, is recognised by sender id")
    func forgottenSelfEchoCaughtById() throws {
        let pair = try makeLinkPair(
            seed: 5, configureA: ControlSound.byDefault.apply, configureB: ControlSound.byDefault.apply)
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 60) { pair.a.isConnected && pair.b.isConnected })
        let beacon = try #require(pair.sounds.first { $0.end == 1 })
        let sent = pair.b.snapshot().transmissions
        for index in 0..<20 {
            pair.b.send([UInt8](repeating: UInt8(index), count: 40))
            pair.run(seconds: 20) {
                pair.b.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count > index
            }
        }
        #expect(pair.b.snapshot().transmissions >= sent + 20)
        let before = pair.b.snapshot()
        #expect(before.self_frames_by_id == 0)
        pair.injectIntoB =
            Array(pair.b.rendered[beacon.from...beacon.to]) + [Float](repeating: 0, count: 4800)
        pair.run(seconds: 4)
        #expect(pair.b.snapshot().self_frames_by_id == 1)
        #expect(pair.b.isConnected)
    }
}
