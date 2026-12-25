import Foundation

/// The sending side of one picture: which part goes next, and what is known about the rest. It does
/// no input or output; the chat model sends the parts it returns and reports what happened to them.
///
/// The link's receipt moves `next` forward only provisionally. The receiving app's
/// `ChatPictureStatus` is what says the picture was kept.
public struct ChatPictureSender: Sendable {
    public enum State: Equatable, Sendable {
        /// Parts are going out, or will when the link is free.
        case sending
        /// Waiting for a connection, which continues it by itself if the same peer comes back.
        case disconnected
        /// A part failed while connected. `resume()` tries again.
        case stalled
        /// Another peer is connected. `sendToCurrentPeer()` starts over with it.
        case otherPeer
        /// Every part arrived; the other app has not said what became of them.
        case awaitingConfirmation
        /// Final: the other app has the picture.
        case confirmed
        /// Final: every part arrived and the other app never answered.
        case unconfirmed
        /// Final: the other app refused the picture, or cannot keep it.
        case refused
        /// Final: stopped here.
        case cancelled

        public var isFinal: Bool {
            switch self {
            case .confirmed, .unconfirmed, .refused, .cancelled: return true
            case .sending, .disconnected, .stalled, .otherPeer, .awaitingConfirmation: return false
            }
        }
    }

    public let picture: ChatPicture
    public private(set) var state: State = .disconnected
    /// Bytes the other device's link has confirmed. Provisional until `state` is `confirmed`.
    public private(set) var sentLength = 0

    private let partLength: Int
    /// The peer the person chose. No other gets a byte without `sendToCurrentPeer()`.
    private var peer: String
    private var currentPeer: String?
    private var outstanding: Range<Int>?
    /// The furthest byte the link ever took for `peer`.
    private var furthest = 0
    /// Where the part that ended the picture began, which is where a question starts again.
    private var lastPartStart = 0
    /// Where the other app asked to continue while a part was still on its way.
    private var correction: Int?
    private var backwardMoves = 0
    private var questions = 0

    /// A receiver that keeps losing its bytes is given up on after this many restarts.
    static let maxBackwardMoves = 3
    /// How often the last part is sent again to ask for an answer.
    static let maxQuestions = 2

    /// `partLength` is the most data to put in one message; `peerIdHex` is the device the person
    /// chose the picture for.
    public init(picture: ChatPicture, partLength: Int, to peerIdHex: String) {
        self.picture = picture
        peer = peerIdHex
        self.partLength = min(max(partLength, ChatPicturePart.minDataLength), ChatPicturePart.maxDataLength)
    }

    /// A connection to `peerIdHex` is up.
    public mutating func connected(to peerIdHex: String) {
        currentPeer = peerIdHex
        outstanding = nil
        guard !state.isFinal else { return }
        state = peer == peerIdHex ? stateFromProgress : .otherPeer
    }

    public mutating func disconnected() {
        currentPeer = nil
        if !state.isFinal { applyCorrection() }
        outstanding = nil
        if !state.isFinal { state = .disconnected }
    }

    /// The next part to send, or nil when there is nothing to send now. Every part returned must be
    /// answered with `partAccepted` and then `partEnded`, with `partEnded` alone when the link did not
    /// take it, or by `disconnected()`.
    public mutating func nextPart() -> ChatPicturePart? {
        guard state == .sending, outstanding == nil else { return nil }
        let end = min(sentLength + partLength, picture.data.count)
        outstanding = sentLength..<end
        return part(sentLength..<end)
    }

    /// The link took the part last returned. Until then nothing the other app says can be about it.
    public mutating func partAccepted() {
        guard let range = outstanding else { return }
        furthest = max(furthest, range.upperBound)
    }

    /// The part last returned has ended: its receipt came, or it failed.
    public mutating func partEnded(delivered: Bool) {
        guard let range = outstanding else { return }
        outstanding = nil
        guard !state.isFinal else { return }
        if delivered {
            sentLength = range.upperBound
            lastPartStart = range.lowerBound
        }
        applyCorrection()
        guard !state.isFinal else { return }
        state = delivered ? stateFromProgress : .stalled
    }

