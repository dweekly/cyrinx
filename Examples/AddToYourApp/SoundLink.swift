import CCyrinx

/// One end of a Cyrinx live link, wrapped for an app. Copy this file into your own app and change it.
///
/// Use it from one thread or queue: `start`, then `update` about 100 times a second for as long as the
/// link runs. Sound comes from elsewhere: on a Mac, `LiveLinkAudioIO` connects `handle` to the
/// microphone and speaker (see `playWithSound` in main.swift).
///
/// **Nothing here proves who the other device is, and anyone in earshot can receive what you send.**
final class SoundLink {
    enum Event {
        /// Another device answered, and messages can be sent now.
        case connected
        /// The connection ended. The link goes on looking for a device.
        case disconnected
        /// A whole message arrived. Its bytes come from a stranger: check them before using them.
        case received([UInt8])
        /// The other device confirmed that it holds the whole message with this number.
        case delivered(UInt64)
        /// The message was not confirmed. When `mayHaveArrived` is true, only the receipt may be
        /// missing, so sending it again could deliver it twice.
        case notDelivered(UInt64, mayHaveArrived: Bool)
        /// `stop` has finished, and it is safe to stop the sound and let go of this object.
        case stopped
    }

    struct Failure: Error {
        let call: String
        let status: Int32
    }

    /// The C link, for the code that plays and records its sound.
    let handle: OpaquePointer

    /// - Parameters:
    ///   - sendProfile: The numbered signal format this device sends.
    ///   - receiveProfile: The format it listens for. It must be what the other device sends.
    ///   - microphones: 1, or 2 when the sound code supplies two microphones.
    init(sendProfile: UInt32, receiveProfile: UInt32, microphones: Int) throws {
        var config = cyrinx_link_config_t()
        cyrinx_link_config_init(&config)
        config.tx_profile_id = sendProfile
        config.rx_profile_id = receiveProfile
        config.channel_count = UInt32(microphones)
        config.random_seed = UInt64.random(in: 1...UInt64.max)  // each device needs its own
        config.max_message_bytes = 4096
        var created: OpaquePointer?
        try Self.check(cyrinx_link_create(&config, &created), "cyrinx_link_create")
        handle = created!
    }

    /// Stop the sound first: nothing may use `handle` after this.
    deinit { cyrinx_link_destroy(handle) }

    /// Starts looking for another device, and connects when it finds one.
    func start() throws { try Self.check(cyrinx_link_start(handle, nil), "cyrinx_link_start") }

    /// Asks to stop. Keep the sound running and keep calling `update` until it reports `stopped`.
    func stop() throws { try Self.check(cyrinx_link_stop(handle, nil), "cyrinx_link_stop") }

    /// Queues a message of 1 to 4,096 bytes and returns its number. Call it after `connected`.
    @discardableResult
    func send(_ message: [UInt8]) throws -> UInt64 {
        var number: UInt64 = 0
        try Self.check(cyrinx_link_send(handle, message, message.count, 0, &number), "cyrinx_link_send")
        return number
    }

    /// Does the work that is due, decoding included, and returns what happened.
    func update() throws -> [Event] {
        let status = cyrinx_link_service(handle)
        var events: [Event] = []
        var raw = cyrinx_link_event_t()
        raw.struct_size = CYRINX_LINK_EVENT_V1_SIZE
        raw.abi_version = CYRINX_LINK_ABI_VERSION
        while cyrinx_link_poll_event(handle, &raw) == CYRINX_STATUS_OK {
            if let event = translate(raw) { events.append(event) }
        }
        // Messages are collected here, not from their events, so a full event queue cannot lose one.
        while let message = try nextMessage() { events.append(.received(message)) }
        try Self.check(status, "cyrinx_link_service")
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
            if raw.outcome == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED { return .delivered(raw.command) }
            return .notDelivered(
                raw.command, mayHaveArrived: raw.outcome == CYRINX_LINK_OUTCOME_UNCONFIRMED)
        case CYRINX_LINK_EVENT_COMMAND_REJECTED:
            // A send the link refused, for example because the connection had just ended.
            return .notDelivered(raw.command, mayHaveArrived: false)
        case CYRINX_LINK_EVENT_LIFECYCLE:
            return raw.state == CYRINX_SESSION_LIFECYCLE_STOPPED.rawValue ? .stopped : nil
        default:
            return nil
        }
    }

    private func nextMessage() throws -> [UInt8]? {
        var transfer: UInt64 = 0
        var length = 0
        guard cyrinx_link_mailbox_peek(handle, &transfer, &length) == CYRINX_STATUS_OK else { return nil }
        var message = [UInt8](repeating: 0, count: length)
        try Self.check(cyrinx_link_claim(handle, transfer, &message, length, &length), "cyrinx_link_claim")
        return message
    }

    private static func check(_ status: Int32, _ call: String) throws {
        if status != CYRINX_STATUS_OK { throw Failure(call: call, status: status) }
    }
}
