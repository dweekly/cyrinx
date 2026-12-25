import CCyrinx
import CStreamRxDiagnostics
import Foundation
import Testing

/// One receiver that listens for several profiles with the same preamble: it reports each frame once
/// its own length is in, as the profile it was sent with.
@Suite struct CyrinxStreamRXShapesTests {
    @Test(arguments: [0, 9_600])
    func eachFrameIsReportedAtItsOwnLengthAsItsOwnProfile(silence: Int) throws {
        let profiles = try Self.family()
        let (air, sent) = try Self.air(profiles, order: [1, 2, 3, 0, 3, 1, 1], silence: silence)
        let frames = try Self.listen(profiles, air).frames
        #expect(frames.map(\.profile) == sent.map(\.profile))
        #expect(frames.map(\.start) == sent.map(\.start))
        #expect(frames.map(\.payload) == sent.map(\.payload))
        for (frame, sent) in zip(frames, sent) {
            #expect(frame.at - sent.end <= Int(CYRINX_STREAM_RX_WINDOW_TAIL_SAMPLES) + 480)
        }
    }

    /// An echo does not delay the frames that follow.
    @Test(arguments: [1, 3], [1_200, 3_600, 4_800, 7_200])
    func anEchoDoesNotDelayTheNextShortFrame(index: Int, delay: Int) throws {
        let profiles = try Self.family()
        let (clean, sent) = try Self.air(profiles, order: [index, index, index], silence: 9_600)
        let gain: Float = delay > 5_000 ? 0.15 : 0.4
        let frames = try Self.listen(profiles, Self.echo(clean, delay: delay, gain: gain)).frames
        #expect(frames.map(\.payload) == sent.map(\.payload))
        for (frame, sent) in zip(frames, sent) {
            #expect(frame.at - sent.end <= Int(CYRINX_STREAM_RX_WINDOW_TAIL_SAMPLES) + 960)
        }
    }

    /// What is reported, and in which order, depends on the sound and not on how it was handed over: cut
    /// frames, quieter ones after louder, echoes, an unreadable frame and lost audio, in seeded mixtures.
    @Test(arguments: 1...6)
    func theSizeOfAPushMakesNoDifference(seed: Int) throws {
        let profiles = try Self.family()
        var rng = SRX.Rng(state: UInt64(seed))
        func pick(_ choices: [Int]) -> Int { choices[Int(abs(rng.unit()) * 997) % choices.count] }
        var (air, sent) = try Self.air(
            profiles, order: (0..<4).map { _ in pick([1, 3, 1, 3, 2]) }, silence: pick([0, 9_600]))
        for (turn, frame) in sent.enumerated() {
            let gain = Float(pick([10, 10, 6, 3])) / 10
            for i in frame.start..<frame.end { air[i] *= gain }
            if turn == seed % 4 {
                for i in (frame.start + 7_000)..<frame.end { air[i] = 0.05 * rng.unit() }
            }
        }
        let cut = sent[0].end - pick([300, 20_000])
        air.removeSubrange(cut..<sent[0].end)
        air = Self.echo(air, delay: pick([300, 2_400, 7_200]), gain: 0.3)
        for i in air.indices { air[i] += 0.002 * rng.unit() }
        let gap = seed.isMultiple(of: 2) ? sent[3].start - pick([100, 5_000, 30_000]) : nil
        func told(_ heard: Listened) -> [String] {
            heard.frames.map { "\($0.profile) \($0.start) \($0.blocksOk) \($0.payload.hashValue)" }
                + heard.gapsAfter.map { "gap \($0)" }
        }
        let small = try told(Self.listen(profiles, air, gapAt: gap))
        #expect(small.count > 1)
        for chunk in [7_919, 50_000, air.count] {
            #expect(try told(Self.listen(profiles, air, gapAt: gap, chunk: chunk)) == small, "\(chunk)")
        }
    }

    /// A chirp with nothing readable behind it is one lost frame, of the longest kind, and what follows
    /// is heard.
    @Test func anUnreadableFrameIsReportedOnceAsTheLongest() throws {
        let profiles = try Self.family()
        let (clean, sent) = try Self.air(profiles, order: [1, 3], silence: 220_000)
        var air = clean
        var rng = SRX.Rng(state: 5)
        let training = sent[0].start + Int(CYRINX_BULK_CHIRP_LEN) + 1_000
        for i in training..<sent[0].end { air[i] = 0.1 * rng.unit() }
        let frames = try Self.listen(profiles, air).frames
        #expect(frames.count == 2)
        #expect(frames.first?.profile == 16)
        #expect(frames.first?.blocksOk == 0)
        #expect(frames.last?.payload == sent[1].payload)
        #expect(frames.last?.profile == sent[1].profile)
    }

