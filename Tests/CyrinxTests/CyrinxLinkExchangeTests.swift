import CCyrinx
import Foundation
import Testing

/// Frame length and payload capacity of a registered profile, from the encoder's capacity query.
func linkProfileSizes(_ id: UInt32) -> (frameSamples: Int, payloadBytes: Int) {
    var profile = cyrinx_profile_v2_t()
    profile.struct_size = CYRINX_PROFILE_V2_SIZE
    profile.abi_version = CYRINX_PROFILE_V2_ABI_VERSION
    precondition(cyrinx_profile_v2_get_by_id_all(id, &profile) == CYRINX_STATUS_OK)
    var result = cyrinx_batch_result_t()
    result.struct_size = CYRINX_BATCH_RESULT_V1_SIZE
    result.abi_version = CYRINX_BATCH_RESULT_ABI_VERSION
    var byte: UInt8 = 0
    var sample: Float = 0
    _ = cyrinx_batch_encode_v2(&profile, &byte, 0, &sample, 0, &result)
    return (Int(result.logical_frame_samples), Int(result.payload_bytes_required))
}

/// Message bytes one bulk frame of this transmit profile carries: the engine's segments, one per
/// 256-byte block, each after an 8-byte header (docs/SESSION_MESSAGES.md).
func linkFragmentCapacity(_ id: UInt32) -> Int {
    linkProfileSizes(id).payloadBytes / Int(CYRINX_LINK_BLOCK_BYTES) * (Int(CYRINX_LINK_BLOCK_BYTES) - 8)
}

func linkTestPayload(_ count: Int, seed: UInt64) -> [UInt8] {
    var state = seed
    return (0..<count).map { _ in
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return UInt8(truncatingIfNeeded: state >> 33)
    }
}

func sha256(_ bytes: [UInt8]) -> [UInt8] {
    var digest = [UInt8](repeating: 0, count: 32)
    bytes.withUnsafeBufferPointer { cyrinx_sha256($0.baseAddress, $0.count, &digest) }
    return digest
}

func eventSHA(_ event: cyrinx_link_event_t) -> [UInt8] {
    withUnsafeBytes(of: event.sha256) { Array($0) }
}

// swiftlint:disable trailing_comma
let outboundReceiptStates: [UInt32] = [
    CYRINX_LINK_TRANSFER_ACCEPTED, CYRINX_LINK_TRANSFER_RENDERING, CYRINX_LINK_TRANSFER_RENDERED,
    CYRINX_LINK_TRANSFER_AWAITING_RECEIPT, CYRINX_LINK_TRANSFER_TERMINAL,
]
// swiftlint:enable trailing_comma
let inboundReceivedStates: [UInt32] = [CYRINX_LINK_TRANSFER_RECEIVING, CYRINX_LINK_TRANSFER_TERMINAL]

/// Start both ends, send `fromA` and `fromB` once each is connected, and run until both senders
/// have a terminal outcome (or the time runs out).
@discardableResult
func exchange(_ pair: LinkVirtualChannel, fromA: [UInt8]?, fromB: [UInt8]?, seconds: Double = 150) -> Bool {
    pair.a.start()
    pair.b.start()
    var sentA = fromA == nil
    var sentB = fromB == nil
    return pair.run(seconds: seconds) {
        if !sentA && pair.a.isConnected, let fromA {
            pair.a.send(fromA)
            sentA = true
        }
        if !sentB && pair.b.isConnected, let fromB {
            pair.b.send(fromB)
            sentB = true
        }
        let doneA = fromA == nil || pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 1
        let doneB = fromB == nil || pair.b.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 1
        let heardA = fromB == nil || !pair.a.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).isEmpty
        let heardB = fromA == nil || !pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).isEmpty
        return sentA && sentB && doneA && doneB && heardA && heardB
    }
}

