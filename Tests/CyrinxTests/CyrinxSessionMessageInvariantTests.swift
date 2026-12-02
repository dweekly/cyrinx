import CCyrinx
import Foundation
import Testing

private let terminal = CYRINX_SESSION_TRANSFER_TERMINAL.rawValue

/// Seeded runs with every fault at once: lost, duplicated, delayed and
/// corrupted control frames, independent block loss, and a bearer that
/// sometimes hands over a block whose bytes were changed but whose CRC
/// passed (an undetected corruption, or a forgery).
enum MessageChaos {
    struct Run {
        var link: MessageLink
        var outcomes: [UInt32: Int] = [:]
        var integrityFailures = 0
        var violations: [String] = []
    }

    /// Change one byte of one block's segment, leaving it marked valid.
    static func tamper(_ perMille: UInt64) -> (inout TestRandom, inout VirtualAir.BulkDelivery) -> Void {
        { random, delivery in
            guard random.below(1000) < perMille else { return }
            let block = Int(random.below(UInt64(delivery.valid.count)))
            let segment = Int(random.below(UInt64(delivery.blockBytes) - 8))
            delivery.bytes[block * Int(delivery.blockBytes) + 8 + segment] ^= 0x01
        }
    }

    static func run(
        seed: UInt64, messages: Int = 3, tamperPerMille: UInt64 = 20, reliable: Bool = false,
        setUp: (MessageLink) -> Void = { _ in }
    ) throws -> Run {
        var random = TestRandom(state: seed ^ 0xC4A0_5000)
        let faults = AirFaults(
            lossPerMille: random.below(100), duplicatePerMille: random.below(50),
            corruptPerMille: random.below(50), maxDelay: random.below(60))
        let link = try MessageLink(seed: seed, faults: faults)
        guard link.establish() else { return Run(link: link, violations: ["never connected"]) }
        link.air.blockFaults = BlockLoss.independent(random.below(60))
        link.air.tamper = tamper(tamperPerMille)
        setUp(link)
        for index in 0..<messages {
            for node in 0..<2 {
                let size = 1 + Int(random.below(12_000))
                let geometry: BulkGeometry = random.below(2) == 0 ? .desk12 : .desk14
                let admitted = link.send(
                    node, messageBytes(size, seed: seed &* 31 &+ UInt64(index * 2 + node)),
                    geometry: geometry,
                    reliable: reliable
                )
                if admitted.status != CYRINX_STATUS_OK {
                    return Run(link: link, violations: ["send refused: \(admitted.reason)"])
                }
            }
        }
        link.run(until: link.air.now + 900_000) { link.settled }
        link.run(until: link.air.now + 70_000)
        var result = Run(link: link)
        for node in 0..<2 { audit(link, node, &result) }
        return result
    }

    /// Outcomes that need no reason: received, receipt confirmed, best-effort complete.
    static let positive: Set<UInt32> = [3, 2, 1]

    /// Every claim matches a send, every confirmation a delivery, and every
    /// transfer ended with an outcome and, unless positive, a reason.
    static func audit(_ link: MessageLink, _ node: Int, _ result: inout Run) {
        result.violations += link.falseDeliveries(to: node) + link.falseReceipts(from: node)
        for view in link.nodes[node].transfers() {
            if view.state != terminal {
                result.violations.append("node \(node) transfer \(view.id) never ended")
            }
            if !positive.contains(view.outcome) && view.reason == 0 {
                result.violations.append("node \(node) transfer \(view.id) ended without a reason")
            }
            result.outcomes[view.outcome, default: 0] += 1
            let integrity = view.reason == CYRINX_SESSION_REASON_INTEGRITY.rawValue
            let conflict = view.reason == CYRINX_SESSION_REASON_BLOCK_CONFLICT.rawValue
            result.integrityFailures += integrity || conflict ? 1 : 0
        }
        let received = link.nodes[node].transfers().filter { $0.outcome == CYRINX_SESSION_OUTCOME_RECEIVED }
        if received.count != link.claimed[node].count {
            result.violations.append(
                "node \(node): \(received.count) received, \(link.claimed[node].count) claimed")
        }
    }

    /// The negative control: a reassembler with the engine's digest and
    /// conflict checks removed (first copy of each segment wins, no digest),
    /// fed the same frames endpoint `node` heard. Returns what it would
    /// have delivered.
    static func uncheckedDeliveries(_ link: MessageLink, to node: Int) -> [[UInt8]] {
        var geometry: [UInt16: (length: Int, segment: Int)] = [:]
        for view in link.nodes[1 - node].transfers() where view.direction == CYRINX_SESSION_DIRECTION_OUTBOUND
        {
            geometry[UInt16(view.message_id)] = (Int(view.bytes), 248)
        }
        var held: [UInt16: [Int: [UInt8]]] = [:]
        var delivered: [[UInt8]] = []
        var done: Set<UInt16> = []
        for (receiver, delivery) in link.air.bulkLog where receiver == node {
            let size = Int(delivery.blockBytes)
            for block in 0..<delivery.valid.count where delivery.valid[block] != 0 {
                let bytes = Array(delivery.bytes[block * size..<(block + 1) * size])
                guard bytes[0] == 0x19 else { continue }
                let id = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
                let index = Int(UInt16(bytes[6]) << 8 | UInt16(bytes[7]))
                guard let shape = geometry[id], !done.contains(id) else { continue }
                let start = index * shape.segment
                guard start < shape.length else { continue }
                let length = min(shape.segment, shape.length - start)
                if held[id, default: [:]][index] == nil {
                    held[id, default: [:]][index] = Array(bytes[8..<8 + length])
                }
                let segments = (shape.length + shape.segment - 1) / shape.segment
                if held[id]!.count == segments {
                    done.insert(id)
                    delivered.append((0..<segments).flatMap { held[id]![$0]! })
                }
            }
        }
        return delivered
    }
}

