import CCyrinx
import CryptoKit
import CyrinxChatApp
import CyrinxChatKit
import CyrinxChatLive
import CyrinxChatLiveLink
import Foundation
import Testing

/// Real C links, no sound: two `LiveChatTransportClient`s over `JoinedLinkPair` exchange chat
/// envelopes both ways with receipts. Simulation only; not over-the-air evidence.
@Suite("Live chat over two joined C links (no audio)", .serialized)
struct JoinedLinkChatTests {
    @Test("the mirrored constants equal cyrinx_link.h")
    func constants() {
        #expect(LinkConstants.eventLifecycle == CYRINX_LINK_EVENT_LIFECYCLE)
        #expect(LinkConstants.eventPeerFound == CYRINX_LINK_EVENT_PEER_FOUND)
        #expect(LinkConstants.eventPeerLost == CYRINX_LINK_EVENT_PEER_LOST)
        #expect(LinkConstants.eventConnection == CYRINX_LINK_EVENT_CONNECTION)
        #expect(LinkConstants.eventTransfer == CYRINX_LINK_EVENT_TRANSFER)
        #expect(LinkConstants.eventCommandRejected == CYRINX_LINK_EVENT_COMMAND_REJECTED)
        #expect(LinkConstants.eventEventsLost == CYRINX_LINK_EVENT_EVENTS_LOST)
        #expect(LinkConstants.connectionEstablishing == CYRINX_LINK_CONNECTION_ESTABLISHING)
        #expect(LinkConstants.reasonNotConnected == CYRINX_LINK_REASON_NOT_CONNECTED)
        #expect(LinkConstants.connectionActive == CYRINX_LINK_CONNECTION_ACTIVE)
        #expect(LinkConstants.connectionClosed == CYRINX_LINK_CONNECTION_CLOSED)
        #expect(LinkConstants.connectionFailed == CYRINX_LINK_CONNECTION_FAILED)
        #expect(LinkConstants.directionOutbound == CYRINX_LINK_DIRECTION_OUTBOUND)
        #expect(LinkConstants.directionInbound == CYRINX_LINK_DIRECTION_INBOUND)
        #expect(LinkConstants.transferAccepted == CYRINX_LINK_TRANSFER_ACCEPTED)
        #expect(LinkConstants.transferRendering == CYRINX_LINK_TRANSFER_RENDERING)
        #expect(LinkConstants.transferRendered == CYRINX_LINK_TRANSFER_RENDERED)
        #expect(LinkConstants.transferAwaitingReceipt == CYRINX_LINK_TRANSFER_AWAITING_RECEIPT)
        #expect(LinkConstants.transferReceiving == CYRINX_LINK_TRANSFER_RECEIVING)
        #expect(LinkConstants.transferTerminal == CYRINX_LINK_TRANSFER_TERMINAL)
        #expect(LinkConstants.outcomeBestEffortComplete == CYRINX_LINK_OUTCOME_BEST_EFFORT_COMPLETE)
        #expect(LinkConstants.outcomeReceiptConfirmed == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED)
        #expect(LinkConstants.outcomeReceived == CYRINX_LINK_OUTCOME_RECEIVED)
        #expect(LinkConstants.outcomePartial == CYRINX_LINK_OUTCOME_PARTIAL)
        #expect(LinkConstants.outcomeFailed == CYRINX_LINK_OUTCOME_FAILED)
        #expect(LinkConstants.outcomeCancelled == CYRINX_LINK_OUTCOME_CANCELLED)
        #expect(LinkConstants.outcomeUnconfirmed == CYRINX_LINK_OUTCOME_UNCONFIRMED)
        #expect(LinkConstants.lifecycleStopped == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue)
        #expect(LinkConstants.lifecycleFailed == CYRINX_SESSION_LIFECYCLE_FAILED.rawValue)
        #expect(LinkConstants.reasonName(CYRINX_LINK_REASON_TIMEOUT) == "timeout")
        #expect(LinkConstants.reasonName(CYRINX_LINK_REASON_QUEUE_FULL) == "queueFull")
        #expect(LinkConstants.reasonName(CYRINX_LINK_REASON_RENDER_FAILED) == "renderFailed")
        #expect(LinkConstants.sessionReasonName(CYRINX_SESSION_REASON_PEER_EXPIRED.rawValue) == "peerExpired")
    }

