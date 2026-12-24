import Foundation

/// Every picture of one conversation, both directions: the rows to show, the next message to put on
/// the link, and the answers owed. It does no input or output and keeps no clock; the chat model feeds
/// it events and sends what `nextMessage` returns.
///
/// At most one of its messages is on its way at a time, and none starts while a message of the person's
/// is unfinished, because one part holds the link for tens of seconds.
public struct ChatPictureExchange: Sendable {
    /// One picture in the conversation.
    public struct Row: Identifiable, Equatable, Sendable {
        public enum State: Equatable, Sendable {
            case sending(ChatPictureSender.State)
            case receiving
            /// Every byte is here; the system decoder is trying it.
            case checking
            case received
            /// It was not a picture this app shows. Nothing of it is kept.
            case refused
            /// Unfinished, and thrown away to make room for others.
            case abandoned
        }

        public let id: String
        public let direction: ChatMessage.Direction
        public let width: Int
        public let height: Int
        public let totalLength: Int
        /// Bytes confirmed by the other device's link (outgoing) or held here (incoming).
        public internal(set) var length = 0
        public internal(set) var state: State
        /// The picture itself, once it may be shown. Nil again when it is no longer kept.
        public internal(set) var picture: ChatPicture?
        /// How many messages the conversation had when this row appeared, for its place in the list.
        public let precedingMessageCount: Int
    }

    /// A complete picture for the system decoder. Answer with `decoded`.
    public struct Undecoded: Equatable, Sendable {
        public let key: ChatPictureReceiver.Key
        public let picture: ChatPicture
    }

    private enum Message: Sendable {
        case part(row: String)
        case answer(ChatPictureStatus, to: String)
    }

    public private(set) var rows: [Row] = []

    /// How many pictures may wait to be sent.
    public static let maxUnfinishedSends = 4
    /// Compressed bytes of finished pictures kept for display.
    public static let maxKeptBytes = 1_048_576
    /// Connected silence after the last part before asking the other app again.
    public static let confirmationTimeoutMs: Int64 = 60_000
    /// How often in a row the link may turn a message away before a picture stops by itself.
    static let maxRefusals = 10
    /// Answers waiting for the link; one for each picture, oldest dropped.
    static let maxAnswers = 16

    private let partLength: Int
    private var senders: [String: ChatPictureSender] = [:]
    private var receiver: ChatPictureReceiver
    private var answers: [(status: ChatPictureStatus, peer: String)] = []
    private var peer: String?
    private var outstanding: Message?
    private var outstandingId: String?
    private var refusals = 0
    private var silentSince: [String: Int64] = [:]

    /// `partLength` is the data of one full turn of the local link.
    public init(partLength: Int, sha256: @escaping @Sendable (Data) -> Data) {
        self.partLength = partLength
        receiver = ChatPictureReceiver(sha256: sha256)
    }

    /// True while time alone, or a free link, can give `nextMessage` something to return: ask it now and
    /// then. False while everything waits for a connection or for the person.
    public var isActive: Bool {
        guard peer != nil else { return false }
        return !answers.isEmpty
            || senders.values.contains { $0.state == .sending || $0.state == .awaitingConfirmation }
    }

    // MARK: Connection

    public mutating func connected(to peerIdHex: String) {
        if peer != nil { disconnected() }
        peer = peerIdHex
        for id in senders.keys { change(id) { $0.connected(to: peerIdHex) } }
    }

    public mutating func disconnected() {
        peer = nil
        outstanding = nil
        outstandingId = nil
        answers = []
        for id in senders.keys { change(id) { $0.disconnected() } }
    }

    // MARK: The person's choices

    /// Queues a picture. False when too many are unfinished already.
    public mutating func send(_ picture: ChatPicture, precedingMessageCount: Int) -> Bool {
        let id = "picture-out-\(picture.id.hexString)"
        guard senders.count < Self.maxUnfinishedSends, !rows.contains(where: { $0.id == id }) else { return false }
        senders[id] = ChatPictureSender(picture: picture, partLength: partLength)
        rows.append(
            Row(
                id: id, direction: .outgoing, width: picture.width, height: picture.height,
                totalLength: picture.data.count, state: .sending(.disconnected), picture: picture,
                precedingMessageCount: precedingMessageCount))
        if let peer { change(id) { $0.connected(to: peer) } }
        return true
    }

    /// Stops a picture for good. Returns the message on its way for it, which the caller cancels.
    public mutating func cancel(_ id: String) -> String? {
        change(id) { $0.cancel() }
        if case .part(id) = outstanding { return outstandingId }
        return nil
    }

    /// Tries again after a part failed.
    public mutating func resume(_ id: String) {
        refusals = 0
        change(id) { $0.resume() }
    }

    /// Starts over with the device that is connected now.
    public mutating func sendToCurrentPeer(_ id: String) {
        change(id) { $0.sendToCurrentPeer() }
    }

    // MARK: Sending

