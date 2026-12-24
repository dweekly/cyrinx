import CCyrinx
import Foundation

/// Helpers for the streaming-receiver suites (C3-09): capture generation from the batch encoder,
/// batch references, a receiver wrapper, and deterministic chunk schedules.
enum SRX {
    /// The fields a delivered frame must share with a batch decode of the same frame.
    struct Decision: Equatable {
        var status: cyrinx_abi_status_t
        var payload: [UInt8]
        var mask: [UInt8]
        var receiver: UInt32
        var reason: UInt32
        var blocksOk: UInt32
    }

    struct Frame: Equatable {
        var decision: Decision
        var frameStart: UInt64
        var frameEnd: UInt64
        var windowStart: UInt64
        var windowEnd: UInt64
        var sequence: UInt64
        var generation: UInt32
    }

    struct Gap: Equatable {
        var start: UInt64
        var end: UInt64
        var causes: UInt32
        var sequence: UInt64
    }

    enum Event: Equatable {
        case frame(Frame)
        case gap(Gap)

        var frame: Frame? {
            if case .frame(let value) = self { return value }
            return nil
        }

        var gap: Gap? {
            if case .gap(let value) = self { return value }
            return nil
        }
    }

    /// A generated multi-frame capture, interleaved with `channels` samples per sample frame.
    struct Capture {
        var channels: Int
        var interleaved: [Float]
        var frameStarts: [Int]
        var frameSamples: Int
        var payloads: [[UInt8]]

        var sampleFrames: Int { interleaved.count / channels }

        /// One channel of sample frames `range`, as a planar array.
        func channel(_ index: Int, _ range: Range<Int>) -> [Float] {
            range.map { interleaved[$0 * channels + index] }
        }
    }

    /// A small deterministic generator (SplitMix64) for noise, payloads and schedules.
    struct Rng {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func below(_ bound: Int) -> Int {
            Int(next() % UInt64(bound))
        }

        mutating func unit() -> Float {
            Float(next() >> 40) / Float(1 << 24) * 2 - 1
        }
    }

    /// A profile of the whole registry, desk profiles 11 to 15 included.
    static func profile(_ id: UInt32) -> cyrinx_profile_v2_t? {
        var profile = C3V2.emptyProfile()
        return cyrinx_profile_v2_get_by_id_all(id, &profile) == CYRINX_STATUS_OK ? profile : nil
    }

    /// Profile 8 cut to `symbols` data symbols and restamped: a valid registry-shaped v2 profile
    /// with short frames, so a thousand-frame replay stays cheap in debug and sanitizer builds.
    static func shortProfile(symbols: UInt32) -> cyrinx_profile_v2_t? {
        guard var profile = profile(8) else { return nil }
        profile.symbol_count = symbols
        profile.classification = CYRINX_CLASSIFICATION_INTERNAL_TEST_FIXTURE.rawValue
        guard C3V2.restamp(&profile) == CYRINX_STATUS_OK else { return nil }
        for blocks in UInt32(1)...64 {
            profile.block_count = blocks
            if cyrinx_profile_v2_validate(&profile) == CYRINX_STATUS_OK { return profile }
        }
        return nil
    }

    /// Frames of `profile` separated by the given silences: `silences[k]` precedes frame k and
    /// the last entry (at least the receiver's tail margin) follows the final frame. Every sample carries low-level noise when
    /// `noise` is nonzero. The second channel, when present, is a scaled copy with its own noise.
    static func capture(
        _ profile: cyrinx_profile_v2_t, channels: Int, silences: [Int], seed: UInt64, noise: Float = 0
    ) -> Capture? {
        guard let sizes = C3V2.sizes(profile), silences.count >= 2 else { return nil }
        var rng = Rng(state: seed)
        var primary: [Float] = []
        var starts: [Int] = []
        var payloads: [[UInt8]] = []
        for index in 0..<(silences.count - 1) {
            primary += [Float](repeating: 0, count: silences[index])
            let payload = C3V2.varied(sizes.payloadBytes, seed: UInt32(truncatingIfNeeded: rng.next()))
            guard let frame = C3V2.encode(profile, payload: payload) else { return nil }
            starts.append(primary.count)
            payloads.append(payload)
            primary += frame
        }
        // The receiver decodes a frame once its tail margin has arrived; a capture that ends
        // sooner holds back its last frame, so the trailing silence is at least that margin.
        primary += [Float](
            repeating: 0, count: max(silences[silences.count - 1], Int(CYRINX_STREAM_RX_WINDOW_TAIL_SAMPLES)))
        var interleaved = [Float](repeating: 0, count: primary.count * channels)
        for i in primary.indices {
            interleaved[i * channels] = primary[i] + noise * rng.unit()
            if channels == 2 {
                interleaved[i * channels + 1] = 0.6 * primary[i] + noise * rng.unit()
            }
        }
        return Capture(
            channels: channels, interleaved: interleaved, frameStarts: starts,
            frameSamples: sizes.frameSamples, payloads: payloads)
    }

