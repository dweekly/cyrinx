import CryptoKit
import CyrinxChatKit
import CyrinxChatLive
import Foundation

/// A fake link: events and mailbox entries are scripted by the test, commands are recorded.
final class ScriptedLinkPort: LinkPort, @unchecked Sendable {
    var maxMessageBytes = 32_768
    var events: [LinkPortEvent] = []
    var mailbox: [(transfer: UInt64, bytes: [UInt8])] = []
    var sent: [(command: UInt64, payload: [UInt8])] = []
    /// The connection each of them names.
    var sentOn: [UInt64] = []
    var cancels: [UInt64] = []
    var nextCommand: UInt64 = 100
    var sendOverride: LinkSendResult?
    var startCount = 0
    var stopCount = 0
    var shutDownCount = 0
    var lifecycleValue: UInt32 = 2

    func start() -> Bool {
        startCount += 1
        return true
    }

    func stop() -> Bool {
        if refuseCommands > 0 {
            refuseCommands -= 1
            return false
        }
        stopCount += 1
        stoppedTooSoon = servicesUntilClosed > 0
        lifecycleValue = LinkConstants.lifecycleStopped
        return true
    }

    func send(_ payload: [UInt8], on connection: UInt64) -> LinkSendResult {
        if let sendOverride { return sendOverride }
        nextCommand += 1
        sent.append((nextCommand, payload))
        sentOn.append(connection)
        return .accepted(command: nextCommand)
    }

    var disconnectCount = 0
    /// The stop came before the end of the connection was reported.
    var stoppedTooSoon = false
    /// Report the end of the connection a little later, as the link does once the other device was told.
    var answersDisconnect = true
    private var servicesUntilClosed = 0

    func disconnect() -> Bool {
        if refuseCommands > 0 {
            refuseCommands -= 1
            return false
        }
        disconnectCount += 1
        if answersDisconnect { servicesUntilClosed = 3 }
        return true
    }

    /// How many stop, disconnect and cancel commands to refuse as a full queue would, before accepting.
    var refuseCommands = 0

    func cancel(transfer: UInt64) -> Bool {
        if refuseCommands > 0 {
            refuseCommands -= 1
            return false
        }
        cancels.append(transfer)
        return true
    }
    func service() {
        guard servicesUntilClosed > 0 else { return }
        servicesUntilClosed -= 1
        if servicesUntilClosed == 0 {
            events.append(Script.connection(LinkConstants.connectionClosed, reason: 1))
        }
    }

    func pollEvent() -> LinkPortEvent? {
        guard !events.isEmpty else { return nil }
        let event = events.removeFirst()
        if event.kind == LinkConstants.eventConnection { lastConnection = event }
        return event
    }

    /// Everything in the mailbox came over the connection reported last, which may have ended.
    private var lastConnection: LinkPortEvent?

    func mailboxPeek() -> LinkMailboxEntry? {
        mailbox.first.map {
            .init(
                transfer: $0.transfer, connection: lastConnection?.connection ?? 0,
                peerWireId: lastConnection?.peerWireId ?? 0)
        }
    }

    func claim(transfer: UInt64) -> [UInt8]? {
        guard let index = mailbox.firstIndex(where: { $0.transfer == transfer }) else { return nil }
        return mailbox.remove(at: index).bytes
    }

    func lifecycle() -> UInt32 { lifecycleValue }
    var problem: String?
    func audioProblem() -> String? { problem }
    func shutdown() { shutDownCount += 1 }
}

enum Script {
    static let local: UInt32 = 0x1122_3344
    static let peer: UInt32 = 0xB1A2_C3D4
    static let peerHex = "b1a2c3d4"

    static func peerFound(_ wire: UInt32 = peer, tick: UInt64 = 50) -> LinkPortEvent {
        var e = LinkPortEvent(kind: LinkConstants.eventPeerFound)
        e.peerWireId = wire
        e.localWireId = local
        e.tick = tick
        return e
    }

    static func peerLost(_ wire: UInt32 = peer, reason: UInt32 = 15) -> LinkPortEvent {
        var e = LinkPortEvent(kind: LinkConstants.eventPeerLost)
        e.peerWireId = wire
        e.reason = reason
        return e
    }

