import CCyrinx
import Foundation

/// One C live link (`cyrinx_link.h`) in Swift types. `SoundMessenger` makes every worker call, one at a time.
/// `render` and `hear` are for the joined pair; with real sound the audio bridge uses `pointer` itself.
final class MessengerLink: @unchecked Sendable {
    enum Event {
        case peerFound(UInt32)
        case peerLost(UInt32)
        case connected(UInt64, peer: UInt32)
        case disconnected(UInt64)
        case send(command: UInt64, Progress)
        case refused(command: UInt64, reason: UInt32)
        case eventsLost
    }

    /// How far a message being sent has come. `transfer` is the number that `cancel` takes.
    enum Progress {
        case accepted(transfer: UInt64)
        case started(transfer: UInt64)
        case ended(SoundMessenger.Outcome)
    }

    struct Message {
        let bytes: Data
        let connection: UInt64
        let peer: UInt32
    }

    static let largestMessage = Int(CYRINX_LINK_MAX_MESSAGE_BYTES)

    let pointer: OpaquePointer
    /// Held while the link is used by the joined pair and while it is closed.
    private let lock = NSLock()
    private var closed = false
    private var beforeClose: (() -> Void)?

    init(configuration: SoundMessenger.Configuration, channels: Int) throws {
        var config = cyrinx_link_config_t()
        cyrinx_link_config_init(&config)
        // The only place that knows the sound formats. A Mac prefers to send 12 and a phone 14, and both
        // listen for both, so that any two devices can exchange messages. The link adds the short format 17
        // by itself (docs/LIVE_LINK.md).
        switch configuration.device {
        case .computer:
            config.tx_profile_id = 12
            config.rx_profile_id = 14
            config.second_rx_profile_id = 12
        case .phone:
            config.tx_profile_id = 14
            config.rx_profile_id = 12
            config.second_rx_profile_id = 14
        }
        config.channel_count = UInt32(channels)
        config.random_seed = UInt64.random(in: 1...UInt64.max)
        config.max_message_bytes = UInt32(configuration.maxMessageBytes)
        config.outbound_capacity = UInt32(SoundMessenger.maxWaiting)
        config.mailbox_capacity = 7
        config.event_capacity = CYRINX_LINK_MAX_EVENTS
        var created: OpaquePointer?
        let status = cyrinx_link_create(&config, &created)
        guard status == CYRINX_STATUS_OK, let created else {
            throw SoundMessenger.StartError.soundUnavailable("the link could not be made (status \(status))")
        }
        pointer = created
    }

    deinit { close() }

    func onClose(_ action: @escaping () -> Void) { beforeClose = action }

    /// Stops the sound, then frees the link. Nothing may be called afterwards except `render` and `hear`.
    func close() {
        beforeClose?()
        beforeClose = nil
        lock.withLock {
            guard !closed else { return }
            closed = true
            cyrinx_link_destroy(pointer)
        }
    }

    // MARK: - Commands: nil or false when the link's queue is full

    func start() -> UInt64? {
        var command: UInt64 = 0
        return cyrinx_link_start(pointer, &command) == CYRINX_STATUS_OK ? command : nil
    }

    func send(_ message: Data, on connection: UInt64) -> UInt64? {
        var command: UInt64 = 0
        let status = message.withUnsafeBytes {
            cyrinx_link_send_on(
                pointer, connection, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, 0, &command)
        }
        return status == CYRINX_STATUS_OK ? command : nil
    }

    func cancel(_ transfer: UInt64) -> Bool { cyrinx_link_cancel(pointer, transfer, nil) == CYRINX_STATUS_OK }
    func disconnect() -> Bool { cyrinx_link_disconnect(pointer, nil) == CYRINX_STATUS_OK }
    func stop() -> Bool { cyrinx_link_stop(pointer, nil) == CYRINX_STATUS_OK }

    // MARK: - State

    func service() -> Bool { cyrinx_link_service(pointer) == CYRINX_STATUS_OK }

    private var snapshot: cyrinx_link_snapshot_t {
        var snapshot = cyrinx_link_snapshot_t()
        snapshot.struct_size = CYRINX_LINK_SNAPSHOT_V1_SIZE
        snapshot.abi_version = CYRINX_LINK_ABI_VERSION
        _ = cyrinx_link_snapshot(pointer, &snapshot)
        return snapshot
    }

    /// Milliseconds of sound, as of the last `service`.
    var tick: UInt64 { snapshot.tick }
    var isStopped: Bool { snapshot.lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue }
    var hasFailed: Bool { snapshot.lifecycle == CYRINX_SESSION_LIFECYCLE_FAILED.rawValue }
    var isConnectionOpen: Bool {
        let state = snapshot.connection_state
        return state == CYRINX_LINK_CONNECTION_ACTIVE || state == CYRINX_LINK_CONNECTION_ESTABLISHING
    }

    // MARK: - Events and messages

