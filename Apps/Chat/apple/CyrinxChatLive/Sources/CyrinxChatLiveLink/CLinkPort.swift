import CCyrinx
import CyrinxChatLive
import Foundation

/// The sound formats (profiles) one end of a chat sends in and listens for. Every kind of device
/// listens for what every kind sends, so any two can find each other (issue #230).
public struct ChatLinkProfiles: Sendable, Equatable {
    public var tx: UInt32
    public var rx: UInt32
    /// A second profile to listen for, or 0 for none.
    public var secondRx: UInt32

    public init(tx: UInt32, rx: UInt32, secondRx: UInt32) {
        self.tx = tx
        self.rx = rx
        self.secondRx = secondRx
    }

    public static let mac = ChatLinkProfiles(tx: 12, rx: 14, secondRx: 12)
    /// What an iPhone uses, and the Android chat (`LiveLinkPort.kt`).
    public static let phone = ChatLinkProfiles(tx: 14, rx: 12, secondRx: 14)
}

/// A `LinkPort` over one C live link (`cyrinx_link_t`). Worker calls only; whoever drives the
/// link's clock (the Mac's audio devices, or `JoinedLinkPair`) is stopped by `shutdown()` through
/// the closure given to `onShutdown` before the link is destroyed.
public final class CLinkPort: LinkPort, @unchecked Sendable {
    public let link: OpaquePointer
    public let maxMessageBytes: Int
    private var beforeDestroy: (() -> Void)?
    private var askAudio: (() -> String?)?
    /// What the system granted when the audio started, in one line; nil where it does not say.
    public internal(set) var audioReport: String?
    private var destroyed = false
    private var eventScratch = cyrinx_link_event_t()

    /// The link configuration the chat uses: a message limit sized to one chat envelope, and the
    /// C defaults otherwise, the control sound among them.
    public static func chatConfig(profiles: ChatLinkProfiles, channels: Int, seed: UInt64)
        -> cyrinx_link_config_t
    {
        var config = cyrinx_link_config_t()
        cyrinx_link_config_init(&config)
        config.tx_profile_id = profiles.tx
        config.rx_profile_id = profiles.rx
        config.second_rx_profile_id = profiles.secondRx
        config.channel_count = UInt32(channels)
        config.random_seed = seed
        config.max_message_bytes = UInt32(chatMaxMessageBytes)
        return config
    }

    /// Room for the largest chat envelope, a picture part of 32,139 bytes: the adapter refuses
    /// anything larger before it reaches the link, and the receiver drops it before decoding.
    public static let chatMaxMessageBytes = 32_768

    public init(config: cyrinx_link_config_t) throws(CLinkPortError) {
        var config = config
        var out: OpaquePointer?
        let status = cyrinx_link_create(&config, &out)
        guard status == CYRINX_STATUS_OK, let out else { throw .createFailed(status: status) }
        link = out
        maxMessageBytes = Int(config.max_message_bytes)
    }

    deinit {
        if !destroyed { shutdown() }
    }

    /// Runs `action` in `shutdown()`, before the link is destroyed.
    func onShutdown(_ action: @escaping () -> Void) { beforeDestroy = action }

    /// Asks `problem` for a reason to end whenever `audioProblem()` is called.
    func watchAudio(_ problem: @escaping () -> String?) { askAudio = problem }

    public func audioProblem() -> String? { askAudio?() }

    public func start() -> Bool { cyrinx_link_start(link, nil) == CYRINX_STATUS_OK }

    public func stop() -> Bool { cyrinx_link_stop(link, nil) == CYRINX_STATUS_OK }

    public func disconnect() -> Bool { cyrinx_link_disconnect(link, nil) == CYRINX_STATUS_OK }

    public func send(_ payload: [UInt8], on connection: UInt64) -> LinkSendResult {
        var command: UInt64 = 0
        let status = payload.withUnsafeBufferPointer {
            cyrinx_link_send_on(link, connection, $0.baseAddress, $0.count, 0, &command)
        }
        if status == CYRINX_STATUS_OK { return .accepted(command: command) }
        if status == CYRINX_STATUS_ERR_BUSY { return .busy }
        return .refused(status: status)
    }

    public func cancel(transfer: UInt64) -> Bool {
        cyrinx_link_cancel(link, transfer, nil) == CYRINX_STATUS_OK
    }

