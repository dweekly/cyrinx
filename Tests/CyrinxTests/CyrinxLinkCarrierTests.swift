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

    /// The time in ms from the start of the fifth transmission of a link that hears itself `delayMs` late
    /// to the start of its sixth. From the fifth on it hears `sound` instead, whose first sample
    /// arrives with the fifth's own.
    static func sixthAfterFifth(
        delayMs: Int, sound: [Float], seconds: Int = 12, gapAtMs: Int? = nil,
        configure: (inout cyrinx_link_config_t) -> Void
    ) throws -> Int {
        let end = try link(seed: 5, configure: configure)
        let delay = delayMs * 48
        let starts = run(end, seconds: seconds) { index, starts in
            guard starts.count >= 5, index >= starts[4] + delay else {
                return index >= delay ? 0.4 * end.rendered[index - delay] : 0
            }
            let at = index - starts[4] - delay
            if at == gapAtMs.map({ $0 * 48 }) { _ = cyrinx_link_declare_gap(end.link, 0) }
            return at < sound.count ? 0.4 * sound[at] : 0
        }
        try #require(starts.count >= 6)
        return (starts[5] - starts[4]) / 48
    }

    static func compactSound(_ messageClass: UInt32) throws -> [Float] {
        try #require(Control.encode(CYRINX_CONTROL_GEOMETRY_COMPACT, messageClass, [1, 2, 3, 4]))
    }

    /// The start of a sound under noise six times as strong: a receiver only just finds it.
    static func faintChirp(_ sound: [Float]) -> [Float] {
        let chirp = sound.prefix(4_096)
        let power = chirp.reduce(0) { $0 + $1 * $1 } / Float(chirp.count)
        let noise = 6 * power.squareRoot()
        var random = Control.Random(state: 11)
        return chirp.map { 0.2 * ($0 + noise * Float(random.gaussian())) }
    }

    static func silence(ms: Int) -> [Float] { [Float](repeating: 0, count: ms * 48) }

    @Test("Another device that starts soon after this one is not taken for its own late sound")
    func aPeerIsNotTakenForTheEcho() throws {
        let beacon = try Self.compactSound(CYRINX_CONTROL_CLASS_BEACON)
        let gap = try Self.sixthAfterFifth(
            delayMs: 200, sound: Self.silence(ms: 280) + beacon, configure: Self.busyCompact)
        #expect(gap >= 200 + 280 + 640)
    }

    /// Soon after the other device's sound comes what a receiver takes for the start of another: an echo
    /// of its end. Nobody who heard it begins so soon. What begins 160 ms later is a new sound.
    @Test("A faint echo of the end of another device's sound does not hold the channel")
    func theTailOfAPeerHoldsNothing() throws {
        let beacon = try Self.compactSound(CYRINX_CONTROL_CLASS_BEACON)
        func gap(chirpAfterMs: Int?, faint: Bool = true) throws -> Int {
            let start = faint ? Self.faintChirp(beacon) : Array(beacon.prefix(6_144))
            let chirp = chirpAfterMs.map { Self.silence(ms: $0) + start } ?? []
            return try Self.sixthAfterFifth(
                delayMs: 200, sound: Self.silence(ms: 280) + beacon + chirp, configure: Self.busyCompact)
        }
        let quiet = try gap(chirpAfterMs: nil)
        for afterMs in [20, 60, 133] {
            #expect(try gap(chirpAfterMs: afterMs) <= quiet + 100, "\(afterMs) ms")
        }
        #expect(try gap(chirpAfterMs: 160) > quiet + 400)
        #expect(try gap(chirpAfterMs: 60, faint: false) > quiet + 400, "a device that has not heard it")
    }

    /// Sensed late, a sound was thought to last for longer than it did: up to 0.15 s here. An answer comes
    /// 250 ms (the way of the sound) and 150 ms (the guard) after a sound, and a little more to read it.
    /// A phone with nothing to say waits 200 ms, not 150, for its application after a receipt.
    @Test("Once a frame has been read, only the guard after it is left of the time it was given")
    func aFrameThatWasReadHoldsNoLonger() throws {
        var options = LinkVirtualChannel.Options()
        (options.delay, options.selfDelay) = (12_000, 12_000)
        let pair = try makeLinkPair(
            seed: 3, options: options, configureA: ControlSound.byDefault.apply,
            configureB: ControlSound.byDefault.apply)
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 30) { pair.a.isConnected && pair.b.isConnected })
        for turn in 0..<12 {
            let end = turn % 2 == 0 ? pair.a : pair.b
            end.send([UInt8](repeating: 7, count: 30 + 12 * turn))
            let confirmed = pair.run(seconds: 30) {
                end.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count > turn / 2
            }
            #expect(confirmed)
        }
        let sounds = pair.sounds
        let answers = zip(sounds, sounds.dropFirst()).filter { $0.end != $1.end }
        let delays = answers.map { ($1.from - $0.to) / 48 }
        #expect(delays.count > 20 && delays.allSatisfy { $0 < 610 }, "\(delays)")
    }

    /// So close together that the start cannot tell them apart, but the other one lasts longer.
    @Test("Nor is one that starts with this one and sends a longer message")
    func aLongerPeerIsNotTakenForTheEcho() throws {
        let text = try Self.compactSound(CYRINX_CONTROL_CLASS_TEXT)
        for delayMs in [200, 230] {
            let gap = try Self.sixthAfterFifth(
                delayMs: delayMs, sound: Self.silence(ms: 20) + text, configure: Self.busyCompact)
            #expect(gap >= delayMs + 20 + text.count / 48, "\(delayMs) ms late")
        }
    }

    /// The control receiver still tries to read this device's damaged sound when the other one starts.
    @Test("Nor is a data frame that begins just after this device's own sound")
    func aDataFrameAfterTheEchoHoldsTheChannel() throws {
        let sender = try Self.link(seed: 9) { _ in }
        let first = try #require(Self.run(sender, seconds: 8) { _, _ in 0 }.first)
        let data = Array(sender.rendered[first..<(first + 3_900 * 48)])
        let own = try Self.compactSound(CYRINX_CONTROL_CLASS_BEACON)
        let chirp = Array(own.prefix(6_144)) + Self.silence(ms: 650 - 128)
        let gap = try Self.sixthAfterFifth(delayMs: 490, sound: chirp + data) {
            Self.busyCompact(&$0)
            $0.beacon_interval_ticks = 600
            $0.beacon_jitter_ticks = 150
        }
        #expect(gap >= 490 + 650 + 3_900)
    }

    /// A third device sends a long data frame, and in the middle of it a louder short sound can be read.
    @Test("Reading one device's frame does not end the hold for another device's longer sound")
    func aFrameReadInsideALongerSoundReleasesNothing() throws {
        let sender = try Self.link(seed: 9) { _ in }
        let first = try #require(Self.run(sender, seconds: 8) { _, _ in 0 }.first)
        let data = sender.rendered[first..<(first + 3_900 * 48)].map { 0.1 * $0 }
        let beacon = try Self.compactSound(CYRINX_CONTROL_CLASS_BEACON)
        for beaconMs in [600, 1_000, 1_800] {
            var sound = Self.silence(ms: 900) + data
            for (index, value) in beacon.enumerated() { sound[(900 + beaconMs) * 48 + index] += value }
            let gap = try Self.sixthAfterFifth(delayMs: 200, sound: sound, seconds: 30) {
                Self.busyCompact(&$0)
                $0.beacon_interval_ticks = 1_000
                $0.beacon_jitter_ticks = 250
            }
            #expect(gap >= 200 + 900 + 3_900, "\(beaconMs) ms")
        }
    }

    /// Something like the start of a data sound, then a real one before the first could have ended. The
    /// receiver tries the first as a short and as a long sound, in vain, while the real one is still on. With
    /// `cut`, some of the real one is missing from the recording: it can't be read, but is still on.
    @Test("A false start does not hide the real sound that begins after it", arguments: [false, true])
    func aFalseStartHidesNothing(cut: Bool) throws {
        let long: UInt32 = 14
        let sender = try LinkEndpoint(name: "sender") {
            liveLinkConfig(&$0, seed: 9, txProfile: long, rxProfile: long)
        }
        let first = try #require(Self.run(sender, seconds: 12) { _, _ in 0 }.first)
        let data = Array(sender.rendered[first..<(first + 4_224 * 48)])
        // Within half a second of this device's own sound a false start is known for one at once, and does not hold the
        // channel until the real sound. Here it comes 0.56 s after it.
        let beforeMs = 1_200
        for laterMs in [1_000, 2_000, 3_000] {
            let start = Array(data.prefix(6_144)) + Self.silence(ms: laterMs - 128)
            let gap = try Self.sixthAfterFifth(
                delayMs: 200, sound: Self.silence(ms: beforeMs) + start + data, seconds: 40,
                gapAtMs: cut ? beforeMs + laterMs + 2_500 : nil
            ) {
                Self.busyCompact(&$0)
                ($0.tx_profile_id, $0.rx_profile_id) = (long, long)
                $0.beacon_interval_ticks = 1_400
                $0.beacon_jitter_ticks = 350
            }
            #expect(gap >= 200 + beforeMs + laterMs + 4_224, "\(laterMs) ms later")
        }
    }

    /// Two receive formats, and the delay is not known yet. With these seeds the first beacon after the
    /// restart is due while the other device can be heard.
    @Test("Nor is a control sound heard just after a restart", arguments: [UInt64(5), 8, 16])
    func aPeerAfterARestartHoldsTheChannel(seed: UInt64) throws {
        let beacon = try Self.compactSound(CYRINX_CONTROL_CLASS_BEACON)
        let end = try Self.link(seed: seed) {
            Self.busyCompact(&$0)
            $0.beacon_jitter_ticks = 800
            $0.second_rx_profile_id = 14
        }
        end.start()
        var started = -1
        var next = -1
        for block in 0..<200 where next < 0 {
            let from = block * 960
            end.render(960)
            for index in from..<(from + 960) where end.rendered[index] != 0 {
                if started < 0 { started = index } else if index > started + 4_800, next < 0 { next = index }
            }
            if started >= 0, from == started / 960 * 960 { end.stop() }
            if started >= 0, from == started / 960 * 960 + 1_920 { end.start() }
            end.capture(
                (from..<(from + 960)).map { index in
                    let at = started < 0 ? -1 : index - started - 280 * 48
                    return at >= 0 && at < beacon.count ? 0.4 * beacon[at] : 0
                })
            end.service()
        }
        try #require(next > 0)
        #expect((next - started) / 48 >= 280 + 640)
    }
}

