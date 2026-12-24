import CCyrinx
import Testing

/// A message for a connection that has ended must not go out on the one that replaced it, and a
/// program must be able to tell on which connection a message arrived without having read every event.
@Suite("Live link: sends and received messages belong to a connection")
struct CyrinxLinkConnectionTests {
    private static func connect(_ pair: LinkVirtualChannel) -> Bool {
        pair.a.start()
        pair.b.start()
        return pair.run(seconds: 160) { pair.a.isConnected && pair.b.isConnected }
    }

    private static func activeConnection(_ end: LinkEndpoint) throws -> cyrinx_link_event_t {
        try #require(
            end.events.last {
                $0.kind == CYRINX_LINK_EVENT_CONNECTION && $0.state == CYRINX_LINK_CONNECTION_ACTIVE
            })
    }

    private static func sendOn(_ end: LinkEndpoint, _ connection: UInt64, _ bytes: [UInt8]) throws -> UInt64 {
        var command: UInt64 = 0
        try #require(
            cyrinx_link_send_on(end.link, connection, bytes, bytes.count, 0, &command) == CYRINX_STATUS_OK)
        return command
    }

    private static func isRefused(_ end: LinkEndpoint, _ command: UInt64) -> Bool {
        end.events.contains {
            $0.kind == CYRINX_LINK_EVENT_COMMAND_REJECTED && $0.command == command
                && $0.status == CYRINX_STATUS_ERR_STATE && $0.reason == CYRINX_LINK_REASON_NOT_CONNECTED
        }
    }

    static func peekEntry(_ end: LinkEndpoint) -> (cyrinx_abi_status_t, cyrinx_link_mailbox_entry_t) {
        var entry = cyrinx_link_mailbox_entry_t()
        entry.struct_size = CYRINX_LINK_MAILBOX_ENTRY_V1_SIZE
        entry.abi_version = CYRINX_LINK_ABI_VERSION
        let status = cyrinx_link_mailbox_peek_entry(end.link, &entry)
        return (status, entry)
    }

    @Test("A message sent on a connection arrives, and its mailbox entry names where it came from")
    func entryNamesConnection() throws {
        let pair = try makeLinkPair(seed: 11)
        try #require(Self.connect(pair))
        let atA = try Self.activeConnection(pair.a)
        let atB = try Self.activeConnection(pair.b)
        let message = Array("only for you".utf8)
        _ = try Self.sendOn(pair.a, atA.connection, message)
        try #require(
            pair.run(seconds: 150) {
                pair.a.terminal(direction: CYRINX_LINK_DIRECTION_OUTBOUND).last?.outcome
                    == CYRINX_LINK_OUTCOME_RECEIPT_CONFIRMED
            })
        let received = try #require(pair.b.terminal(direction: CYRINX_LINK_DIRECTION_INBOUND).last)
        let (status, entry) = Self.peekEntry(pair.b)
        #expect(status == CYRINX_STATUS_OK)
        #expect(entry.transfer == received.transfer && entry.length == UInt64(message.count))
        #expect(entry.connection == atB.connection && entry.peer == atB.peer && entry.peer != 0)
        #expect(entry.peer_wire_id == atB.peer_wire_id && entry.peer_wire_id == atA.local_wire_id)
        #expect(
            withUnsafeBytes(of: entry.sha256) { Array($0) }
                == withUnsafeBytes(of: received.sha256) { Array($0) })
        #expect(pair.b.claim(entry.transfer) == message)
        #expect(Self.peekEntry(pair.b).0 == CYRINX_STATUS_ERR_NOT_FOUND)
    }

    @Test("A message for a connection that was replaced is refused, not sent on the new one")
    func replacedConnectionRefuses() throws {
        let pair = try makeLinkPair(seed: 11)
        try #require(Self.connect(pair))
        let old = try Self.activeConnection(pair.a).connection
        let closing = pair.a.disconnectCommand()
        #expect(closing != 0)
        try #require(
            pair.run(seconds: 120) {
                pair.a.connection(CYRINX_LINK_CONNECTION_CLOSED) != nil
                    && pair.b.connection(CYRINX_LINK_CONNECTION_CLOSED) != nil
            })
        let whileClosed = try Self.sendOn(pair.a, old, [1])
        pair.a.start()  // allows it to connect again
        try #require(pair.run(seconds: 300) { pair.a.isConnected && pair.b.isConnected })
        #expect(Self.isRefused(pair.a, whileClosed))
        #expect(try Self.activeConnection(pair.a).connection != old)
        let started = pair.a.snapshot().transfers_started
        let stale = try Self.sendOn(pair.a, old, [2])
        // The same low 32 bits as the active connection, but not its id.
        let active = try Self.activeConnection(pair.a).connection
        let wide = try Self.sendOn(pair.a, active + (1 << 32), [3])
        pair.run(seconds: 0.1)
        #expect(Self.isRefused(pair.a, stale) && Self.isRefused(pair.a, wide))
        #expect(pair.a.snapshot().transfers_started == started)
    }

    @Test("Bad arguments are refused at once")
    func badArguments() throws {
        let end = try LinkEndpoint(name: "A") { liveLinkConfig(&$0, seed: 5, txProfile: 12, rxProfile: 14) }
        let invalid = CYRINX_STATUS_ERR_INVALID_ARGUMENT
        #expect(cyrinx_link_send_on(nil, 1, [1], 1, 0, nil) == invalid)
        #expect(cyrinx_link_send_on(end.link, 0, [1], 1, 0, nil) == invalid)
        #expect(cyrinx_link_send_on(end.link, 1, nil, 1, 0, nil) == invalid)
        #expect(cyrinx_link_send_on(end.link, 1, [1], 1, 2, nil) == invalid)
        #expect(cyrinx_link_mailbox_peek_entry(end.link, nil) == invalid)
        var unversioned = cyrinx_link_mailbox_entry_t()
        #expect(cyrinx_link_mailbox_peek_entry(end.link, &unversioned) == invalid)
        unversioned.struct_size = CYRINX_LINK_MAILBOX_ENTRY_V1_SIZE
        unversioned.abi_version = CYRINX_LINK_ABI_VERSION + 1
        #expect(cyrinx_link_mailbox_peek_entry(end.link, &unversioned) == invalid)
        unversioned.struct_size = CYRINX_LINK_MAILBOX_ENTRY_V1_SIZE - 1
        unversioned.abi_version = CYRINX_LINK_ABI_VERSION
        #expect(cyrinx_link_mailbox_peek_entry(end.link, &unversioned) == invalid)
        #expect(Self.peekEntry(end).0 == CYRINX_STATUS_ERR_NOT_FOUND)
    }
}