/// Every check of one delivered direction: the sender's states and receipt, the receiver's states,
/// hash and the claimed bytes.
func expectDelivered(_ payload: [UInt8], from sender: LinkEndpoint, to receiver: LinkEndpoint) throws {
    let out = try #require(sender.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).last)
    #expect(out.outcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED, "\(sender.name): \(describe(out))")
    #expect(sender.states(of: out.transfer) == outboundReceiptStates)
    #expect(out.bytes == UInt64(payload.count))
    #expect(eventSHA(out) == sha256(payload))
    let full: UInt32 =
        out.fragments_total > 32 ? 0 : out.fragments_total == 32 ? .max : (1 << out.fragments_total) - 1
    #expect(out.fragment_mask == full && out.fragments_valid == out.fragments_total)
    let rendered = try #require(
        sender.events.first { $0.transfer == out.transfer && $0.state == CYRINX_LINK_TRANSFER_RENDERED })
    #expect(rendered.sample_end > rendered.sample_first)

    let inbound = try #require(receiver.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).last)
    #expect(inbound.outcome == CYRINX_LINK_OUTCOME_RECEIVED, "\(receiver.name): \(describe(inbound))")
    // The engine reports `receiving` only for a message of more than one segment.
    let inboundStates = receiver.states(of: inbound.transfer)
    #expect(inboundStates == inboundReceivedStates || inboundStates == [CYRINX_LINK_TRANSFER_TERMINAL])
    #expect(inbound.fragments_total == out.fragments_total)
    #expect(eventSHA(inbound) == sha256(payload))
    #expect(receiver.claim(inbound.transfer) == payload)
    #expect(receiver.claim(inbound.transfer) == nil, "a mailbox entry is claimed once")
}

func expectComplementaryRoles(_ pair: LinkVirtualChannel) throws {
    let a = try #require(pair.a.connection(CYRINX_LINK_CONNECTION_ACTIVE))
    let b = try #require(pair.b.connection(CYRINX_LINK_CONNECTION_ACTIVE))
    #expect(Set([a.role, b.role]) == [CYRINX_LINK_ROLE_INITIATOR, CYRINX_LINK_ROLE_RESPONDER])
    #expect(a.peer_wire_id == b.local_wire_id && b.peer_wire_id == a.local_wire_id)
    // The initiator elected from a peer its engine discovered. The responder may have accepted
    // the CONNECT before its own engine heard one of the initiator's beacons.
    let initiator = a.role == CYRINX_LINK_ROLE_INITIATOR ? pair.a : pair.b
    let initiatorPeer = a.role == CYRINX_LINK_ROLE_INITIATOR ? a.peer_wire_id : b.peer_wire_id
    #expect(
        initiator.events.contains {
            $0.kind == CYRINX_LINK_EVENT_PEER_FOUND && $0.peer_wire_id == initiatorPeer
        })
}

@Suite("Live link: two links over a virtual PCM channel")
struct CyrinxLinkExchangeTests {
    enum Size: String, CaseIterable, Sendable {
        case oneByte, oneFrame, threeFrames
        func bytes(profile: UInt32) -> Int {
            switch self {
            case .oneByte: return 1
            case .oneFrame: return linkFragmentCapacity(profile)
            case .threeFrames: return 2 * linkFragmentCapacity(profile) + 1
            }
        }
    }

