import CryptoKit
import CyrinxChatKit
import Foundation

/// Errors of the live adapter that the contract's transport-misuse cases
/// (`ChatSimulatedTransportError`) do not cover.
public enum LiveChatTransportError: Error, Equatable, Sendable, LocalizedError {
    /// The link's command queue is full; nothing was sent.
    case linkBusy
    /// The link refused the command outright (status from `cyrinx_link.h`).
    case linkRefused(status: Int32)
    /// The encoded envelope is larger than the link's `max_message_bytes`.
    case envelopeTooLarge(bytes: Int, limit: Int)
    /// The link is connected (or connecting) to a different peer; it holds one connection at a
    /// time and elects its peer itself.
    case linkBusyWithAnotherPeer

    public var errorDescription: String? {
        switch self {
        case .linkBusy: return "The link is busy. Try again in a moment."
        case .linkRefused: return "The link refused the message."
        case .envelopeTooLarge: return "Message too large for the link."
        case .linkBusyWithAnotherPeer: return "A different device is connected now."
        }
    }
}

/// What the adapter knows about each message, for the diagnostics sheet and the bench result.
/// Holds hashes and states, never message text.
public struct LiveChatDiagnostics: Equatable, Sendable {
    public struct Outbound: Equatable, Sendable {
        public var messageIdHex: String
        public var sequence: UInt64
        public var envelopeSHA256: String
        public var envelopeBytes: Int
        public var status: String
        public var failureReason: String?
        public var linkTransfer: UInt64
        public var linkOutcome: String?
    }

    public struct Inbound: Equatable, Sendable {
        public var messageIdHex: String
        public var sequence: UInt64
        public var senderIdHex: String
        public var envelopeSHA256: String
        public var envelopeBytes: Int
        public var linkTransfer: UInt64
    }

    public init() {}

    public var outbound: [Outbound] = []
    public var inbound: [Inbound] = []
    public var localWireIdHex: String?
    public var connectionPeerIdHex: String?
    /// Received link messages that were not delivered to the chat, by cause.
    public var droppedEnvelopes: [String: Int] = [:]
    /// Inbound link transfers that ended without a message (partial, failed, cancelled).
    public var inboundTransfersLost = 0
    /// Link events lost to its full event queue (`events-lost`).
    public var linkEventsLost: UInt64 = 0
    public var linkLifecycle: UInt32 = 0
    /// The session reason of the last lifecycle event (why it stopped or failed).
    public var linkLifecycleReason: String?
    /// Commands the link refused that were not sends (start, stop, cancel), with the reason.
    public var linkRejections: [String] = []
    /// The link's snapshot counters (`LinkPort.counters`), while the link exists.
    public var linkCounters: [String: UInt64] = [:]
    /// False until `start()` asked the link to start.
    public var startRequested = false
    /// Peers the link has reported and not lost.
    public var peersHeard = 0
    /// `LinkPort.audioReport`, and what `LinkPort.audioProblem` ended the session with.
    public var audioReport: String?
    public var audioProblem: String?
}

/// `ChatTransportClient` over the C live link (`cyrinx_link.h`, through a `LinkPort`).
///
/// Mapping (Apps/Chat/LIVE.md has the full table):
/// - peers: link `peer-found` / `peer-lost` become `peerFound` / `peerLost`; a peer's id is its
///   4-byte link wire id, big-endian, which is also the `senderId` of the envelopes it sends.
/// - connection: the link elects roles and connects on its own once it hears a peer.
///   `establishing` becomes `connecting`, `active` becomes `connected`, `closed` and `failed`
///   become `disconnected(reason)`. `connect(toPeer:)` only accepts a discovered peer and shows
///   `connecting` while the link works; it cannot steer the link to a different peer.
/// - outgoing messages: `send` encodes an envelope and queues it on the link (`queued`); the
///   first rendered sample is `transmitting`; only the peer's receipt confirming every fragment,
///   with the link's SHA-256 equal to the envelope's, is `delivered`. Every other ending is
///   `failed(reason)`: no receipt in time is `noAcknowledgment`, some fragments lost `partial`.
/// - incoming messages: each complete message claimed from the link's mailbox is decoded as an
///   envelope. Anything that is not a valid envelope from the connected peer, a repeated message
///   id or an older sequence is dropped and counted, never shown.
/// - no `degraded` and no `linkBudgetChanged`: the link reports no link quality.
///
/// Threads: every link call and every state change happens under one lock. `pumpOnce()` services
/// the link; with `pumpInterval` set, `start()` runs it on a background task. Peer-supplied text
/// reaches only `ChatMessage.content`; this type never logs or prints it.
public final class LiveChatTransportClient: ChatTransportClient, @unchecked Sendable {
    public let events: AsyncStream<ChatEvent>

