import CCyrinx
import Foundation
import Testing

/// Hand-built announcements and blocks, and direct injection, for hostile-
/// peer and command tests of session messages (C3-19).
extension MessageLink {
    /// After endpoint 0 restarted: start it again and connect to endpoint 1
    /// once endpoint 1's old connection has ended and it beacons again.
    @discardableResult
    func reconnect(limit: UInt64) -> Bool {
        air.start(0, at: air.now)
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
            if asked && views.allSatisfy({ $0.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue }) {
                connection = views.map(\.id)
                return true
            }
        }
        return false
    }

    /// Hand endpoint `node` one control message, as its bearer would.
    @discardableResult
    func inject(_ node: Int, control bytes: [UInt8]) -> SessionStep {
        let epoch = nodes[node].snapshot().epoch
        return bytes.withUnsafeBytes { raw in
            air.command(node, CYRINX_SESSION_INPUT_CONTROL_RECEIVED) {
                $0.epoch = epoch
                $0.data = raw.baseAddress
                $0.data_len = UInt64(raw.count)
            }
        }
    }

    /// Hand endpoint `node` one bulk frame of `blocks` (each block_bytes
    /// long), all CRC-valid unless `valid` says otherwise.
    @discardableResult
    func inject(_ node: Int, blocks: [[UInt8]], valid: [UInt8]? = nil, profile: UInt32 = 14) -> SessionStep {
        let delivery = VirtualAir.BulkDelivery(
            bytes: blocks.flatMap { $0 }, valid: valid ?? blocks.map { _ in 1 },
            blockBytes: UInt32(blocks.first?.count ?? 0), profile: profile,
            epoch: nodes[node].snapshot().epoch, airtime: 0)
        return delivery.bytes.withUnsafeBytes { data in
            delivery.valid.withUnsafeBytes { flags in
                air.command(node, CYRINX_SESSION_INPUT_BULK_RECEIVED) {
                    $0.epoch = delivery.epoch
                    $0.data = data.baseAddress
                    $0.data_len = UInt64(data.count)
                    $0.aux = flags.baseAddress
                    $0.aux_len = UInt64(flags.count)
                    $0.arg1 = delivery.blockBytes
                    $0.value = UInt64(profile)
                }
            }
        }
    }

    /// The association id and the message-id direction bit of messages that
    /// endpoint `node` would accept from its peer.
    func peerAddress(of node: Int) -> (tag: UInt32, direction: UInt16) {
        let view = nodes[node].snapshot().connection
        return (view.tag, view.role == CYRINX_SESSION_ROLE_RESPONDER ? 0x8000 : 0)
    }
}

private func bigEndianBytes(_ value: UInt64, _ count: Int) -> [UInt8] {
    (0..<count).reversed().map { UInt8((value >> (8 * UInt64($0))) & 0xFF) }
}

/// A message announcement built independently of the engine's encoder:
/// type 7, association u24, message id u16, reliable bit | length u23,
/// segment bytes, four digest bytes, CRC over the service id (0) and the rest.
func makeAnnounce(
    tag: UInt32, id: UInt16, length: Int, segment: UInt8 = 248, digest: [UInt8], reliable: Bool = false
) -> [UInt8] {
    var bytes: [UInt8] = [0x17] + bigEndianBytes(UInt64(tag), 3) + bigEndianBytes(UInt64(id), 2)
    bytes +=
        bigEndianBytes(UInt64(length) | (reliable ? 0x80_0000 : 0), 3) + [segment] + Array(digest.prefix(4))
    let crc = sessionCRC16([0, 0] + bytes)
    return bytes + [UInt8(crc >> 8), UInt8(crc & 0xFF)]
}

/// An acknowledgement fragment built independently of the engine's encoder:
/// type 8, association u24, message id u16, two digest bytes, flags
/// (1 complete, 2 refused, 4 cumulative), start u16, bitmap, CRC.
func makeAck(
    tag: UInt32, id: UInt16, digest: [UInt8], flags: UInt8, start: UInt16 = 0, bitmap: [UInt8] = []
) -> [UInt8] {
    var bytes: [UInt8] = [0x18] + bigEndianBytes(UInt64(tag), 3) + bigEndianBytes(UInt64(id), 2)
    bytes += Array(digest.prefix(2)) + [flags] + bigEndianBytes(UInt64(start), 2) + bitmap
    let crc = sessionCRC16([0, 0] + bytes)
    return bytes + [UInt8(crc >> 8), UInt8(crc & 0xFF)]
}

/// The first four bytes of a message's SHA-256, as the announcement carries.
func digestPrefix(_ bytes: [UInt8]) -> [UInt8] {
    var digest = [UInt8](repeating: 0, count: 32)
    bytes.withUnsafeBufferPointer { cyrinx_sha256($0.baseAddress, $0.count, &digest) }
    return Array(digest.prefix(4))
}

/// One data block: type 9, association u24, message id u16, index u16, then
/// the segment, padded to `blockBytes` with 0x5A.
func makeBlock(tag: UInt32, id: UInt16, index: UInt16, segment: [UInt8], blockBytes: Int = 256) -> [UInt8] {
    var bytes: [UInt8] = [0x19] + bigEndianBytes(UInt64(tag), 3) + bigEndianBytes(UInt64(id), 2)
    bytes += bigEndianBytes(UInt64(index), 2) + segment
    return bytes + [UInt8](repeating: 0x5A, count: max(0, blockBytes - bytes.count))
}

/// The blocks of a whole message, segment by segment.
func makeBlocks(tag: UInt32, id: UInt16, message: [UInt8], blockBytes: Int = 256) -> [[UInt8]] {
    let segment = blockBytes - 8
    return stride(from: 0, to: message.count, by: segment).map { start in
        makeBlock(
            tag: tag, id: id, index: UInt16(start / segment),
            segment: Array(message[start..<min(message.count, start + segment)]), blockBytes: blockBytes)
    }
}