    @Test(
        "A message is delivered with a receipt in each direction", arguments: Size.allCases,
        ControlSound.allCases)
    func deliversBothWays(size: Size, sound: ControlSound) throws {
        let configure: (inout cyrinx_link_config_t) -> Void = {
            sound.apply(&$0)
            $0.max_message_bytes = 40000
        }
        let pair = try makeLinkPair(seed: 11, configureA: configure, configureB: configure)
        let fromA = linkTestPayload(size.bytes(profile: 12), seed: 1)
        let fromB = linkTestPayload(size.bytes(profile: 14), seed: 2)
        #expect(exchange(pair, fromA: fromA, fromB: fromB, seconds: 200))
        try expectComplementaryRoles(pair)
        try expectDelivered(fromA, from: pair.a, to: pair.b)
        try expectDelivered(fromB, from: pair.b, to: pair.a)
        // The engine's segments: 248 message bytes per 256-byte block.
        #expect(
            pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).last?.fragments_total
                == UInt32((fromA.count + 247) / 248))
        #expect(
            pair.b.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).last?.fragments_total
                == UInt32((fromB.count + 247) / 248))
        for end in [pair.a, pair.b] {
            let s = end.snapshot()
            #expect(s.self_frames_gated > 0, "\(end.name) heard itself and the gate dropped it")
            #expect(s.self_frames_by_id == 0, "\(end.name): nothing of its own got past that gate")
            #expect(!end.events.contains { $0.kind == CYRINX_LINK_EVENT_COMMAND_REJECTED })
        }
    }

    @Test(
        "Delivery survives a 40 ppm clock offset, a stronger echo and more noise",
        arguments: ControlSound.allCases)
    func clockOffsetEchoAndNoise(sound: ControlSound) throws {
        var options = LinkVirtualChannel.Options()
        options.clockPPM = 40
        options.echoGain = 0.3
        options.noiseRMS = 0.01
        options.delay = 2000
        let pair = try makeLinkPair(
            seed: 23, options: options, configureA: sound.apply, configureB: sound.apply)
        let fromA = Array("ping from the Mac side".utf8)
        let fromB = Array("pong from the phone side".utf8)
        // This much noise costs about one frame a run, and each costs a retry. Over seeds 1 to 32
        // the exchange took a median of 50 s; this seed is the slowest, 180 s, having lost two
        // acceptances and a return.
        #expect(exchange(pair, fromA: fromA, fromB: fromB, seconds: 200))
        try expectDelivered(fromA, from: pair.a, to: pair.b)
        try expectDelivered(fromB, from: pair.b, to: pair.a)
    }

    @Test(
        "Both ends started on the same tick converge on complementary roles",
        arguments: [3, 4, 5] as [UInt64])
    func simultaneousStart(seed: UInt64) throws {
        let pair = try makeLinkPair(seed: seed)
        pair.a.start()
        pair.b.start()
        let converged = pair.run(seconds: 120) { pair.a.isConnected && pair.b.isConnected }
        #expect(converged)
        try expectComplementaryRoles(pair)
    }

    @Test("An end that starts 9 s later is found and connected")
    func staggeredStart() throws {
        let pair = try makeLinkPair(seed: 31)
        pair.a.start()
        pair.run(seconds: 9)
        pair.b.start()
        let converged = pair.run(seconds: 120) { pair.a.isConnected && pair.b.isConnected }
        #expect(converged)
        try expectComplementaryRoles(pair)
    }

    // Silence `length` samples starting `offset` samples into fragment `fragment` of the first
    // message A renders, once its first sample is known.
    // swiftlint:disable:next function_parameter_count
    func loseInsideFragment(
        _ pair: LinkVirtualChannel, payload: [UInt8], fragment: Int, offset: Int, length: Int,
        seconds: Double,
        flags: UInt32 = 0
    ) {
        let frame = linkProfileSizes(12).frameSamples
        let config = cyrinx_link_config_t.defaults
        // The engine asks for one frame at a time, so each starts from an idle transmitter.
        let stride = frame + Int(config.tail_samples) + Int(config.lead_in_samples) + 960
        pair.a.start()
        pair.b.start()
        var sent = false
        var placed = false
        pair.run(seconds: seconds) {
            if !sent && pair.a.isConnected {
                pair.a.send(payload, flags: flags)
                sent = true
            }
            if !placed,
                pair.a.transfers(direction: CYRINX_LINK_DIRECTION_OUTBOUND)
                    .contains(where: { $0.state == CYRINX_LINK_TRANSFER_RENDERING })
            {
                // `rendering` is committed when the engine plans the message, before its
                // announcement (one control frame) and its first bulk frame are played.
                let start = pair.position + (1 + fragment) * stride + offset
                pair.lostSpansFromA.append(start..<(start + length))
                placed = true
            }
            return !pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).isEmpty
                && !pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).isEmpty
        }
    }

    @Test("Best effort: a lost stretch inside the middle frame gives partial at the receiver, never received")
    func lostBlockGivesPartial() throws {
        let pair = try makeLinkPair(
            seed: 41, configureA: { $0.max_message_bytes = 40000 },
            configureB: {
                $0.max_message_bytes = 40000
                $0.reassembly_timeout_ticks = 20000
            })
        let payload = linkTestPayload(2 * linkFragmentCapacity(12) + 1, seed: 9)
        let frame = linkProfileSizes(12).frameSamples
        loseInsideFragment(
            pair, payload: payload, fragment: 1, offset: frame / 4, length: 72000, seconds: 200,
            flags: CYRINX_LINK_SEND_BEST_EFFORT)
        let out = try #require(pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).first)
        #expect(out.outcome == CYRINX_LINK_OUTCOME_BEST_EFFORT_COMPLETE, "\(describe(out))")
        let inbound = try #require(pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).first)
        #expect(inbound.outcome == CYRINX_LINK_OUTCOME_PARTIAL, "\(describe(inbound))")
        #expect(inbound.fragments_valid > 0 && inbound.fragments_valid < inbound.fragments_total)
        #expect(pair.b.claim(inbound.transfer) == nil, "partial bytes are never handed over as a message")
        #expect(!pair.b.events.contains { $0.outcome == CYRINX_LINK_OUTCOME_RECEIVED })
        let damage = pair.b.snapshot()
        #expect(
            damage.fragments_damaged + damage.frames_unparsed >= 1,
            "the lost frame was heard, as damaged or unreadable")
    }

    @Test("Reliable: a frame lost whole is sent again and the message is delivered once")
    func lostBlockInSingleFrameRetransmitted() throws {
        let pair = try makeLinkPair(seed: 43)
        let payload = linkTestPayload(600, seed: 3)
        let frame = linkProfileSizes(12).frameSamples
        // All of its data: the frame holds many copies of the message's three blocks, and any part of it may
        // be enough to read them.
        loseInsideFragment(
            pair, payload: payload, fragment: 0, offset: frame / 4, length: frame * 3 / 4, seconds: 300)
        let damage = pair.b.snapshot()
        #expect(
            damage.fragments_damaged + damage.frames_unparsed >= 1,
            "the lost frame was heard, as damaged or unreadable")
        try expectDelivered(payload, from: pair.a, to: pair.b)
        #expect(pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).count == 1)
    }

    @Test(
        "Cancelling during render ends it cancelled with the rendered range; the peer receives nothing"
    )
    func cancelDuringRender() throws {
        let pair = try makeLinkPair(
            seed: 51, configureA: { $0.max_message_bytes = 40000 },
            configureB: { $0.max_message_bytes = 40000 })
        let payload = linkTestPayload(2 * linkFragmentCapacity(12) + 1, seed: 5)
        pair.a.start()
        pair.b.start()
        var sent = false
        var cancelled = false
        var queuedBehind: UInt64 = 0
        pair.run(seconds: 150) {
            if !sent && pair.a.isConnected {
                pair.a.send(payload)
                queuedBehind = pair.a.send(Array("second".utf8))
                sent = true
            }
            if !cancelled,
                let rendering = pair.a.transfers(direction: CYRINX_LINK_DIRECTION_OUTBOUND)
                    .first(where: { $0.state == CYRINX_LINK_TRANSFER_RENDERING }),
                pair.position > Int(rendering.tick) * 48 + 400_000  // inside the first bulk frame
            {
                pair.a.cancel(rendering.transfer)
                if let second = pair.a.accepted(command: queuedBehind) { pair.a.cancel(second.transfer) }
                cancelled = true
            }
            return pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 2
                && (!pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).isEmpty
                    || pair.position > 40 * 48000)
        }
        let ends = pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND)
        try #require(ends.count == 2)
        let first = ends.first { $0.reason == CYRINX_LINK_REASON_CANCEL_DURING_RENDER }
        let during = try #require(first, "\(ends.map(describe))")
        #expect(during.outcome == CYRINX_LINK_OUTCOME_CANCELLED)
        #expect(during.sample_end > during.sample_first)
        // The second message may already be planned into the same turn: any cancel stage.
        #expect(ends.allSatisfy { $0.outcome == CYRINX_LINK_OUTCOME_CANCELLED }, "\(ends.map(describe))")
        #expect(!pair.b.events.contains { $0.outcome == CYRINX_LINK_OUTCOME_RECEIVED })
        #expect(pair.b.snapshot().mailbox_count == 0)
        // A repeated cancel of a finished transfer is refused, not a second outcome.
        let again = pair.a.cancel(during.transfer)
        pair.run(seconds: 0.1)
        #expect(
            pair.a.events.contains {
                $0.kind == CYRINX_LINK_EVENT_COMMAND_REJECTED && $0.command == again
                    && $0.reason == CYRINX_LINK_REASON_ALREADY_TERMINAL
            })
        #expect(pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 2)
    }

    @Test("Over the MFSK control bearer, discovery, connection and one message each way")
    func mfskBearer() throws {
        let mfsk: (inout cyrinx_link_config_t) -> Void = {
            $0.bearer = CYRINX_LINK_BEARER_MFSK
            $0.control_geometry = CYRINX_CONTROL_GEOMETRY_S120_K45
        }
        let pair = try makeLinkPair(seed: 61, configureA: mfsk, configureB: mfsk)
        let fromA = Array("over mfsk".utf8)
        let fromB = Array("and back".utf8)
        #expect(exchange(pair, fromA: fromA, fromB: fromB))
        try expectComplementaryRoles(pair)
        try expectDelivered(fromA, from: pair.a, to: pair.b)
        try expectDelivered(fromB, from: pair.b, to: pair.a)
        #expect(pair.a.snapshot().control_received > 0 && pair.b.snapshot().control_received > 0)
    }

    /// The longest control frame (9.2 s) needs a turn too long for the default silence limit, so
    /// the link shortens the turn instead of refusing its own defaults (#246).
    @Test("The longest MFSK control geometry works with the default timeouts")
    func mfskLongestGeometry() throws {
        let mfsk: (inout cyrinx_link_config_t) -> Void = {
            $0.bearer = CYRINX_LINK_BEARER_MFSK
            $0.control_geometry = CYRINX_CONTROL_GEOMETRY_S360_K285
        }
        let pair = try makeLinkPair(seed: 61, configureA: mfsk, configureB: mfsk)
        let fromA = Array("over the longest symbols".utf8)
        let fromB = Array("and back".utf8)
        #expect(exchange(pair, fromA: fromA, fromB: fromB))
        try expectDelivered(fromA, from: pair.a, to: pair.b)
        try expectDelivered(fromB, from: pair.b, to: pair.a)
    }

    @Test("Stopping mid-session closes the connection and reaches stopped")
    func stopClosesConnection() throws {
        let pair = try makeLinkPair(seed: 71)
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 120) { pair.a.isConnected && pair.b.isConnected })
        pair.a.send(Array("unfinished".utf8))
        pair.run(seconds: 0.5)
        pair.a.stop()
        let stopped = pair.run(seconds: 20) {
            pair.a.events.contains {
                $0.kind == CYRINX_LINK_EVENT_LIFECYCLE
                    && $0.state == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue
            }
        }
        #expect(stopped)
        #expect(pair.a.connection(CYRINX_LINK_CONNECTION_CLOSED) != nil)
        let out = try #require(pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).first)
        #expect(out.outcome == CYRINX_LINK_OUTCOME_CANCELLED)
        #expect(pair.a.snapshot().lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue)
    }
}