    /// The next event that means something here, or nil when there is none.
    func nextEvent() -> Event? {
        var raw = cyrinx_link_event_t()
        raw.struct_size = CYRINX_LINK_EVENT_V1_SIZE
        raw.abi_version = CYRINX_LINK_ABI_VERSION
        while cyrinx_link_poll_event(pointer, &raw) == CYRINX_STATUS_OK {
            if let event = Self.translate(raw) { return event }
        }
        return nil
    }

    private static func translate(_ raw: cyrinx_link_event_t) -> Event? {
        switch raw.kind {
        case CYRINX_LINK_EVENT_PEER_FOUND: return .peerFound(raw.peer_wire_id)
        case CYRINX_LINK_EVENT_PEER_LOST: return .peerLost(raw.peer_wire_id)
        case CYRINX_LINK_EVENT_CONNECTION: return connection(raw)
        case CYRINX_LINK_EVENT_TRANSFER: return progress(raw).map { .send(command: raw.command, $0) }
        case CYRINX_LINK_EVENT_COMMAND_REJECTED: return .refused(command: raw.command, reason: raw.reason)
        case CYRINX_LINK_EVENT_EVENTS_LOST: return .eventsLost
        default: return nil
        }
    }

    private static func connection(_ raw: cyrinx_link_event_t) -> Event? {
        switch raw.state {
        case CYRINX_LINK_CONNECTION_ACTIVE: return .connected(raw.connection, peer: raw.peer_wire_id)
        case CYRINX_LINK_CONNECTION_CLOSED, CYRINX_LINK_CONNECTION_FAILED:
            return .disconnected(raw.connection)
        default: return nil
        }
    }

    private static func progress(_ raw: cyrinx_link_event_t) -> Progress? {
        guard raw.direction == CYRINX_LINK_DIRECTION_OUTBOUND else { return nil }
        switch raw.state {
        case CYRINX_LINK_TRANSFER_TERMINAL: return .ended(outcome(raw.outcome, raw.reason))
        case CYRINX_LINK_TRANSFER_ACCEPTED: return .accepted(transfer: raw.transfer)
        default: return .started(transfer: raw.transfer)
        }
    }

    static func outcome(_ outcome: UInt32, _ reason: UInt32) -> SoundMessenger.Outcome {
        switch outcome {
        case CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED: return .delivered
        case CYRINX_LINK_OUTCOME_UNCONFIRMED: return .unconfirmed
        case CYRINX_LINK_OUTCOME_CANCELLED:
            // Also when this end disconnects. What was already played may have arrived.
            return reason == CYRINX_LINK_REASON_CANCEL_BEFORE_RENDER ? .cancelled : .unconfirmed
        case CYRINX_LINK_OUTCOME_PARTIAL where reason == CYRINX_LINK_REASON_NONE:
            return .notDelivered(.incomplete)
        default: return .notDelivered(Self.reason(reason))
        }
    }

    static func reason(_ reason: UInt32) -> SoundMessenger.Outcome.Reason {
        switch reason {
        case CYRINX_LINK_REASON_NOT_CONNECTED, CYRINX_LINK_REASON_CONNECTION_ENDED,
            CYRINX_LINK_REASON_REMOTE_CLOSE, CYRINX_LINK_REASON_STOPPED, CYRINX_LINK_REASON_TIMEOUT:
            return .connectionEnded
        case CYRINX_LINK_REASON_REMOTE_REFUSED: return .refused
        case CYRINX_LINK_REASON_RETRIES_EXHAUSTED: return .incomplete
        default: return .other(reason)
        }
    }

    /// Takes the oldest received message, or nil when none is waiting or it came over a connection later than
    /// `last`.
    func nextMessage(through last: UInt64 = .max) -> Message? {
        var entry = cyrinx_link_mailbox_entry_t()
        entry.struct_size = CYRINX_LINK_MAILBOX_ENTRY_V1_SIZE
        entry.abi_version = CYRINX_LINK_ABI_VERSION
        guard cyrinx_link_mailbox_peek_entry(pointer, &entry) == CYRINX_STATUS_OK,
            entry.connection <= last
        else { return nil }
        var bytes = Data(count: Int(entry.length))
        var length = 0
        let status = bytes.withUnsafeMutableBytes {
            cyrinx_link_claim(
                pointer, entry.transfer, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, &length)
        }
        guard status == CYRINX_STATUS_OK else { return nil }
        return Message(bytes: bytes, connection: entry.connection, peer: entry.peer_wire_id)
    }

    // MARK: - Sound of the joined pair

    /// Fills `samples` with what this end plays; silence once it is closed.
    func render(_ samples: inout [Float]) {
        lock.withLock {
            guard !closed, cyrinx_link_render(pointer, &samples, samples.count) == CYRINX_STATUS_OK else {
                samples = [Float](repeating: 0, count: samples.count)
                return
            }
        }
    }

    func hear(_ samples: [Float]) {
        lock.withLock { if !closed { _ = cyrinx_link_push_capture(pointer, samples, samples.count) } }
    }
}
