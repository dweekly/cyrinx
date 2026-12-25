import CCyrinx
import Testing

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
            let before = alone.b.snapshot()
            alone.injectIntoB = sound
            alone.run(seconds: 8)
            let after = alone.b.snapshot()
            #expect(after.frames_received == before.frames_received + 1, "\(lost) ms lost")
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