    /// The other app's word on this picture. Ignored unless it comes from the peer the parts went to.
    /// The end of the connection can be reported before a last message that came over it, so a final word
    /// also counts after it.
    public mutating func received(_ status: ChatPictureStatus, from peerIdHex: String) {
        guard status.pictureId == picture.id, peerIdHex == peer, !state.isFinal, furthest > 0,
            peerIdHex == currentPeer || status.state != .holding
        else { return }
        switch status.state {
        case .complete:
            // Not before every byte went out: until then it cannot be true.
            guard furthest == picture.data.count, status.held == picture.data.count else { return }
            sentLength = picture.data.count
            state = .confirmed
        case .refused:
            state = .refused
        case .holding:
            guard status.held <= furthest, status.held < picture.data.count else { return }
            // An answer to an earlier part, naming the start of the one now on its way: nothing to change.
            guard outstanding?.lowerBound != status.held else { return }
            correction = status.held
            guard outstanding == nil else { return }
            applyCorrection()
            if state == .awaitingConfirmation || state == .sending { state = stateFromProgress }
        }
    }

    /// Call after a while of connected silence in `awaitingConfirmation`. Sends the last part again,
    /// which makes the other app answer, and gives up on an answer after `maxQuestions` of those.
    public mutating func confirmationOverdue() {
        guard state == .awaitingConfirmation else { return }
        guard questions < Self.maxQuestions else {
            state = .unconfirmed
            return
        }
        questions += 1
        sentLength = lastPartStart
        state = .sending
    }

    /// Tries again after `stalled`.
    public mutating func resume() {
        if state == .stalled { state = stateFromProgress }
    }

    /// Starts over with the peer that is connected now, after `otherPeer`. Only on the person's word.
    public mutating func sendToCurrentPeer() {
        guard state == .otherPeer, let currentPeer else { return }
        peer = currentPeer
        sentLength = 0
        furthest = 0
        lastPartStart = 0
        correction = nil
        backwardMoves = 0
        questions = 0
        state = .sending
    }

    /// Stops for good. The caller also cancels the part on its way, if there is one.
    public mutating func cancel() {
        if !state.isFinal { state = .cancelled }
    }

    private var stateFromProgress: State {
        sentLength < picture.data.count ? .sending : .awaitingConfirmation
    }

    private mutating func applyCorrection() {
        guard let held = correction else { return }
        correction = nil
        if held < sentLength {
            backwardMoves += 1
            if backwardMoves > Self.maxBackwardMoves {
                state = .refused
                return
            }
        }
        sentLength = held
    }

    private func part(_ range: Range<Int>) -> ChatPicturePart {
        ChatPicturePart(
            pictureId: picture.id, digest: picture.digest, totalLength: picture.data.count,
            offset: range.lowerBound, width: picture.width, height: picture.height,
            data: Data([UInt8](picture.data)[range]))
    }
}

/// The receiving side of every picture: puts parts together within fixed bounds, and says what to
/// answer. Everything it is given is hostile.
public struct ChatPictureReceiver: Sendable {
    /// A picture is its sender's: the same id from another sender is another picture.
    public struct Key: Hashable, Sendable {
        public let senderIdHex: String
        public let pictureId: Data
    }

    /// A complete picture for the system decoder, good for as long as the receiver holds its bytes.
    public struct Assembled: Equatable, Sendable {
        public let key: Key
        public let picture: ChatPicture
        /// Tells it from a later picture under the same key.
        fileprivate let generation: UInt64
    }

    /// What one part led to.
    public struct Result: Equatable, Sendable {
        /// Bytes held of a picture that is still arriving.
        public var held: Int?
        /// The whole picture, digest and form checked. Decode it, then call `finish`.
        public var assembled: Assembled?
        /// What to tell the sender.
        public var answer: ChatPictureStatus?
        /// Partials thrown away to make room.
        public var evicted: [Key] = []
    }

    private struct Partial: Sendable {
        let first: ChatPicturePart
        let generation: UInt64
        var bytes = Data()
    }

