import CCyrinx

/// One end of a Cyrinx live link, wrapped for an app. Copy this file into your own app and change it.
///
/// Use it from one thread or queue: `start`, then `update` about 100 times a second for as long as the
/// link runs. To finish, call `disconnect`, wait for `disconnected`, call `stop`, and go on calling
/// `update` until `isStopped`.
///
/// Sound comes from elsewhere: on a Mac, `LiveLinkAudioIO` connects `handle` to the microphone and
/// speaker (see `playWithSound` in main.swift). It does not keep this object alive, so your code must.
///
/// **Nothing here proves who the other device is, and anyone in earshot can receive what you send.**
final class SoundLink {
    enum Event {
        /// Another device answered, and messages can be sent now.
        case connected
        /// The connection ended, or an attempt to connect failed. Unless you called `disconnect` or
        /// `stop`, the link goes on looking for a device, which may be a different one next time.
        case disconnected
        /// A whole message arrived. Its bytes come from a stranger: check them before using them.
        case received([UInt8])
        /// The other device's link confirmed that it holds the whole message with this number. That
        /// does not say its app has read or saved it.
        case delivered(UInt64)
        /// The message was not confirmed. When `mayHaveArrived` is true nobody can tell whether it
        /// did, so sending it again could deliver it twice.
        case notDelivered(UInt64, mayHaveArrived: Bool)
        /// `update` was called too rarely and some events were dropped. A result you are waiting for
        /// may never come. Received messages are not affected.
        case eventsLost
        /// The link failed and will do nothing more. Start again with a new one.
        case failed
    }

    struct Failure: Error {
        let call: String
        let status: Int32
    }

    /// The C link, for the code that plays and records its sound.
    let handle: OpaquePointer

    /// The largest message the wrapper accepts. Both devices need the same limit or the receiver
    /// refuses larger messages. The C library allows up to 65,536.
    static let maxMessageBytes = 4096

    private var sends: Set<UInt64> = []
    private var lateError: Error?