extension CyrinxLinkCarrierTests {
    /// As aFalseStartHidesNothing, but within half a second of this device's own sound. With nothing behind it the false start is dismissed,
    /// and the real one is found although it begins before the first would have ended.
    @Test("A dismissed false start does not hide the real sound either")
    func aDismissedStartHidesNothing() throws {
        let long: UInt32 = 14
        let sender = try LinkEndpoint(name: "sender") {
            liveLinkConfig(&$0, seed: 9, txProfile: long, rxProfile: long)
        }
        let first = try #require(Self.run(sender, seconds: 12) { _, _ in 0 }.first)
        let data = Array(sender.rendered[first..<(first + 4_224 * 48)])
        for laterMs in [900, 1_300] {
            let start = Array(data.prefix(6_144)) + Self.silence(ms: laterMs - 128)
            let gap = try Self.sixthAfterFifth(
                delayMs: 200, sound: Self.silence(ms: 900) + start + data, seconds: 60
            ) {
                Self.busyCompact(&$0)
                ($0.tx_profile_id, $0.rx_profile_id) = (long, long)
                $0.beacon_interval_ticks = 2_800
                $0.beacon_jitter_ticks = 700
            }
            #expect(gap >= 200 + 900 + laterMs + 4_224, "\(laterMs) ms later")
        }
    }

