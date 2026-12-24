import CCyrinx
import Foundation
import Testing

/// A bulk profile as the host names it to the engine (C3-19): the engine
/// does no DSP and only needs the block size and the blocks per frame.
struct BulkGeometry {
    var profile: UInt32
    var blockBytes: UInt32
    var blocks: UInt32
    /// Message bytes one block carries after the 8-byte block header.
    var segmentBytes: Int { Int(blockBytes) - 8 }

    /// Desk profile 12: 42 blocks of 256 bytes (10,752 payload bytes) per frame.
    static let desk12 = BulkGeometry(profile: 12, blockBytes: 256, blocks: 42)
    /// Desk profile 14: 11 blocks of 256 bytes (2,816 payload bytes) per frame.
    static let desk14 = BulkGeometry(profile: 14, blockBytes: 256, blocks: 11)
}

/// Seeded block-loss classes for `VirtualAir.blockFaults`.
enum BlockLoss {
    /// Exactly one block of every frame fails its CRC, as measured at 63 cm
    /// on 2026-11-30 (41 of 42, 10 of 11).
    static func onePerFrame() -> (inout TestRandom, Int) -> [Bool] {
        { random, count in
            var valid = Array(repeating: true, count: count)
            valid[Int(random.below(UInt64(count)))] = false
            return valid
        }
    }

    /// A run of `length` consecutive blocks fails in every frame.
    static func burst(_ length: Int) -> (inout TestRandom, Int) -> [Bool] {
        { random, count in
            var valid = Array(repeating: true, count: count)
            let start = Int(random.below(UInt64(count)))
            for index in start..<min(count, start + length) { valid[index] = false }
            return valid
        }
    }

    /// Each block fails independently with probability perMille / 1000.
    static func independent(_ perMille: UInt64) -> (inout TestRandom, Int) -> [Bool] {
        { random, count in (0..<count).map { _ in random.below(1000) >= perMille } }
    }

    /// The first block of every frame fails its CRC, and so does each copy of it: a frame with room to
    /// spare repeats its blocks, and then one lost copy loses nothing. For `VirtualAir.tamper`.
    static func firstAndItsCopies(_: inout TestRandom, _ delivery: inout VirtualAir.BulkDelivery) {
        let size = Int(delivery.blockBytes)
        let first = delivery.bytes.prefix(size)
        for index in delivery.valid.indices
        where delivery.bytes[(index * size)...].prefix(size).elementsEqual(first) {
            delivery.valid[index] = 0
        }
    }
}

/// The wire type of a session control message (low nibble of byte 0).
func wireType(_ bytes: [UInt8]) -> UInt8 { bytes.isEmpty ? 0 : bytes[0] & 0x0F }

/// Two engines on one virtual air, connected (endpoint 0 the initiator,
/// endpoint 1 the responder), exchanging messages.
final class MessageLink {
    let air: VirtualAir
    var connection: [UInt64] = [0, 0]
    /// The tick both connections were first seen active.
    private(set) var establishedAt: UInt64 = 0
    /// Messages each endpoint asked to send, in order, with their transfer ids.
    private(set) var sent: [[(id: UInt64, bytes: [UInt8])]] = [[], []]
    /// Messages each endpoint claimed from its mailbox, in order.
    private(set) var claimed: [[[UInt8]]] = [[], []]

    init(
        seed: UInt64, faults: AirFaults = AirFaults(),
        configure: @escaping (Int, inout cyrinx_session_config_t) -> Void = { _, _ in }
    ) throws {
        var speaking = false
        air = try VirtualAir(count: 2, seed: seed, faults: faults) { index, config in
            config.max_message_bytes = CYRINX_SESSION_MAX_MESSAGE
            configure(index, &config)
            speaking = speaking || config.association_flags & CYRINX_SESSION_SPEAK_UP != 0
        }
        if speaking { air.soundSensedAfter = 200 }  // which the flag asks of a host
    }

    var nodes: [SessionEngine] { air.nodes }

    /// Start both, let endpoint 0 connect to endpoint 1 once it hears it, and
    /// run until both connections are active. False if they never were.
    @discardableResult
    func establish(limit: UInt64 = 400_000) -> Bool {
        air.start(0, at: air.now)
        air.start(1, at: air.now + 100)
        var asked = false
        var tick = air.now
        while tick < limit {
            tick += 250
            air.run(until: tick)
            if !asked, let peer = nodes[0].peers().first {
                asked = true
                air.command(0, CYRINX_SESSION_INPUT_CONNECT) { $0.handle = peer.handle }
            }
            let views = nodes.map { $0.snapshot().connection }
            if views.allSatisfy({ $0.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue }) {
                connection = views.map(\.id)
                establishedAt = tick
                return true
            }
        }
        return false
    }

