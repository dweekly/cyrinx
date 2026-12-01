import CCyrinx
import Foundation
import Testing

private let terminal = CYRINX_SESSION_TRANSFER_TERMINAL.rawValue

/// Regressions for the first review of C3-19 messages.
@Suite struct CyrinxSessionMessageReviewTests {
    private typealias Configure = (Int, inout cyrinx_session_config_t) -> Void

    private func connected(_ seed: UInt64, _ configure: @escaping Configure = { _, _ in }) throws
        -> MessageLink
    {
        let link = try MessageLink(seed: seed, configure: configure)
        #expect(link.establish())
        return link
    }

    @Test func aRefusedAnnouncementSendsNoFrameThatTurn() throws {
        let link = try connected(91)
        var armed = true
        link.air.sinkRefuses = { node, bulk in
            guard node == 0, !bulk, armed else { return false }
            armed = false
            return true
        }
        let sent = link.send(0, messageBytes(500, seed: 1))
        link.run(until: link.air.now + 200_000) { link.claimed[1].count == 1 }
        #expect(!armed && link.claimed[1].count == 1)
        #expect(link.nodes[1].snapshot().messages_rejected == 0)  // no unannounced block reached it
        #expect(link.transfer(0, sent.handle)?.rounds == 2)
    }

    @Test func aSecondMessageWaitsForTheNextTurnWithoutSpendingARound() throws {
        let link = try connected(92) { _, config in (config.frames_per_turn, config.max_rounds) = (1, 1) }
        link.send(0, [1])
        link.send(0, [2])
        link.run(until: link.air.now + 200_000) { link.claimed[1].count == 2 }
        #expect(link.claimed[1] == [[1], [2]])
    }

    @Test func aResponderLeaseTooShortIsRefusedAndShortGrantsAreBounded() throws {
        let unfit = try connected(93) { node, config in if node == 1 { config.turn_lease_ticks = 8192 } }
        #expect(unfit.send(1, [1]).reason == CYRINX_SESSION_REASON_PROFILE_INVALID.rawValue)
        // The initiator's grants (4,096 ticks) never hold an announcement and a frame.
        let starved = try connected(94) { node, config in
            config.max_rounds = 3
            if node == 0 { config.turn_lease_ticks = 4096 }
        }
        let accepted = starved.send(1, [1])
        starved.run(until: starved.air.now + 400_000) {
            starved.transfer(1, accepted.handle)?.state == terminal
        }
        let view = try #require(starved.transfer(1, accepted.handle))
        #expect(view.reason == CYRINX_SESSION_REASON_RETRIES_EXHAUSTED.rawValue && view.rounds == 3)
    }

    @Test func nothingIsAdmittedOnAConnectionThatIsNotActive() throws {
        let link = try connected(95)
        link.air.command(1, CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = link.connection[1] }
        link.send(0, messageBytes(300, seed: 2))
        link.run(until: link.air.now + 100_000)
        #expect(link.nodes[1].transfers().isEmpty && link.claimed[1].isEmpty)
    }