    /// Heard in the garage: the end of a data sound, taken for a new one, delayed the receipt for it by over a second.
    @Test("A faint echo of the end of a data sound holds the channel only until it is known for one")
    func theTailOfADataSoundHoldsNothing() throws {
        let beacon = try Self.compactSound(CYRINX_CONTROL_CLASS_BEACON)
        let sender = try LinkEndpoint(name: "sender") {
            liveLinkConfig(&$0, seed: 9, txProfile: 14, rxProfile: 14)
        }
        let first = try #require(Self.run(sender, seconds: 12) { _, _ in 0 }.first)
        let data = Array(sender.rendered[first..<(first + 4_224 * 48)])
        func gap(afterMs: Int = 0, _ chirp: [Float] = []) throws -> Int {
            let sound = Self.silence(ms: 700) + data + Self.silence(ms: afterMs) + chirp
            return try Self.sixthAfterFifth(delayMs: 200, sound: sound, seconds: 20) {
                Self.busyCompact(&$0)
                ($0.tx_profile_id, $0.rx_profile_id) = (14, 14)
                $0.beacon_interval_ticks = 600
                $0.beacon_jitter_ticks = 150
            }
        }
        let quiet = try gap()
        for afterMs in [20, 60, 133] {
            #expect(try gap(afterMs: afterMs, Self.faintChirp(beacon)) <= quiet + 300, "\(afterMs) ms")
        }
        // Another device that starts there is not talked over, not even before its chirp is located. (One that starts
        // later begins too close to this device's own next sound to be heard in time.)
        for afterMs in [20, 60] {
            let end = 200 + 700 + 4_224 + afterMs + beacon.count / 48
            #expect(try gap(afterMs: afterMs, beacon) >= end, "another device after \(afterMs) ms")
        }
    }
}