    private struct Finished: Sendable {
        let first: ChatPicturePart
        let state: ChatPictureStatus.State
        let held: Int
    }

    static let maxPartials = 4
    static let maxPartialBytes = 262_144
    static let maxFinished = 64

    private let sha256: @Sendable (Data) -> Data
    private var generation: UInt64 = 0
    private var partials: [Key: Partial] = [:]
    /// Least recently extended first.
    private var order: [Key] = []
    private var finished: [Key: Finished] = [:]
    private var finishedOrder: [Key] = []

    /// `sha256` is the platform's own; this package has no cryptography of its own.
    public init(sha256: @escaping @Sendable (Data) -> Data) {
        self.sha256 = sha256
    }

    /// Bytes held of an unfinished picture, and nil for a finished one.
    func heldLength(of key: Key) -> Int? {
        finished[key] == nil ? partials[key]?.bytes.count ?? 0 : nil
    }

    public mutating func receive(_ part: ChatPicturePart, from senderIdHex: String) -> Result {
        let key = Key(senderIdHex: senderIdHex, pictureId: part.pictureId)
        if let done = finished[key] {
            // The sender missed the first answer, or asks again.
            guard Self.isSamePicture(done.first, part) else { return Result() }
            return Result(answer: .init(pictureId: part.pictureId, state: done.state, held: done.held))
        }
        let held = partials[key]?.bytes.count ?? 0
        if let first = partials[key]?.first {
            guard Self.isSamePicture(first, part) else { return Result() }
        }
        guard part.offset == held else {
            return Result(answer: .init(pictureId: part.pictureId, state: .holding, held: held))
        }

        var result = Result()
        if partials[key] == nil {
            generation += 1
            partials[key] = Partial(first: Self.header(of: part), generation: generation)
        }
        partials[key]?.bytes.append(part.data)
        order.removeAll { $0 == key }
        order.append(key)
        while partials.count > Self.maxPartials || partials.values.reduce(0, { $0 + $1.bytes.count }) > Self.maxPartialBytes {
            let oldest = order.removeFirst()
            partials[oldest] = nil
            result.evicted.append(oldest)
        }
        guard let partial = partials[key], partial.bytes.count == part.totalLength else {
            result.held = partials[key]?.bytes.count
            return result
        }
        let bytes = partial.bytes

        guard sha256(bytes) == part.digest, let size = ChatJPEG.check(bytes), size == (part.width, part.height)
        else {
            result.answer = finish(key, partial, shown: false)
            return result
        }
        let picture = ChatPicture(
            id: part.pictureId, digest: part.digest, width: part.width, height: part.height, data: bytes)
        result.assembled = Assembled(key: key, picture: picture, generation: partial.generation)
        return result
    }

    /// The system decoder has tried the assembled picture. Returns the answer for the sender, or nil if
    /// the picture was evicted meanwhile, even if another has begun under the same key.
    public mutating func finish(_ assembled: Assembled, shown: Bool) -> ChatPictureStatus? {
        guard let partial = partials[assembled.key], partial.generation == assembled.generation else { return nil }
        return finish(assembled.key, partial, shown: shown)
    }

    private mutating func finish(_ key: Key, _ partial: Partial, shown: Bool) -> ChatPictureStatus {
        partials[key] = nil
        order.removeAll { $0 == key }
        let done = Finished(
            first: partial.first, state: shown ? .complete : .refused, held: shown ? partial.bytes.count : 0)
        finished[key] = done
        finishedOrder.append(key)
        if finishedOrder.count > Self.maxFinished { finished[finishedOrder.removeFirst()] = nil }
        return ChatPictureStatus(pictureId: key.pictureId, state: done.state, held: done.held)
    }

    /// Every part of one picture says the same about it.
    private static func isSamePicture(_ a: ChatPicturePart, _ b: ChatPicturePart) -> Bool {
        a.digest == b.digest && a.totalLength == b.totalLength && a.width == b.width && a.height == b.height
    }

    private static func header(of part: ChatPicturePart) -> ChatPicturePart {
        var header = part
        header.data = Data()
        return header
    }
}