    /// Batch decode of planar channels with exactly sized outputs.
    static func batch(_ profile: cyrinx_profile_v2_t, primary: [Float], secondary: [Float]?) -> Decision? {
        guard let sizes = C3V2.sizes(profile) else { return nil }
        var profile = profile
        var payload = [UInt8](repeating: 0, count: sizes.payloadBytes)
        var mask = [UInt8](repeating: 0, count: sizes.blocks)
        var result = C3Support.emptyResult()
        let second = secondary ?? []
        let status = primary.withUnsafeBufferPointer { first in
            second.withUnsafeBufferPointer { other -> cyrinx_abi_status_t in
                var input = cyrinx_batch_input_t()
                input.struct_size = CYRINX_BATCH_INPUT_V1_SIZE
                input.abi_version = CYRINX_BATCH_INPUT_ABI_VERSION
                input.channel_count = secondary == nil ? 1 : 2
                input.channels.0 = cyrinx_batch_channel_view_t(
                    samples: first.baseAddress, sample_count: UInt64(first.count), first_sample: 0, stride: 1,
                    role: CYRINX_BATCH_ROLE_PRIMARY)
                if secondary != nil {
                    input.channels.1 = cyrinx_batch_channel_view_t(
                        samples: other.baseAddress, sample_count: UInt64(other.count), first_sample: 0,
                        stride: 1, role: CYRINX_BATCH_ROLE_SECONDARY)
                }
                return cyrinx_batch_decode_v2(
                    &profile, &input, &payload, payload.count, &mask, mask.count, &result)
            }
        }
        if status != CYRINX_STATUS_OK {
            payload = [UInt8](repeating: 0, count: sizes.payloadBytes)
            mask = [UInt8](repeating: 0, count: sizes.blocks)
        }
        return Decision(
            status: status, payload: payload, mask: mask, receiver: result.selected_receiver,
            reason: result.selection_reason, blocksOk: status == CYRINX_STATUS_OK ? result.blocks_ok : 0)
    }

    /// The batch decision for each frame of `capture`, decoded alone from its own samples.
    static func references(_ profile: cyrinx_profile_v2_t, _ capture: Capture) -> [Decision]? {
        var decisions: [Decision] = []
        for start in capture.frameStarts {
            let range = start..<(start + capture.frameSamples)
            let primary = capture.channel(0, range)
            let secondary = capture.channels == 2 ? capture.channel(1, range) : nil
            guard let decision = batch(profile, primary: primary, secondary: secondary) else { return nil }
            decisions.append(decision)
        }
        return decisions
    }
}

extension SRX {
    /// An allocator that counts what the receiver obtains from it.
    final class CountingAllocator {
        var allocations = 0
        var deallocations = 0
        var liveBytes = 0
        var peakBytes = 0

        var table: cyrinx_stream_rx_allocator_t {
            cyrinx_stream_rx_allocator_t(
                allocate: { user, bytes in
                    guard let user else { return nil }
                    let me = Unmanaged<CountingAllocator>.fromOpaque(user).takeUnretainedValue()
                    me.allocations += 1
                    me.liveBytes += bytes
                    me.peakBytes = max(me.peakBytes, me.liveBytes)
                    return malloc(bytes)
                },
                deallocate: { user, pointer, bytes in
                    guard let user else { return }
                    let me = Unmanaged<CountingAllocator>.fromOpaque(user).takeUnretainedValue()
                    me.deallocations += 1
                    me.liveBytes -= bytes
                    free(pointer)
                },
                user: Unmanaged.passUnretained(self).toOpaque())
        }
    }

    /// A config with the defaults, except an ingress ring of `ingress` sample frames when given.
    static func config(channels: Int, ingress: Int = 0) -> cyrinx_stream_rx_config_t {
        var config = cyrinx_stream_rx_config_t()
        config.struct_size = CYRINX_STREAM_RX_CONFIG_V1_SIZE
        config.abi_version = CYRINX_STREAM_RX_CONFIG_ABI_VERSION
        config.channel_count = UInt32(channels)
        config.ingress_capacity_frames = UInt64(ingress)
        return config
    }

    /// A receiver whose ingress ring holds all of `capture`, so no schedule can overflow it.
    static func receiver(_ profile: cyrinx_profile_v2_t, for capture: Capture) -> Receiver? {
        Receiver(
            profile, channels: capture.channels,
            config: config(channels: capture.channels, ingress: capture.sampleFrames))
    }

    /// Owns one receiver context.
    final class Receiver {
        let handle: OpaquePointer
        let channels: Int
        let blocks: Int
        let payloadBytes: Int
        /// Kept until after `deinit`, where destroying the context calls it. As two separate
        /// locals in a test, an optimized build may release the allocator before the receiver.
        private let allocator: CountingAllocator?

