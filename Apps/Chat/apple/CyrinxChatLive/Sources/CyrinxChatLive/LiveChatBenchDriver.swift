import CyrinxChatApp
import CyrinxChatKit
import Foundation

/// Bench automation for the live chat, shared by the apps (launch arguments) and the headless
/// `chat-live-peer`: once the model is connected it sends one message through `ChatModel.send`,
/// exactly as the composer does, then waits until that message is terminal and one message has
/// arrived (or the time runs out), and writes a JSON result: each message's envelope SHA-256 and
/// its delivery state at this end. Never message text.
///
/// Like the Android app's `LiveChatBench` it can then send a made-up contact card and a picture, each once
/// the one before has ended and `pauseSeconds` have passed, and wait for `expect` things to arrive. The
/// result's `timeline` has the times of each by this device's own clock, and its `signals` say when the
/// link's counts of sounds changed, to about 0.02 s.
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
        public var sendCard = false
        /// The bytes of a picture file, sent at `pictureSize`.
        public var sendPicture: Data?
        public var pictureSize = ChatPictureImages.Size.small
        /// Between the end of one step and the next.
        public var pauseSeconds: Double = 0
        /// Messages and pictures to wait for.
        public var expect = 1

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
    private let startedUnixMs = Int64(Date().timeIntervalSince1970 * 1_000)
    private var items: [Item] = []
    /// The steps taken so far, by the place of their item; nil for a step that was refused.
    private var taken: [String?] = []
    private var lastStepEnded = 0.0
    private var signals: [[Double]] = []
    /// Why the run ended early (the link never ran, or no audio moved), for the result.
    private var failure: String?
    private var lastHealth: LiveChatDiagnostics?
    private var discoveredAt: Double?
    private var connectingAt: Double?
    private var connectedAt: Double?
    /// The connection ended while this end was still running.
    private var disconnectedAt: Double?
    /// The peer of the last connection seen; stopping the link ends the connection.
    private var connectionPeer: String?

    private enum Step: String { case text, card, picture }

    /// What happened to one message or picture, in seconds since the bench began.
    private struct Item {
        let id: String
        let what: String
        let outgoing: Bool
        var asked: Double?
        var seen: Double?
        var ended: Double?
        var state: String
        var bytes: Int?

        var json: [String: Any] {
            [
                "id": id, "what": what, "direction": outgoing ? "outgoing" : "incoming",
                "asked_s": asked ?? NSNull(), "seen_s": seen ?? NSNull(), "ended_s": ended ?? NSNull(),
                "state": state, "bytes": bytes ?? NSNull(),
            ] as [String: Any]
        }
    }

    /// The link's counts of sounds.
    private static let signalNames = [
        "transmissions", "control_received", "self_frames_gated", "frames_received", "carrier_deferrals",
    ]

    /// Made up: whoever is in earshot can receive it.
    static let card = ChatContact(
        name: "Test Card", phones: ["+1 555 0100"], emails: ["test@example.com"],
        organization: "Example Company", webAddresses: ["https://example.com"])

    private var steps: [Step] {
        (options.sendText == nil ? [] : [.text]) + (options.sendCard ? [.card] : [])
            + (options.sendPicture == nil ? [] : [.picture])
    }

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
            if let why = health.audioProblem {
                failure = why
                say("sound stopped: \(why)")
                break
            }
            noteSignals(health.linkCounters)
            if case .connected = model.connection, taken.count < steps.count, lastStepHasEnded,
                taken.isEmpty || now - lastStepEnded >= options.pauseSeconds
            {
                await take(steps[taken.count])
            }
            if doneAt == nil && finished { doneAt = Date() }
            if let doneAt, Date().timeIntervalSince(doneAt) >= options.lingerSeconds { break }
            // Short beside the moment (150 ms) for which a device keeps its turn after a receipt.
            do { try await Task.sleep(for: .milliseconds(20)) } catch { break }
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

    private var now: Double { Date().timeIntervalSince(started) }

    /// Sends one thing as the person would, and notes the row that it made.
    private func take(_ step: Step) async {
        let asked = now
        let before = Set(items.map(\.id))
        switch step {
        case .text: await model.send(options.sendText ?? "")
        case .card: await model.send(content: .contact(Self.card))
        case .picture:
            if let picture = options.sendPicture, let recipient = model.pictureRecipient {
                await model.sendPicture(picture, size: options.pictureSize, to: recipient)
            }
        }
        observe()
        if let made = items.firstIndex(where: { $0.outgoing && !before.contains($0.id) }) {
            items[made].asked = asked
            taken.append(items[made].id)
        } else {
            say("\(step.rawValue) refused: \(model.composerError ?? "no row")")
            items.append(
                Item(
                    id: "refused \(taken.count + 1)", what: step.rawValue, outgoing: true, asked: asked,
                    ended: asked, state: "refused"))
            taken.append(nil)
            lastStepEnded = asked
        }
    }

    private var lastStepHasEnded: Bool {
        guard let last = taken.last, let id = last else { return true }
        guard let ended = items.first(where: { $0.id == id })?.ended else { return false }
        lastStepEnded = ended
        return true
    }

    private var arrived: Int {
        items.filter { !$0.outgoing && ($0.state == "delivered" || $0.state == "received") }.count
    }

    private var finished: Bool {
        taken.count == steps.count && lastStepHasEnded && arrived >= options.expect
    }

    private var succeeded: Bool {
        taken.count == steps.count && arrived >= options.expect
            && taken.allSatisfy { id in
                items.contains { $0.id == id && ($0.state == "delivered" || $0.state == "confirmed") }
            }
    }

    private func noteSignals(_ counters: [String: UInt64]) {
        // No counters: the link is gone.
        let counts = Self.signalNames.compactMap { counters[$0].map { Double($0) } }
        guard counts.count == Self.signalNames.count, signals.count < 5_000,
            signals.last.map({ Array($0.dropFirst()) }) != counts
        else { return }
        signals.append([now] + counts)
    }

    private func observe() {
        let now = self.now
        if let peer = client.diagnostics().connectionPeerIdHex { connectionPeer = peer }
        if discoveredAt == nil && !model.peers.isEmpty { discoveredAt = now }
        switch model.connection {
        case .connecting: if connectingAt == nil { connectingAt = now }
        case .connected, .degraded: if connectedAt == nil { connectedAt = now }
        case .disconnected: if connectedAt != nil && disconnectedAt == nil { disconnectedAt = now }
        }
        for message in model.messages {
            var what = "text"
            if case .contact = message.content { what = "card" }
            note(
                message.id.hexString, what, outgoing: message.direction == .outgoing,
                state: Self.statusName(message.status).0, ended: Self.isTerminal(message.status), now)
        }
        for row in model.pictures.rows {
            let (state, ended) = Self.pictureState(row.state)
            note(
                row.id, "picture", outgoing: row.direction == .outgoing, state: state, ended: ended, now,
                bytes: row.totalLength)
        }
    }

    private func note(
        _ id: String, _ what: String, outgoing: Bool, state: String, ended: Bool, _ now: Double,
        bytes: Int? = nil
    ) {
        var index = items.firstIndex { $0.id == id }
        if index == nil {
            items.append(Item(id: id, what: what, outgoing: outgoing, seen: now, state: state, bytes: bytes))
            index = items.count - 1
        }
        guard let index, items[index].ended == nil else { return }
        items[index].state = state
        if ended { items[index].ended = now }
    }

    private static func pictureState(_ state: ChatPictureExchange.Row.State) -> (String, Bool) {
        switch state {
        case .sending(let sending): return ("\(sending)", sending.isFinal)
        case .receiving, .checking: return ("\(state)", false)
        case .received, .refused, .abandoned: return ("\(state)", true)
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
            "end": label, "pass": pass, "sent_requested": !steps.isEmpty,
            "started_unix_ms": startedUnixMs, "elapsed_s": Date().timeIntervalSince(started),
            "discovered_s": discoveredAt ?? NSNull(), "connecting_s": connectingAt ?? NSNull(),
            "connected_s": connectedAt ?? NSNull(), "disconnected_s": disconnectedAt ?? NSNull(),
            "timeline": items.map(\.json),
            "signals": ["columns": ["t_s"] + Self.signalNames, "rows": signals],
            "audio_route": diagnostics.audioReport ?? NSNull(),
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
