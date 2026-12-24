import CCyrinx

/// One end of a Cyrinx live link, wrapped for an app. Copy this file into your own app and change it.
///
/// Use it from one thread or queue: `start`, then `update` about 100 times a second for as long as the
/// link runs. To finish, call `disconnect`, wait until not `isConnected`, call `stop`, and go on
/// calling `update` until `isStopped`. Put a time limit on both waits.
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
        /// A confirmation came back that the other device holds the whole message with this number.
        /// That does not say its app has read or saved it, and confirmations can be faked.
        case delivered(UInt64)
        /// The message was not confirmed. When `mayHaveArrived` is true nobody can tell whether it
        /// did, so sending it again could deliver it twice.
        case notDelivered(UInt64, mayHaveArrived: Bool)
        /// `update` was called too rarely and some events were dropped. A result you are waiting for
        /// may never come. Received messages are not affected.
        case eventsLost
        /// The link could not start, or failed, and will do nothing more. `stop` it, and use a new one.
        case failed
        /// A call into the C library went wrong. The link may recover, so go on calling `update`.
        case problem(Failure)
    }

    struct Failure: Error {
        let call: String
        let status: Int32
    }

    /// The C link, for the code that plays and records its sound.
    let handle: OpaquePointer

    private var sends: Set<UInt64> = []
    private var startNumber: UInt64 = 0
    private var stopNumber: UInt64 = 0
    private var stopRequested = false
    private var stopSeen = false

    /// - Parameters:
    ///   - sendProfile: The numbered signal format this device sends.
    ///   - receiveProfile: The format another kind of device sends. The link listens for this one and
    ///     for `sendProfile`, so it also hears a device like itself.
    ///   - microphones: 1, or 2 when the sound code supplies two microphones.
    ///   - maxMessageBytes: The largest message to send or accept, at most 65,536. A message must fit
    ///     the limits of both devices.
    init(
        sendProfile: UInt32, receiveProfile: UInt32, microphones: Int, maxMessageBytes: UInt32 = 4096
    ) throws {
        guard (1...2).contains(microphones) else {
            throw Failure(call: "microphones must be 1 or 2", status: CYRINX_STATUS_ERR_INVALID_ARGUMENT)
        }
        var config = cyrinx_link_config_t()
        cyrinx_link_config_init(&config)
        config.tx_profile_id = sendProfile
        config.rx_profile_id = receiveProfile
        if receiveProfile != sendProfile { config.second_rx_profile_id = sendProfile }
        config.channel_count = UInt32(microphones)
        config.random_seed = UInt64.random(in: 1...UInt64.max)  // each device needs its own
        config.max_message_bytes = maxMessageBytes
        var created: OpaquePointer?
        try Self.check(cyrinx_link_create(&config, &created), "cyrinx_link_create")
        handle = created!
    }

    /// Stop the sound first: nothing may use `handle` after this.
    deinit { cyrinx_link_destroy(handle) }

    /// Starts looking for another device, and connects when it finds one.
    func start() throws {
        try Self.check(cyrinx_link_start(handle, &startNumber), "cyrinx_link_start")
        stopRequested = false
        stopSeen = false
    }

    /// Ends the connection politely. The link first tries to send any receipt this device still owes.
    /// `stop` alone would skip that, leaving the other device unsure about a message that arrived.
    /// Messages of your own that are not finished are given up.
    func disconnect() throws { try Self.check(cyrinx_link_disconnect(handle, nil), "cyrinx_link_disconnect") }

    /// Asks to stop. Keep the sound running and keep calling `update` until `isStopped`.
    func stop() throws {
        try Self.check(cyrinx_link_stop(handle, &stopNumber), "cyrinx_link_stop")
        stopRequested = true
        stopSeen = false
    }

    /// True once `stop` has finished. Then it is safe to stop the sound and let go of this object.
    var isStopped: Bool { stopSeen && snapshot?.lifecycle == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue }

    /// True from when a connection is ready until it has ended, including while it is being closed.
    var isConnected: Bool { snapshot?.connection_state == CYRINX_LINK_CONNECTION_ACTIVE }

    private var snapshot: cyrinx_link_snapshot_t? {
        var snapshot = cyrinx_link_snapshot_t()
        snapshot.struct_size = CYRINX_LINK_SNAPSHOT_V1_SIZE
        snapshot.abi_version = CYRINX_LINK_ABI_VERSION
        return cyrinx_link_snapshot(handle, &snapshot) == CYRINX_STATUS_OK ? snapshot : nil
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

    /// Does the work that is due, decoding included, and returns what happened. It does not throw,
    /// because messages can arrive in the same call in which something else goes wrong.
    func update() -> [Event] {
        let status = cyrinx_link_service(handle)
        stopSeen = stopRequested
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
            if let failure = error as? Failure { events.append(.problem(failure)) }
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
            if raw.command == startNumber { return .failed }
            if raw.command == stopNumber {
                return .problem(Failure(call: "stopping the link", status: raw.status))
            }
            // A send the link refused, for example because the connection had just ended. Refusing to
            // disconnect when nothing is connected needs no answer.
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