        init?(
            _ profile: cyrinx_profile_v2_t, channels: Int, config: cyrinx_stream_rx_config_t? = nil,
            allocator: CountingAllocator? = nil
        ) {
            guard let sizes = C3V2.sizes(profile) else { return nil }
            var profile = profile
            var config = config ?? SRX.config(channels: channels)
            var out: OpaquePointer?
            var table = allocator?.table
            let status: cyrinx_abi_status_t
            if table != nil {
                status = cyrinx_stream_rx_create(&profile, &config, &table!, &out)
            } else {
                status = cyrinx_stream_rx_create(&profile, &config, nil, &out)
            }
            guard status == CYRINX_STATUS_OK, let out else { return nil }
            handle = out
            self.allocator = allocator
            self.channels = channels
            blocks = sizes.blocks
            payloadBytes = sizes.payloadBytes
        }

        deinit {
            cyrinx_stream_rx_destroy(handle)
        }

        /// Push sample frames [from, to) of an interleaved buffer.
        @discardableResult
        func push(_ buffer: UnsafeBufferPointer<Float>, from: Int, to: Int) -> cyrinx_abi_status_t {
            guard let base = buffer.baseAddress else { return cyrinx_stream_rx_push(handle, nil, 0) }
            return cyrinx_stream_rx_push(handle, base + from * channels, to - from)
        }

        @discardableResult
        func process() -> cyrinx_abi_status_t {
            cyrinx_stream_rx_process(handle)
        }

        func snapshot() -> cyrinx_stream_rx_snapshot_t {
            var snapshot = cyrinx_stream_rx_snapshot_t()
            snapshot.struct_size = CYRINX_STREAM_RX_SNAPSHOT_V1_SIZE
            snapshot.abi_version = CYRINX_STREAM_RX_SNAPSHOT_ABI_VERSION
            _ = cyrinx_stream_rx_snapshot(handle, &snapshot)
            return snapshot
        }

        /// Remove every queued event.
        func drainAll() -> [Event] {
            var events: [Event] = []
            while let event = drainOne() {
                events.append(event)
            }
            return events
        }

        func drainOne() -> Event? {
            var event = cyrinx_stream_rx_event_t()
            event.struct_size = CYRINX_STREAM_RX_EVENT_V1_SIZE
            event.abi_version = CYRINX_STREAM_RX_EVENT_ABI_VERSION
            var payload = [UInt8](repeating: 0, count: payloadBytes)
            var mask = [UInt8](repeating: 0, count: blocks)
            let status = cyrinx_stream_rx_drain(handle, &event, &payload, payload.count, &mask, mask.count)
            guard status == CYRINX_STATUS_OK else { return nil }
            if event.kind == CYRINX_STREAM_RX_EVENT_GAP {
                return .gap(
                    Gap(
                        start: event.gap_start_sample, end: event.gap_end_sample, causes: event.gap_causes,
                        sequence: event.sequence))
            }
            let decision = Decision(
                status: event.status, payload: payload, mask: mask, receiver: event.selected_receiver,
                reason: event.selection_reason, blocksOk: event.blocks_ok)
            return .frame(
                Frame(
                    decision: decision, frameStart: event.frame_start_sample,
                    frameEnd: event.frame_end_sample, windowStart: event.window_start_sample,
                    windowEnd: event.window_end_sample, sequence: event.sequence,
                    generation: event.generation))
        }
    }

    /// Chunk sizes for a seeded schedule: mostly irregular audio-callback sizes, with single
    /// samples and long runs mixed in. Zero entries are zero-length pushes.
    static func randomChunks(total: Int, seed: UInt64) -> [Int] {
        var rng = Rng(state: seed)
        var chunks: [Int] = []
        var done = 0
        while done < total {
            let size: Int
            switch rng.below(10) {
            case 0: size = 0
            case 1, 2: size = 1 + rng.below(16)
            case 3, 4, 5, 6: size = 17 + rng.below(1_024)
            default: size = 1_025 + rng.below(20_000)
            }
            let take = min(size, total - done)
            chunks.append(take)
            done += take
        }
        return chunks
    }

    /// Push `capture` in `chunks` (sizes summing to its length). After each push the worker runs
    /// `process` and `drain` as the seeded `rng` decides, including extra calls with nothing to do.
    /// Returns every event, in drain order.
    static func feed(_ rx: Receiver, _ capture: Capture, chunks: [Int], seed: UInt64 = 1) -> [Event] {
        var rng = Rng(state: seed)
        var events: [Event] = []
        capture.interleaved.withUnsafeBufferPointer { buffer in
            var position = 0
            for chunk in chunks {
                // A schedule may sum past the capture's end; never push past it.
                let end = min(position + chunk, capture.sampleFrames)
                rx.push(buffer, from: position, to: end)
                position = end
                let action = rng.below(8)
                if action < 6 {
                    rx.process()
                }
                if action == 0 || action == 6 {
                    events += rx.drainAll()
                    rx.process()
                    events += rx.drainAll()
                }
            }
        }
        while rx.process() == CYRINX_STATUS_ERR_BUSY {
            events += rx.drainAll()
        }
        events += rx.drainAll()
        return events
    }
}
