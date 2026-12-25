import CCyrinx
import Foundation
import Testing

private let terminal = CYRINX_SESSION_TRANSFER_TERMINAL.rawValue
private let complete = CYRINX_SESSION_OUTCOME_BEST_EFFORT_COMPLETE

/// How one best-effort message from endpoint 0 ended on both sides.
struct BestEffortOutcome {
    var sender: cyrinx_session_transfer_view_t?
    var inbound: cyrinx_session_transfer_view_t?
    var delivered: Bool
    var falseDeliveries: [String]
    var rejected: UInt64
}

enum BestEffort {
    /// Send one message 0 -> 1 under `setUp`'s faults and run until both
    /// sides are terminal and the reassembly timeout has passed.
    static func run(
        seed: UInt64, size: Int, geometry: BulkGeometry = .desk14, from sender: Int = 0,
        setUp: (VirtualAir) -> Void = { _ in }
    ) throws -> BestEffortOutcome {
        let receiver = 1 - sender
        let link = try MessageLink(seed: seed)
        #expect(link.establish())
        setUp(link.air)
        let accepted = link.send(sender, messageBytes(size, seed: seed), geometry: geometry)
        #expect(accepted.status == CYRINX_STATUS_OK)
        link.run(until: link.air.now + 200_000) {
            link.transfer(sender, accepted.handle)?.state == terminal && !link.claimed[receiver].isEmpty
        }
        link.run(until: link.air.now + 70_000)  // past the reassembly timeout
        let inbound = link.nodes[receiver].transfers().first {
            $0.direction == CYRINX_SESSION_DIRECTION_INBOUND
        }
        return BestEffortOutcome(
            sender: link.transfer(sender, accepted.handle), inbound: inbound,
            delivered: link.claimed[receiver].count == 1, falseDeliveries: link.falseDeliveries(to: receiver),
            rejected: link.nodes[receiver].snapshot().messages_rejected)
    }
}

/// Best effort under each loss class: never a false delivery, every
/// transfer ends with a stated outcome, and the sender never claims more
/// than local rendering.
@Suite struct CyrinxSessionMessageLossTests {
    @Test func oneLostBlockPerFrameLeavesAStatedPartialAndNoDelivery() throws {
        for geometry in [BulkGeometry.desk14, .desk12] {
            let size = 3 * geometry.segmentBytes * Int(geometry.blocks) / 2
            let outcome = try BestEffort.run(seed: 3, size: size, geometry: geometry) {
                $0.blockFaults = BlockLoss.onePerFrame()
            }
            #expect(outcome.sender?.outcome == complete)  // rendered locally; nothing more is claimed
            #expect(!outcome.delivered && outcome.falseDeliveries.isEmpty)
            let inbound = try #require(outcome.inbound)
            #expect(inbound.state == terminal && inbound.outcome == CYRINX_SESSION_OUTCOME_PARTIAL)
            #expect(inbound.reason == CYRINX_SESSION_REASON_REASSEMBLY_TIMEOUT.rawValue)
            #expect(inbound.segments_done < inbound.segments_total && inbound.segments_done > 0)
        }
    }

    @Test func blockBurstsLeaveAStatedPartial() throws {
        let outcome = try BestEffort.run(seed: 4, size: 5000) { $0.blockFaults = BlockLoss.burst(4) }
        #expect(!outcome.delivered && outcome.falseDeliveries.isEmpty)
        #expect(outcome.inbound?.outcome == CYRINX_SESSION_OUTCOME_PARTIAL)
    }

    @Test func wholeLostFramesCreateNoInboundRecord() throws {
        let outcome = try BestEffort.run(seed: 5, size: 900) { air in air.dropFrame = { _, _, bulk in bulk } }
        #expect(outcome.sender?.outcome == complete)
        #expect(outcome.inbound == nil && !outcome.delivered)
    }

    /// They are kept in case it is announced again, which a best-effort message never is.
    @Test func withoutItsAnnouncementAMessageIsNotReported() throws {
        let outcome = try BestEffort.run(seed: 6, size: 900) { air in
            air.dropFrame = { _, bytes, bulk in !bulk && wireType(bytes) == 7 }
        }
        #expect(outcome.inbound == nil && !outcome.delivered)
        #expect(outcome.rejected == 0)
    }

    @Test func lostTurnHandoversOnlyDelayDelivery() throws {
        // The first three grants or returns after the responder's send are
        // lost, all before its message is delivered (three in a row stay
        // inside the link timeout; a fourth lease plus latency would not).
        let link = try MessageLink(seed: 7)
        #expect(link.establish())
        var dropped = 0
        link.air.dropFrame = { [unowned link] _, bytes, bulk in  // the link owns its air: no cycle
            guard !bulk, [4, 6].contains(wireType(bytes)), link.claimed[0].isEmpty, dropped < 3 else {
                return false
            }
            dropped += 1
            return true
        }
        let bytes = messageBytes(6000, seed: 7)
        #expect(link.send(1, bytes).status == CYRINX_STATUS_OK)
        link.run(until: link.air.now + 400_000) { link.claimed[0].count == 1 }
        #expect(dropped == 3)
        #expect(link.claimed[0] == [bytes])
    }

    @Test func aSinkFailureIsRetriedInALaterTurn() throws {
        var refusals = 2
        let outcome = try BestEffort.run(seed: 8, size: 5000) { air in
            air.sinkRefuses = { _, bulk in
                guard bulk else { return false }
                refusals -= 1
                return refusals >= 0
            }
        }
        #expect(outcome.delivered)
        #expect((outcome.sender?.rounds ?? 0) >= 2)
    }
}