    /// A frame that starts behind a chirp with nothing readable is reported at its own length.
    @Test func anUnreadableChirpDoesNotDelayWhatFollows() throws {
        let profiles = try Self.family()
        let (clean, sent) = try Self.air(profiles, order: [1, 1, 3], silence: 0)
        var air = clean
        for i in (sent[0].start + Int(CYRINX_BULK_CHIRP_LEN))..<sent[0].end { air[i] = 0 }
        let frames = try Self.listen(profiles, air).frames
        #expect(frames.map(\.payload) == sent.dropFirst().map(\.payload))
        for (frame, sent) in zip(frames, sent.dropFirst()) {
            #expect(frame.at - sent.end <= Int(CYRINX_STREAM_RX_WINDOW_TAIL_SAMPLES) + 480)
        }
    }

    /// Audio lost right after a short frame, before the receiver's usual margin, does not cost the frame.
    @Test(arguments: [1, 3])
    func aGapJustAfterAShortFrameKeepsIt(index: Int) throws {
        let profiles = try Self.family()
        let (air, sent) = try Self.air(profiles, order: [index], silence: 0)
        let frames = try Self.listen(profiles, air, gapAt: sent[0].end + 100).frames
        #expect(frames.map(\.payload) == sent.map(\.payload))
        #expect(frames.map(\.profile) == sent.map(\.profile))
    }

    /// A chirp that nothing follows keeps the receiver waiting for the longest frame. A whole short frame
    /// that arrives meanwhile is still read when a gap ends the wait.
    @Test func aGapDoesNotCostTheFrameBehindAnUnreadableOne() throws {
        let profiles = try Self.family()
        let (clean, sent) = try Self.air(profiles, order: [1, 1], silence: 0)
        var air = clean
        for i in (sent[0].start + Int(CYRINX_BULK_CHIRP_LEN))..<sent[0].end { air[i] = 0 }
        let heard = try Self.listen(profiles, air, gapAt: sent[1].end + 512)
        let frames = heard.frames
        #expect(frames.map(\.payload) == [sent[1].payload])
        #expect(frames.first?.start == sent[1].start)
        #expect(heard.gapsAfter == [1])
    }

    /// A sender may stop a frame early and start another. The new one starts inside the first one's span,
    /// where echoes are ignored, and is read whatever its length.
    @Test(arguments: [0, 2, 3], [1, 0.5, 0.1] as [Float])
    func aFrameThatCutsAShorterOneShortIsRead(index: Int, gain: Float) throws {
        let profiles = try Self.family()
        let (clean, sent) = try Self.air(profiles, order: [1, index], silence: 0)
        let cut = 300
        let air = Array(clean[..<(sent[0].end - cut)] + clean[sent[0].end...].map { $0 * gain })
        let frames = try Self.listen(profiles, air).frames
        #expect(frames.map(\.payload) == sent.map(\.payload))
        #expect(frames.map(\.profile) == sent.map(\.profile))
    }

    /// The same between two profiles of equal length, in whichever order they are listed.
    @Test(arguments: [[11, 12], [12, 11]] as [[UInt32]])
    func aCutBetweenEqualLengthsIsReadInAnyOrder(ids: [UInt32]) throws {
        let profiles = try ids.map { try #require(SRX.profile($0)) }
        let first = try #require(ids.firstIndex(of: 11))
        let (clean, sent) = try Self.air(profiles, order: [first, 1 - first], silence: 0)
        let air = Array(clean[..<(sent[0].end - 300)] + clean[sent[0].end...])
        #expect(try Self.listen(profiles, air).frames.map(\.profile) == [11, 12])
    }

    /// A short frame whose echo moves, too much for its own receiver, is read by following the echo once the
    /// sound has ended. The start of a longer frame is not mistaken for one, and a gap ends the wait early.
    @Test func aShortFrameWithAMovingEchoIsReadWhenEchoesAreFollowed() throws {
        let profiles = try Self.family()
        let (clean, sent) = try Self.air(profiles, order: [1, 0], silence: 9_600)
        let air = Self.withMovingEcho(clean, sent[0], metresPerSecond: 0.1)
        let without = try Self.listen(profiles, air).frames
        #expect(without.first?.payload != sent[0].payload, "the echo is meant to be too much")
        let frames = try Self.listen(profiles, air, follow: 0b10).frames
        #expect(frames.map(\.payload) == sent.map(\.payload))
        #expect(frames.map(\.profile) == sent.map(\.profile))
        #expect(try #require(frames.first).at - sent[0].end <= 24_576 + 960)
        #expect(
            try Self.listen(profiles, air, chunk: air.count, follow: 0b10).frames.map(\.start)
                == frames.map(\.start))
        let cut = try Self.listen(profiles, air, gapAt: sent[0].end + 600, follow: 0b10).frames
        #expect(cut.map(\.payload) == sent.map(\.payload))
    }

