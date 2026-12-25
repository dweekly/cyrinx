import Foundation

/// Every picture of one conversation, both directions: the rows to show, the next message to put on
/// the link, and the answers owed. It does no input or output and keeps no clock; the chat model feeds
/// it events and sends what `nextMessage` returns.
///
/// At most one of its messages is on its way at a time. No part starts while a message of the person's is
/// unfinished, because one part holds the link for many seconds; the short answers do not wait.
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
        public let place: Place
        /// Tells it from another picture that its sender gives the same id.
        let digest: Data

        fileprivate func isSamePicture(as part: ChatPicturePart) -> Bool {
            digest == part.digest && totalLength == part.totalLength && width == part.width && height == part.height
        }
    }

    /// What the conversation held when a row appeared, for the row's place in the list.
    public struct Place: Equatable, Sendable {
        public let messages: Int
        public let gapNotices: Int

        public init(messages: Int, gapNotices: Int = 0) {
            self.messages = messages
            self.gapNotices = gapNotices
        }
    }

    /// A message for the link, and the only peer that may get it.
    public struct Outgoing: Equatable, Sendable {
        public let content: ChatContent
        public let peerIdHex: String
    }

    private struct Answer: Sendable {
        let status: ChatPictureStatus
        let peerIdHex: String
        /// How often the link did not take or deliver it.
        var failures = 0
        /// The picture is complete or refused, and that will not change.
        var isFinal: Bool { status.state != .holding }

        func isAbout(_ other: Answer) -> Bool {
            status.pictureId == other.status.pictureId && peerIdHex == other.peerIdHex
        }
    }

    private enum Message: Sendable {
        case part(row: String)
        case answer(Answer)
    }

    public private(set) var rows: [Row] = []

    /// How many pictures may wait to be sent.
    public static let maxUnfinishedSends = 4
    /// Compressed bytes of finished pictures kept for display.
    public static let maxKeptBytes = 1_048_576
    /// Connected silence after the last part before asking the other app again.
    public static let confirmationTimeoutMs: Int64 = 60_000
    /// How often in a row the link may turn a message away, or fail an answer, before it is given up.
    static let maxRefusals = 10
    /// Answers waiting for the link; one for each picture, oldest dropped.
    static let maxAnswers = 16

    private let partLength: Int
    private var senders: [String: ChatPictureSender] = [:]
    private var receiver: ChatPictureReceiver
    /// Owed to the devices they name, the newest last. The final ones outlive a connection: otherwise a
    /// picture whose last part arrived just before it broke would stay unconfirmed until its sender asks again.
    private var answers: [Answer] = []
    /// An answer has just failed: a picture that waits goes before the next try.
    private var picturesFirst = false
    /// The peer of the connection as the exchange knows it.
    public private(set) var peer: String?
    private var outstanding: Message?
    private var outstandingId: String?
    /// How often in a row the link turned away a part of each picture.
    private var refusals: [String: Int] = [:]
    /// Complete pictures for the system decoder. Each is still among the receiver's, so its limits hold here.
    private var undecoded: [ChatPictureReceiver.Assembled] = []
    private var isDecoding = false
    private var silentSince: [String: Int64] = [:]

    /// `partLength` is the most picture data to put in one message.
    public init(partLength: Int, sha256: @escaping @Sendable (Data) -> Data) {
        self.partLength = partLength
        receiver = ChatPictureReceiver(sha256: sha256)
    }

    /// True while time alone, or a free link, can give `nextMessage` something to return: ask it now and
    /// then. False while everything waits for a connection or for the person.
    public var isActive: Bool {
        guard peer != nil else { return false }
        return answers.contains { $0.peerIdHex == peer }
            || senders.values.contains { $0.state == .sending || $0.state == .awaitingConfirmation }
    }

    // MARK: Connection

    /// A connection to `peerIdHex` is up. Without effect when it is the one already known.
    public mutating func connected(to peerIdHex: String) {
        guard peer != peerIdHex else { return }
        if peer != nil { disconnected() }
        peer = peerIdHex
        for id in senders.keys { change(id) { $0.connected(to: peerIdHex) } }
    }

    public mutating func disconnected() {
        peer = nil
        if case .answer(let answer) = outstanding { retry(answer) }
        outstanding = nil
        outstandingId = nil
        // The word on an unfinished picture may be out of date by the next connection.
        answers.removeAll { !$0.isFinal }
        // Only silence while connected counts.
        silentSince = [:]
        for id in senders.keys { change(id) { $0.disconnected() } }
    }

    /// Some of the transport's events were lost, perhaps the end of the message on its way. Its picture
    /// waits for the person to go on; a final answer is sent again, which does no harm if it had arrived.
    public mutating func eventsLost() {
        guard let message = outstanding, outstandingId != nil else { return }
        outstanding = nil
        outstandingId = nil
        switch message {
        case .part(let row): change(row) { $0.partEnded(delivered: false) }
        case .answer(let answer): retry(answer)
        }
    }

    // MARK: The person's choices

    /// Queues a picture for the peer that was connected when the person chose it. Any other peer gets it
    /// only after `sendToCurrentPeer`. False when too many are unfinished already.
    public mutating func send(_ picture: ChatPicture, to peerIdHex: String, at place: Place) -> Bool {
        let id = "picture-out-\(picture.id.hexString)"
        guard senders.count < Self.maxUnfinishedSends, !rows.contains(where: { $0.id == id }) else { return false }
        senders[id] = ChatPictureSender(picture: picture, partLength: partLength, to: peerIdHex)
        rows.append(
            Row(
                id: id, direction: .outgoing, width: picture.width, height: picture.height,
                totalLength: picture.data.count, state: .sending(.disconnected), picture: picture,
                place: place, digest: picture.digest))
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
        refusals[id] = nil
        change(id) { $0.resume() }
    }

    /// Starts over with the device that is connected now.
    public mutating func sendToCurrentPeer(_ id: String) {
        refusals[id] = nil
        change(id) { $0.sendToCurrentPeer() }
    }

    // MARK: Sending

    /// The next message for the link, or nil. Each one returned must be answered with `accepted` or
    /// `turnedAway`. `personWaiting` is true while a message of the person's is unfinished.
    public mutating func nextMessage(personWaiting: Bool, nowMs: Int64) -> Outgoing? {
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
        guard let peer, outstanding == nil else { return nil }
        answers = answers.filter { isUpToDate($0) }
        // Answers are short, and the other device stands still without them.
        let picturesGoFirst = picturesFirst && !personWaiting && senders.values.contains { $0.state == .sending }
        let fresh = answers.firstIndex { $0.peerIdHex == peer && $0.failures == 0 }
        if let next = fresh ?? (picturesGoFirst ? nil : answers.firstIndex { $0.peerIdHex == peer }) {
            let answer = answers.remove(at: next)
            outstanding = .answer(answer)
            return Outgoing(content: .pictureStatus(answer.status), peerIdHex: peer)
        }
        guard !personWaiting else { return nil }
        for id in rows.map(\.id) {
            guard var sender = senders[id], let part = sender.nextPart() else { continue }
            senders[id] = sender
            picturesFirst = false
            outstanding = .part(row: id)
            return Outgoing(content: .picturePart(part), peerIdHex: peer)
        }
        return nil
    }

    /// The link took the message under this id. True when it is no longer wanted and should be cancelled.
    public mutating func accepted(messageIdHex: String) -> Bool {
        guard let outstanding else { return true }
        outstandingId = messageIdHex
        guard case .part(let row) = outstanding else { return false }
        refusals[row] = nil
        change(row) { $0.partAccepted() }
        return senders[row] == nil
    }

    /// The link did not take the message. It is offered again on a later `nextMessage`.
    public mutating func turnedAway() {
        guard let message = outstanding else { return }
        outstanding = nil
        switch message {
        case .part(let row):
            let count = refusals[row, default: 0] + 1
            refusals[row] = count
            let again = count < Self.maxRefusals
            change(row) {
                $0.partEnded(delivered: false)
                if again { $0.resume() }
            }
        case .answer(let answer):
            putBack(answer)
        }
    }

    /// A message ended, delivered or not. False when it was not one of these.
    public mutating func ended(messageIdHex: String, delivered: Bool) -> Bool {
        guard let message = outstanding, outstandingId == messageIdHex else { return false }
        outstanding = nil
        outstandingId = nil
        switch message {
        case .part(let row): change(row) { $0.partEnded(delivered: delivered) }
        case .answer(let answer): if !delivered { retry(answer) }
        }
        return true
    }

    // MARK: Receiving

    /// Takes a part or a status from the other device. Ask `nextUndecoded` afterwards.
    public mutating func received(_ content: ChatContent, from senderIdHex: String, at place: Place) {
        switch content {
        case .text, .contact:
            break
        case .pictureStatus(let status):
            change("picture-out-\(status.pictureId.hexString)") { $0.received(status, from: senderIdHex) }
        case .picturePart(let part):
            let key = ChatPictureReceiver.Key(senderIdHex: senderIdHex, pictureId: part.pictureId)
            // Another picture under the id of one in the list, after the receiver forgot that one, would
            // take over its row. No honest sender uses an id twice.
            let id = Self.rowId(key)
            let known = rows.first { $0.id == id }
            guard known?.isSamePicture(as: part) ?? true else { return }
            let result = receiver.receive(part, from: senderIdHex)
            if let answer = result.answer { owe(answer, to: senderIdHex) }
            for evicted in result.evicted {
                undecoded.removeAll { $0.key == evicted }
                update(evicted) { $0.state = .abandoned }
            }
            let refused = result.answer?.state == .refused
            guard result.held != nil || result.assembled != nil || refused else { return }
            if known == nil {
                rows.append(
                    Row(
                        id: id, direction: .incoming, width: part.width, height: part.height,
                        totalLength: part.totalLength, state: .receiving, place: place, digest: part.digest))
            }
            update(key) {
                // A repeat of a picture already shown, after its id was forgotten, changes nothing.
                guard $0.state != .received else { return }
                $0.length = result.held ?? (refused ? 0 : part.totalLength)
                $0.state = refused ? .refused : result.assembled == nil ? .receiving : .checking
            }
            if let assembled = result.assembled { undecoded.append(assembled) }
        }
    }

    /// The next complete picture for the system decoder, one at a time: a decoded picture takes far more
    /// memory than its bytes. Answer with `decoded`.
    public mutating func nextUndecoded() -> ChatPictureReceiver.Assembled? {
        guard !isDecoding, !undecoded.isEmpty else { return nil }
        isDecoding = true
        return undecoded.removeFirst()
    }

    /// The system decoder's verdict on a complete picture.
    public mutating func decoded(_ assembled: ChatPictureReceiver.Assembled, shown: Bool) {
        isDecoding = false
        guard let answer = receiver.finish(assembled, shown: shown) else { return }
        owe(answer, to: assembled.key.senderIdHex)
        update(assembled.key) {
            guard shown || $0.state != .received else { return }
            if !shown { $0.length = 0 }
            $0.state = shown ? .received : .refused
            $0.picture = shown ? assembled.picture : nil
        }
        dropOldPictures()
    }

    // MARK: Internals

    private static func rowId(_ key: ChatPictureReceiver.Key) -> String {
        "picture-in-\(key.senderIdHex)-\(key.pictureId.hexString)"
    }

    private mutating func owe(_ status: ChatPictureStatus, to peerIdHex: String) {
        let answer = Answer(status: status, peerIdHex: peerIdHex)
        guard peerIdHex == peer || answer.isFinal && answers.count < Self.maxAnswers else { return }
        // The same word again keeps its place and its count of failures.
        guard !answers.contains(where: { $0.isAbout(answer) && $0.status == status }) else { return }
        // Only the newest word on each picture matters.
        answers.removeAll { $0.isAbout(answer) }
        makeRoom()
        answers.append(answer)
    }

    /// After the link took an answer and perhaps lost it. Only a final one: the other device may have sent
    /// more since the word on an unfinished picture was given, and would go back to where it was then.
    private mutating func retry(_ answer: Answer) {
        guard answer.isFinal else { return }
        picturesFirst = true
        putBack(answer)
    }

    /// Puts an answer that did not get through first in line, unless there is newer word on its picture.
    private mutating func putBack(_ answer: Answer) {
        var answer = answer
        answer.failures += 1
        guard answer.failures < Self.maxRefusals, !answers.contains(where: { $0.isAbout(answer) }) else { return }
        makeRoom()
        answers.insert(answer, at: 0)
    }

    /// More parts may have come, or the picture gone, since an answer named the bytes held.
    private func isUpToDate(_ answer: Answer) -> Bool {
        let key = ChatPictureReceiver.Key(senderIdHex: answer.peerIdHex, pictureId: answer.status.pictureId)
        return answer.isFinal || receiver.heldLength(of: key) == answer.status.held
    }

    /// Devices that are gone, perhaps for good, give way first; then the oldest.
    private mutating func makeRoom() {
        guard answers.count >= Self.maxAnswers else { return }
        answers.remove(at: answers.firstIndex { $0.peerIdHex != peer } ?? 0)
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
            refusals[id] = nil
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