    public func service() { _ = cyrinx_link_service(link) }

    public func pollEvent() -> LinkPortEvent? {
        eventScratch = cyrinx_link_event_t()
        eventScratch.struct_size = CYRINX_LINK_EVENT_V1_SIZE
        eventScratch.abi_version = CYRINX_LINK_ABI_VERSION
        guard cyrinx_link_poll_event(link, &eventScratch) == CYRINX_STATUS_OK else { return nil }
        let e = eventScratch
        var out = LinkPortEvent(kind: e.kind)
        out.status = e.status
        out.state = e.state
        out.reason = e.reason
        out.outcome = e.outcome
        out.direction = e.direction
        out.role = e.role
        out.peerWireId = e.peer_wire_id
        out.localWireId = e.local_wire_id
        out.fragmentsTotal = e.fragments_total
        out.fragmentsValid = e.fragments_valid
        out.fragmentMask = e.fragment_mask
        out.tick = e.tick
        out.command = e.command
        out.transfer = e.transfer
        out.bytes = e.bytes
        out.connection = e.connection
        out.value = e.value
        let digest = withUnsafeBytes(of: e.sha256) { Array($0) }
        out.sha256 = digest.allSatisfy { $0 == 0 } ? nil : digest
        return out
    }

    public func mailboxPeek() -> LinkMailboxEntry? {
        var entry = cyrinx_link_mailbox_entry_t()
        entry.struct_size = CYRINX_LINK_MAILBOX_ENTRY_V1_SIZE
        entry.abi_version = CYRINX_LINK_ABI_VERSION
        guard cyrinx_link_mailbox_peek_entry(link, &entry) == CYRINX_STATUS_OK else { return nil }
        return .init(transfer: entry.transfer, connection: entry.connection, peerWireId: entry.peer_wire_id)
    }

    public func claim(transfer: UInt64) -> [UInt8]? {
        // One claim sized from the peek; the link bounds every message by max_message_bytes.
        var buffer = [UInt8](repeating: 0, count: max(maxMessageBytes, 1))
        var length = 0
        let status = buffer.withUnsafeMutableBufferPointer {
            cyrinx_link_claim(link, transfer, $0.baseAddress, $0.count, &length)
        }
        guard status == CYRINX_STATUS_OK, length <= buffer.count else { return nil }
        return Array(buffer.prefix(length))
    }

    public func lifecycle() -> UInt32 {
        var snapshot = cyrinx_link_snapshot_t()
        snapshot.struct_size = CYRINX_LINK_SNAPSHOT_V1_SIZE
        snapshot.abi_version = CYRINX_LINK_ABI_VERSION
        guard cyrinx_link_snapshot(link, &snapshot) == CYRINX_STATUS_OK else {
            return LinkConstants.lifecycleFailed
        }
        return snapshot.lifecycle
    }

    public func counters() -> [String: UInt64] {
        var s = cyrinx_link_snapshot_t()
        s.struct_size = CYRINX_LINK_SNAPSHOT_V1_SIZE
        s.abi_version = CYRINX_LINK_ABI_VERSION
        guard cyrinx_link_snapshot(link, &s) == CYRINX_STATUS_OK else { return [:] }
        return [
            "lifecycle": UInt64(s.lifecycle), "connection_state": UInt64(s.connection_state),
            "captured_samples": s.captured_samples, "rendered_samples": s.rendered_samples,
            "frames_received": s.frames_received, "control_received": s.control_received,
            "transmissions": s.transmissions,
            "frames_unparsed": s.frames_unparsed, "fragments_damaged": s.fragments_damaged,
            "frames_ignored": s.frames_ignored, "self_frames_gated": s.self_frames_gated,
            "self_frames_by_id": s.self_frames_by_id, "carrier_deferrals": s.carrier_deferrals,
            "receiver_overflows": s.receiver_overflows, "render_underruns": s.render_underruns,
            "events_dropped": s.events_dropped, "engine_control_rejected": s.engine_control_rejected,
        ]
    }

    public func shutdown() {
        guard !destroyed else { return }
        destroyed = true
        beforeDestroy?()
        beforeDestroy = nil
        askAudio = nil
        cyrinx_link_destroy(link)
    }
}

public enum CLinkPortError: Error, Equatable, Sendable {
    case createFailed(status: Int32)
}
