/// The part of the C live link's public API (`cyrinx_link.h`) the chat adapter uses: commands,
/// `service`, events, the mailbox and the lifecycle from the snapshot. Nothing of the link's
/// stand-in protocol is visible here, so the adapter keeps working when the session engine
/// replaces it.
///
/// Every call is a worker call in the header's sense: the adapter makes them one at a time, under
/// its own lock. A real port also owns the audio (or the simulated channel) that drives the link's
/// clock; `shutdown()` stops that and destroys the link.
public protocol LinkPort: AnyObject {
    /// The link's `max_message_bytes`.
    var maxMessageBytes: Int { get }
    /// `cyrinx_link_start`; false when the command could not be queued.
    func start() -> Bool
    /// `cyrinx_link_stop`; false when the command could not be queued.
    func stop() -> Bool
    /// `cyrinx_link_disconnect`: ends the connection and tells the other device, with a receipt still owed to
    /// it, at this end's next turn; the connection's closed event follows. False when the command could not
    /// be queued.
    func disconnect() -> Bool
    /// `cyrinx_link_send_on` with no flags (a receipt is requested): sent only over that connection.
    func send(_ payload: [UInt8], on connection: UInt64) -> LinkSendResult
    /// `cyrinx_link_cancel`; false when the command could not be queued (try again later).
    func cancel(transfer: UInt64) -> Bool
    /// `cyrinx_link_service`.
    func service()
    /// `cyrinx_link_poll_event`, nil when there is none.
    func pollEvent() -> LinkPortEvent?
    /// `cyrinx_link_mailbox_peek_entry`: the oldest received message, nil when the mailbox is empty.
    func mailboxPeek() -> LinkMailboxEntry?
    /// `cyrinx_link_claim`: the message's bytes, removing it from the mailbox; nil when the claim
    /// failed (the entry is then gone or was never there).
    func claim(transfer: UInt64) -> [UInt8]?
    /// The lifecycle field of `cyrinx_link_snapshot` (`cyrinx_session_lifecycle_t`).
    func lifecycle() -> UInt32
    /// `cyrinx_link_snapshot`'s counters by name (captured_samples, rendered_samples,
    /// frames_received, transmissions, ...), for diagnostics; empty when unavailable.
    func counters() -> [String: UInt64]
    /// Why this device's sound has stopped for good, in words for the person; nil while it goes on. Asked
    /// after every `service`.
    func audioProblem() -> String?
    /// What the system granted when the audio started, in one line, for diagnostics.
    var audioReport: String? { get }
    /// Stop the audio or channel and destroy the link. Called once, after the link stopped or a
    /// stop timed out. No other call follows.
    func shutdown()
}

extension LinkPort {
    public func counters() -> [String: UInt64] { [:] }
    public func audioProblem() -> String? { nil }
    public var audioReport: String? { nil }
}

/// A received message that waits in the link's mailbox, with the connection and device that it came from:
/// that connection may have ended since.
public struct LinkMailboxEntry: Equatable, Sendable {
    public var transfer: UInt64
    public var connection: UInt64
    public var peerWireId: UInt32

    public init(transfer: UInt64, connection: UInt64, peerWireId: UInt32) {
        self.transfer = transfer
        self.connection = connection
        self.peerWireId = peerWireId
    }
}

public enum LinkSendResult: Equatable, Sendable {
    /// Queued; the id its events will carry.
    case accepted(command: UInt64)
    /// `CYRINX_STATUS_ERR_BUSY`: the command queue is full.
    case busy
    /// Any other refusal (a payload over `max_message_bytes`, for example).
    case refused(status: Int32)
}