@Suite struct CyrinxSessionMessageInvariantTests {
    @Test(.tags(.manySeeds)) func everySeedEndsInExactDeliveryOrAStatedOutcome() throws {
        var outcomes: [UInt32: Int] = [:]
        var delivered = 0
        var checksFired = 0
        for seed in testSeeds(200) {
            let run = try MessageChaos.run(seed: seed)
            #expect(run.violations.isEmpty, "seed \(seed): \(run.violations)")
            run.outcomes.forEach { outcomes[$0.key, default: 0] += $0.value }
            delivered += run.link.claimed.map(\.count).reduce(0, +)
            checksFired += run.integrityFailures
        }
        // Not vacuous: messages were delivered, and some were stopped by the
        // digest or conflict check (the 2% of frames with a changed block).
        #expect(delivered > 0)
        #expect(testSeeds(200).count < 50 || checksFired > 0)
        print(
            "message chaos: outcomes \(outcomes.sorted { $0.key < $1.key }), delivered \(delivered), "
                + "checks fired \(checksFired)"
        )
    }

    @Test func removingTheDigestAndConflictChecksProducesFalseDeliveries() throws {
        var engineViolations = 0
        var uncheckedViolations = 0
        // Forty seeds: a tampered block reaches a complete message in roughly
        // one seed-endpoint in three, so a handful of seeds can miss it.
        for seed in UInt64(1)...40 {
            let run = try MessageChaos.run(seed: seed, messages: 2, tamperPerMille: 300)
            engineViolations += run.violations.count
            for node in 0..<2 {
                let unchecked = MessageChaos.uncheckedDeliveries(run.link, to: node)
                uncheckedViolations +=
                    MessageLink.falseDeliveries(
                        claimed: unchecked, sent: run.link.sent[1 - node].map(\.bytes)
                    ).count
            }
        }
        #expect(engineViolations == 0)
        #expect(uncheckedViolations > 0)  // the same frames fool a receiver without the checks
    }

    @Test func aGivenSeedGivesByteIdenticalTraces() throws {
        func traces(_ seed: UInt64) throws -> [[UInt8]] {
            try MessageChaos.run(seed: seed, messages: 2).link.nodes.map(\.trace)
        }
        #expect(try traces(9) == traces(9))
        #expect(try traces(9) != traces(10))
    }

    /// A transfer record rebuilt from its last state change and description.
    private func matches(
        _ view: cyrinx_session_transfer_view_t, _ change: cyrinx_session_change_t,
        _ info: cyrinx_session_change_t
    ) {
        #expect(info.state == view.direction && info.detail & 0xFFFF == view.message_id)
        #expect(info.detail >> 16 == view.flags & 0xFFFF)
        #expect(info.value == view.bytes | UInt64(view.profile_id) << 32)
        #expect(change.state == view.state && change.reason == view.reason)
        #expect(change.detail & 0xFF == view.direction && (change.detail >> 8) & 0xFF == view.outcome)
        #expect((change.detail >> 16) & 1 == (view.flags & CYRINX_SESSION_TRANSFER_IN_MAILBOX != 0 ? 1 : 0))
        #expect(change.value == UInt64(view.segments_done) | UInt64(view.segments_total) << 32)
    }

    @Test func aFacadeRebuiltFromCommitsMatchesTheTransferSnapshot() throws {
        let link = try MessageLink(seed: 41, faults: AirFaults(lossPerMille: 30))
        #expect(link.establish())
        link.air.blockFaults = BlockLoss.independent(20)
        var cursors: [UInt64] = []
        var facades: [[UInt64: cyrinx_session_change_t]] = [[:], [:]]
        var descriptions: [[UInt64: cyrinx_session_change_t]] = [[:], [:]]
        for node in 0..<2 {
            let (subscribed, baseline) = link.nodes[node].subscribe()
            #expect(baseline.transfer_count == 0)
            cursors.append(subscribed.handle)
        }
        func drain() {
            for node in 0..<2 {
                while case (CYRINX_STATUS_OK, let commit?) = link.nodes[node].peek(cursors[node]) {
                    for change in commit.changes where change.kind == CYRINX_SESSION_CHANGE_TRANSFER.rawValue
                    {
                        facades[node][change.handle] = change
                    }
                    for change in commit.changes
                    where change.kind == CYRINX_SESSION_CHANGE_TRANSFER_INFO.rawValue {
                        descriptions[node][change.handle] = change
                    }
                    link.nodes[node].acknowledge(
                        cursors[node], epoch: commit.epoch, generation: commit.generation)
                }
            }
        }
        for index in 0..<4 {
            link.send(index % 2, messageBytes(500 + index * 3000, seed: UInt64(index)), geometry: .desk12)
        }
        link.run(until: link.air.now + 500_000) {
            drain()
            return link.settled && link.claimed.map(\.count).reduce(0, +) >= 3
        }
        drain()
        for node in 0..<2 {
            let views = link.nodes[node].transfers()
            #expect(!views.isEmpty)
            for view in views {
                let change = try #require(facades[node][view.id])
                matches(view, change, try #require(descriptions[node][view.id]))
            }
        }
    }
}
