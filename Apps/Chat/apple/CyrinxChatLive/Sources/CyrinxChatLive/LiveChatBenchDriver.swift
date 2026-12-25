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
        /// How long to keep the link running after this end is done. The session engine
        /// acknowledges a received message in this end's next turn, so stopping sooner makes the
        /// peer report a delivered message as failed (issue #205); 45 s covers one turn lease plus
        /// latency for profiles 12 and 14.
        public var lingerSeconds: Double
        /// How long the link may take to be running with audio flowing before the run fails.
        public var startupSeconds: Double = 15

        public init(sendText: String?, resultPath: String?, seconds: Double = 150, lingerSeconds: Double = 45)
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
    /// Why the run ended early (the link never ran, or no audio moved), for the result.
    private var failure: String?
    private var lastHealth: LiveChatDiagnostics?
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
        var lastReport = Date.distantPast
        while Date().timeIntervalSince(started) < options.seconds {
            observe()
            let health = client.diagnostics()
            if Date().timeIntervalSince(lastReport) >= 5 {
                lastReport = Date()
                say("link " + Self.healthLine(health))
            }
            if failure == nil,
                let why = Self.startFailure(
                    health, elapsed: Date().timeIntervalSince(started),
                    grace: options.startupSeconds)
            {
                failure = why
                say("link did not start: \(why)")
                break
            }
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
        lastHealth = client.diagnostics()
        await model.teardown()
        // A run whose requested result could not be written must not report success: the file
        // at that path, if any, is an earlier run's.
        let pass = succeeded && failure == nil
        let written = writeResult(pass: pass)
        return pass && written
    }

    private func say(_ line: String) {
        print("chat bench [\(label)] t=\(Int(Date().timeIntervalSince(started)))s " + line)
        fflush(stdout)
    }

    public static func healthLine(_ d: LiveChatDiagnostics) -> String {
        let c = d.linkCounters
        return "lifecycle=\(d.linkLifecycle) captured=\(c["captured_samples"] ?? 0) "
            + "rendered=\(c["rendered_samples"] ?? 0) tx=\(c["transmissions"] ?? 0) "
            + "rx_frames=\(c["frames_received"] ?? 0) unparsed=\(c["frames_unparsed"] ?? 0) "
            + "deferrals=\(c["carrier_deferrals"] ?? 0) overflows=\(c["receiver_overflows"] ?? 0) "
            + "peers=\(d.peersHeard) peer=\(d.connectionPeerIdHex ?? "-")"
    }

    /// A reason the link is not usable, once the startup grace has passed; nil while healthy.
    /// Lifecycle 2 is running (`cyrinx_session_lifecycle_t`).
    public static func startFailure(_ d: LiveChatDiagnostics, elapsed: Double, grace: Double) -> String? {
        guard d.startRequested else { return elapsed >= grace ? "start never requested" : nil }
        if d.linkLifecycle == LinkConstants.lifecycleFailed || !d.linkRejections.isEmpty {
            return "link failed: lifecycle \(d.linkLifecycle) reason \(d.linkLifecycleReason ?? "-") "
                + "rejections \(d.linkRejections)"
        }
        guard elapsed >= grace else { return nil }
        let c = d.linkCounters
        if d.linkLifecycle != 2 {
            return "link not running after \(Int(grace)) s: lifecycle \(d.linkLifecycle) "
                + "reason \(d.linkLifecycleReason ?? "-")"
        }
        if (c["captured_samples"] ?? 0) == 0 { return "no capture audio reached the link" }
        if (c["rendered_samples"] ?? 0) == 0 { return "the link rendered no audio" }
        if (c["transmissions"] ?? 0) == 0 && elapsed >= grace + 30 { return "the link transmitted nothing" }
        // Beacons come every 2 to 8 s; discovery over the air took about 16 s with the older, longer ones.
        if d.peersHeard == 0 && d.connectionPeerIdHex == nil && elapsed >= grace + 60 {
            return "no peer heard in \(Int(elapsed)) s: tx \(c["transmissions"] ?? 0), frames received "
                + "\(c["frames_received"] ?? 0), unparsed \(c["frames_unparsed"] ?? 0)"
        }
        return nil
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
            "failure": failure ?? NSNull(),
            "link_start_requested": lastHealth?.startRequested ?? false,
            "link_lifecycle": lastHealth.map { Int($0.linkLifecycle) } ?? NSNull(),
            "link_lifecycle_reason": lastHealth?.linkLifecycleReason ?? NSNull(),
            "link_rejections": lastHealth?.linkRejections ?? [],
            "link_counters": (lastHealth?.linkCounters ?? [:]).mapValues { NSNumber(value: $0) },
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
