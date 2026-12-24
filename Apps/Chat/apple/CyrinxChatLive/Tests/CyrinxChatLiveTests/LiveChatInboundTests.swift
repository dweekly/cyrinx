import CyrinxChatKit
import CyrinxChatLive
import Testing

/// Which received messages the live adapter shows (the Kotlin twin is in LiveChatRobustnessTest).
@Suite("Live chat inbound messages")
struct LiveChatInboundTests {
    /// The link reports the end first when it handled the message and the close in one service, and a
    /// message that waited for room in its mailbox after the next connection began.
    @Test("a message received before its connection ended is shown", arguments: [0, 1, 2])
    func receivedBeforeClose(eventsBeforeReport: Int) async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        // One service after a stall can report all of this at once.
        port.mailbox += [
            (1, Script.envelope(sequence: 1, body: "last", id: 0xA1)),
            (2, Script.envelope(sequence: 1, body: "first", id: 0xA2)),
        ]
        var events = [
            Script.connection(LinkConstants.connectionClosed, reason: 22),
            Script.connection(LinkConstants.connectionActive, id: 2), Script.received(transfer: 2, id: 2),
        ]
        events.insert(Script.received(transfer: 1), at: eventsBeforeReport)
        port.events += events
        client.pumpOnce()
        #expect(client.diagnostics().droppedEnvelopes.isEmpty)
        await client.stop()
        let shown = await allEvents(client).compactMap { kind -> String? in
            if case .messageReceived(let message) = kind { message.body } else { nil }
        }
        #expect(shown == ["last", "first"])
    }
}