    @Test func aLocalCloseOrStopCancelsWhatIsPending() throws {
        let link = try connected(96)
        let big = link.send(0, messageBytes(8 * 11 * 248, seed: 3))
        link.run(until: link.air.now + 60_000) { (link.transfer(0, big.handle)?.segments_done ?? 0) > 0 }
        let queued = link.send(0, [4])
        link.air.command(0, CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = link.connection[0] }
        #expect(link.transfer(0, big.handle)?.reason == CYRINX_SESSION_REASON_CANCEL_DURING_RENDER.rawValue)
        #expect(
            link.transfer(0, queued.handle)?.reason == CYRINX_SESSION_REASON_CANCEL_BEFORE_RENDER.rawValue)
        let inbound = try #require(link.nodes[1].transfers().first)
        link.air.command(1, CYRINX_SESSION_INPUT_STOP) { _ in }
        let stopped = try #require(link.transfer(1, inbound.id))
        #expect(stopped.outcome == CYRINX_SESSION_OUTCOME_CANCELLED || stopped.state == terminal)
    }

    @Test func aLaggingCursorKeepsTerminalRecordsAndRebaseReportsThem() throws {
        let link = try connected(97) { _, config in config.event_queue_capacity = 1 }
        let cursor = link.nodes[0].subscribe().0.handle
        var ids: [UInt64] = []
        for index in 0..<17 {
            let sent = link.send(0, [UInt8(index)])
            if sent.status == CYRINX_STATUS_OK {
                ids.append(sent.handle)
                link.air.command(0, CYRINX_SESSION_INPUT_CANCEL) { $0.handle = sent.handle }
            } else {
                #expect(sent.reason == CYRINX_SESSION_REASON_QUEUE_FULL.rawValue && index == 16)
            }
        }
        let (_, snapshot) = link.nodes[0].rebase(cursor)
        let held = withUnsafeBytes(of: snapshot.transfers) { raw in
            raw.bindMemory(to: cyrinx_session_transfer_view_t.self).prefix(Int(snapshot.transfer_count)).map(
                \.id)
        }
        #expect(Set(ids).isSubset(of: Set(held)) && ids.count == 16)
        #expect(link.send(0, [9]).status == CYRINX_STATUS_OK)  // acknowledged records are reused again
    }

    @Test func stoppingDiscardsTheMailboxAndAClaimAfterwardsChangesNothing() throws {
        let link = try connected(98)
        link.send(0, messageBytes(200, seed: 5))
        link.run(until: link.air.now + 100_000, drain: false) { link.nodes[1].snapshot().mailbox_count == 1 }
        let inbound = try #require(link.nodes[1].transfers().first)
        link.air.command(1, CYRINX_SESSION_INPUT_STOP) { _ in }
        link.run(until: link.air.now + 1000, drain: false)
        let before = link.nodes[1].snapshot()
        #expect(before.lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue && before.mailbox_count == 0)
        #expect(link.claim(1, inbound.id).0.reason == CYRINX_SESSION_REASON_TRANSFER_UNKNOWN.rawValue)
        #expect(link.nodes[1].snapshot().generation == before.generation)
    }

    @Test func renderedIsCommittedBeforeCompletionAndTransfersCarryTheirDescription() throws {
        let link = try connected(99)
        let cursors = link.nodes.map { $0.subscribe().0.handle }
        var changes: [[(UInt64, cyrinx_session_change_t)]] = [[], []]
        let sent = link.send(0, messageBytes(400, seed: 6))
        link.run(until: link.air.now + 100_000) {
            for node in 0..<2 {
                while case (CYRINX_STATUS_OK, let commit?) = link.nodes[node].peek(cursors[node]) {
                    changes[node] += commit.changes.map { (commit.generation, $0) }
                    link.nodes[node].acknowledge(
                        cursors[node], epoch: commit.epoch, generation: commit.generation)
                }
            }
            return link.claimed[1].count == 1
        }
        let mine = changes[0].filter { $0.1.handle == sent.handle }
        let rendered = mine.first { $0.1.state == CYRINX_SESSION_TRANSFER_RENDERED.rawValue }
        let done = mine.first {
            $0.1.kind == CYRINX_SESSION_CHANGE_TRANSFER.rawValue && $0.1.state == terminal
        }
        #expect(rendered != nil && done != nil && rendered!.0 < done!.0)
        let info = mine.filter { $0.1.kind == CYRINX_SESSION_CHANGE_TRANSFER_INFO.rawValue }.map(\.1)
        #expect(info.last.map { $0.value == 400 | UInt64(14) << 32 && $0.detail & 0xFFFF != 0 } == true)
        let inbound = try #require(link.nodes[1].transfers().first)
        #expect(inbound.profile_id == 14)
        #expect(changes[1].contains { $0.1.kind == CYRINX_SESSION_CHANGE_TRANSFER_INFO.rawValue })
    }

    @Test func messagesCancelledInTheQueueUseNoWireId() throws {
        let link = try connected(100)
        let first = link.send(0, messageBytes(6 * 11 * 248, seed: 7))
        for _ in 0..<20 {
            let queued = link.send(0, [1])
            link.air.command(0, CYRINX_SESSION_INPUT_CANCEL) { $0.handle = queued.handle }
        }
        let last = link.send(0, [2])
        link.run(until: link.air.now + 300_000) { link.claimed[1].count == 2 }
        let ids = [first, last].compactMap { link.transfer(0, $0.handle)?.message_id }
        #expect(ids.count == 2 && ids[1] == ids[0] + 1)
    }
}
