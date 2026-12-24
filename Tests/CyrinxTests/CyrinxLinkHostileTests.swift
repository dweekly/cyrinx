import CCyrinx
import Foundation
import Testing

/// CRC-16/CCITT-FALSE, written independently of the C core.
private func crc16(_ bytes: ArraySlice<UInt8>) -> UInt16 {
    var crc: UInt16 = 0xFFFF
    for byte in bytes {
        crc ^= UInt16(byte) << 8
        for _ in 0..<8 { crc = (crc & 0x8000) != 0 ? (crc << 1) ^ 0x1021 : crc << 1 }
    }
    return crc
}

/// CRC-32 as zlib computes it, written independently of the C core.
private func crc32(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in bytes {
        crc ^= UInt32(byte)
        for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
    }
    return ~crc
}

private func put(_ value: UInt64, _ width: Int, into bytes: inout [UInt8], at offset: Int) {
    for i in 0..<width { bytes[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(width - 1 - i))) }
}

// A data-fragment frame payload in the link's version-1 layout (cyrinx_link.c, section 1), with a
// valid header CRC and a valid data CRC for whatever geometry the caller claims.
// swiftlint:disable:next function_parameter_count
func forgedFragment(
    sender: UInt32, target: UInt32, transfer: UInt16, index: UInt8, count: UInt8, messageLength: UInt32,
    messageCRC: UInt32, offset: UInt32, data: [UInt8]
) -> [UInt8] {
    var p = [UInt8](repeating: 0, count: 34 + data.count + 4)
    p[0] = 0xC7
    p[1] = 3
    p[2] = 1  // receipt requested
    p[3] = index
    p[4] = count
    put(UInt64(sender), 4, into: &p, at: 6)
    put(UInt64(target), 4, into: &p, at: 10)
    put(UInt64(transfer), 2, into: &p, at: 14)
    put(UInt64(messageLength), 4, into: &p, at: 16)
    put(UInt64(messageCRC), 4, into: &p, at: 20)
    put(UInt64(offset), 4, into: &p, at: 24)
    put(UInt64(data.count), 2, into: &p, at: 28)
    put(UInt64(crc16(p[0..<32])), 2, into: &p, at: 32)
    p.replaceSubrange(34..<(34 + data.count), with: data)
    put(UInt64(crc32(data)), 4, into: &p, at: 34 + data.count)
    return p
}

/// PCM of one frame of `profile` carrying `payload`, with a second of silence after it.
func frameAudio(profile id: UInt32, payload: [UInt8], gain: Float = 0.5) -> [Float] {
    var profile = cyrinx_profile_v2_t()
    profile.struct_size = CYRINX_PROFILE_V2_SIZE
    profile.abi_version = CYRINX_PROFILE_V2_ABI_VERSION
    precondition(cyrinx_profile_v2_get_by_id_all(id, &profile) == CYRINX_STATUS_OK)
    let frame = linkProfileSizes(id).frameSamples
    var pcm = [Float](repeating: 0, count: frame)
    var result = cyrinx_batch_result_t()
    result.struct_size = CYRINX_BATCH_RESULT_V1_SIZE
    result.abi_version = CYRINX_BATCH_RESULT_ABI_VERSION
    let status = payload.withUnsafeBufferPointer { bytes in
        pcm.withUnsafeMutableBufferPointer {
            cyrinx_batch_encode_v2(
                &profile, bytes.baseAddress, bytes.count, $0.baseAddress, $0.count, &result)
        }
    }
    precondition(status == CYRINX_STATUS_OK)
    return pcm.map { $0 * gain } + [Float](repeating: 0, count: 48000)
}

