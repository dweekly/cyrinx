import Foundation

/// Platform-neutral chat transport contract. Apps/Chat/CONTRACT.md §1.8.
///
/// Consumed by UI models (never touched directly by UI code -- see
/// Apps/Chat/README.md); implemented here by `SimulatedChatTransportClient`
/// and, in C3-31, by a live Cyrinx 3 SDK adapter behind the same contract.
public protocol ChatTransportClient {
    func start() async throws
    func stop() async

    /// Bounded, buffering newest 512 (drop-oldest); see the `eventSeq`
    /// gap-detection contract and bounded-buffer policy documented on
    /// `ChatEvent` and implemented by `ChatEventEmitter`
    /// (CONTRACT.md §1.7): a consumer detects drops by watching for
    /// `eventSeq` gaps (`gap = currentEventSeq - previousEventSeq - 1`);
    /// survivors keep their true, originally assigned `eventSeq` and
    /// relative order, so a gap is always detectable even though it is
    /// never actively resynced in this sample.
    var events: AsyncStream<ChatEvent> { get }

    func connect(toPeer idHex: String) async throws
    func disconnect() async

    /// Returns on queue acceptance, NOT delivery -- see
    /// `ChatMessageDisplayStatus`'s honest-delivery caveat (CONTRACT.md
    /// §1.5). The returned string is the new message's `messageIdHex`.
    func send(content: ChatContent) async throws -> String
    /// Like `send(content:)`, but fails when the current connection is with any other peer. A transport
    /// whose connections change without being asked checks that together with taking the message.
    func send(content: ChatContent, onlyTo peerIdHex: String) async throws -> String
    func cancelSend(messageIdHex: String) async

    /// The peer of the current connection, when the transport chose it itself (the live link does).
    /// Nil otherwise: the peer is then the one `connect(toPeer:)` named.
    var connectedPeerIdHex: String? { get }
}

extension ChatTransportClient {
    public var connectedPeerIdHex: String? { nil }

    public func send(content: ChatContent, onlyTo peerIdHex: String) async throws -> String {
        try await send(content: content)
    }

    /// Sends a text.
    public func send(body: String) async throws -> String {
        try await send(content: .text(body))
    }
}