    private let lock = NSLock()
    private let port: LinkPort
    private let continuation: AsyncStream<ChatEvent>.Continuation
    private let pumpInterval: Duration?
    private let stopTimeout: Duration
    private let goodbyeTimeout: Duration
    private let nowWallClockMs: @Sendable () -> Int64
    private let randomBytes: @Sendable (Int) -> [UInt8]

    // All below: guarded by `lock`.
    private var nextEventSeq: UInt64 = 0
    private var started = false
    private var terminal = false
    private var finished = false
    private var failureShown = false
    private var portShutDown = false
    private var pumpTask: Task<Void, Never>?
    private var connection: ChatConnectionState = .disconnected(reason: nil)
    private var localWireId: UInt32?
    private var connectionPeer: UInt32?
    private var peers: [UInt32: ChatPeer] = [:]
    private var presentPeers: Set<UInt32> = []
    private var nextSequence: UInt64 = 1
    /// The link connection the current sequence scope belongs to (ENVELOPE.md: sequences are
    /// scoped to one connection).
    private var scopeConnection: UInt64?
    private var stopAccepted = false
    /// The session has ended here, and the other device is still to be told: for `goodbyeTimeout` at most.
    private var goodbye = false
    private var goodbyeAccepted = false
    private var outgoing: [Outgoing] = []
    /// The ids of every message shown. Never forgotten: a repeat would make two rows with one key.
    private var deliveredIds: Set<Data> = []
    /// By connection. Earlier ones are kept for messages that are still to be reported.
    private var lastDeliveredSequence: [UInt64: UInt64] = [:]
    private var diagnosticsState = LiveChatDiagnostics()

    private struct Outgoing {
        var idHex: String
        var command: UInt64
        var transfer: UInt64 = 0
        var sha256: [UInt8]
        var sequence: UInt64
        var bytes: Int
        var status: ChatMessageDisplayStatus = .queued
        var cancelRequested = false
        /// The link accepted the cancel command; until then it is retried after every service.
        var cancelQueued = false
        var linkOutcome: String?

        var isTerminal: Bool {
            switch status {
            case .delivered, .failed: return true
            case .queued, .transmitting: return false
            }
        }
    }

    /// The largest forward jump in a sender's sequence that is accepted (and shown as a gap).
    static let maxSequenceJump: UInt64 = 1024

