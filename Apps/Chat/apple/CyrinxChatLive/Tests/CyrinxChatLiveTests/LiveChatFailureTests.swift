import CyrinxChatKit
import CyrinxChatLive
import Foundation
import Testing

/// What the person sees when the link itself fails or refuses, over the scripted link.
@Suite("Live chat adapter: a link that fails or refuses")
struct LiveChatFailureTests {
    @Test("a link that fails is reported once, its messages fail, and it is then let go")
    func linkFails() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        let id = try await client.send(body: "hello")
        // In the order of the C link: the connection, its messages, then the link (4: the transport failed).
        var failed = LinkPortEvent(kind: LinkConstants.eventLifecycle)
        failed.state = LinkConstants.lifecycleFailed
        failed.reason = 4
        port.events += [
            Script.connection(LinkConstants.connectionFailed, reason: 6),
            Script.outbound(
                command: port.sent[0].command, state: LinkConstants.transferTerminal,
                outcome: LinkConstants.outcomeFailed, reason: 6),
            failed,
        ]
        client.pumpOnce()
        await #expect(throws: ChatSimulatedTransportError.notConnected) { try await client.send(body: "more") }
        await client.stop()
        #expect(port.disconnectCount == 0)  // nobody can be told any more
        #expect(port.stopCount == 1 && port.shutDownCount == 1)
        let events = await allEvents(client).dropFirst(3)
        #expect(events.count == 4)
        #expect(events.first == .messageStatusChanged(messageIdHex: id, status: .queued))
        #expect(
            events.dropFirst(2).first
                == .messageStatusChanged(messageIdHex: id, status: .failed(reason: LinkConstants.reasonName(6))))
        #expect(
            events.dropFirst().first == .connectionChanged(.disconnected(reason: LinkConstants.reasonName(6))))
        #expect(events.last == .clientFailed(reason: LinkConstants.sessionReasonName(failed.reason)))
    }

    @Test("a message that the link refuses or that is too long for it is an error, and uses no number")
    func refused() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        port.sendOverride = .refused(status: -1)
        await #expect(throws: LiveChatTransportError.linkRefused(status: -1)) {
            try await client.send(body: "one")
        }
        port.sendOverride = nil
        port.maxMessageBytes = 100
        await #expect {
            try await client.send(body: String(repeating: "x", count: 100))
        } throws: {
            if case .envelopeTooLarge(_, limit: 100)? = $0 as? LiveChatTransportError { true } else { false }
        }
        #expect(port.sent.isEmpty)
        try await client.send(body: "two")
        #expect(try ChatEnvelopeCodec.decode(Data(port.sent[0].payload)).sequence == 1)
        #expect(client.diagnostics().outbound.count == 1)
        await client.stop()
    }

    @Test("a message that did not arrive whole is counted and not shown")
    func incomplete() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        var lost = Script.received(transfer: 5)
        lost.outcome = LinkConstants.outcomePartial
        port.events.append(lost)
        client.pumpOnce()
        #expect(client.diagnostics().inboundTransfersLost == 1)
        await client.stop()
        #expect(await allEvents(client).count == 4)  // found, connecting, connected, disconnected
    }

    @Test("asking for the peer that is already connected changes nothing")
    func connectAgain() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        try await client.connect(toPeer: Script.peerHex)
        #expect(client.connectionState == .connected)
        await client.stop()
    }
}