@Suite("Live link: turn-taking and recovery")
struct CyrinxLinkRecoveryTests {
    @Test("Sends queued at the same moment on a connection idle for 7 s both arrive")
    func simultaneousSendAfterIdle() throws {
        let pair = try makeLinkPair(seed: 11)
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 120) { pair.a.isConnected && pair.b.isConnected })
        pair.run(seconds: 7)
        let fromA = Array("after idle, from A".utf8)
        let fromB = Array("after idle, from B".utf8)
        pair.a.send(fromA)
        pair.b.send(fromB)
        let done = pair.run(seconds: 120) {
            pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 1
                && pair.b.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 1
                && !pair.a.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).isEmpty
                && !pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).isEmpty
        }
        #expect(done)
        try expectDelivered(fromA, from: pair.a, to: pair.b)
        try expectDelivered(fromB, from: pair.b, to: pair.a)
    }
}

extension cyrinx_link_config_t {
    static var defaults: cyrinx_link_config_t {
        var config = cyrinx_link_config_t()
        cyrinx_link_config_init(&config)
        return config
    }
}

extension CyrinxLinkExchangeTests {
    @Test("With the compact control frame, delivery both ways is much faster than on the frame bearer")
    func compactControlFrame() throws {
        let compact: (inout cyrinx_link_config_t) -> Void = {
            $0.bearer = CYRINX_LINK_BEARER_MFSK
            $0.control_geometry = CYRINX_CONTROL_GEOMETRY_COMPACT
        }
        let fromA = Array("over the compact frame".utf8)
        let fromB = Array("and back".utf8)
        let frame: (inout cyrinx_link_config_t) -> Void = { $0.bearer = CYRINX_LINK_BEARER_FRAME }
        var seconds: [Double] = []
        for configure in [compact, frame] {
            let pair = try makeLinkPair(seed: 62, configureA: configure, configureB: configure)
            #expect(exchange(pair, fromA: fromA, fromB: fromB))
            try expectComplementaryRoles(pair)
            try expectDelivered(fromA, from: pair.a, to: pair.b)
            try expectDelivered(fromB, from: pair.b, to: pair.a)
            seconds.append(Double(pair.position) / 48_000)
        }
        print("compact control: exchange took \(seconds[0]) s, \(seconds[1]) s on the frame bearer")
        #expect(seconds[0] < 0.4 * seconds[1])
    }