    static func connection(
        _ state: UInt32, peer wire: UInt32 = peer, reason: UInt32 = 0, id: UInt64 = 1
    ) -> LinkPortEvent {
        var e = LinkPortEvent(kind: LinkConstants.eventConnection)
        e.connection = id
        e.state = state
        e.peerWireId = wire
        e.localWireId = local
        e.reason = reason
        return e
    }

    static func outbound(
        command: UInt64, transfer: UInt64 = 1, state: UInt32, outcome: UInt32 = 0, reason: UInt32 = 0,
        sha256: [UInt8]? = nil
    ) -> LinkPortEvent {
        var e = LinkPortEvent(kind: LinkConstants.eventTransfer)
        e.direction = LinkConstants.directionOutbound
        e.command = command
        e.transfer = transfer
        e.state = state
        e.outcome = outcome
        e.reason = reason
        e.sha256 = sha256
        return e
    }

    static func received(transfer: UInt64, id: UInt64 = 1, from wire: UInt32 = peer) -> LinkPortEvent {
        var e = LinkPortEvent(kind: LinkConstants.eventTransfer)
        e.direction = LinkConstants.directionInbound
        e.transfer = transfer
        e.state = LinkConstants.transferTerminal
        e.outcome = LinkConstants.outcomeReceived
        e.connection = id
        e.peerWireId = wire
        return e
    }

    static func rejected(command: UInt64, reason: UInt32) -> LinkPortEvent {
        var e = LinkPortEvent(kind: LinkConstants.eventCommandRejected)
        e.command = command
        e.reason = reason
        return e
    }

    static func envelope(
        from wire: UInt32 = peer, sequence: UInt64, body: String, id: UInt8 = 0xA0
    ) -> [UInt8] {
        envelope(from: wire, sequence: sequence, content: .text(body), id: Data(repeating: id, count: 16))
    }

    static func envelope(
        from wire: UInt32 = peer, sequence: UInt64, content: ChatContent,
        id: Data = Data(repeating: 0xA0, count: 16)
    ) -> [UInt8] {
        let sender = Data([
            UInt8(wire >> 24), UInt8((wire >> 16) & 0xFF), UInt8((wire >> 8) & 0xFF), UInt8(wire & 0xFF),
        ])
        let envelope = ChatEnvelope(
            messageId: id, senderId: sender, sequence: sequence, content: content)
        return [UInt8](try! ChatEnvelopeCodec.encode(envelope))
    }

    static func sha256(_ bytes: [UInt8]) -> [UInt8] { Array(SHA256.hash(data: Data(bytes))) }
}

/// Every event the client emitted, once its stream has finished (after `stop()`).
func allEvents(_ client: LiveChatTransportClient) async -> [ChatEvent.Kind] {
    var out: [ChatEvent.Kind] = []
    for await event in client.events { out.append(event.kind) }
    return out
}

func makeClient(_ port: ScriptedLinkPort, goodbyeTimeout: Duration = .milliseconds(100))
    -> LiveChatTransportClient {
    let counter = Counter()
    return LiveChatTransportClient(
        port: port, pumpInterval: nil, stopTimeout: .milliseconds(200), goodbyeTimeout: goodbyeTimeout,
        nowWallClockMs: { 1234 },
        randomBytes: { count in [UInt8](repeating: counter.next(), count: count) })
}

/// Starts the client and scripts discovery and an active connection.
func connected(_ port: ScriptedLinkPort, goodbyeTimeout: Duration = .milliseconds(100)) async throws
    -> LiveChatTransportClient
{
    let client = makeClient(port, goodbyeTimeout: goodbyeTimeout)
    try await client.start()
    port.events += [
        Script.peerFound(), Script.connection(LinkConstants.connectionEstablishing),
        Script.connection(LinkConstants.connectionActive),
    ]
    client.pumpOnce()
    return client
}

/// Message ids 0x01..., 0x02..., in send order.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt8 = 0
    func next() -> UInt8 {
        lock.withLock {
            value &+= 1
            return value
        }
    }
}
