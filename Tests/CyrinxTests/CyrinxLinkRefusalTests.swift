import CCyrinx
import Foundation
import Testing

/// Commands a connected link cannot carry out. A coverage run found that no test reached these answers.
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
}