    @Test(
        "an envelope each way, delivered with receipts, hashes equal at both ends", .timeLimit(.minutes(3)),
        arguments: [
            (ChatLinkProfiles.mac, ChatLinkProfiles.phone), (.mac, .mac), (.phone, .phone),
        ])
    func exchange(ends: (ChatLinkProfiles, ChatLinkProfiles)) async throws {
        let pair = try JoinedLinkPair(seed: 3, a: ends.0, b: ends.1)
        let a = LiveChatTransportClient(port: pair.a, pumpInterval: nil)
        let b = LiveChatTransportClient(port: pair.b, pumpInterval: nil)
        try await a.start()
        try await b.start()
        pair.start {
            a.pumpOnce()
            b.pumpOnce()
        }

        let connected = await waitFor(seconds: 60) {
            a.connectionState == .connected && b.connectionState == .connected
        }
        try #require(connected, "both ends connected")
        let idA = try await a.send(body: "hello from A \u{1B}[31m")
        let idB = try await b.send(body: "hello from B")
        let done = await waitFor(seconds: 120) {
            let da = a.diagnostics()
            let db = b.diagnostics()
            return da.outbound.allSatisfy { $0.status != "queued" && $0.status != "transmitting" }
                && db.outbound.allSatisfy { $0.status != "queued" && $0.status != "transmitting" }
                && !da.inbound.isEmpty && !db.inbound.isEmpty
        }
        let da = a.diagnostics()
        let db = b.diagnostics()
        await a.stop()
        let told = await waitFor(seconds: 60) { b.connectionState == .disconnected(reason: "remoteClose") }
        await b.stop()
        pair.stop()
        #expect(told, "the other end learns that this one ended")
        try #require(done, "both messages ended and both arrived")
        #expect(da.outbound.map(\.status) == ["delivered"])
        #expect(db.outbound.map(\.status) == ["delivered"])
        #expect(da.outbound.first?.messageIdHex == idA)
        #expect(db.outbound.first?.messageIdHex == idB)
        #expect(db.inbound.map(\.envelopeSHA256) == da.outbound.map(\.envelopeSHA256))
        #expect(da.inbound.map(\.envelopeSHA256) == db.outbound.map(\.envelopeSHA256))
        #expect(da.droppedEnvelopes.isEmpty && db.droppedEnvelopes.isEmpty)

        let receivedByB = await bodies(b)
        let receivedByA = await bodies(a)
        #expect(receivedByB == ["hello from A \u{1B}[31m"])
        #expect(receivedByA == ["hello from B"])
    }

    @Test("a picture crosses the links in parts and both apps agree on it", .timeLimit(.minutes(3)))
    @MainActor
    func picture() async throws {
        let pair = try JoinedLinkPair(seed: 5)
        let a = LiveChatTransportClient(port: pair.a, pumpInterval: nil)
        let b = LiveChatTransportClient(port: pair.b, pumpInterval: nil)
        // The fixture is padded, so only the form check and the digest look at it here.
        let modelA = ChatModel(transport: a, canDecodePicture: { _ in true })
        let modelB = ChatModel(transport: b, canDecodePicture: { _ in true })
        modelA.start()
        modelB.start()
        try await a.start()
        try await b.start()
        pair.start {
            a.pumpOnce()
            b.pumpOnce()
        }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../fixtures/picture-16x12.jpg").standardized
        let jpeg = try Data(contentsOf: fixture)
        // One full part of a Mac and a short one.
        let data = jpeg.dropLast(2) + Data(repeating: 0x55, count: 32_000) + jpeg.suffix(2)
        let picture = ChatPicture(
            id: Data(repeating: 9, count: 16), digest: Data(SHA256.hash(data: data)), width: 16, height: 12, data: data)
        let deadline = Date().addingTimeInterval(150)
        while modelA.pictureRecipient == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        modelA.sendPicture(picture, to: try #require(modelA.pictureRecipient))
        while modelA.pictures.rows[0].state != .sending(.confirmed), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(modelA.pictures.rows[0].state == .sending(.confirmed))
        #expect(modelB.pictures.rows.map(\.state) == [.received])
        #expect(modelB.pictures.rows.first?.picture == picture)
        #expect(modelA.messages.isEmpty && modelB.messages.isEmpty)
        await modelA.teardown()
        await modelB.teardown()
        pair.stop()
    }

    private func bodies(_ client: LiveChatTransportClient) async -> [String] {
        var out: [String] = []
        for await event in client.events {
            if case .messageReceived(let message) = event.kind { out.append(message.body) }
        }
        return out
    }

    /// Polls `condition` until true or the wall-clock budget runs out; returns the last result so a
    /// timeout fails the caller's `#require`.
    private func waitFor(seconds: Double, _ condition: @escaping @Sendable () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }
}