/// One `cyrinx_link_event_t`, the fields the adapter reads. Values are the header's constants
/// (`LinkConstants`).
public struct LinkPortEvent: Equatable, Sendable {
    public var kind: UInt32
    public var status: Int32 = 0
    public var state: UInt32 = 0
    public var reason: UInt32 = 0
    public var outcome: UInt32 = 0
    public var direction: UInt32 = 0
    public var role: UInt32 = 0
    public var peerWireId: UInt32 = 0
    public var localWireId: UInt32 = 0
    public var fragmentsTotal: UInt32 = 0
    public var fragmentsValid: UInt32 = 0
    public var fragmentMask: UInt32 = 0
    public var tick: UInt64 = 0
    public var command: UInt64 = 0
    public var transfer: UInt64 = 0
    public var bytes: UInt64 = 0
    /// The link-wide connection id (CONNECTION events), never reused.
    public var connection: UInt64 = 0
    /// Kind-specific; for EVENTS_LOST the number of events dropped.
    public var value: UInt64 = 0
    /// The message's SHA-256 when the link has all of it, else nil.
    public var sha256: [UInt8]?

    public init(kind: UInt32) { self.kind = kind }
}

/// The `cyrinx_link.h` constants the adapter uses, mirrored so this target needs no C import.
/// `CyrinxChatLiveLinkTests` checks every value against the header.
public enum LinkConstants {
    public static let eventLifecycle: UInt32 = 1
    public static let eventPeerFound: UInt32 = 2
    public static let eventPeerLost: UInt32 = 3
    public static let eventConnection: UInt32 = 4
    public static let eventTransfer: UInt32 = 5
    public static let eventCommandRejected: UInt32 = 6
    public static let eventEventsLost: UInt32 = 7

    /// Of a refused command: there is no such connection, or no longer.
    public static let reasonNotConnected: UInt32 = 2

    public static let connectionEstablishing: UInt32 = 1
    public static let connectionActive: UInt32 = 2
    public static let connectionClosed: UInt32 = 3
    public static let connectionFailed: UInt32 = 4

    public static let directionOutbound: UInt32 = 1
    public static let directionInbound: UInt32 = 2

    public static let transferAccepted: UInt32 = 1
    public static let transferRendering: UInt32 = 2
    public static let transferRendered: UInt32 = 3
    public static let transferAwaitingReceipt: UInt32 = 4
    public static let transferReceiving: UInt32 = 5
    public static let transferTerminal: UInt32 = 6

    public static let outcomeBestEffortComplete: UInt32 = 1
    public static let outcomeReceiptConfirmed: UInt32 = 2
    public static let outcomeReceived: UInt32 = 3
    public static let outcomePartial: UInt32 = 4
    public static let outcomeFailed: UInt32 = 5
    public static let outcomeCancelled: UInt32 = 6
    /// Sent in full, never answered: the peer may hold it.
    public static let outcomeUnconfirmed: UInt32 = 7

    /// `cyrinx_session_lifecycle_t`.
    public static let lifecycleStopped: UInt32 = 0
    public static let lifecycleFailed: UInt32 = 4

    /// `CYRINX_LINK_REASON_*` by value, as the chat contract's free-text reason strings
    /// (CONTRACT.md 1.2). TIMEOUT on an outbound message is the contract's own
    /// `noAcknowledgment`; see `LiveChatTransportClient.outboundFailureReason`.
    public static func reasonName(_ reason: UInt32) -> String {
        switch reason {
        case 0: return "none"
        case 1: return "timeout"
        case 2: return "notConnected"
        case 3: return "remoteIncomplete"
        case 4: return "remoteRefused"
        case 5: return "stopped"
        case 6: return "transportFault"
        case 7, 8, 9: return "cancelled"
        case 10: return "superseded"
        case 11: return "mailboxFull"
        case 12: return "integrity"
        case 13: return "tooLarge"
        case 14: return "queueFull"
        case 15: return "unknownTransfer"
        case 16: return "alreadyTerminal"
        case 17: return "lifecycle"
        case 18: return "renderFailed"
        case 19: return "retriesExhausted"
        case 20: return "connectionEnded"
        case 21: return "blockConflict"
        case 22: return "remoteClose"
        case 23: return "engine"
        default: return "linkReason\(reason)"
        }
    }

    /// `cyrinx_session_reason_t` by value, for PEER_LOST and LIFECYCLE events.
    public static func sessionReasonName(_ reason: UInt32) -> String {
        switch reason {
        case 4: return "transportFault"
        case 7: return "stopped"
        case 15: return "peerExpired"
        case 16: return "runEnded"
        case 17: return "peerEvicted"
        default: return "sessionReason\(reason)"
        }
    }
}