    @Test("The defaults are the compact control frame, and settle a text each way within seconds")
    func defaultSettings() throws {
        let defaults = cyrinx_link_config_t.defaults
        #expect(defaults.bearer == CYRINX_LINK_BEARER_MFSK)
        #expect(defaults.control_geometry == CYRINX_CONTROL_GEOMETRY_COMPACT)
        // Everything but the profiles and the seed as cyrinx_link_config_init leaves it.
        let asInitialized: (inout cyrinx_link_config_t) -> Void = { config in
            var fresh = cyrinx_link_config_t.defaults
            fresh.random_seed = config.random_seed
            fresh.tx_profile_id = config.tx_profile_id
            fresh.rx_profile_id = config.rx_profile_id
            config = fresh
        }
        let pair = try makeLinkPair(seed: 66, configureA: asInitialized, configureB: asInitialized)
        let (fromA, fromB) = (Array("hello".utf8), linkTestPayload(600, seed: 66))
        #expect(exchange(pair, fromA: fromA, fromB: fromB))
        try expectComplementaryRoles(pair)
        try expectDelivered(fromA, from: pair.a, to: pair.b)
        try expectDelivered(fromB, from: pair.b, to: pair.a)
        #expect(pair.position < 40 * 48_000)
    }

    @Test("A text of up to 238 bytes goes whole in one control frame, and reports where it was heard")
    func shortTexts() throws {
        let compact: (inout cyrinx_link_config_t) -> Void = {
            $0.bearer = CYRINX_LINK_BEARER_MFSK
            $0.control_geometry = CYRINX_CONTROL_GEOMETRY_COMPACT
        }
        let pair = try makeLinkPair(seed: 63, configureA: compact, configureB: compact)
        let fromA = (0..<238).map { UInt8($0) }
        let fromB = (0..<239).map { UInt8(255 - $0) }
        #expect(exchange(pair, fromA: fromA, fromB: fromB))
        try expectDelivered(fromA, from: pair.a, to: pair.b)
        try expectDelivered(fromB, from: pair.b, to: pair.a)
        let text = try #require(pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).first)
        let long = try #require(pair.b.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).first)
        // 1.15 s of sound against 4.2 s, each with the padding around it.
        #expect(text.sample_first > 0 && (55_296..<65_000).contains(text.sample_end - text.sample_first))
        #expect(long.sample_end - long.sample_first > 200_000)
    }

