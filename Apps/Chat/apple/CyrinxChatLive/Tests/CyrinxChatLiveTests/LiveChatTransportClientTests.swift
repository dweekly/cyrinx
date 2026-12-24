import CyrinxChatApp
import CyrinxChatKit
import CyrinxChatLive
import Foundation
import Testing

/// The live adapter driven by a scripted fake link: each link event sequence must give the chat
/// states CONTRACT.md defines, and nothing the link has not reported.
@Suite("LiveChatTransportClient over a scripted link")
struct LiveChatTransportClientTests {
    let peer = ChatPeer(id: Data([0xB1, 0xA2, 0xC3, 0xD4]), discoveredAtMs: 50)

    @Test("discovery and connection map to peerFound, connecting, connected")
    func discoveryAndConnect() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        #expect(client.connectionState == .connected)
        await client.stop()
        #expect(
            await allEvents(client) == [
                .peerFound(peer), .connectionChanged(.connecting), .connectionChanged(.connected),
                .connectionChanged(.disconnected(reason: "stopped")),
            ])
        #expect(port.stopCount == 1)
        #expect(port.shutDownCount == 1)
    }

    @Test("happy send: queued, transmitting, delivered only on a receipt whose hash matches")
    func sendReceiptConfirmed() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        let id = try await client.send(body: "hello")
        let (command, payload) = try #require(port.sent.first)
        let envelope = try ChatEnvelopeCodec.decode(Data(payload))
        #expect(envelope.body == "hello")
        #expect(envelope.sequence == 1)
        #expect(envelope.senderId == Data([0x11, 0x22, 0x33, 0x44]))
        port.events += [
            Script.outbound(command: command, state: LinkConstants.transferAccepted),
            Script.outbound(command: command, state: LinkConstants.transferRendering),
        ]
        client.pumpOnce()
        port.events += [
            Script.outbound(command: command, state: LinkConstants.transferRendered),
            Script.outbound(command: command, state: LinkConstants.transferAwaitingReceipt),
        ]
        client.pumpOnce()
        #expect(client.diagnostics().outbound.first?.status == "transmitting")
        port.events.append(
            Script.outbound(
                command: command, state: LinkConstants.transferTerminal,
                outcome: LinkConstants.outcomeReceiptConfirmed, sha256: Script.sha256(payload)))
        client.pumpOnce()
        await client.stop()
        let events = await allEvents(client)
        #expect(
            Array(events.dropFirst(3)) == [
                .messageStatusChanged(messageIdHex: id, status: .queued),
                .messageStatusChanged(messageIdHex: id, status: .transmitting),
                .messageStatusChanged(messageIdHex: id, status: .delivered),
                .connectionChanged(.disconnected(reason: "stopped")),
            ])
    }

    @Test("a contact card crosses in both directions; a bad one is refused before the link sees it")
    func contactCard() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        let card = ChatContent.contact(ChatContact(name: "Ada", phones: ["+1 555 0100"]))
        _ = try await client.send(content: card)
        let payload = try #require(port.sent.first).payload
        #expect(try ChatEnvelopeCodec.decode(Data(payload)).content == card)
        await #expect(throws: (any Error).self) {
            try await client.send(content: .contact(ChatContact(name: "")))
        }
        #expect(port.sent.count == 1)
        port.mailbox.append((1, Script.envelope(sequence: 1, content: card)))
        client.pumpOnce()
        await client.stop()
        let received = await allEvents(client).compactMap { kind -> ChatContent? in
            if case .messageReceived(let message) = kind { return message.content }
            return nil
        }
        #expect(received == [card])
    }

    @Test("a receipt for different bytes is not delivery")
    func receiptHashMismatch() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        let id = try await client.send(body: "hello")
        let command = try #require(port.sent.first).command
        port.events.append(
            Script.outbound(
                command: command, state: LinkConstants.transferTerminal,
                outcome: LinkConstants.outcomeReceiptConfirmed, sha256: [UInt8](repeating: 7, count: 32)))
        client.pumpOnce()
        await client.stop()
        #expect(
            await allEvents(client).contains(
                .messageStatusChanged(messageIdHex: id, status: .failed(reason: "integrity"))))
    }

    @Test(
        "link endings other than a confirmed receipt are failed with a reason",
        arguments: [
            (LinkConstants.outcomeFailed, UInt32(1), "noAcknowledgment"),
            (LinkConstants.outcomePartial, UInt32(1), "partial"),
            (LinkConstants.outcomeFailed, UInt32(3), "remoteIncomplete"),
            (LinkConstants.outcomeFailed, UInt32(4), "remoteRefused"),
            (LinkConstants.outcomeCancelled, UInt32(8), "cancelled"),
            (LinkConstants.outcomeFailed, UInt32(6), "transportFault"),
            (LinkConstants.outcomeFailed, UInt32(19), "noAcknowledgment"),
            (LinkConstants.outcomeFailed, UInt32(20), "connectionEnded"),
            (LinkConstants.outcomeFailed, UInt32(22), "remoteClose"),
            (LinkConstants.outcomeUnconfirmed, UInt32(19), "unconfirmed"),
            (LinkConstants.outcomeUnconfirmed, UInt32(20), "unconfirmed"),
        ])
    func failedOutcomes(outcome: UInt32, reason: UInt32, expected: String) async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        let id = try await client.send(body: "x")
        let command = try #require(port.sent.first).command
        port.events += [
            Script.outbound(command: command, state: LinkConstants.transferRendering),
            Script.outbound(
                command: command, state: LinkConstants.transferTerminal, outcome: outcome, reason: reason),
        ]
        client.pumpOnce()
        await client.stop()
        let events = await allEvents(client)
        #expect(events.contains(.messageStatusChanged(messageIdHex: id, status: .failed(reason: expected))))
        #expect(!events.contains(.messageStatusChanged(messageIdHex: id, status: .delivered)))
    }

    @Test("a send the link rejects (queue full) is failed; a full command queue throws")
    func queueFull() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        let id = try await client.send(body: "one")
        let command = try #require(port.sent.first).command
        port.events.append(Script.rejected(command: command, reason: 14))
        client.pumpOnce()
        port.sendOverride = .busy
        await #expect(throws: LiveChatTransportError.linkBusy) { try await client.send(body: "two") }
        await client.stop()
        #expect(
            await allEvents(client).contains(
                .messageStatusChanged(messageIdHex: id, status: .failed(reason: "queueFull"))))
    }

    @Test("cancel before the link admitted the send cancels its transfer once known")
    func cancelBeforeTransferKnown() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        let id = try await client.send(body: "cancel me")
        let command = try #require(port.sent.first).command
        await client.cancelSend(messageIdHex: id)
        #expect(port.cancels.isEmpty)
        port.events.append(
            Script.outbound(command: command, transfer: 9, state: LinkConstants.transferAccepted))
        client.pumpOnce()
        #expect(port.cancels == [9])
        port.events.append(
            Script.outbound(
                command: command, transfer: 9, state: LinkConstants.transferTerminal,
                outcome: LinkConstants.outcomeCancelled, reason: 7))
        client.pumpOnce()
        await client.stop()
        #expect(
            await allEvents(client).contains(
                .messageStatusChanged(messageIdHex: id, status: .failed(reason: "cancelled"))))
    }

    @Test("peer lost is reported; the link keeps its connection, so the state stays connected")
    func peerLost() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        port.events.append(Script.peerLost())
        client.pumpOnce()
        #expect(client.connectionState == .connected)
        await client.stop()
        #expect(await allEvents(client).contains(.peerLost(peerIdHex: Script.peerHex, reason: "peerExpired")))
    }

    @Test("a failed connection is disconnected with the link's reason, and its sends fail")
    func connectionFailed() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        let id = try await client.send(body: "x")
        let command = try #require(port.sent.first).command
        port.events += [
            Script.outbound(
                command: command, state: LinkConstants.transferTerminal, outcome: LinkConstants.outcomeFailed,
                reason: 1),
            Script.connection(LinkConstants.connectionFailed, reason: 1),
        ]
        client.pumpOnce()
        #expect(client.connectionState == .disconnected(reason: "timeout"))
        await #expect(throws: ChatSimulatedTransportError.notConnected) { try await client.send(body: "y") }
        await client.stop()
        let events = await allEvents(client)
        #expect(
            events.contains(
                .messageStatusChanged(messageIdHex: id, status: .failed(reason: "noAcknowledgment"))))
        // stop() does not repeat a disconnected state.
        #expect(events.last == .connectionChanged(.disconnected(reason: "timeout")))
    }

    @Test("command preconditions: unknown peer, not connected, connecting while the link elects")
    func preconditions() async throws {
        let port = ScriptedLinkPort()
        let client = makeClient(port)
        try await client.start()
        await #expect(throws: ChatSimulatedTransportError.unknownPeer) {
            try await client.connect(toPeer: Script.peerHex)
        }
        await #expect(throws: ChatSimulatedTransportError.notConnected) { try await client.send(body: "x") }
        port.events.append(Script.peerFound())
        client.pumpOnce()
        try await client.connect(toPeer: Script.peerHex)
        #expect(client.connectionState == .connecting)
        port.events.append(Script.connection(LinkConstants.connectionActive, peer: 0x0102_0304))
        client.pumpOnce()
        await #expect(throws: LiveChatTransportError.linkBusyWithAnotherPeer) {
            try await client.connect(toPeer: Script.peerHex)
        }
        // A message for the device that was connected before does not go to this one.
        await #expect(throws: LiveChatTransportError.linkBusyWithAnotherPeer) {
            try await client.send(content: .text("x"), onlyTo: Script.peerHex)
        }
        _ = try await client.send(content: .text("x"), onlyTo: "01020304")
        await client.stop()
        await #expect(throws: ChatSimulatedTransportError.terminal) { try await client.start() }
    }

    @Test("disconnect fails open sends, ends the connection, stops the link, then emits nothing")
    func disconnectIsTerminal() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        let first = try await client.send(body: "a")
        let second = try await client.send(body: "b")
        await client.disconnect()
        #expect(port.stopCount == 1)
        #expect(port.shutDownCount == 1)
        await #expect(throws: ChatSimulatedTransportError.terminal) { try await client.send(body: "c") }
        port.events.append(Script.peerLost())
        client.pumpOnce()
        await client.stop()
        #expect(port.shutDownCount == 1)
        let events = await allEvents(client)
        #expect(
            Array(events.suffix(3)) == [
                .messageStatusChanged(messageIdHex: first, status: .failed(reason: "disconnected")),
                .messageStatusChanged(messageIdHex: second, status: .failed(reason: "disconnected")),
                .connectionChanged(.disconnected(reason: "userInitiated")),
            ])
    }

    @Test("received envelopes: delivered once, in sequence, with gaps surfaced and stale ones dropped")
    func receivePath() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        let first = Script.envelope(sequence: 1, body: "one", id: 1)
        port.mailbox += [(1, first), (2, first), (3, Script.envelope(sequence: 4, body: "four", id: 4))]
        port.mailbox.append((4, Script.envelope(sequence: 2, body: "late", id: 2)))
        port.mailbox.append((5, Script.envelope(sequence: 5000, body: "jump", id: 5)))
        client.pumpOnce()
        #expect(port.mailbox.isEmpty)
        let diagnostics = client.diagnostics()
        #expect(diagnostics.droppedEnvelopes == ["duplicate": 1, "staleSequence": 1, "sequenceJump": 1])
        await client.stop()
        let received = await allEvents(client).compactMap { kind -> String? in
            switch kind {
            case .messageReceived(let message): return "\(message.sequence):\(message.body)"
            case .messageGap(let from, let to): return "gap \(from)-\(to)"
            default: return nil
            }
        }
        #expect(received == ["1:one", "gap 2-3", "4:four"])
    }

    @Test("an envelope from anyone but the connected peer is dropped")
    func senderMismatch() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        port.mailbox.append((1, Script.envelope(from: 0xDEAD_BEEF, sequence: 1, body: "spoof")))
        client.pumpOnce()
        #expect(client.diagnostics().droppedEnvelopes == ["senderMismatch": 1])
        await client.stop()
        #expect(!(await allEvents(client)).contains { if case .messageReceived = $0 { true } else { false } })
    }

    /// The happyPair model projection (fixtures/model-traces/happyPair.jsonl) without its
    /// linkBudgetChanged line, which the live link cannot supply.
    @Test("ChatModel over the live adapter projects the contract's happyPair states")
    @MainActor
    func modelProjection() async throws {
        let port = ScriptedLinkPort()
        let client = makeClient(port)
        let model = ChatModel(transport: client, now: { 0 })
        let recorder = ChatModelTraceRecorder()
        model.traceRecorder = recorder
        try await client.start()
        port.events += [
            Script.peerFound(), Script.connection(LinkConstants.connectionEstablishing),
            Script.connection(LinkConstants.connectionActive),
        ]
        client.pumpOnce()
        await model.consumeExactly(3)
        await model.send("hello")
        await model.consumeExactly(1)
        let (command, payload) = try #require(port.sent.first)
        port.events += [
            Script.outbound(command: command, state: LinkConstants.transferAccepted),
            Script.outbound(command: command, state: LinkConstants.transferRendering),
            Script.outbound(
                command: command, state: LinkConstants.transferTerminal,
                outcome: LinkConstants.outcomeReceiptConfirmed, sha256: Script.sha256(payload)),
        ]
        client.pumpOnce()
        await model.consumeExactly(2)
        let golden = try String(contentsOf: Self.fixture("model-traces/happyPair.jsonl"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        func projection(_ line: String) throws -> String {
            let object = try #require(
                try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            let messages = (object["messages"] as? [[String: Any]] ?? []).map {
                "\($0["direction"]!)/\($0["sequence"]!)/\($0["status"]!)"
            }
            return "\(object["connection"]!) \(messages) peers=\((object["peers"] as? [String])?.count ?? -1)"
                + " banner=\(object["banner"] is NSNull)"
        }
        let expected = try golden.filter { !$0.contains("\"eventSeq\": 3,") }.map(projection)
        #expect(try recorder.lines.map(projection) == expected)
        await client.stop()
    }

    static func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/\(name)")
    }
}
