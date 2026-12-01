import CyrinxChatApp
import CyrinxChatKit
import Foundation

/// Bench automation for the live chat, shared by the Mac app (launch arguments) and the headless
/// `chat-live-peer`: once the model is connected it sends one message through `ChatModel.send`,
/// exactly as the composer does, then waits until that message is terminal and one message has
/// arrived (or the time runs out), and writes a JSON result: each message's envelope SHA-256 and
/// its delivery state at this end. Never message text.
@MainActor
public final class LiveChatBenchDriver {
    public struct Options: Sendable {
        public var sendText: String?
        public var resultPath: String?
        public var seconds: Double
        public var lingerSeconds: Double

        public init(sendText: String?, resultPath: String?, seconds: Double = 150, lingerSeconds: Double = 15)
        {
            self.sendText = sendText
            self.resultPath = resultPath
            self.seconds = seconds
            self.lingerSeconds = lingerSeconds
        }
    }

    private let model: ChatModel
    private let client: LiveChatTransportClient
    private let options: Options
    private let label: String
    private let started = Date()
    private var sent = false
    private var discoveredAt: Double?
    private var connectingAt: Double?
    private var connectedAt: Double?
    /// The peer of the last connection seen; stopping the link ends the connection.
    private var connectionPeer: String?

    public init(model: ChatModel, client: LiveChatTransportClient, options: Options, label: String) {
        self.model = model
        self.client = client
        self.options = options
        self.label = label
    }

    /// Runs until done or out of time, then stops the transport (through the model) and writes the
    /// result. Returns true when this end's message was delivered and one message arrived.
    public func run() async -> Bool {
        var doneAt: Date?
        while Date().timeIntervalSince(started) < options.seconds {
            observe()
            if !sent, case .connected = model.connection, let text = options.sendText {
                sent = true
                await model.send(text)
            }
            if doneAt == nil && finished { doneAt = Date() }
            if let doneAt, Date().timeIntervalSince(doneAt) >= options.lingerSeconds { break }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
        }
        // Cancelled by the owner: stop the transport, but publish nothing.
        if Task.isCancelled {
            await model.teardown()
            return false
        }
        observe()
        await model.teardown()
        // A run whose requested result could not be written must not report success: the file
        // at that path, if any, is an earlier run's.
        let written = writeResult(pass: succeeded)
        return succeeded && written
    }

    private var outgoingMessages: [ChatMessage] { model.messages.filter { $0.direction == .outgoing } }
    private var incomingMessages: [ChatMessage] { model.messages.filter { $0.direction == .incoming } }

    private var finished: Bool {
        let sendDone =
            options.sendText == nil
            || (sent && outgoingMessages.allSatisfy { Self.isTerminal($0.status) }
                && !outgoingMessages.isEmpty)
        return sendDone && !incomingMessages.isEmpty
    }

    private var succeeded: Bool {
        let sendOK = options.sendText == nil || outgoingMessages.contains { $0.status == .delivered }
        return sendOK && !incomingMessages.isEmpty
    }

    private func observe() {
        let now = Date().timeIntervalSince(started)
        if let peer = client.diagnostics().connectionPeerIdHex { connectionPeer = peer }
        if discoveredAt == nil && !model.peers.isEmpty { discoveredAt = now }
        switch model.connection {
        case .connecting: if connectingAt == nil { connectingAt = now }
        case .connected, .degraded: if connectedAt == nil { connectedAt = now }
        case .disconnected: break
        }
    }

    private static func isTerminal(_ status: ChatMessageDisplayStatus) -> Bool {
        switch status {
        case .delivered, .failed: return true
        case .queued, .transmitting: return false
        }
    }

    private static func statusName(_ status: ChatMessageDisplayStatus) -> (String, String?) {
        switch status {
        case .queued: return ("queued", nil)
        case .transmitting: return ("transmitting", nil)
        case .delivered: return ("delivered", nil)
        case .failed(let reason): return ("failed", reason)
        }
    }

    /// True when written, or when no result was requested.
    private func writeResult(pass: Bool) -> Bool {
        guard let path = options.resultPath else { return true }
        let diagnostics = client.diagnostics()
        func row(_ message: ChatMessage) -> [String: Any] {
            let idHex = message.id.map { String(format: "%02x", $0) }.joined()
            let (status, reason) = Self.statusName(message.status)
            var out: [String: Any] = [
                "direction": message.direction == .outgoing ? "outgoing" : "incoming",
                "message_id": idHex, "sequence": message.sequence, "status": status,
                "failure_reason": reason ?? NSNull(),
            ]
            if let record = diagnostics.outbound.first(where: { $0.messageIdHex == idHex }) {
                out["envelope_sha256"] = record.envelopeSHA256
                out["envelope_bytes"] = record.envelopeBytes
                out["link_outcome"] = record.linkOutcome ?? NSNull()
                out["link_transfer"] = record.linkTransfer
            }
            if let record = diagnostics.inbound.first(where: { $0.messageIdHex == idHex }) {
                out["envelope_sha256"] = record.envelopeSHA256
                out["envelope_bytes"] = record.envelopeBytes
                out["sender_id"] = record.senderIdHex
                out["link_transfer"] = record.linkTransfer
            }
            return out
        }
        let result: [String: Any] = [
            "end": label, "pass": pass, "sent_requested": options.sendText != nil,
            "elapsed_s": Date().timeIntervalSince(started),
            "discovered_s": discoveredAt ?? NSNull(), "connecting_s": connectingAt ?? NSNull(),
            "connected_s": connectedAt ?? NSNull(),
            "local_wire_id": diagnostics.localWireIdHex ?? NSNull(),
            "connection_peer": connectionPeer ?? NSNull(),
            "messages": model.messages.map(row),
            "message_gaps": model.messageGaps,
            "dropped_envelopes": diagnostics.droppedEnvelopes,
            "inbound_transfers_lost": diagnostics.inboundTransfersLost,
            "link_events_lost": diagnostics.linkEventsLost,
            "banner": model.banner.map { _ in "present" } ?? NSNull(),
        ]
        do {
            let data = try JSONSerialization.data(
                withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
            // A result from an earlier run must not pass for this one: never overwrite.
            try data.write(to: URL(fileURLWithPath: path), options: [.withoutOverwriting])
            return true
        } catch {
            FileHandle.standardError.write(Data("chat bench: cannot write the result: \(error)\n".utf8))
            return false
        }
    }
}