    /// One microphone hears a frame badly, the other whole but later. What the first one gives is no reason
    /// to pass over the second one's copy.
    @Test func aCleanerCopyAfterOneReadInPartIsRead() throws {
        let profiles = try Self.family()
        let (clean, sent) = try Self.air(profiles, order: [2], silence: 0)
        let late = 5_200
        var near = clean
        var rng = SRX.Rng(state: 7)
        for i in sent[0].start..<sent[0].end { near[i] += 0.08 * rng.unit() }
        let far = [Float](repeating: 0, count: late) + clean.dropLast(late)
        let frames = try Self.listen(profiles, near, second: far).frames
        #expect(frames.map(\.profile) == [16, 16])
        #expect(frames.map(\.start) == [sent[0].start, sent[0].start + late])
        let first = try #require(frames.first).blocksOk
        #expect(first > 0 && first < 47, "the first copy was meant to be read in part")
        #expect(frames.last?.payload == sent[0].payload)
    }

    /// Sixteen chirps far quieter than the frame, all still listed for a longer length, do not push it out.
    @Test func quietChirpsDoNotPushOutALoudFrame() throws {
        let profiles = try Self.family()
        let (clean, sent) = try Self.air(profiles, order: [2], silence: 0)
        let chirp = clean[sent[0].start..<(sent[0].start + Int(CYRINX_BULK_CHIRP_LEN))]
        let faint = chirp.map { $0 * 0.001 } + [Float](repeating: 0, count: 1_000)
        var rng = SRX.Rng(state: 3)
        /* Not quite as clean as the faint ones: that is what used to decide. */
        let loud = clean[sent[0].start...].map { $0 + 0.002 * rng.unit() }
        let lead = [Float](repeating: 0, count: 9_000) + (0..<16).flatMap { _ in faint }
        let frames = try Self.listen(profiles, lead + loud).frames
        #expect(frames.filter { $0.blocksOk > 0 }.map(\.payload) == [sent[0].payload])
    }

    /// Nor when the frame is loud on the second microphone only.
    @Test func aFrameLoudOnTheSecondMicrophoneIsNotPushedOut() throws {
        let profiles = try Self.family()
        let (clean, sent) = try Self.air(profiles, order: [2], silence: 0)
        let chirp = clean[sent[0].start..<(sent[0].start + Int(CYRINX_BULK_CHIRP_LEN))]
        let others =
            [Float](repeating: 0, count: 9_000)
            + (0..<16).flatMap { _ in chirp.map { $0 * 0.4 } + [Float](repeating: 0, count: 1_000) }
        let near = others + clean[sent[0].start...].map { $0 * 0.2 }
        let far = others + clean[sent[0].start...]
        let frames = try Self.listen(profiles, near, second: far).frames
        #expect(frames.filter { $0.blocksOk > 0 }.map(\.payload) == [sent[0].payload])
    }

    /// A gap behind a whole frame does not make it longer.
    @Test(arguments: 0...3, [100, 500])
    func aFrameEndsWhereItsProfileSaysAlsoBeforeAGap(index: Int, after: Int) throws {
        let profiles = try Self.family()
        let (air, sent) = try Self.air(profiles, order: [index], silence: 0)
        let frames = try Self.listen(profiles, air, gapAt: sent[0].end + after).frames
        #expect(frames.map(\.payload) == sent.map(\.payload))
        #expect(frames.map(\.end) == sent.map(\.end))
    }

    /// Two guards a few samples apart could be read as each other, and so could two profiles that differ
    /// only in how loud they are.
    @Test func profilesThatCouldBeMistakenForEachOtherAreRefused() throws {
        let short = try #require(SRX.profile(17))
        var close = short
        close.cyclic_prefix -= 2
        var loud = short
        loud.amplitude *= 0.5
        for var other in [close, loud] {
            other.id = 19
            other.classification = CYRINX_CLASSIFICATION_INTERNAL_TEST_FIXTURE.rawValue
            #expect(C3V2.restamp(&other) == CYRINX_STATUS_OK)
            var config = SRX.config(channels: 1)
            var handle: OpaquePointer?
            #expect(
                cyrinx_test_stream_rx_create_shapes([short, other], 2, 0, &config, &handle)
                    == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        }
    }

