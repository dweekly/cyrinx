import CCyrinx
import CStreamRxDiagnostics
import Foundation
import Testing

/// One receiver that listens for several profiles with the same preamble: it reports each frame once
/// its own length is in, as the profile it was sent with.
@Suite struct CyrinxStreamRXShapesTests {
    /// Two long sounds and two short ones. Not in order of length.
    static func family() throws -> [cyrinx_profile_v2_t] {
        try [14, 17, 16, 18].map { try #require(SRX.profile($0)) }
    }

    struct Heard: Equatable {
        var profile: UInt32
        var start: Int
        var blocksOk: UInt32
        var payload: [UInt8]
        /// Samples pushed when it was reported.
        var at: Int
    }

    struct Listened {
        var frames: [Heard] = []
        var awaiting: [Int] = []
        var snapshot = cyrinx_stream_rx_snapshot_t()
    }

    /// Pushes `air` 480 samples at a time and collects frames, and the sample counts at which one was
    /// awaited.
    static func listen(_ profiles: [cyrinx_profile_v2_t], _ air: [Float], gapAt: Int? = nil) throws
        -> Listened
    {
        var config = SRX.config(channels: 1)
        var handle: OpaquePointer?
        let status = cyrinx_test_stream_rx_create_shapes(profiles, UInt32(profiles.count), &config, &handle)
        #expect(status == CYRINX_STATUS_OK)
        let rx = try #require(handle)
        defer { cyrinx_stream_rx_destroy(rx) }
        var frames: [Heard] = []
        var awaiting: [Int] = []
        var snapshot = cyrinx_stream_rx_snapshot_t()
        snapshot.struct_size = CYRINX_STREAM_RX_SNAPSHOT_V1_SIZE
        snapshot.abi_version = CYRINX_STREAM_RX_SNAPSHOT_ABI_VERSION
        var position = 0
        while position < air.count {
            var end = min(position + 480, air.count)
            if let gapAt, position < gapAt { end = min(end, gapAt) }
            if position == gapAt {
                #expect(cyrinx_stream_rx_declare_gap(rx, 100) == CYRINX_STATUS_OK)
            }
            let pushed = air[position..<end].withUnsafeBufferPointer {
                cyrinx_stream_rx_push(rx, $0.baseAddress, $0.count)
            }
            #expect(pushed == CYRINX_STATUS_OK)
            position = end
            #expect(cyrinx_stream_rx_process(rx) == CYRINX_STATUS_OK)
            _ = cyrinx_stream_rx_snapshot(rx, &snapshot)
            if snapshot.acquisition_state == CYRINX_STREAM_RX_STATE_FRAME_PENDING {
                awaiting.append(position)
            }
            while true {
                var event = cyrinx_stream_rx_event_t()
                event.struct_size = CYRINX_STREAM_RX_EVENT_V1_SIZE
                event.abi_version = CYRINX_STREAM_RX_EVENT_ABI_VERSION
                var payload = [UInt8](repeating: 0, count: 64 * 256)
                var mask = [UInt8](repeating: 0, count: 64)
                let drained = cyrinx_stream_rx_drain(rx, &event, &payload, payload.count, &mask, mask.count)
                #expect(drained == CYRINX_STATUS_OK || drained == CYRINX_STATUS_ERR_NOT_FOUND)
                guard drained == CYRINX_STATUS_OK else { break }
                #expect(mask.reduce(0) { $0 + UInt32($1) } == event.blocks_ok)
                guard event.kind == CYRINX_STREAM_RX_EVENT_FRAME else { continue }
                frames.append(
                    Heard(
                        profile: event.profile_id, start: Int(event.frame_start_sample),
                        blocksOk: event.blocks_ok,
                        payload: Array(payload.prefix(Int(event.payload_bytes))), at: position))
            }
        }
        return Listened(frames: frames, awaiting: awaiting, snapshot: snapshot)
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

    /// The echo of a short frame must not keep the receiver waiting as long as the longest one lasts.
    @Test func theEchoOfAShortFrameIsGivenUpSoonAfterIt() throws {
        let profiles = try Self.family()
        let (clean, sent) = try Self.air(profiles, order: [1], silence: 0)
        var air = clean
        let delay = 5_200
        for i in stride(from: air.count - 1, through: delay, by: -1) { air[i] += 0.35 * air[i - delay] }
        let heard = try Self.listen(profiles, air)
        #expect(heard.frames.map(\.payload) == sent.map(\.payload))
        #expect(heard.snapshot.suppressed_candidates + heard.snapshot.suppressed_duplicates > 0)
        let last = try #require(heard.awaiting.last)
        let wait = 20_480  // until where profile 14's next guard interval would have been repeated
        #expect(last <= sent[0].end + delay + wait + 480)
    }

    /// A chirp with nothing readable behind it is one lost frame, of the longest kind, and what follows
    /// is heard.
    @Test func anUnreadableFrameIsReportedOnceAsTheLongest() throws {
        let profiles = try Self.family()
        let (clean, sent) = try Self.air(profiles, order: [1, 3], silence: 9_600)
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
        #expect(heard.snapshot.declared_gaps == 1)
    }

    /// A sender may stop a frame early and start another. The new one starts inside the first one's span,
    /// where echoes are ignored, and is read whatever its length.
    @Test(arguments: [0, 2, 3])
    func aFrameThatCutsAShorterOneShortIsRead(index: Int) throws {
        let profiles = try Self.family()
        let (clean, sent) = try Self.air(profiles, order: [1, index], silence: 0)
        let cut = 300
        let air = Array(clean[..<(sent[0].end - cut)] + clean[sent[0].end...])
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

    /// Two guards a few samples apart could be read as each other.
    @Test func nearlyEqualGuardsAreRefused() throws {
        let short = try #require(SRX.profile(17))
        var other = short
        other.id = 19
        other.cyclic_prefix -= 2
        other.classification = CYRINX_CLASSIFICATION_INTERNAL_TEST_FIXTURE.rawValue
        #expect(C3V2.restamp(&other) == CYRINX_STATUS_OK)
        var config = SRX.config(channels: 1)
        var handle: OpaquePointer?
        #expect(
            cyrinx_test_stream_rx_create_shapes([short, other], 2, &config, &handle)
                == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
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
                cyrinx_test_stream_rx_create_shapes(profiles, UInt32(profiles.count), &config, &handle)
                    == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
            #expect(handle == nil)
        }
    }
}
