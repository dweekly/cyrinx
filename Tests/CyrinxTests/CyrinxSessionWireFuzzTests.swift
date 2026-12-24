import CCyrinx
import Foundation
import Testing

/// Seeded mutations of real session wire traffic fed to two connected
/// engines mid-transfer: the inbound control path (beacons, association,
/// turn, announcement and acknowledgement messages) and the bulk path (data
/// and fill blocks with their validity flags), modelled on the diagnostics
/// reader's fuzz test (CyrinxDiagFuzzTests). Half the mutated control
/// messages get a recomputed CRC so they reach the decoders rather than
/// stopping at the checksum. The sanitizer runs check the memory side; this
/// test checks that every input is applied or refused by status, that the
/// engines' bounded tables stay bounded, that no message is delivered unless
/// it was sent, and that the mutations reach every rejection counter, so the
/// loop is not vacuous.
@Suite struct CyrinxSessionWireFuzzTests {
    struct Corpus {
        var control: [[UInt8]] = []
        var bulk: [VirtualAir.BulkDelivery] = []
    }

    /// Traffic from a short exchange in both directions, reliable and not.
    static func corpus() throws -> Corpus {
        let link = try MessageLink(seed: 170)
        #expect(link.establish())
        link.air.blockFaults = BlockLoss.onePerFrame()
        link.send(0, messageBytes(3000, seed: 1), reliable: true)
        link.send(1, messageBytes(600, seed: 2), reliable: true)
        link.send(0, messageBytes(300, seed: 3))
        link.run(until: link.air.now + 400_000) { link.settled }
        var corpus = Corpus()
        for frame in link.air.frames {
            if let bulk = frame.bulk {
                corpus.bulk.append(
                    VirtualAir.BulkDelivery(
                        bytes: frame.bytes,
                        valid: Array(repeating: 1, count: frame.bytes.count / Int(bulk.blockBytes)),
                        blockBytes: bulk.blockBytes, profile: bulk.profile, epoch: 0, airtime: 0))
            } else {
                corpus.control.append(frame.bytes)
            }
        }
        return corpus
    }

    static func mutate(_ bytes: inout [UInt8], _ random: inout TestRandom) {
        var edits = 1 + random.below(3)
        while edits > 0 && !bytes.isEmpty {
            let at = Int(random.below(UInt64(bytes.count)))
            switch random.below(5) {
            case 0: bytes[at] ^= UInt8(1 << random.below(8))
            case 1: bytes[at] = UInt8(truncatingIfNeeded: random.next())
            case 2: bytes.removeLast(Int(random.below(UInt64(min(8, bytes.count)))))
            case 3: bytes.append(UInt8(truncatingIfNeeded: random.next()))
            default: bytes[at] = [0x00, 0xFF, 0x7F, 0x80][Int(random.below(4))]
            }
            edits -= 1
        }
    }

    /// Recompute the CRC a decoder checks: a beacon's covers its own bytes,
    /// every other message's covers the service id (0) first.
    static func withCRC(_ bytes: [UInt8]) -> [UInt8] {
        guard bytes.count >= 3 else { return bytes }
        let body = Array(bytes.prefix(bytes.count - 2))
        let crc = (bytes[0] & 0x0F) == 1 ? sessionCRC16(body) : sessionCRC16([0, 0] + body)
        return body + [UInt8(crc >> 8), UInt8(crc & 0xFF)]
    }

    /// One mutated input to a random endpoint; a refusal by status is a violation.
    static func injectOne(_ link: MessageLink, _ corpus: Corpus, _ random: inout TestRandom) -> String? {
        let node = Int(random.below(2))
        if random.below(3) == 0, var delivery = corpus.bulk.randomElement(using: &random) {
            mutate(&delivery.bytes, &random)
            let size = Int(delivery.blockBytes)
            let padded = delivery.bytes + [UInt8](repeating: 0, count: size)
            let blocks = (0..<delivery.valid.count).map { Array(padded[$0 * size..<($0 + 1) * size]) }
            let valid = delivery.valid.map { _ in UInt8(random.below(5) == 0 ? 0 : 1) }
            let step = link.inject(node, blocks: blocks, valid: valid, profile: delivery.profile)
            return step.status == CYRINX_STATUS_OK ? nil : "bulk refused \(step.status)"
        }
        guard var bytes = corpus.control.randomElement(using: &random) else { return nil }
        mutate(&bytes, &random)
        if random.below(2) == 0 { bytes = withCRC(bytes) }
        let step = link.inject(node, control: Array(bytes.prefix(Int(CYRINX_SESSION_CONTROL_MAX))))
        return step.status == CYRINX_STATUS_OK ? nil : "control refused \(step.status)"
    }

    /// Bounded tables, no false delivery; the rejection counters are summed.
    static func audit(_ link: MessageLink, _ counters: inout [String: UInt64]) -> [String] {
        var violations: [String] = []
        for node in 0..<2 {
            let view = link.nodes[node].snapshot()
            if view.transfer_count > CYRINX_SESSION_MAX_TRANSFERS || view.mailbox_count > 4
                || view.peer_count > CYRINX_SESSION_MAX_PEERS
            {
                violations.append("node \(node): a bounded table overflowed")
            }
            violations += link.falseDeliveries(to: node)
            counters["control_rejected", default: 0] += view.control_rejected
            counters["messages_rejected", default: 0] += view.messages_rejected
            counters["acks_rejected", default: 0] += view.acks_rejected
            counters["turn_rejected", default: 0] += view.turn_rejected
            counters["associations_ignored", default: 0] += view.associations_ignored
        }
        return violations
    }

    @Test(.tags(.manySeeds)) func mutatedWireTrafficIsAppliedOrRefusedSafely() throws {
        let corpus = try Self.corpus()
        #expect(corpus.control.count > 10 && corpus.bulk.count > 2)
        var violations: [String] = []
        var counters: [String: UInt64] = [:]
        for seed in testSeeds(20) {
            var random = TestRandom(state: seed ^ 0xF022)
            let link = try MessageLink(seed: 170 + seed)
            guard link.establish() else { continue }
            link.send(0, messageBytes(5000, seed: seed), reliable: true)
            link.send(1, messageBytes(700, seed: seed &+ 1), reliable: random.below(2) == 0)
            for round in 0..<300 {
                if let problem = Self.injectOne(link, corpus, &random) {
                    violations.append("seed \(seed): \(problem)")
                }
                if round % 10 == 0 { link.run(until: link.air.now + 1500) }
            }
            link.run(until: link.air.now + 200_000)
            violations += Self.audit(link, &counters).map { "seed \(seed): \($0)" }
        }
        print("wire fuzz: \(counters.sorted { $0.key < $1.key })")
        #expect(violations.isEmpty, "\(violations.prefix(10))")
        #expect(counters.values.allSatisfy { $0 > 0 }, "\(counters)")
    }
}

extension TestRandom: RandomNumberGenerator {}