    @Test("A text cancelled before any of it has played reports no samples")
    func cancelBeforeRender() throws {
        let compact: (inout cyrinx_link_config_t) -> Void = {
            $0.bearer = CYRINX_LINK_BEARER_MFSK
            $0.control_geometry = CYRINX_CONTROL_GEOMETRY_COMPACT
        }
        let pair = try makeLinkPair(seed: 65, configureA: compact, configureB: compact)
        pair.a.start()
        pair.b.start()
        #expect(pair.run(seconds: 60) { pair.a.isConnected && pair.b.isConnected })
        pair.run(seconds: 6) { false }
        pair.a.speakerStalled = true
        pair.a.send([1, 2, 3])
        var asked = false
        pair.run(seconds: 30) {
            let text = pair.a.transfers(direction: CYRINX_LINK_DIRECTION_OUTBOUND).last
            if !asked, let text, text.state == CYRINX_LINK_TRANSFER_RENDERING {
                asked = true
                pair.a.cancel(text.transfer)
            }
            return !pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).isEmpty
        }
        let end = try #require(pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).first)
        #expect(end.outcome == CYRINX_LINK_OUTCOME_CANCELLED, "\(describe(end))")
        #expect(end.sample_first == 0 && end.sample_end == 0, "\(describe(end))")
    }

    @Test("Once quiet, either end's text or longer message goes out without waiting for a turn")
    func speaksUpOnceQuiet() throws {
        let compact: (inout cyrinx_link_config_t) -> Void = {
            $0.bearer = CYRINX_LINK_BEARER_MFSK
            $0.control_geometry = CYRINX_CONTROL_GEOMETRY_COMPACT
        }
        let pair = try makeLinkPair(seed: 64, configureA: compact, configureB: compact)
        pair.a.start()
        pair.b.start()
        #expect(pair.run(seconds: 60) { pair.a.isConnected && pair.b.isConnected })
        for (sender, receiver) in [(pair.a, pair.b), (pair.b, pair.a)] {
            for count in [40, 600] {
                pair.run(seconds: 6) { false }
                let payload = (0..<count).map { UInt8($0 & 0xFF) }
                let before = pair.position
                sender.send(payload)
                let finished = sender.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count + 1
                #expect(
                    pair.run(seconds: 30) {
                        sender.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == finished
                    })
                let seconds = Double(pair.position - before) / 48_000
                print("\(sender.name): \(count) bytes confirmed after \(seconds) s")
                #expect(seconds < (count == 40 ? 4 : 12))
                try expectDelivered(payload, from: sender, to: receiver)
            }
        }
    }
}