    /// The next message for the link, or nil. Each one returned must be answered with `accepted` or
    /// `turnedAway`. `personWaiting` is true while a message of the person's is unfinished.
    public mutating func nextMessage(personWaiting: Bool, nowMs: Int64) -> ChatContent? {
        for id in senders.keys {
            guard senders[id]?.state == .awaitingConfirmation else {
                silentSince[id] = nil
                continue
            }
            let since = silentSince[id] ?? nowMs
            silentSince[id] = since
            if nowMs - since >= Self.confirmationTimeoutMs {
                silentSince[id] = nil
                change(id) { $0.confirmationOverdue() }
            }
        }
        guard peer != nil, outstanding == nil else { return nil }
        // Answers are short, and the other device stands still without them.
        if !answers.isEmpty {
            let answer = answers.removeFirst()
            outstanding = .answer(answer.status, to: answer.peer)
            return .pictureStatus(answer.status)
        }
        guard !personWaiting else { return nil }
        for id in rows.map(\.id) {
            guard var sender = senders[id], let part = sender.nextPart() else { continue }
            senders[id] = sender
            outstanding = .part(row: id)
            return .picturePart(part)
        }
        return nil
    }

    /// The link took the message under this id. True when it is no longer wanted and should be cancelled.
    public mutating func accepted(messageIdHex: String) -> Bool {
        refusals = 0
        guard let outstanding else { return true }
        outstandingId = messageIdHex
        if case .part(let row) = outstanding { return senders[row] == nil }
        return false
    }

    /// The link did not take the message. It is offered again on a later `nextMessage`.
    public mutating func turnedAway() {
        guard let message = outstanding else { return }
        outstanding = nil
        refusals += 1
        switch message {
        case .part(let row):
            let again = refusals < Self.maxRefusals
            change(row) {
                $0.partEnded(delivered: false)
                if again { $0.resume() }
            }
        case .answer(let status, let to):
            if refusals < Self.maxRefusals { answers.insert((status, to), at: 0) }
        }
    }

    /// A message ended, delivered or not. False when it was not one of these.
    public mutating func ended(messageIdHex: String, delivered: Bool) -> Bool {
        guard let message = outstanding, outstandingId == messageIdHex else { return false }
        outstanding = nil
        outstandingId = nil
        // An answer that got lost is not repeated: the sender asks again.
        if case .part(let row) = message { change(row) { $0.partEnded(delivered: delivered) } }
        return true
    }

    // MARK: Receiving

    /// Takes a part or a status from the other device. Returns a picture that is complete.
    public mutating func received(
        _ content: ChatContent, from senderIdHex: String, precedingMessageCount: Int
    ) -> Undecoded? {
        switch content {
        case .text, .contact:
            return nil
        case .pictureStatus(let status):
            change("picture-out-\(status.pictureId.hexString)") { $0.received(status, from: senderIdHex) }
            return nil
        case .picturePart(let part):
            let key = ChatPictureReceiver.Key(senderIdHex: senderIdHex, pictureId: part.pictureId)
            let result = receiver.receive(part, from: senderIdHex)
            if let answer = result.answer { owe(answer, to: senderIdHex) }
            for evicted in result.evicted { update(evicted) { $0.state = .abandoned } }
            let refused = result.answer?.state == .refused
            guard result.held != nil || result.assembled != nil || refused else { return nil }
            let id = Self.rowId(key)
            if !rows.contains(where: { $0.id == id }) {
                rows.append(
                    Row(
                        id: id, direction: .incoming, width: part.width, height: part.height,
                        totalLength: part.totalLength, state: .receiving, precedingMessageCount: precedingMessageCount))
            }
            update(key) {
                // A repeat of a picture already shown, after its id was forgotten, changes nothing.
                guard $0.state != .received else { return }
                $0.length = result.held ?? (refused ? 0 : part.totalLength)
                $0.state = refused ? .refused : result.assembled == nil ? .receiving : .checking
            }
            return result.assembled.map { Undecoded(key: key, picture: $0) }
        }
    }

    /// The system decoder's verdict on a complete picture.
    public mutating func decoded(_ undecoded: Undecoded, shown: Bool) {
        guard let answer = receiver.finish(undecoded.key, shown: shown) else { return }
        owe(answer, to: undecoded.key.senderIdHex)
        update(undecoded.key) {
            guard $0.state != .received else { return }
            $0.state = shown ? .received : .refused
            $0.picture = shown ? undecoded.picture : nil
        }
        dropOldPictures()
    }

    // MARK: Internals

    private static func rowId(_ key: ChatPictureReceiver.Key) -> String {
        "picture-in-\(key.senderIdHex)-\(key.pictureId.hexString)"
    }

    private mutating func owe(_ status: ChatPictureStatus, to peerIdHex: String) {
        guard peerIdHex == peer else { return }
        // Only the newest word on each picture matters.
        answers.removeAll { $0.status.pictureId == status.pictureId }
        answers.append((status, peerIdHex))
        if answers.count > Self.maxAnswers { answers.removeFirst() }
    }

    private mutating func update(_ key: ChatPictureReceiver.Key, _ body: (inout Row) -> Void) {
        let id = Self.rowId(key)
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        body(&rows[index])
    }

    private mutating func change(_ id: String, _ body: (inout ChatPictureSender) -> Void) {
        guard var sender = senders[id], let index = rows.firstIndex(where: { $0.id == id }) else { return }
        body(&sender)
        rows[index].state = .sending(sender.state)
        rows[index].length = sender.sentLength
        senders[id] = sender.state.isFinal ? nil : sender
        if sender.state.isFinal {
            silentSince[id] = nil
            dropOldPictures()
        }
    }

    private mutating func dropOldPictures() {
        var kept = 0
        for index in rows.indices.reversed() where senders[rows[index].id] == nil {
            guard let picture = rows[index].picture else { continue }
            kept += picture.data.count
            if kept > Self.maxKeptBytes { rows[index].picture = nil }
        }
    }
}
