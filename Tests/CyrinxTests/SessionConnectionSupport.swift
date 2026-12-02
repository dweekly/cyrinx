import CCyrinx
import Foundation
import Testing

/// How one election run ended.
struct ElectionOutcome {
    /// Ticks from both endpoints having asked to connect (or the one asking)
    /// until both connections were active, or nil if they never were.
    var convergedAfter: UInt64?
    /// The tick the initiator's connection became active.
    var electedAt: UInt64?
    var roles: [UInt32] = []
    var states: [UInt32] = []
    var reasons: [UInt32] = []
    /// Frames from the two that overlapped after the election.
    var overlaps = 0
    var reclaimed: UInt64 = 0
    var air: VirtualAir?
}

enum Election {
    static let lossy = AirFaults(lossPerMille: 100, duplicatePerMille: 50, corruptPerMille: 50, maxDelay: 50)

    /// Two endpoints start `offset` ticks apart, discover each other and ask
    /// to connect (both, or only endpoint 0 with endpoint 1 accepting). The
    /// run continues `settle` ticks after both are active so the turn rule is
    /// exercised; every frame after the election is checked for overlap.
    static func run(
        seed: UInt64, faults: AirFaults = lossy, symmetric: Bool = true, offset: UInt64? = nil,
        limit: UInt64 = 400_000, settle: UInt64 = 120_000,
        configure: @escaping (Int, inout cyrinx_session_config_t) -> Void = { _, _ in }
    ) throws -> ElectionOutcome {
        let air = try VirtualAir(count: 2, seed: seed, faults: faults, configure: configure)
        air.start(0, at: 0)
        air.start(1, at: offset ?? (seed % 4 == 0 ? 0 : (seed &* 2_654_435_761) % 5000))
        var asked: [UInt64?] = [nil, nil]
        var outcome = ElectionOutcome()
        var tick: UInt64 = 0
        var settleUntil: UInt64?
        while tick < (settleUntil ?? limit) {
            tick += 250
            air.run(until: tick)
            // Symmetric: both ask in the same tick, once each has heard the
            // other. One-sided: endpoint 0 asks once it has heard endpoint 1.
            let heard = air.nodes.map { !$0.peers().isEmpty }
            if asked[0] == nil && (symmetric ? heard[0] && heard[1] : heard[0]) {
                for node in (symmetric ? [0, 1] : [0]) {
                    let peer = air.nodes[node].peers()[0]
                    asked[node] = tick
                    air.command(node, CYRINX_SESSION_INPUT_CONNECT) { $0.handle = peer.handle }
                }
            }
            let connections = air.nodes.map { $0.snapshot().connection }
            let active = connections.allSatisfy { $0.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue }
            if active && settleUntil == nil, let first = asked.compactMap({ $0 }).max() {
                outcome.convergedAfter = tick - min(first, tick)
                settleUntil = tick + settle
            }
            let terminal = connections.allSatisfy { $0.id != 0 && $0.state >= 6 }
            if terminal && settleUntil == nil && asked.allSatisfy({ $0 != nil || !symmetric }) { break }
        }
        let connections = air.nodes.map { $0.snapshot().connection }
        outcome.roles = connections.map(\.role)
        outcome.states = connections.map(\.state)
        outcome.reasons = connections.map(\.reason)
        outcome.reclaimed = air.nodes.map { $0.snapshot().turns_reclaimed }.reduce(0, +)
        outcome.electedAt =
            air.connectionLog.first {
                $0.state == CYRINX_SESSION_CONNECTION_ACTIVE.rawValue
                    && $0.role == CYRINX_SESSION_ROLE_INITIATOR
            }?.tick
        if let elected = outcome.electedAt {
            // The rule holds while the connection lasts: up to the first tick
            // at which either side's connection ended.
            let ended = air.connectionLog.first { $0.tick >= elected && $0.state >= 6 }?.tick ?? .max
            outcome.overlaps = air.overlappingFrames(from: elected, until: ended).count
        }
        outcome.air = air
        return outcome
    }
}

private func bigEndian(_ value: UInt32, bytes count: Int) -> [UInt8] {
    (0..<count).reversed().map { UInt8((value >> (8 * UInt32($0))) & 0xFF) }
}

/// Connection messages: the CRC covers the 16-bit service id (not sent) first.
private func withCRC(_ bytes: [UInt8], service: UInt16 = 0) -> [UInt8] {
    let crc = sessionCRC16([UInt8(service >> 8), UInt8(service & 0xFF)] + bytes)
    return bytes + [UInt8(crc >> 8), UInt8(crc & 0xFF)]
}

/// A hand-built version-1 association message (independent of the engine's
/// encoder): type, security, sender, target, 24-bit id, then the timing in
/// 256-tick units (default: a request's lease and an acceptance's return time
/// under the default configuration, 96 and 13).
func makeAssociation(
    request: Bool, sender: UInt32, target: UInt32, tag: UInt32, security: UInt8 = 0, service: UInt16 = 0,
    timing: UInt8? = nil
) -> [UInt8] {
    var bytes: [UInt8] = [request ? 0x12 : 0x13, security]
    bytes += bigEndian(sender, bytes: 4) + bigEndian(target, bytes: 4) + bigEndian(tag, bytes: 3)
    bytes.append(timing ?? (request ? 96 : 13))
    return withCRC(bytes, service: service)
}

/// A hand-built turn grant (lease > 0; `.returned()` makes it a return) or
/// close, addressed from `from` to `to`.
func makeTurn(
    tag: UInt32, sequence: UInt8, lease: UInt8, close: Bool = false, from: UInt32, to: UInt32
) -> [UInt8] {
    var bytes: [UInt8] = [close ? 0x15 : 0x14, lease]
    bytes += bigEndian(from, bytes: 4) + bigEndian(to, bytes: 4) + bigEndian(tag, bytes: 3) + [sequence]
    return withCRC(bytes)
}

extension Array where Element == UInt8 {
    /// A hand-built grant turned into the return of the same grant (type 6, flags 0).
    func returned() -> [UInt8] {
        var bytes = Array(prefix(14))
        bytes[0] = 0x16
        bytes[1] = 0
        return withCRC(bytes)
    }

    /// The same message with its CRC recomputed after an edit.
    func recrc() -> [UInt8] { withCRC(Array(prefix(count - 2))) }
}
