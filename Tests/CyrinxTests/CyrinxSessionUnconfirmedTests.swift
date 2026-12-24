import CCyrinx
import Foundation
import Testing

private let terminal = CYRINX_SESSION_TRANSFER_TERMINAL.rawValue
private let unconfirmed = CYRINX_SESSION_OUTCOME_UNCONFIRMED

/// "Unconfirmed" is a result (#220), and an acknowledgement owed at a
/// graceful close is drained before the close (#205).
@Suite struct CyrinxSessionUnconfirmedTests {
    /// Endpoint `sender` sends one reliable message; as soon as the receiver
    /// holds it (its receipt still owed), the receiver runs `stop` once.
    private func endAtDelivery(
        seed: UInt64, sender: Int, dropAcks: Bool = false, _ stop: @escaping (MessageLink, Int) -> Void
    ) throws -> (MessageLink, cyrinx_session_transfer_view_t?) {
        let link = try MessageLink(seed: seed)
        #expect(link.establish())
        let receiver = 1 - sender
        var stopped = false
        link.air.afterEvent = { [unowned link] node in  // the link owns its air: no cycle
            guard !stopped, node == receiver,
                link.nodes[receiver].transfers().contains(where: {
                    $0.outcome == CYRINX_SESSION_OUTCOME_RECEIVED
                })
            else { return }
            stopped = true
            link.drainMailboxes()  // the application took the message
            stop(link, receiver)
        }
        if dropAcks { link.air.dropFrame = { _, bytes, bulk in !bulk && wireType(bytes) == 8 } }
        let sent = link.send(sender, messageBytes(2000, seed: seed), reliable: true)
        link.run(until: link.air.now + 400_000) { link.transfer(sender, sent.handle)?.state == terminal }
        link.run(until: link.air.now + 60_000)  // the CLOSE that follows a drained receipt
        #expect(stopped)
        return (link, link.transfer(sender, sent.handle))
    }

    /// #205: the receiver disconnects while it owes the receipt. It sends
    /// the receipt in its turn before CLOSE, so the sender is confirmed.
    @Test(arguments: [0, 1])
    func aReceiptOwedAtDisconnectReachesTheSender(sender: Int) throws {
        let (link, view) = try endAtDelivery(seed: 140 + UInt64(sender), sender: sender) { link, node in
            link.air.command(node, CYRINX_SESSION_INPUT_DISCONNECT) { $0.handle = link.connection[node] }
        }
        #expect(view?.outcome == CYRINX_SESSION_OUTCOME_RECEIPT_CONFIRMED)
        #expect(link.claimed[1 - sender] == [messageBytes(2000, seed: 140 + UInt64(sender))])
        let ended = link.nodes.map { $0.snapshot().connection }
        #expect(ended[1 - sender].state == CYRINX_SESSION_CONNECTION_CLOSED.rawValue)
        #expect(ended[sender].reason == CYRINX_SESSION_REASON_REMOTE_CLOSE.rawValue)
    }

    /// The receiver stops (an immediate close: nothing more is sent) while it
    /// owes the receipt, as on 2026-12-01 over the air: the message arrived,
    /// and the sender reports it unconfirmed, not failed.
    @Test(arguments: [0, 1])
    func aReceiverThatStopsBeforeItsReceiptLeavesTheSenderUnconfirmed(sender: Int) throws {
        let (link, view) = try endAtDelivery(seed: 150 + UInt64(sender), sender: sender) { link, node in
            link.air.command(node, CYRINX_SESSION_INPUT_STOP) { _ in }
        }
        #expect(link.claimed[1 - sender].count == 1)
        #expect(view?.outcome == unconfirmed)
        #expect(view?.reason != 0)
    }

    /// The sender itself stops or disconnects while it waits for the
    /// receipt: unconfirmed with the local reason, not cancelled. An explicit
    /// CANCEL stays cancelled (CyrinxSessionReliableTests).
    @Test(arguments: [CYRINX_SESSION_INPUT_STOP, CYRINX_SESSION_INPUT_DISCONNECT])
    func aSenderThatEndsWhileAwaitingItsReceiptReportsUnconfirmed(kind: cyrinx_session_input_kind_t) throws {
        let link = try MessageLink(seed: 160)
        #expect(link.establish())
        link.air.dropFrame = { _, bytes, bulk in !bulk && wireType(bytes) == 8 }
        let sent = link.send(0, messageBytes(2000, seed: 160), reliable: true)
        link.run(until: link.air.now + 100_000) {
            link.transfer(0, sent.handle)?.state == CYRINX_SESSION_TRANSFER_AWAITING_RECEIPT.rawValue
        }
        link.air.command(0, kind) { $0.handle = link.connection[0] }
        let view = try #require(link.transfer(0, sent.handle))
        #expect(view.outcome == unconfirmed)
        let expected =
            kind == CYRINX_SESSION_INPUT_STOP
            ? CYRINX_SESSION_REASON_STOP_REQUESTED : CYRINX_SESSION_REASON_LOCAL_CLOSE
        #expect(view.reason == expected.rawValue)
    }

    /// A message never sent in full is not unconfirmed: a stop while its
    /// frames are still going out cancels it during render.
    @Test func aMessageNotYetSentInFullIsCancelledNotUnconfirmed() throws {
        let link = try MessageLink(seed: 161)
        #expect(link.establish())
        let sent = link.send(0, messageBytes(12 * 11 * 248, seed: 161), reliable: true)
        link.run(until: link.air.now + 60_000) { (link.transfer(0, sent.handle)?.state ?? 0) >= 2 }
        link.air.command(0, CYRINX_SESSION_INPUT_STOP) { _ in }
        #expect(link.transfer(0, sent.handle)?.outcome == CYRINX_SESSION_OUTCOME_CANCELLED)
    }
}