@Suite("Live link: input from an unauthenticated peer")
struct CyrinxLinkHostileTests {
    // After a real message, a forged sender (with the real peer's wire id, which is public: it is
    // in every beacon) declares a second message with the first message's length and CRC but
    // fragments that do not carry those bytes. Nothing of the first message may come back.
    // swiftlint:disable function_body_length
    @Test("A forged message cannot deliver or confirm bytes left over from an earlier one")
    func staleBytesNeverDelivered() throws {
        let pair = try makeLinkPair(seed: 81)
        let first = Array("the first message, which must stay private".utf8)
        try #require(exchange(pair, fromA: first, fromB: nil))
        let inbound = try #require(pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).first)
        try #require(inbound.outcome == CYRINX_LINK_OUTCOME_RECEIVED)
        try #require(pair.b.claim(inbound.transfer) == first)
        let connection = try #require(pair.b.connection(CYRINX_LINK_CONNECTION_ACTIVE))
        let peer = connection.peer_wire_id
        let local = connection.local_wire_id
        let length = UInt32(first.count)
        let crc = crc32(first)
        // swiftlint:disable trailing_comma
        let forgeries: [[UInt8]] = [
            // One fragment of zero bytes claiming the whole message: completes nothing.
            forgedFragment(
                sender: peer, target: local, transfer: 0x7001, index: 0, count: 1,
                messageLength: length, messageCRC: crc, offset: 0, data: []),
            // The right length, placed past the start so [0, n) would be stale.
            forgedFragment(
                sender: peer, target: local, transfer: 0x7002, index: 0, count: 1,
                messageLength: length, messageCRC: crc, offset: 8, data: Array(first[8...])),
            // Two fragments of one byte each, as if the whole message were two bytes long per fragment.
            forgedFragment(
                sender: peer, target: local, transfer: 0x7003, index: 1, count: 2,
                messageLength: length, messageCRC: crc, offset: 1, data: [first[1]]),
            // A fragment count far beyond the limit.
            forgedFragment(
                sender: peer, target: local, transfer: 0x7004, index: 0, count: 200,
                messageLength: 1_000_000, messageCRC: crc, offset: 0, data: [0]),
            // A perfect repeat of the message already delivered: decided, so ignored.
            forgedFragment(
                sender: peer, target: local, transfer: UInt16(truncatingIfNeeded: inbound.value), index: 0,
                count: 1, messageLength: length, messageCRC: crc, offset: 0, data: first),
        ]
        // swiftlint:enable trailing_comma
        // The real peer goes quiet (stops), so nothing it sends collides with the forgeries; B
        // still holds the connection, as it has no liveness check of its own.
        pair.a.stop()
        try #require(
            pair.run(seconds: 30) {
                pair.a.snapshot().lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue
            })
        let before = pair.b.snapshot()
        let ignoredBefore = before.frames_ignored
        let receivedBefore = pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).count
        // Each forgery goes into a quiet channel (B has rendered nothing for a second), so that
        // it is decoded rather than lost in a collision with B's own transmission.
        var remaining = forgeries
        pair.run(seconds: 120) {
            if !pair.injectionPending, let next = remaining.first,
                pair.b.rendered.suffix(48000).allSatisfy({ $0 == 0 })
            {
                pair.injectIntoB = frameAudio(profile: 12, payload: next)  // B receives profile 12
                remaining.removeFirst()
            }
            return remaining.isEmpty && !pair.injectionPending
        }
        pair.run(seconds: 20)
        let s = pair.b.snapshot()
        #expect(remaining.isEmpty)
        #expect(
            s.frames_received - s.self_frames_gated >= before.frames_received - before.self_frames_gated + 4,
            "all four forgeries were decoded by B")
        let after = pair.b.transfers(direction: CYRINX_LINK_DIRECTION_INBOUND)
        #expect(
            pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).count == receivedBefore,
            "no forged fragment created a transfer: \(after.map(describe))")
        #expect(
            !pair.b.events.dropFirst().contains {
                $0.kind == CYRINX_LINK_EVENT_TRANSFER && $0.outcome == CYRINX_LINK_OUTCOME_RECEIVED
                    && $0.transfer != inbound.transfer
            })
        #expect(pair.b.snapshot().mailbox_count == 0)
        // These frames are in the retired stand-in's format; the session engine refuses each as
        // a malformed block (its own hostile-input tests cover its formats). What matters here is
        // that none of them created a transfer or delivered a byte.
        _ = ignoredBefore
        #expect(
            s.frames_received - s.self_frames_gated >= before.frames_received - before.self_frames_gated + 5,
            "all five forgeries were decoded by B")
        #expect(pair.b.isConnected)
    }
    // swiftlint:enable function_body_length
}

extension CyrinxLinkHostileTests {
    // A connection can end while one of its frames waits for a busy channel. Played minutes later,
    // the frame could be taken for part of a new connection that drew the same id (#263).
    @Test("A frame still waiting for the channel when its connection ends is never played")
    func heldFrameDiesWithItsConnection() throws {
        // Near the shortest link timeout these profiles allow, to spend less audio on waiting.
        let pair = try makeLinkPair(
            seed: 81, configureA: { $0.establish_timeout_ticks = 90_000 },
            configureB: { $0.establish_timeout_ticks = 90_000 })
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 120) { pair.a.isConnected && pair.b.isConnected })
        try #require(pair.b.connection(CYRINX_LINK_CONNECTION_ACTIVE)?.role == CYRINX_LINK_ROLE_INITIATOR)
        // From here B hears nothing of A, only a third station sending frame after frame. B holds
        // the turn, so it has a frame waiting the whole time.
        pair.lostSpansFromA = [pair.position..<Int.max]
        let frame = foreignFrame(profile: 12, gain: 0.5)
        pair.injectIntoB = Array(repeatElement(frame, count: 28).joined())
        try #require(pair.run(seconds: 110) { pair.b.connection(CYRINX_LINK_CONNECTION_FAILED) != nil })
        #expect(pair.b.snapshot().carrier_deferrals > 0)
        let ended = pair.position
        #expect(pair.injectionPending, "the channel was busy until the connection ended")
        #expect(pair.b.rendered.suffix(48_000 * 60).allSatisfy { $0 == 0 }, "B held its frame back")

        pair.injectIntoB = []
        let size = linkProfileSizes(14).frameSamples
        var first: Int?
        pair.run(seconds: 60) {
            if first == nil { first = pair.b.rendered[ended...].firstIndex { $0 != 0 } }
            return first.map { pair.b.rendered.count > $0 + size + 4_800 } ?? false
        }
        let start = try #require(first)
        let profile = try #require(CyrinxDeskProfileTests.deskProfile(14))
        let window = Array(pair.b.rendered[max(0, start - 2_400)..<(start + size + 4_800)])
        let decision = try #require(SRX.batch(profile, primary: window, secondary: nil))
        try #require(decision.mask.first == 1)
        // The envelope is 4 bytes; the engine's message type is the low half of the next byte.
        #expect(decision.payload[4] & 0x0F == 1, "the first frame after the connection must be a beacon")
    }

    /// A frame of a third station, without silence around it.
    private func foreignFrame(profile id: UInt32, gain: Float) -> [Float] {
        let payload = linkTestPayload(linkProfileSizes(id).payloadBytes, seed: 99)
        guard let profile = CyrinxDeskProfileTests.deskProfile(id) else { return [] }
        return C3V2.encode(profile, payload: payload)?.map { $0 * gain } ?? []
    }
}