    public init(
        port: LinkPort,
        pumpInterval: Duration? = .milliseconds(10),
        stopTimeout: Duration = .seconds(10),
        goodbyeTimeout: Duration = .seconds(8),
        nowWallClockMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) },
        randomBytes: @escaping @Sendable (Int) -> [UInt8] = { count in
            var generator = SystemRandomNumberGenerator()
            return (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
        }
    ) {
        self.port = port
        self.pumpInterval = pumpInterval
        self.stopTimeout = stopTimeout
        self.goodbyeTimeout = goodbyeTimeout
        self.nowWallClockMs = nowWallClockMs
        self.randomBytes = randomBytes
        var captured: AsyncStream<ChatEvent>.Continuation?
        events = AsyncStream(bufferingPolicy: .bufferingNewest(512)) { captured = $0 }
        continuation = captured!
    }

    // MARK: - ChatTransportClient

    public func start() async throws {
        let launchPump: Bool = try lock.withLock {
            if terminal { throw ChatSimulatedTransportError.terminal }
            if started { return false }
            guard port.start() else { throw LiveChatTransportError.linkBusy }
            started = true
            diagnosticsState.startRequested = true
            return pumpInterval != nil
        }
        if launchPump, let interval = pumpInterval {
            let task = Task.detached { [weak self] in
                while !Task.isCancelled {
                    guard let self, self.pumpOnce() else { return }
                    try? await Task.sleep(for: interval)
                }
            }
            lock.withLock { pumpTask = task }
        }
    }

    public func stop() async {
        let alreadyTerminal: Bool = lock.withLock {
            if finished { return true }
            if !terminal { terminate(statusReason: "stopped", connectionReason: "stopped") }
            return false
        }
        if alreadyTerminal { return }
        await drained()
        lock.withLock {
            finished = true
            pumpTask?.cancel()
            pumpTask = nil
            continuation.finish()
        }
    }

    public func connect(toPeer idHex: String) async throws {
        try lock.withLock {
            if terminal { throw ChatSimulatedTransportError.terminal }
            guard let wire = Self.wireId(fromHex: idHex), peers[wire] != nil else {
                throw ChatSimulatedTransportError.unknownPeer
            }
            if let current = connectionPeer {
                if current != wire { throw LiveChatTransportError.linkBusyWithAnotherPeer }
                return  // the link is already connecting or connected to it
            }
            // The link elects and connects by itself when it next hears the peer's beacon.
            if case .disconnected = connection {
                setConnection(.connecting)
            }
        }
    }

    public func disconnect() async {
        let needsDrain: Bool = lock.withLock {
            if terminal { return false }
            terminate(statusReason: "disconnected", connectionReason: "userInitiated")
            return true
        }
        if needsDrain { await drained() }
    }

    public func send(content: ChatContent) async throws -> String {
        try enqueue(content, onlyTo: nil)
    }

    public func send(content: ChatContent, onlyTo peerIdHex: String) async throws -> String {
        try enqueue(content, onlyTo: peerIdHex)
    }

    private func enqueue(_ content: ChatContent, onlyTo peerIdHex: String?) throws -> String {
        try lock.withLock {
            if terminal { throw ChatSimulatedTransportError.terminal }
            switch connection {
            case .connected, .degraded: break
            case .disconnected, .connecting: throw ChatSimulatedTransportError.notConnected
            }
            if let peerIdHex, connectionPeer != Self.wireId(fromHex: peerIdHex) {
                throw LiveChatTransportError.linkBusyWithAnotherPeer
            }
            guard let localWireId, let scopeConnection else { throw ChatSimulatedTransportError.notConnected }
            let messageId = Data(randomBytes(ChatEnvelope.messageIdLength))
            let envelope = ChatEnvelope(
                messageId: messageId, senderId: Self.wireBytes(localWireId), sequence: nextSequence,
                content: content)
            let encoded = [UInt8](try ChatEnvelopeCodec.encode(envelope))
            guard encoded.count <= port.maxMessageBytes else {
                throw LiveChatTransportError.envelopeTooLarge(
                    bytes: encoded.count, limit: port.maxMessageBytes)
            }
            // Its sequence number holds for this connection only, so it must not go out on a later one.
            switch port.send(encoded, on: scopeConnection) {
            case .accepted(let command):
                let idHex = Self.hex(messageId)
                outgoing.append(
                    Outgoing(
                        idHex: idHex, command: command, sha256: Self.sha256(encoded), sequence: nextSequence,
                        bytes: encoded.count))
                nextSequence += 1
                emit(.messageStatusChanged(messageIdHex: idHex, status: .queued))
                return idHex
            case .busy:
                throw LiveChatTransportError.linkBusy
            case .refused(let status):
                throw LiveChatTransportError.linkRefused(status: status)
            }
        }
    }

    public func cancelSend(messageIdHex: String) async {
        lock.withLock {
            guard !terminal, let index = outgoing.firstIndex(where: { $0.idHex == messageIdHex }),
                !outgoing[index].isTerminal
            else { return }
            outgoing[index].cancelRequested = true
            if outgoing[index].transfer != 0 {
                outgoing[index].cancelQueued = port.cancel(transfer: outgoing[index].transfer)
            }
            // The outcome arrives as the transfer's terminal event: `failed(cancelled)`, or
            // `delivered` when the receipt was already on its way (a cancel cannot recall a
            // message the peer has).
        }
    }

    // MARK: - Pump

    /// Services the link once and turns its events and mailbox into chat events. Returns false once
    /// the link has been shut down.
    @discardableResult
    public func pumpOnce() -> Bool {
        let (goesOn, lost) = lock.withLock {
            guard !portShutDown else { return (false, false) }
            let wasTerminal = terminal
            serviceLocked()
            return (true, terminal && !wasTerminal)
        }
        // Lets go of the microphone and speaker. Not awaited: stopping also cancels the pump that calls this.
        if lost { Task.detached { await self.stop() } }
        return goesOn
    }

    /// The adapter's view of every message and its counters; never message text.
    public func diagnostics() -> LiveChatDiagnostics {
        lock.withLock {
            var snapshot = diagnosticsState
            snapshot.localWireIdHex = localWireId.map { String(format: "%08x", $0) }
            snapshot.connectionPeerIdHex = connectionPeer.map { String(format: "%08x", $0) }
            snapshot.peersHeard = presentPeers.count
            snapshot.audioReport = port.audioReport
            snapshot.outbound = outgoing.map { message in
                var status = "queued"
                var reason: String?
                switch message.status {
                case .queued: status = "queued"
                case .transmitting: status = "transmitting"
                case .delivered: status = "delivered"
                case .failed(let why):
                    status = "failed"
                    reason = why
                }
                return .init(
                    messageIdHex: message.idHex, sequence: message.sequence,
                    envelopeSHA256: Self.hex(message.sha256), envelopeBytes: message.bytes, status: status,
                    failureReason: reason, linkTransfer: message.transfer, linkOutcome: message.linkOutcome)
            }
            if !portShutDown {
                snapshot.linkLifecycle = port.lifecycle()
                snapshot.linkCounters = port.counters()
            }
            return snapshot
        }
    }

    public var connectedPeerIdHex: String? { lock.withLock { connectionPeer.map { Self.hex($0) } } }

    /// The connection state this client last emitted.
    public var connectionState: ChatConnectionState { lock.withLock { connection } }

    // MARK: - Internals (all called with `lock` held)

    private func serviceLocked() {
        port.service()
        while let event = port.pollEvent() {
            handle(event)
        }
        // Cancels the link's full command queue refused earlier.
        for index in outgoing.indices
        where outgoing[index].cancelRequested && !outgoing[index].cancelQueued
            && outgoing[index].transfer != 0
            && !outgoing[index].isTerminal
        {
            outgoing[index].cancelQueued = port.cancel(transfer: outgoing[index].transfer)
        }
        // Complete messages whose events were lost to a full event queue.
        while let entry = port.mailboxPeek() {
            guard let bytes = port.claim(transfer: entry.transfer) else { break }
            deliver(bytes, transfer: entry.transfer, from: entry.peerWireId, over: entry.connection)
        }
        // A lost event may have said that the connection changed, and the link does not repeat it. Going on
        // could mean refusing every message, so the session ends; what had arrived was handed over above.
        if diagnosticsState.linkEventsLost > 0 && !terminal {
            if !failureShown {
                emit(.clientFailed(reason: "The app fell behind and lost track of the connection."))
            }
            terminate(statusReason: "linkEventsLost", connectionReason: "linkEventsLost")
        }
        // Without sound the link's clock stands still, and no timeout of its own would ever end the session.
        if diagnosticsState.audioProblem == nil, let why = port.audioProblem() {
            diagnosticsState.audioProblem = why
            guard !terminal else { return }
            emit(.clientFailed(reason: why))
            terminate(statusReason: "audioStopped", connectionReason: "audioStopped")
        }
    }

    private func handle(_ e: LinkPortEvent) {
        switch e.kind {
        case LinkConstants.eventLifecycle:
            diagnosticsState.linkLifecycle = e.state
            diagnosticsState.linkLifecycleReason = LinkConstants.sessionReasonName(e.reason)
            if e.state == LinkConstants.lifecycleFailed {
                goodbye = false
                failureShown = true
                emit(.clientFailed(reason: LinkConstants.sessionReasonName(e.reason)))
            }
        case LinkConstants.eventPeerFound:
            if e.localWireId != 0 { localWireId = e.localWireId }
            observePeer(e.peerWireId, tick: e.tick)
        case LinkConstants.eventPeerLost:
            guard presentPeers.remove(e.peerWireId) != nil else { return }
            emit(
                .peerLost(
                    peerIdHex: Self.hex(e.peerWireId), reason: LinkConstants.sessionReasonName(e.reason)))
        case LinkConstants.eventConnection:
            handleConnection(e)
        case LinkConstants.eventTransfer:
            if e.direction == LinkConstants.directionOutbound {
                handleOutbound(e)
            } else if e.state == LinkConstants.transferTerminal {
                handleInboundEnd(e)
            }
        case LinkConstants.eventCommandRejected:
            if let index = outgoing.firstIndex(where: { $0.command == e.command && $0.command != 0 }) {
                finish(index, .failed(reason: LinkConstants.reasonName(e.reason)), linkOutcome: "rejected")
            } else {
                if e.reason == LinkConstants.reasonNotConnected { goodbye = false }  // nobody to tell
                diagnosticsState.linkRejections.append(
                    "command \(e.command): \(LinkConstants.reasonName(e.reason)) status \(e.status)")
            }
        case LinkConstants.eventEventsLost:
            diagnosticsState.linkEventsLost += max(e.value, 1)
            // A lost event may have been a send's rejection or outcome, which will never come
            // again: without that evidence no open message can be shown as anything but failed.
            for index in outgoing.indices where !outgoing[index].isTerminal {
                finish(index, .failed(reason: "linkEventsLost"), linkOutcome: "unknown")
            }
        default:
            break
        }
    }

    private func observePeer(_ wire: UInt32, tick: UInt64) {
        guard wire != 0, !presentPeers.contains(wire) else { return }
        let peer = ChatPeer(id: Self.wireBytes(wire), discoveredAtMs: Int64(clamping: tick))
        peers[wire] = peer
        presentPeers.insert(wire)
        emit(.peerFound(peer))
    }

    private func handleConnection(_ e: LinkPortEvent) {
        if e.localWireId != 0 { localWireId = e.localWireId }
        switch e.state {
        case LinkConstants.connectionEstablishing:
            connectionPeer = e.peerWireId
            observePeer(e.peerWireId, tick: e.tick)
            if connection != .connecting { setConnection(.connecting) }
        case LinkConstants.connectionActive:
            if scopeConnection != e.connection {
                // A new connection is a new sequence scope at both ends.
                scopeConnection = e.connection
                nextSequence = 1
            }
            connectionPeer = e.peerWireId
            observePeer(e.peerWireId, tick: e.tick)
            setConnection(.connected)
        case LinkConstants.connectionClosed, LinkConstants.connectionFailed:
            connectionPeer = nil
            goodbye = false
            let reason = LinkConstants.reasonName(e.reason)
            setConnection(.disconnected(reason: e.reason == 0 ? "transportFault" : reason))
        default:
            break
        }
    }

    private func handleInboundEnd(_ e: LinkPortEvent) {
        guard e.outcome == LinkConstants.outcomeReceived else {
            diagnosticsState.inboundTransfersLost += 1
            return
        }
        // Checked against the connection it came over, which may already have ended: the link
        // reports the end first when both fall in one service, or when its mailbox was full.
        if let bytes = port.claim(transfer: e.transfer) {
            deliver(bytes, transfer: e.transfer, from: e.peerWireId, over: e.connection)
        }
    }

    private func handleOutbound(_ e: LinkPortEvent) {
        guard let index = outgoing.firstIndex(where: { $0.command == e.command && $0.command != 0 }) else {
            return
        }
        if e.transfer != 0 && outgoing[index].transfer == 0 {
            outgoing[index].transfer = e.transfer
            if outgoing[index].cancelRequested && !outgoing[index].isTerminal {
                outgoing[index].cancelQueued = port.cancel(transfer: e.transfer)
            }
        }
        switch e.state {
        case LinkConstants.transferRendering:
            if outgoing[index].status == .queued {
                outgoing[index].status = .transmitting
                emit(.messageStatusChanged(messageIdHex: outgoing[index].idHex, status: .transmitting))
            }
        case LinkConstants.transferTerminal:
            let outcome = Self.outcomeName(e.outcome)
            if e.outcome == LinkConstants.outcomeReceiptConfirmed {
                // Delivered only with the link's evidence that the peer holds exactly these bytes.
                if let sha = e.sha256, sha == outgoing[index].sha256 {
                    finish(index, .delivered, linkOutcome: outcome)
                } else {
                    finish(index, .failed(reason: "integrity"), linkOutcome: outcome)
                }
            } else {
                finish(index, .failed(reason: Self.outboundFailureReason(e)), linkOutcome: outcome)
            }
        default:
            break
        }
    }

    static func outboundFailureReason(_ e: LinkPortEvent) -> String {
        switch e.outcome {
        case LinkConstants.outcomePartial: return "partial"
        case LinkConstants.outcomeCancelled: return "cancelled"
        case LinkConstants.outcomeUnconfirmed: return "unconfirmed"
        case LinkConstants.outcomeBestEffortComplete: return "noAcknowledgment"
        default:
            // No receipt in time, or none after every retransmission round the link allows.
            return e.reason == 1 || e.reason == 19 ? "noAcknowledgment" : LinkConstants.reasonName(e.reason)
        }
    }

    static func outcomeName(_ outcome: UInt32) -> String {
        switch outcome {
        case 1: return "best-effort-complete"
        case 2: return "receipt-confirmed"
        case 3: return "received"
        case 4: return "partial"
        case 5: return "failed"
        case 6: return "cancelled"
        case 7: return "unconfirmed"
        default: return "outcome\(outcome)"
        }
    }

    private func finish(_ index: Int, _ status: ChatMessageDisplayStatus, linkOutcome: String) {
        guard !outgoing[index].isTerminal else { return }
        outgoing[index].status = status
        outgoing[index].linkOutcome = linkOutcome
        emit(.messageStatusChanged(messageIdHex: outgoing[index].idHex, status: status))
    }

    /// A complete message from the mailbox: hostile until the envelope decoder and the checks
    /// below accept it. `sender` and `scope` are the peer and the connection it came over.
    private func deliver(_ bytes: [UInt8], transfer: UInt64, from sender: UInt32?, over scope: UInt64?) {
        func drop(_ cause: String) { diagnosticsState.droppedEnvelopes[cause, default: 0] += 1 }
        if terminal { return drop("afterDisconnect") }
        guard bytes.count <= ChatEnvelope.maxAnyEncodedLength else { return drop("oversize") }
        let envelope: ChatEnvelope
        do {
            envelope = try ChatEnvelopeCodec.decode(Data(bytes))
        } catch let error as ChatEnvelopeError {
            return drop("envelope.\(error)")
        } catch {
            return drop("envelope")
        }
        guard let sender, let scope, envelope.senderId == Self.wireBytes(sender) else {
            return drop("senderMismatch")
        }
        guard !deliveredIds.contains(envelope.messageId) else { return drop("duplicate") }
        // An id already used by one of our own messages would make two rows with one key.
        let idHex = Self.hex(envelope.messageId)
        guard !outgoing.contains(where: { $0.idHex == idHex }) else { return drop("idCollision") }
        let last = lastDeliveredSequence[scope] ?? 0
        guard envelope.sequence > last else { return drop("staleSequence") }
        // A forged envelope with a huge sequence would make every later real one stale.
        guard envelope.sequence - last <= Self.maxSequenceJump else { return drop("sequenceJump") }
        if envelope.sequence > last + 1 {
            // No retransmission exists below this layer: a skipped sequence will not arrive later.
            emit(.messageGap(fromSequence: last + 1, toSequence: envelope.sequence - 1))
        }
        lastDeliveredSequence[scope] = envelope.sequence
        deliveredIds.insert(envelope.messageId)
        let message = ChatMessage(
            id: envelope.messageId, sequence: envelope.sequence, direction: .incoming,
            content: envelope.content,
            senderPeerIdHex: Self.hex(envelope.senderId), sentAtWallClockMs: nowWallClockMs(),
            status: .delivered)
        diagnosticsState.inbound.append(
            .init(
                messageIdHex: idHex, sequence: envelope.sequence,
                senderIdHex: Self.hex(envelope.senderId), envelopeSHA256: Self.hex(Self.sha256(bytes)),
                envelopeBytes: bytes.count, linkTransfer: transfer))
        emit(.messageReceived(message))
    }

    /// The contract's terminal sweep (CONTRACT.md 2, "Lifecycle cancellation"), then the link's goodbye or stop.
    /// Emits the sweep and the terminal connection state; nothing is emitted after it.
    private func terminate(statusReason: String, connectionReason: String) {
        for index in outgoing.indices where !outgoing[index].isTerminal {
            finish(
                index, .failed(reason: statusReason), linkOutcome: outgoing[index].linkOutcome ?? "abandoned")
        }
        let connected = connection == .connected
        let alreadyDisconnected: Bool
        if case .disconnected = connection { alreadyDisconnected = true } else { alreadyDisconnected = false }
        // stop() emits its state only when not already disconnected; disconnect() always does.
        if !(alreadyDisconnected && connectionReason == "stopped") {
            setConnection(.disconnected(reason: connectionReason))
        }
        terminal = true
        goodbye = started && connected
        askLinkToEnd()
    }

    /// Without the goodbye the other device shows this one as connected until it has heard nothing for minutes.
    /// A command that a full queue refused is given again by the next call.
    private func askLinkToEnd() {
        guard started else { return }
        if goodbye {
            if !goodbyeAccepted { goodbyeAccepted = port.disconnect() }
        } else if !stopAccepted {
            stopAccepted = port.stop()
        }
    }

    /// In a task of its own: in one that was cancelled, the pauses would return at once.
    private func drained() async {
        await Task.detached { await self.drainAndShutDown() }.value
    }

    /// Keeps servicing the link (emitting nothing) until it reports stopped or the timeouts run
    /// out, then shuts the port down. The audio keeps running meanwhile, so the transmitter drains.
    private func drainAndShutDown() async {
        let clock = ContinuousClock()
        let goodbyeDeadline = clock.now + goodbyeTimeout
        var deadline = goodbyeDeadline + stopTimeout
        while clock.now < deadline {
            let done: Bool = lock.withLock {
                guard !portShutDown else { return true }
                guard started, diagnosticsState.audioProblem == nil else { return true }
                if clock.now >= goodbyeDeadline { goodbye = false }
                if !goodbye { deadline = min(deadline, clock.now + stopTimeout) }
                askLinkToEnd()
                serviceLocked()
                return port.lifecycle() == LinkConstants.lifecycleStopped
            }
            if done { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        lock.withLock {
            guard !portShutDown else { return }
            portShutDown = true
            port.shutdown()
        }
    }

    private func setConnection(_ state: ChatConnectionState) {
        if terminal { return }
        connection = state
        emit(.connectionChanged(state))
    }

    private func emit(_ kind: ChatEvent.Kind) {
        // After the terminal sweep nothing is shown: the contract allows no event after
        // `disconnect()`/`stop()` has emitted its terminal state.
        if terminal || finished { return }
        continuation.yield(ChatEvent(eventSeq: nextEventSeq, kind: kind))
        nextEventSeq += 1
    }

    // MARK: - Encoding helpers

    static func wireBytes(_ wire: UInt32) -> Data {
        Data([UInt8(wire >> 24), UInt8((wire >> 16) & 0xFF), UInt8((wire >> 8) & 0xFF), UInt8(wire & 0xFF)])
    }

    static func wireId(fromHex hex: String) -> UInt32? {
        guard hex.count == 8, let value = UInt32(hex, radix: 16) else { return nil }
        return value
    }

    static func hex(_ wire: UInt32) -> String { String(format: "%08x", wire) }

    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(_ bytes: [UInt8]) -> [UInt8] { Array(SHA256.hash(data: Data(bytes))) }
}
