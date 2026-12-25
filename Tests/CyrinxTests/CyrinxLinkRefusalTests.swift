import CCyrinx
import Foundation
import Testing

/// Commands a connected link cannot carry out, and what a stop cannot save. No test reached these before.
@Suite("Live link: refused commands")
struct CyrinxLinkRefusalTests {
    private func rejection(_ end: LinkEndpoint, _ command: UInt64) -> cyrinx_link_event_t? {
        end.events.first { $0.kind == CYRINX_LINK_EVENT_COMMAND_REJECTED && $0.command == command }
    }

    @Test("An empty message, a stale cancel and a start while stopping are refused, and nothing else changes")
    func refusedCommandsAreAnsweredAndHarmless() throws {
        let pair = try makeLinkPair(seed: 24)
        pair.a.start()
        pair.b.start()
        try #require(pair.run(seconds: 120) { pair.a.isConnected && pair.b.isConnected })

        let empty = pair.a.send([])
        let message = messageBytes(40, seed: 24)
        let sent = pair.a.send(message)
        let received = pair.run(seconds: 60) {
            !pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).isEmpty
                && !pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).isEmpty
        }
        let refused = try #require(rejection(pair.a, empty))
        #expect(refused.status == CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        #expect(refused.reason == CYRINX_LINK_REASON_TOO_LARGE)
        #expect(pair.a.accepted(command: empty) == nil)

        // The message sent right after it goes through as usual.
        #expect(received)
        let transfer = try #require(pair.a.accepted(command: sent)).transfer
        let arrived = pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND)
        #expect(arrived.count == 1 && pair.b.claim(arrived[0].transfer) == message)
        let ended = pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND)
        #expect(ended.map(\.transfer) == [transfer])
        #expect(ended.first?.outcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED)

        // Cancelling it now is too late: its confirmed outcome stands.
        let late = pair.a.cancel(transfer)
        pair.run(seconds: 0.1)
        #expect(rejection(pair.a, late)?.reason == CYRINX_LINK_REASON_ALREADY_TERMINAL)
        #expect(pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 1)

        // A start that overtakes the stop is refused, and the stop completes.
        pair.a.stop()
        let early = pair.a.start()
        let stopped = pair.run(seconds: 20) {
            pair.a.snapshot().lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue
        }
        #expect(stopped)
        #expect(rejection(pair.a, early)?.reason == CYRINX_LINK_REASON_LIFECYCLE)
        #expect(rejection(pair.a, early)?.status == CYRINX_STATUS_ERR_BUSY)
    }

    @Test(
        "Stopping with both mailboxes full keeps what fits and reports the other message as lost, once",
        arguments: [false, true])
    func stopWithFullMailboxes(slotFreed: Bool) throws {
        let pair = try makeLinkPair(seed: 11, configureB: { $0.mailbox_capacity = 1 })
        try #require(CyrinxLinkEventTests.connect(pair))
        pair.a.send([1])
        pair.a.send([2])
        try #require(
            pair.run(seconds: 200) { pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).count == 2 })
        let inbound = CYRINX_LINK_DIRECTION_INBOUND
        let first = try #require(pair.b.terminal(direction: inbound).first)
        #expect(pair.b.terminal(direction: inbound).count == 1, "the second waits for the mailbox")
        if slotFreed { #expect(pair.b.claim(first.transfer) == [1]) }
        pair.b.stop()
        let stopped = pair.run(seconds: 20) {
            pair.b.snapshot().lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue
        }
        #expect(stopped)
        let ends = pair.b.terminal(direction: inbound)
        try #require(ends.count == 2, "each message ends once")
        if slotFreed {
            #expect(ends[1].outcome == CYRINX_LINK_OUTCOME_RECEIVED)
            #expect(pair.b.claim(ends[1].transfer) == [2])
        } else {
            #expect(ends[1].outcome == CYRINX_LINK_OUTCOME_FAILED)
            #expect(ends[1].reason == CYRINX_LINK_REASON_STOPPED)
            #expect(pair.b.claim(ends[1].transfer) == nil)
            #expect(pair.b.claim(first.transfer) == [1], "what was in the mailbox outlives the stop")
        }
    }
}
