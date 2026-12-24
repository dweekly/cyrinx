import CyrinxChatKit
import CyrinxChatLive
import Foundation
import Testing

/// Reconnection scopes, full link queues and lost link events.
@Suite("LiveChatTransportClient under reconnection and full link queues")
struct LiveChatRobustnessTests {
    @Test("a new link connection starts a new sequence scope at both ends")
    func sequenceScopePerConnection() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        port.mailbox += [
            (1, Script.envelope(sequence: 1, body: "a1", id: 1)),
            (2, Script.envelope(sequence: 2, body: "a2", id: 2)),
        ]
        client.pumpOnce()
        _ = try await client.send(body: "first")
        port.events += [
            Script.connection(LinkConstants.connectionFailed, reason: 1),
            Script.connection(LinkConstants.connectionEstablishing, id: 2),
            Script.connection(LinkConstants.connectionActive, id: 2),
        ]
        client.pumpOnce()
        port.events.append(Script.connection(LinkConstants.connectionActive, id: 2))  // repeated: no reset
        port.mailbox.append((3, Script.envelope(sequence: 1, body: "b1", id: 3)))
        client.pumpOnce()
        _ = try await client.send(body: "second")
        let sequences = try port.sent.map { try ChatEnvelopeCodec.decode(Data($0.payload)).sequence }
        #expect(sequences == [1, 1])
        await client.stop()
        let received = await allEvents(client).compactMap { kind -> String? in
            if case .messageReceived(let message) = kind { return message.body }
            return nil
        }
        #expect(received == ["a1", "a2", "b1"])
    }

    @Test("a stop refused by a full command queue is asked again")
    func stopRetried() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        port.refuseCommands = 2
        await client.disconnect()
        #expect(port.stopCount == 1)
        #expect(port.shutDownCount == 1)
        await client.stop()
    }

    @Test("a cancel refused by a full command queue is retried after service")
    func cancelRetried() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        let id = try await client.send(body: "cancel me")
        let command = try #require(port.sent.first).command
        port.events.append(
            Script.outbound(command: command, transfer: 9, state: LinkConstants.transferAccepted))
        client.pumpOnce()
        port.refuseCommands = 1
        await client.cancelSend(messageIdHex: id)
        #expect(port.cancels.isEmpty)
        client.pumpOnce()
        #expect(port.cancels == [9])
        client.pumpOnce()
        #expect(port.cancels == [9])
        await client.stop()
    }

    @Test("lost link events fail every open message; none stays queued forever")
    func eventsLostFailOpenSends() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        let id = try await client.send(body: "x")
        var lost = LinkPortEvent(kind: LinkConstants.eventEventsLost)
        lost.value = 3
        port.events.append(lost)
        client.pumpOnce()
        #expect(client.diagnostics().linkEventsLost == 3)
        await client.stop()
        #expect(
            await allEvents(client).contains(
                .messageStatusChanged(messageIdHex: id, status: .failed(reason: "linkEventsLost"))))
    }

    @Test("a received message with the id of one of our own is dropped")
    func idCollision() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        _ = try await client.send(body: "mine")
        let ours = try ChatEnvelopeCodec.decode(Data(try #require(port.sent.first).payload)).messageId
        port.mailbox.append((1, Script.envelope(sequence: 1, content: .text("x"), id: ours)))
        client.pumpOnce()
        #expect(client.diagnostics().droppedEnvelopes == ["idCollision": 1])
        await client.stop()
    }

    @Test("the id of a shown message is never accepted again, however many follow")
    func shownIdsAreNotForgotten() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        func id(_ n: UInt64) -> Data { withUnsafeBytes(of: n.bigEndian) { Data(repeating: 0, count: 8) + Data($0) } }
        // More than the 4,096 ids that were once remembered.
        for n in 1...UInt64(4_200) {
            port.mailbox.append((n, Script.envelope(sequence: n, content: .text("x"), id: id(n))))
            client.pumpOnce()
        }
        port.mailbox.append((5_000, Script.envelope(sequence: 4_201, content: .text("again"), id: id(1))))
        client.pumpOnce()
        #expect(client.diagnostics().droppedEnvelopes == ["duplicate": 1])
        await client.stop()
    }
}