    /// SEND on endpoint `node`'s connection.
    @discardableResult
    func send(_ node: Int, _ bytes: [UInt8], geometry: BulkGeometry = .desk14, reliable: Bool = false)
        -> SessionStep
    {
        let outcome = bytes.withUnsafeBytes { raw in
            air.command(node, CYRINX_SESSION_INPUT_SEND) {
                $0.handle = connection[node]
                $0.data = raw.baseAddress
                $0.data_len = UInt64(raw.count)
                $0.arg0 = geometry.profile
                $0.arg1 = reliable ? CYRINX_SESSION_SEND_RELIABLE : 0
                $0.value = UInt64(geometry.blockBytes) << 32 | UInt64(geometry.blocks)
            }
        }
        if outcome.status == CYRINX_STATUS_OK { sent[node].append((outcome.handle, bytes)) }
        return outcome
    }

    /// CLAIM one mailbox entry into a buffer of `capacity` bytes.
    func claim(_ node: Int, _ id: UInt64, capacity: Int = Int(CYRINX_SESSION_MAX_MESSAGE)) -> (
        SessionStep, [UInt8]
    ) {
        var buffer = [UInt8](repeating: 0xEE, count: capacity)
        let outcome = buffer.withUnsafeMutableBytes { raw in
            air.command(node, CYRINX_SESSION_INPUT_CLAIM) {
                $0.handle = id
                $0.output = raw.baseAddress
                $0.value = UInt64(raw.count)
            }
        }
        guard outcome.status == CYRINX_STATUS_OK else { return (outcome, []) }
        return (outcome, Array(buffer.prefix(Int(outcome.value))))
    }

    /// Claim every message waiting in each endpoint's mailbox, oldest first.
    func drainMailboxes() {
        for node in 0..<2 {
            let waiting = nodes[node].transfers()
                .filter { $0.flags & CYRINX_SESSION_TRANSFER_IN_MAILBOX != 0 }
                .sorted { $0.id < $1.id }
            for view in waiting {
                let (outcome, bytes) = claim(node, view.id)
                if outcome.status == CYRINX_STATUS_OK { claimed[node].append(bytes) }
            }
        }
    }

    func transfer(_ node: Int, _ id: UInt64) -> cyrinx_session_transfer_view_t? {
        nodes[node].transfers().first { $0.id == id }
    }

    /// Every outbound message of both endpoints is terminal, and no inbound
    /// one is still being reassembled.
    var settled: Bool {
        nodes.allSatisfy { engine in
            engine.transfers().allSatisfy { $0.state == CYRINX_SESSION_TRANSFER_TERMINAL.rawValue }
        }
    }

    /// Run in steps of 250 ticks, draining mailboxes (unless `drain` is
    /// false), until `done` or `limit`.
    @discardableResult
    func run(until limit: UInt64, drain: Bool = true, _ done: () -> Bool = { false }) -> UInt64 {
        var tick = air.now
        while tick < limit {
            tick += 250
            air.run(until: tick)
            if drain { drainMailboxes() }
            if done() { break }
        }
        return tick
    }

    /// The no-false-delivery invariant for one direction: what `receiver`
    /// claimed is, byte for byte, an in-order subsequence of what the other
    /// endpoint sent. Returns the violations (empty when it holds).
    func falseDeliveries(to receiver: Int) -> [String] {
        Self.falseDeliveries(claimed: claimed[receiver], sent: sent[1 - receiver].map(\.bytes))
    }

    /// The receipt invariant for one sender: every message it reports
    /// receiptConfirmed was claimed, byte for byte, by the other endpoint.
    /// Each confirmation consumes a distinct claim: two confirmed sends of
    /// the same bytes need two deliveries.
    func falseReceipts(from sender: Int) -> [String] {
        var unmatched = claimed[1 - sender]
        return sent[sender].compactMap { message in
            guard transfer(sender, message.id)?.outcome == CYRINX_SESSION_OUTCOME_RECEIPT_CONFIRMED else {
                return nil
            }
            if let index = unmatched.firstIndex(of: message.bytes) {
                unmatched.remove(at: index)
                return nil
            }
            return "transfer \(message.id) confirmed but never delivered"
        }
    }

    static func falseDeliveries(claimed: [[UInt8]], sent: [[UInt8]]) -> [String] {
        var violations: [String] = []
        var next = 0
        for (index, message) in claimed.enumerated() {
            guard let found = sent[next...].firstIndex(of: message) else {
                violations.append(
                    "claimed message \(index) (\(message.count) bytes) was never sent in this order")
                continue
            }
            next = found + 1
        }
        return violations
    }
}

/// Deterministic message bytes for a seed.
func messageBytes(_ count: Int, seed: UInt64) -> [UInt8] {
    var random = TestRandom(state: seed &* 0x2545_F491_4F6C_DD1D)
    return (0..<count).map { _ in UInt8(truncatingIfNeeded: random.next()) }
}