    /// - Parameters:
    ///   - sendProfile: The numbered signal format this device sends.
    ///   - receiveProfile: The format it listens for. It must be what the other device sends.
    ///   - microphones: 1, or 2 when the sound code supplies two microphones.
    init(sendProfile: UInt32, receiveProfile: UInt32, microphones: Int) throws {
        guard (1...2).contains(microphones) else {
            throw Failure(call: "microphones must be 1 or 2", status: CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        }
        var config = cyrinx_link_config_t()
        cyrinx_link_config_init(&config)
        config.tx_profile_id = sendProfile
        config.rx_profile_id = receiveProfile
        config.channel_count = UInt32(microphones)
        config.random_seed = UInt64.random(in: 1...UInt64.max)  // each device needs its own
        config.max_message_bytes = UInt32(Self.maxMessageBytes)
        var created: OpaquePointer?
        try Self.check(cyrinx_link_create(&config, &created), "cyrinx_link_create")
        handle = created!
    }

    /// Stop the sound first: nothing may use `handle` after this.
    deinit { cyrinx_link_destroy(handle) }

    /// Starts looking for another device, and connects when it finds one.
    func start() throws { try Self.check(cyrinx_link_start(handle, nil), "cyrinx_link_start") }

    /// Ends the connection politely. Any receipt this device still owes is sent first, which `stop`
    /// alone would skip, leaving the other device unsure about a message that arrived. Messages of
    /// your own that are not finished are given up. Go on calling `update` until `disconnected`.
    func disconnect() throws { try Self.check(cyrinx_link_disconnect(handle, nil), "cyrinx_link_disconnect") }

    /// Asks to stop. Keep the sound running and keep calling `update` until `isStopped`.
    func stop() throws { try Self.check(cyrinx_link_stop(handle, nil), "cyrinx_link_stop") }

    /// True before `start`, and again once `stop` has finished or the link has failed. Then it is safe
    /// to stop the sound and let go of this object.
    var isStopped: Bool {
        var snapshot = cyrinx_link_snapshot_t()
        snapshot.struct_size = CYRINX_LINK_SNAPSHOT_V1_SIZE
        snapshot.abi_version = CYRINX_LINK_ABI_VERSION
        guard cyrinx_link_snapshot(handle, &snapshot) == CYRINX_STATUS_OK else { return false }
        return snapshot.lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue
            || snapshot.lifecycle == CYRINX_SESSION_LIFECYCLE_FAILED.rawValue
    }

    /// Queues a message of 1 to `maxMessageBytes` bytes and returns its number. Call it after
    /// `connected`. It ends in exactly one `delivered` or `notDelivered`, unless events are lost.
    @discardableResult
    func send(_ message: [UInt8]) throws -> UInt64 {
        var number: UInt64 = 0
        try Self.check(cyrinx_link_send(handle, message, message.count, 0, &number), "cyrinx_link_send")
        sends.insert(number)
        return number
    }

    /// Does the work that is due, decoding included, and returns what happened. If something also went
    /// wrong, the next call throws it, so that a message taken from the link is never thrown away.
    func update() throws -> [Event] {
        if let error = lateError {
            lateError = nil
            throw error
        }
        let status = cyrinx_link_service(handle)
        var events: [Event] = []
        var raw = cyrinx_link_event_t()
        raw.struct_size = CYRINX_LINK_EVENT_V1_SIZE
        raw.abi_version = CYRINX_LINK_ABI_VERSION
        do {
            while try Self.found(cyrinx_link_poll_event(handle, &raw), "cyrinx_link_poll_event") {
                if let event = translate(raw) { events.append(event) }
            }
            // Messages are collected here, not from their events, so a full event queue cannot lose one.
            while let message = try nextMessage() { events.append(.received(message)) }
            try Self.check(status, "cyrinx_link_service")
        } catch {
            lateError = error
        }
        return events
    }

    private func translate(_ raw: cyrinx_link_event_t) -> Event? {
        switch raw.kind {
        case CYRINX_LINK_EVENT_CONNECTION:
            switch raw.state {
            case CYRINX_LINK_CONNECTION_ACTIVE: return .connected
            case CYRINX_LINK_CONNECTION_CLOSED, CYRINX_LINK_CONNECTION_FAILED: return .disconnected
            default: return nil
            }
        case CYRINX_LINK_EVENT_TRANSFER:
            guard raw.direction == CYRINX_LINK_DIRECTION_OUTBOUND, raw.state == CYRINX_LINK_TRANSFER_TERMINAL
            else { return nil }
            sends.remove(raw.command)
            if raw.outcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED { return .delivered(raw.command) }
            // A message given up after it began to play may have been heard in full.
            let cancelledLate =
                raw.outcome == CYRINX_LINK_OUTCOME_CANCELLED
                && raw.reason != CYRINX_LINK_REASON_CANCEL_BEFORE_RENDER
            return .notDelivered(
                raw.command, mayHaveArrived: raw.outcome == CYRINX_LINK_OUTCOME_UNCONFIRMED || cancelledLate)
        case CYRINX_LINK_EVENT_COMMAND_REJECTED:
            // A send the link refused, for example because the connection had just ended. Other refused
            // requests, such as disconnecting when nothing is connected, are left out.
            guard sends.remove(raw.command) != nil else { return nil }
            return .notDelivered(raw.command, mayHaveArrived: false)
        case CYRINX_LINK_EVENT_EVENTS_LOST:
            return .eventsLost
        case CYRINX_LINK_EVENT_LIFECYCLE:
            return raw.state == CYRINX_SESSION_LIFECYCLE_FAILED.rawValue ? .failed : nil
        default:
            return nil
        }
    }

    private func nextMessage() throws -> [UInt8]? {
        var transfer: UInt64 = 0
        var length = 0
        guard try Self.found(cyrinx_link_mailbox_peek(handle, &transfer, &length), "cyrinx_link_mailbox_peek")
        else { return nil }
        var message = [UInt8](repeating: 0, count: length)
        try Self.check(cyrinx_link_claim(handle, transfer, &message, length, &length), "cyrinx_link_claim")
        return message
    }

    /// False when there was nothing to read; any other problem is an error.
    private static func found(_ status: Int32, _ call: String) throws -> Bool {
        if status == CYRINX_STATUS_ERR_NOT_FOUND { return false }
        try check(status, call)
        return true
    }

    private static func check(_ status: Int32, _ call: String) throws {
        if status != CYRINX_STATUS_OK { throw Failure(call: call, status: status) }
    }
}