    /// The event names the profile by its number, so two may not share one.
    @Test func profilesWithTheSameNumberAreRefused() throws {
        let short = try #require(SRX.profile(17))
        var other = try #require(SRX.profile(18))
        other.id = short.id
        other.classification = CYRINX_CLASSIFICATION_INTERNAL_TEST_FIXTURE.rawValue
        #expect(C3V2.restamp(&other) == CYRINX_STATUS_OK)
        var config = SRX.config(channels: 1)
        var handle: OpaquePointer?
        #expect(
            cyrinx_test_stream_rx_create_shapes([short, other], 2, 0, &config, &handle)
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

    /// With the same guard and coding, one symbol more or less is enough to tell them apart.
    @Test func aFrameOneSymbolLongerGoesByItsOwnName() throws {
        let short = try #require(SRX.profile(17))
        var longer = short
        longer.id = 19
        longer.symbol_count += 1
        longer.classification = CYRINX_CLASSIFICATION_INTERNAL_TEST_FIXTURE.rawValue
        longer.block_count = 4
        #expect(C3V2.restamp(&longer) == CYRINX_STATUS_OK)
        let (air, sent) = try Self.air([short, longer], order: [1, 0, 1], silence: 0)
        let frames = try Self.listen([short, longer], air).frames
        #expect(frames.map(\.profile) == sent.map(\.profile))
        #expect(frames.map(\.payload) == sent.map(\.payload))
    }

    @Test func profilesMustBeginAlikeAndBeFew() throws {
        let desk = try #require(SRX.profile(14))
        var other = desk
        other.chirp_f1 += 1_000
        other.classification = CYRINX_CLASSIFICATION_INTERNAL_TEST_FIXTURE.rawValue
        #expect(C3V2.restamp(&other) == CYRINX_STATUS_OK)
        #expect(cyrinx_profile_v2_validate(&other) == CYRINX_STATUS_OK)
        var config = SRX.config(channels: 1)
        var handle: OpaquePointer?
        for profiles in [[], [desk, other], [cyrinx_profile_v2_t](repeating: desk, count: 5)] {
            #expect(
                cyrinx_test_stream_rx_create_shapes(
                    profiles, UInt32(profiles.count), 0, &config, &handle)
                    == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
            #expect(handle == nil)
        }
    }
}

extension CyrinxStreamRXShapesTests {
    /// A receiver of one format follows echoes on its own frames. A frame of another format, which has its
    /// guard intervals elsewhere, is reported unread as it would be without.
    @Test(arguments: [(12, 0.04), (14, 0.03)] as [(UInt32, Double)])
    func aFrameOfItsOwnFormatIsFollowed(_ id: UInt32, _ speed: Double) throws {
        let profiles = try [id, 26 - id].map { try #require(SRX.profile($0)) }
        for index in 0...1 {
            let (clean, sent) = try Self.air(profiles, order: [index], silence: 0)
            let air = Self.withMovingEcho(clean, sent[0], metresPerSecond: speed)
            let without = try Self.listen([profiles[0]], air).frames
            let frames = try Self.listen([profiles[0]], air, follow: 1).frames
            #expect(without.first?.payload != sent[0].payload, "the echo is meant to be too much")
            #expect(index == 0 ? frames.map(\.payload) == sent.map(\.payload) : frames == without)
        }
    }

    /// A frame that a gap cuts off right after its chirp counts as one that was coming in, however little
    /// follows the chirp. The link keeps silent for the rest of it.
    @Test(arguments: [4_096, 4_200, 4_700, 5_200, 5_700, 6_200])
    func aChirpJustBeforeAGapIsNoticed(_ heard: Int) throws {
        let profiles = try [UInt32(17), 14].map { try #require(SRX.profile($0)) }
        for chunk in [480, 700, 60_000] {
            let (air, sent) = try Self.air(profiles, order: [1], silence: 0)
            let listened = try Self.listen(profiles, air, gapAt: sent[0].start + heard, chunk: chunk)
            #expect(listened.cuts == 1, "in pieces of \(chunk)")
        }
    }

    /// A short tone in the last samples before a gap can look like a chirp. Inside a frame that was read it
    /// is not taken for one.
    @Test(arguments: [Float(0), 0.2])
    func aToneBeforeAGapInAFrameThatWasReadIsNoChirp(_ level: Float) throws {
        let profiles = try [UInt32(17), 14].map { try #require(SRX.profile($0)) }
        let (air, sent) = try Self.air(profiles, order: [0], silence: 0)
        let gap = sent[0].end + 2_500
        var other = [Float](repeating: 0, count: air.count)
        for i in 0..<128 {
            other[gap - 3_000 + i] = level * Float(sin(2 * Double.pi * 9_000 * Double(i) / 48_000))
        }
        let listened = try Self.listen(profiles, air, second: other, gapAt: gap)
        #expect(listened.frames.map(\.payload) == sent.map(\.payload))
        #expect(listened.cuts == 0)
    }

    /// The same while a false start waits to be tried again with its echoes followed, which comes earlier
    /// than the longer format would.
    @Test func aChirpBeforeAGapIsNoticedBesideAFalseStart() throws {
        let profiles = try [UInt32(17), 14].map { try #require(SRX.profile($0)) }
        let (real, sent) = try Self.air(profiles, order: [1], silence: 0)
        let (whole, first) = try Self.air(profiles, order: [0], silence: 0)
        let start = first[0].start
        var air = [Float](repeating: 0, count: 81_936) + real
        for i in start..<(start + 4_096) { air[i] = whole[i] }
        for follow in [UInt32(0), 1] {
            let listened = try Self.listen(
                profiles, air, gapAt: 81_936 + sent[0].start + 5_064, chunk: 960, follow: follow)
            #expect(listened.cuts == 2, "\(follow)")
        }
    }

    /// The link's audio waits while a frame is decoded, so a live receiver gives up on one that would take
    /// long: after 55 estimates of the channel, or a few more.
    @Test func aLiveReceiverEndsAfterAFixedAmountOfWork() throws {
        let profile = try #require(SRX.profile(14))
        let (clean, sent) = try Self.air([profile], order: [0], silence: 0)
        var air = Self.withMovingEcho(clean, sent[0], metresPerSecond: 0.1)
        var rng = SRX.Rng(state: 7)
        for i in sent[0].start..<sent[0].end { air[i] += 0.2 * rng.unit() }
        let free = cyrinx_test_echo_solves([profile], air, air.count, false)
        let live = cyrinx_test_echo_solves([profile], air, air.count, true)
        #expect(free > 70, "the frame is meant to take long, \(free)")
        #expect(live >= 40 && live <= 60, "\(live) of \(free)")
    }

    /// What phones listen for: the short sound and the sturdy one are followed, the dense one, which is the
    /// longest, is not. Each is still taken for what it is.
    @Test(arguments: [[1, 0], [0, 1], [0, 2], [2, 0]])
    func bothKindsFromAMovingPhoneAreReadBesideTheDenseOne(_ order: [Int]) throws {
        let profiles = try [14, 17, 16].map { try #require(SRX.profile($0)) }
        var (air, sent) = try Self.air(profiles, order: order, silence: 9_600)
        for frame in sent where frame.profile != 16 {
            air = Self.withMovingEcho(air, frame, metresPerSecond: frame.profile == 17 ? 0.08 : 0.04)
        }
        let without = try Self.listen(profiles, air).frames.map(\.payload)
        for frame in sent {
            #expect(
                without.contains(frame.payload) == (frame.profile == 16),
                "\(frame.profile): the echo is meant to be too much")
        }
        let frames = try Self.listen(profiles, air, follow: 0b11).frames
        #expect(frames.map(\.payload) == sent.map(\.payload))
        #expect(frames.map(\.profile) == sent.map(\.profile))
        #expect(try Self.listen(profiles, air, chunk: air.count, follow: 0b11).frames.count == 2)
    }

    /// A listed frame remembers one kind to try again. Two kinds can be marked beside a longer one when it is
    /// known whether the sound ended with the first before the second is tried, and not otherwise.
    @Test func kindsToFollowMustEndFarEnoughApart() throws {
        let short = try #require(SRX.profile(17))
        var next = short
        next.id = 19
        next.symbol_count += 1
        next.classification = CYRINX_CLASSIFICATION_INTERNAL_TEST_FIXTURE.rawValue
        next.block_count = 4
        #expect(C3V2.restamp(&next) == CYRINX_STATUS_OK)
        let sturdy = try #require(SRX.profile(14))
        let dense = try #require(SRX.profile(16))
        func create(_ profiles: [cyrinx_profile_v2_t], _ follow: UInt32) -> cyrinx_abi_status_t {
            var config = SRX.config(channels: 1)
            var handle: OpaquePointer?
            defer { cyrinx_stream_rx_destroy(handle) }
            return cyrinx_test_stream_rx_create_shapes(
                profiles, UInt32(profiles.count), follow, &config, &handle)
        }
        #expect(create([sturdy, short, dense], 0b111) == CYRINX_STATUS_OK)
        #expect(create([short, next, sturdy], 0b101) == CYRINX_STATUS_OK)
        #expect(create([short, next, sturdy], 0b110) == CYRINX_STATUS_OK)
        #expect(create([short, next, sturdy], 0b011) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }

    /// A frame is followed also beside a format hardly longer, or just as long: there is no time to hear
    /// whether the sound goes on.
    @Test(arguments: [[12, 14], [12, 11]] as [[UInt32]])
    func aFrameHardlyShorterThanAnotherIsFollowed(_ ids: [UInt32]) throws {
        let profiles = try ids.map { try #require(SRX.profile($0)) }
        let (clean, sent) = try Self.air(profiles, order: [0], silence: 0)
        let air = Self.withMovingEcho(clean, sent[0], metresPerSecond: 0.04)
        #expect(try Self.listen(profiles, air).frames.first?.payload != sent[0].payload)
        #expect(try Self.listen(profiles, air, follow: 1).frames.map(\.payload) == sent.map(\.payload))
    }

    /// A tone that goes on after a short frame is not the rest of a longer one.
    @Test(arguments: [1_000, 12_000])
    func aToneAfterAFrameDoesNotKeepItFromBeingFollowed(_ hertz: Double) throws {
        let profiles = try Self.family()
        let (clean, sent) = try Self.air(profiles, order: [1], silence: 0)
        var air = Self.withMovingEcho(clean, sent[0], metresPerSecond: 0.1)
        for i in (sent[0].end + 2_000)..<air.count {
            air[i] += 0.1 * Float(sin(2 * Double.pi * hertz * Double(i) / 48_000))
        }
        #expect(try Self.listen(profiles, air).frames.first?.payload != sent[0].payload)
        #expect(try Self.listen(profiles, air, follow: 0b10).frames.first?.payload == sent[0].payload)
    }

    /// A quieter sender that starts near the end of a short frame has most of its own to itself.
    @Test func aQuieterSenderThatStartsLateInAFrameIsHeard() throws {
        let profiles = try Self.family()
        let (one, first) = try Self.air(profiles, order: [1], silence: 0)
        let (two, other) = try Self.air(profiles, order: [0], silence: 0)
        var air = [Float](repeating: 0, count: 42_000) + two.map { 0.7 * $0 }
        for (i, sample) in one.enumerated() { air[i] += sample }
        let frames = try Self.listen(profiles, air).frames
        #expect(frames.map(\.payload) == [first[0].payload, other[0].payload])
    }

    /// Two microphones tell two senders apart also when the second is quieter on both.
    @Test(arguments: [8_192, 11_999])
    func aQuieterSenderIsHeardWithTwoMicrophones(_ late: Int) throws {
        let profiles = try Self.family()
        let (one, first) = try Self.air(profiles, order: [1], silence: 0)
        let (two, other) = try Self.air(profiles, order: [0], silence: 0)
        let a = one + [Float](repeating: 0, count: two.count + late - one.count)
        let b = [Float](repeating: 0, count: late) + two
        let frames = try Self.listen(
            profiles, zip(a, b).map { $0 + 0.8 * $1 }, second: zip(a, b).map { $0 - 0.8 * $1 }
        ).frames
        #expect(frames.map(\.payload) == [first[0].payload, other[0].payload])
    }

    /// Both senders fade alike, so each is alone where the other one is weak. The second is quieter, starts
    /// within the first one's whole frame, and one microphone reads both.
    @Test func aQuieterFadingSenderIsHeardWithOneMicrophone() throws {
        let profiles = try [UInt32(17), 14].map { try #require(SRX.profile($0)) }
        let (one, first) = try Self.air(profiles, order: [1], silence: 0)
        let two = try #require(
            C3V2.encode(profiles[1], payload: C3V2.varied(first[0].payload.count, seed: 9)))
        let start = first[0].start
        var air = one
        for i in air.indices { air[i] = 0 }
        for (i, sample) in two.enumerated() {
            let fade = Float(0.5 - 0.5 * sin(2 * Double.pi * Double(i - 6_144) / 16_384))
            air[start + i] += fade * one[start + i]
            air[start + 8_192 + i] += 0.8 * fade * sample
        }
        let frames = try Self.listen(profiles, air).frames
        #expect(
            frames.map(\.payload) == [first[0].payload, C3V2.varied(first[0].payload.count, seed: 9)])
        #expect(frames.map(\.start) == [start, start + 8_192])
    }

    /// An echo of a whole frame decodes to nothing between that frame and a second sender's: that says
    /// nothing about the second sender.
    @Test func anEchoDoesNotHideASecondSender() throws {
        let profiles = try [UInt32(17), 16].map { try #require(SRX.profile($0)) }
        let (one, first) = try Self.air(profiles, order: [0], silence: 0)
        let (two, other) = try Self.air(profiles, order: [1], silence: 0)
        let a = one + [Float](repeating: 0, count: two.count + 5_600 - one.count)
        let b = [Float](repeating: 0, count: 5_600) + two
        let near = zip(Self.echo(a, delay: 1_024, gain: 0.25), b).map { $0 + 0.1 * $1 }
        let far = zip(a, b).map { 0.1 * $0 + $1 }
        let frames = try Self.listen(profiles, near, second: far).frames
        #expect(frames.map(\.payload) == [first[0].payload, other[0].payload])
    }

    /// Two senders at once, each louder on another microphone. The second chirp lies inside the first frame,
    /// which arrives whole, but is louder than the first on one side, so it is no echo.
    @Test(arguments: [0, 2, 3])
    func aSecondSenderOnTheOtherMicrophoneIsHeard(_ second: Int) throws {
        let profiles = try Self.family()
        let (one, first) = try Self.air(profiles, order: [1], silence: 0)
        let (two, other) = try Self.air(profiles, order: [second], silence: 0)
        let late = 12_000
        let count = max(one.count, two.count + late)
        let a = one + [Float](repeating: 0, count: count - one.count)
        let after = [Float](repeating: 0, count: count - late - two.count)
        let b = [Float](repeating: 0, count: late) + two + after
        let frames = try Self.listen(
            profiles, zip(a, b).map { $0 + 0.1 * $1 }, second: zip(a, b).map { 0.1 * $0 + $1 }
        ).frames
        let payloads = Set(frames.map(\.payload))
        #expect(payloads.contains(first[0].payload))
        #expect(payloads.contains(other[0].payload))
    }
}

extension CyrinxStreamRXShapesTests {
    /// Two long sounds and two short ones. Not in order of length.
    static func family() throws -> [cyrinx_profile_v2_t] {
        try [14, 17, 16, 18].map { try #require(SRX.profile($0)) }
    }

    struct Heard: Equatable {
        var profile: UInt32
        var start: Int
        var end: Int
        var blocksOk: UInt32
        var payload: [UInt8]
        var validity: [UInt8]
        /// Samples pushed when it was reported.
        var at: Int
    }

    struct Listened {
        var frames: [Heard] = []
        var awaiting: [Int] = []
        /// How many frames had been reported before each gap was.
        var gapsAfter: [Int] = []
        var snapshot = cyrinx_stream_rx_snapshot_t()
        /// Frames that a gap cut off, as the live link is told of them.
        var cuts: UInt32 = 0
    }

    static func drain(_ rx: OpaquePointer, at: Int, frames: inout [Heard], gapsAfter: inout [Int]) {
        while true {
            var event = cyrinx_stream_rx_event_t()
            event.struct_size = CYRINX_STREAM_RX_EVENT_V1_SIZE
            event.abi_version = CYRINX_STREAM_RX_EVENT_ABI_VERSION
            var payload = [UInt8](repeating: 0, count: 64 * 256)
            var mask = [UInt8](repeating: 0, count: 64)
            let drained = cyrinx_stream_rx_drain(rx, &event, &payload, payload.count, &mask, mask.count)
            #expect(drained == CYRINX_STATUS_OK || drained == CYRINX_STATUS_ERR_NOT_FOUND)
            guard drained == CYRINX_STATUS_OK else { break }
            #expect(mask.count { $0 != 0 } == Int(event.blocks_ok))
            guard event.kind == CYRINX_STREAM_RX_EVENT_FRAME else {
                gapsAfter.append(frames.count)
                continue
            }
            frames.append(
                Heard(
                    profile: event.profile_id, start: Int(event.frame_start_sample),
                    end: Int(event.frame_end_sample), blocksOk: event.blocks_ok,
                    payload: Array(payload.prefix(Int(event.payload_bytes))),
                    validity: Array(mask.prefix(Int(event.payload_bytes) / 256)), at: at))
        }
    }

    /// Pushes `air` `chunk` samples at a time and collects frames, and the sample counts at which one was
    /// awaited.
    static func listen(
        _ profiles: [cyrinx_profile_v2_t], _ air: [Float], second: [Float]? = nil, gapAt: Int? = nil,
        chunk: Int = 480, follow: UInt32 = 0, addCopies: Bool = false
    ) throws -> Listened {
        let channels = second == nil ? 1 : 2
        let heard = second.map { zip(air, $0).flatMap { [$0, $1] } } ?? air
        var config = SRX.config(channels: channels)
        config.ingress_capacity_frames = UInt64(max(chunk, 96_000))
        var handle: OpaquePointer?
        let status = cyrinx_test_stream_rx_create_shapes(
            profiles, UInt32(profiles.count), follow, &config, &handle)
        #expect(status == CYRINX_STATUS_OK)
        let rx = try #require(handle)
        let cuts = UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
        cuts.initialize(to: 0)
        cyrinx_test_stream_rx_count_cuts(rx, cuts)
        let store = addCopies ? cyrinx_test_stream_rx_add_copies(rx) : nil
        defer {
            cyrinx_stream_rx_destroy(rx)
            free(store)
            cuts.deallocate()
        }
        var frames: [Heard] = []
        var awaiting: [Int] = []
        var gapsAfter: [Int] = []
        var snapshot = cyrinx_stream_rx_snapshot_t()
        snapshot.struct_size = CYRINX_STREAM_RX_SNAPSHOT_V1_SIZE
        snapshot.abi_version = CYRINX_STREAM_RX_SNAPSHOT_ABI_VERSION
        var position = 0
        while position < air.count {
            var end = min(position + chunk, air.count)
            if let gapAt, position < gapAt { end = min(end, gapAt) }
            if position == gapAt {
                #expect(cyrinx_stream_rx_declare_gap(rx, 100) == CYRINX_STATUS_OK)
            }
            let length = end - position
            let pushed = heard[(position * channels)..<(end * channels)].withUnsafeBufferPointer {
                cyrinx_stream_rx_push(rx, $0.baseAddress, length)
            }
            #expect(pushed == CYRINX_STATUS_OK)
            position = end
            #expect(cyrinx_stream_rx_process(rx) == CYRINX_STATUS_OK)
            _ = cyrinx_stream_rx_snapshot(rx, &snapshot)
            if snapshot.acquisition_state == CYRINX_STREAM_RX_STATE_FRAME_PENDING {
                awaiting.append(position)
            }
            drain(rx, at: position, frames: &frames, gapsAfter: &gapsAfter)
        }
        return Listened(
            frames: frames, awaiting: awaiting, gapsAfter: gapsAfter, snapshot: snapshot, cuts: cuts.pointee)
    }

    /// `air` with a moving echo of one frame, and noise until a tenth of a second after it.
    static func withMovingEcho(_ air: [Float], _ sent: Sent, metresPerSecond: Double) -> [Float] {
        let end = sent.end + 4_800
        let moved = DeskChannel.addMovingEcho(
            Array(air[sent.start..<end]), metresPerSecond: metresPerSecond, seed: 21)
        let heard = moved.dropFirst(DeskChannel.leadIn).prefix(end - sent.start)
        return Array(air[..<sent.start] + heard + air[end...])
    }

    struct Sent {
        var profile: UInt32
        var start: Int
        var end: Int
        var payload: [UInt8]
    }

    /// `order` (indices into `profiles`) sent one after another, `silence` samples apart.
    static func air(
        _ profiles: [cyrinx_profile_v2_t], order: [Int], silence: Int
    ) throws -> ([Float], [Sent]) {
        var air = [Float](repeating: 0, count: 9_000)
        var sent: [Sent] = []
        for (turn, index) in order.enumerated() {
            let sizes = try #require(C3V2.sizes(profiles[index]))
            let payload = C3V2.varied(sizes.payloadBytes, seed: UInt32(turn + 1))
            let frame = try #require(C3V2.encode(profiles[index], payload: payload))
            sent.append(
                Sent(
                    profile: profiles[index].id, start: air.count, end: air.count + frame.count,
                    payload: payload))
            air += frame + [Float](repeating: 0, count: silence)
        }
        return (air + [Float](repeating: 0, count: 260_000), sent)
    }

    static func echo(_ air: [Float], delay: Int, gain: Float) -> [Float] {
        var out = air
        for i in delay..<air.count { out[i] += gain * air[i - delay] }
        return out
    }
}

extension CyrinxStreamRXShapesTests {
    /// The tone repeats itself as a guard interval does, so the frame looks like a longer one. It is read all
    /// the same, also when a gap ends the wait.
    @Test(arguments: [14, 17] as [UInt32], [false, true])
    func aLoudToneBesideAFrameDoesNotHideIt(profile: UInt32, cut: Bool) throws {
        let profiles = try Self.family()
        let index = try #require(profiles.firstIndex { $0.id == profile })
        let (clean, sent) = try Self.air(profiles, order: [index], silence: 220_000)
        let span = sent[0].start..<sent[0].end
        let power = clean[span].reduce(0) { $0 + $1 * $1 } / Float(span.count)
        for from in profile == 17 ? [45_000] : [39_000, 75_000, 87_000, 135_000] {
            var air = clean
            for i in 0..<12_480 {
                air[span.upperBound - from + i] +=
                    4 * (2 * power).squareRoot() * Float(sin(2 * .pi * 1_500 * Double(i) / 48_000))
            }
            let frames = try Self.listen(profiles, air, gapAt: cut ? span.upperBound + 5_000 : nil).frames
            #expect(frames.map(\.payload) == sent.map(\.payload), "\(from)")
            // A short frame is not kept waiting: what the sender says next could end the wait.
            if profile == 17, !cut, let frame = frames.first {
                #expect(frame.at - span.upperBound <= Int(CYRINX_STREAM_RX_WINDOW_TAIL_SAMPLES) + 480)
            }
        }
    }
}
