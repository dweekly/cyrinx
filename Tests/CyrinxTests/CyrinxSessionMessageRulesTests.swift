import CCyrinx
import Foundation
import Testing

private let terminal = CYRINX_SESSION_TRANSFER_TERMINAL.rawValue

/// SEND, CANCEL and CLAIM: refusals before admission, cancellation by
/// stage, the mailbox's bounds, and a sender that restarts (C3-19).
@Suite struct CyrinxSessionMessageCommandTests {
    @Test func sendIsRefusedBeforeAdmissionWithAReason() throws {
        let link = try MessageLink(seed: 21) { _, config in config.outbound_capacity = 2 }
        let early = link.send(0, [1])
        #expect(early.reason == CYRINX_SESSION_REASON_LIFECYCLE_STATE.rawValue)
        #expect(link.establish())
        func refusal(_ bytes: [UInt8], geometry: BulkGeometry = .desk14, reliable: Bool = false) -> UInt32 {
            link.send(0, bytes, geometry: geometry, reliable: reliable).reason
        }
        #expect(refusal([]) == CYRINX_SESSION_REASON_TOO_LARGE.rawValue)
        #expect(
            refusal([UInt8](repeating: 1, count: Int(CYRINX_SESSION_MAX_MESSAGE) + 1))
                == CYRINX_SESSION_REASON_TOO_LARGE.rawValue)
        #expect(refusal([1], reliable: true) == CYRINX_SESSION_REASON_UNSUPPORTED.rawValue)
        let shortBlocks = [BulkGeometry(profile: 1, blockBytes: 8, blocks: 4)]
        let longBlocks = [BulkGeometry(profile: 1, blockBytes: 264, blocks: 4)]
        let noBlocks = [BulkGeometry(profile: 1, blockBytes: 256, blocks: 0)]
        let tooMany = [BulkGeometry(profile: 1, blockBytes: 256, blocks: 65)]
        for bad in shortBlocks + longBlocks + noBlocks + tooMany {
            #expect(refusal([1], geometry: bad) == CYRINX_SESSION_REASON_PROFILE_INVALID.rawValue)
        }
        // 1,025 one-byte segments: more than a message may have.
        #expect(
            refusal(
                [UInt8](repeating: 1, count: 1025),
                geometry: BulkGeometry(profile: 1, blockBytes: 9, blocks: 64))
                == CYRINX_SESSION_REASON_TOO_LARGE.rawValue)
        // More frames than frames_per_turn * max_rounds could ever carry.
        #expect(
            refusal(
                [UInt8](repeating: 1, count: 1000),
                geometry: BulkGeometry(profile: 1, blockBytes: 9, blocks: 1))
                == CYRINX_SESSION_REASON_TOO_LARGE.rawValue)
        #expect(link.send(0, [1]).status == CYRINX_STATUS_OK)
        #expect(link.send(0, [2]).status == CYRINX_STATUS_OK)
        #expect(refusal([3]) == CYRINX_SESSION_REASON_QUEUE_FULL.rawValue)
        let wrong = link.air.command(0, CYRINX_SESSION_INPUT_SEND) { $0.handle = 999 }
        #expect(wrong.reason == CYRINX_SESSION_REASON_CONNECTION_UNKNOWN.rawValue)
        // Every refusal left no record behind.
        #expect(link.nodes[0].transfers().count == 2)
    }

    @Test func cancellationNamesTheStageItTookEffectIn() throws {
        let link = try MessageLink(seed: 22)
        #expect(link.establish())
        let first = link.send(0, messageBytes(5 * 42 * 248, seed: 1), geometry: .desk12)
        let second = link.send(0, [9, 9])
        // The first is on the air after its announcement and first frame.
        link.run(until: link.air.now + 60_000) { (link.transfer(0, first.handle)?.segments_done ?? 0) > 0 }
        #expect(link.transfer(0, first.handle)?.state == CYRINX_SESSION_TRANSFER_RENDERING.rawValue)
        let during = link.air.command(0, CYRINX_SESSION_INPUT_CANCEL) { $0.handle = first.handle }
        #expect(during.status == CYRINX_STATUS_OK)
        #expect(link.transfer(0, first.handle)?.reason == CYRINX_SESSION_REASON_CANCEL_DURING_RENDER.rawValue)
        #expect(link.transfer(0, first.handle)?.outcome == CYRINX_SESSION_OUTCOME_CANCELLED)
        let third = link.send(0, [7])
        link.air.command(0, CYRINX_SESSION_INPUT_CANCEL) { $0.handle = third.handle }
        #expect(link.transfer(0, third.handle)?.reason == CYRINX_SESSION_REASON_CANCEL_BEFORE_RENDER.rawValue)
        link.run(until: link.air.now + 120_000) { link.claimed[1].count == 1 }
        #expect(link.claimed[1] == [[9, 9]])  // the cancelled messages never complete at the receiver
        // Cancelling after a terminal outcome changes nothing; inbound ones cannot be cancelled.
        let late = link.air.command(0, CYRINX_SESSION_INPUT_CANCEL) { $0.handle = second.handle }
        #expect(late.disposition == CYRINX_SESSION_DISPOSITION_NO_CHANGE.rawValue)
        let inbound = try #require(link.nodes[1].transfers().first)
        let refused = link.air.command(1, CYRINX_SESSION_INPUT_CANCEL) { $0.handle = inbound.id }
        #expect(refused.reason == CYRINX_SESSION_REASON_UNSUPPORTED.rawValue)
        link.run(until: link.air.now + 70_000)
        #expect(link.settled)
    }

    @Test func theMailboxIsBoundedAndClaimIsSingleUse() throws {
        let link = try MessageLink(seed: 23) { node, config in
            if node == 1 { config.mailbox_capacity = 1 }
        }
        #expect(link.establish())
        let firstBytes = messageBytes(700, seed: 2)
        link.send(0, firstBytes)
        link.send(0, messageBytes(800, seed: 3))
        link.run(until: link.air.now + 150_000, drain: false) {
            link.nodes[1].transfers().filter { $0.state == terminal }.count == 2
        }
        let inbound = link.nodes[1].transfers().sorted { $0.id < $1.id }
        try #require(inbound.count == 2)
        #expect(inbound.map(\.outcome) == [CYRINX_SESSION_OUTCOME_RECEIVED, CYRINX_SESSION_OUTCOME_FAILED])
        #expect(inbound[1].reason == CYRINX_SESSION_REASON_MAILBOX_FULL.rawValue)
        #expect(link.nodes[1].snapshot().mailbox_count == 1)
        let small = link.claim(1, inbound[0].id, capacity: 699)
        #expect(small.0.reason == CYRINX_SESSION_REASON_BUFFER_TOO_SMALL.rawValue && small.0.value == 700)
        let (claim, bytes) = link.claim(1, inbound[0].id, capacity: 700)
        #expect(claim.status == CYRINX_STATUS_OK && bytes == firstBytes)
        let again = link.claim(1, inbound[0].id)
        #expect(again.0.reason == CYRINX_SESSION_REASON_TRANSFER_UNKNOWN.rawValue)
        #expect(link.nodes[1].snapshot().mailbox_count == 0)
    }

    @Test func aSenderThatRestartsStartsAFreshAssociationAndIdSequence() throws {
        let link = try MessageLink(seed: 24)
        #expect(link.establish())
        let before = messageBytes(3000, seed: 4)
        link.send(0, before)
        link.run(until: link.air.now + 100_000) { link.claimed[1].count == 1 }
        let firstId = try #require(link.nodes[0].transfers().first).message_id
        link.air.command(0, CYRINX_SESSION_INPUT_STOP) { _ in }
        link.run(until: link.air.now + 100_000)  // endpoint 1's connection times out
        #expect(link.nodes[1].snapshot().connection.state == CYRINX_SESSION_CONNECTION_FAILED.rawValue)
        #expect(link.reconnect(limit: link.air.now + 300_000))
        let after = messageBytes(2000, seed: 5)
        let accepted = link.send(0, after)
        link.run(until: link.air.now + 100_000) { link.claimed[1].count == 2 }
        #expect(link.claimed[1] == [before, after])
        #expect(link.transfer(0, accepted.handle)?.message_id == firstId)  // ids restart with the association
        #expect(accepted.handle > 1)  // transfer ids do not
    }

    @Test func configurationKeepsATransferRecordFree() throws {
        #expect(throws: SessionEngineError.self) {
            try SessionEngine {
                $0.outbound_capacity = 8
                $0.mailbox_capacity = 7
            }
        }
        _ = try SessionEngine {
            $0.outbound_capacity = 8
            $0.mailbox_capacity = 6
        }
    }

    @Test func readTxServesOnlyTheFrameInFlight() throws {
        let link = try MessageLink(seed: 25)
        #expect(link.establish())
        var buffer = [UInt8](repeating: 0, count: 4096)
        var length: UInt64 = 0
        let stale = buffer.withUnsafeMutableBytes {
            cyrinx_session_read_tx(link.nodes[0].context, 1, 1, $0.baseAddress, UInt64($0.count), &length)
        }
        #expect(stale == CYRINX_STATUS_ERR_NOT_FOUND)
        #expect(cyrinx_session_read_tx(nil, 1, 1, nil, 0, nil) == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
    }
}
