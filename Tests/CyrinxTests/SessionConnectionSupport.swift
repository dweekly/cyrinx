import CCyrinx
import Foundation
import Testing

private func bigEndian(_ value: UInt32, bytes count: Int) -> [UInt8] {
    (0..<count).reversed().map { UInt8((value >> (8 * UInt32($0))) & 0xFF) }
}

/// Connection messages: the CRC covers the 16-bit service id (not sent) first.
private func withCRC(_ bytes: [UInt8], service: UInt16 = 0) -> [UInt8] {
    let crc = sessionCRC16([UInt8(service >> 8), UInt8(service & 0xFF)] + bytes)
    return bytes + [UInt8(crc >> 8), UInt8(crc & 0xFF)]
}

/// A hand-built version-2 association message (independent of the engine's
/// encoder): type, whether security is required and the request's number, sender, target, 24-bit id, then the timing in
/// 256-tick units (default: a request's lease and an acceptance's return time
/// under the default configuration, 96 and 13).
func makeAssociation(
    request: Bool, sender: UInt32, target: UInt32, tag: UInt32, security: UInt8 = 0, service: UInt16 = 0,
    timing: UInt8? = nil, number: UInt8 = 1
) -> [UInt8] {
    var bytes: [UInt8] = [request ? 0x22 : 0x23, (security != 0 ? 0x80 : 0) | number]
    bytes += bigEndian(sender, bytes: 4) + bigEndian(target, bytes: 4) + bigEndian(tag, bytes: 3)
    bytes.append(timing ?? (request ? 96 : 13))
    return withCRC(bytes, service: service)
}

/// A hand-built turn grant (lease > 0; `.returned()` makes it a return) or
/// close, addressed from `from` to `to`.
func makeTurn(
    tag: UInt32, sequence: UInt8, lease: UInt8, close: Bool = false, from: UInt32, to: UInt32
) -> [UInt8] {
    var bytes: [UInt8] = [close ? 0x25 : 0x24, lease]
    bytes += bigEndian(from, bytes: 4) + bigEndian(to, bytes: 4) + bigEndian(tag, bytes: 3) + [sequence]
    return withCRC(bytes)
}

extension Array where Element == UInt8 {
    /// A hand-built grant turned into the return of the same grant (type 6, flags 0).
    func returned() -> [UInt8] {
        var bytes = Array(prefix(14))
        bytes[0] = 0x26
        bytes[1] = 0
        return withCRC(bytes)
    }

    /// The same message with its CRC recomputed after an edit.
    func recrc() -> [UInt8] { withCRC(Array(prefix(count - 2))) }
}
