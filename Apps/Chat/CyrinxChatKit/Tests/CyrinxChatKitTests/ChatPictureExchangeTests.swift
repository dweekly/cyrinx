import Foundation
import Testing

@testable import CyrinxChatKit

/// `#expect` for a mutating call, which the macro cannot capture.
private func expect(_ condition: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(condition, sourceLocation: sourceLocation)
}

/// Two `ChatPictureExchange`s joined by hand. SHA-256 is replaced by a toy digest: the package has none.
@Suite struct ChatPictureExchangeTests {
    private static let toyDigest: @Sendable (Data) -> Data = { data in
        Data((0..<32).map { i in data.reduce(UInt8(i)) { $0 &* 31 &+ $1 } })
    }

    private struct Side {
        var exchange = ChatPictureExchange(partLength: 1024, sha256: toyDigest)
        let id: String
        var nowMs: Int64 = 0
        var messages = 0

        /// Sends one message to `other` if there is one; returns whether there was.
        mutating func turn(to other: inout Side, delivered: Bool = true, shown: Bool = true) -> Bool {
            guard let content = exchange.nextMessage(personWaiting: false, nowMs: nowMs) else { return false }
            messages += 1
            expect(!exchange.accepted(messageIdHex: "\(messages)"))
            if delivered, let whole = other.exchange.received(content, from: id, precedingMessageCount: 0) {
                other.exchange.decoded(whole, shown: shown)
            }
            expect(exchange.ended(messageIdHex: "\(messages)", delivered: delivered))
            return true
        }
    }

    private static func picture(_ id: UInt8 = 7, padding: Int = 2000) -> ChatPicture {
        let data = padded(to: 646 + padding)
        return ChatPicture(id: Data(repeating: id, count: 16), digest: toyDigest(data), width: 16, height: 12, data: data)
    }

    private static func pair() -> (Side, Side) {
        var a = Side(id: "aaaaaaaa")
        var b = Side(id: "bbbbbbbb")
        a.exchange.connected(to: b.id)
        b.exchange.connected(to: a.id)
        return (a, b)
    }

    @Test func pictureCrossesAndIsConfirmed() {
        var (a, b) = Self.pair()
        let picture = Self.picture()
        expect(a.exchange.send(picture, precedingMessageCount: 3))
        while a.turn(to: &b) {}
        #expect(a.exchange.rows[0].state == .sending(.awaitingConfirmation))
        #expect(b.exchange.rows[0].state == .received)
        #expect(b.exchange.rows[0].picture == picture)
        expect(b.turn(to: &a))
        #expect(a.exchange.rows[0].state == .sending(.confirmed))
        #expect(a.exchange.rows[0].precedingMessageCount == 3)
        #expect(!a.exchange.isActive && !b.exchange.isActive)
    }

    @Test func personGoesFirstButAnswersDoNotWait() {
        var (a, b) = Self.pair()
        expect(a.exchange.send(Self.picture(padding: 0), precedingMessageCount: 0))
        expect(a.exchange.nextMessage(personWaiting: true, nowMs: 0) == nil)
        expect(a.turn(to: &b))
        let answer = b.exchange.nextMessage(personWaiting: true, nowMs: 0)
        guard case .pictureStatus(let status)? = answer else {
            Issue.record("no answer")
            return
        }
        #expect(status.state == .complete)
    }

    @Test func undecodablePictureIsRefused() {
        var (a, b) = Self.pair()
        expect(a.exchange.send(Self.picture(), precedingMessageCount: 0))
        while a.turn(to: &b, shown: false) {}
        #expect(b.exchange.rows[0].state == .refused && b.exchange.rows[0].picture == nil)
        expect(b.turn(to: &a))
        #expect(a.exchange.rows[0].state == .sending(.refused))
    }

    @Test func resumesWithTheSamePeerAndAsksForAnother() {
        var (a, b) = Self.pair()
        expect(a.exchange.send(Self.picture(), precedingMessageCount: 0))
        expect(a.turn(to: &b))
        a.exchange.disconnected()
        expect(a.exchange.nextMessage(personWaiting: false, nowMs: 0) == nil)
        a.exchange.connected(to: "cccccccc")
        #expect(a.exchange.rows[0].state == .sending(.otherPeer))
        expect(a.exchange.nextMessage(personWaiting: false, nowMs: 0) == nil)
        a.exchange.connected(to: b.id)
        while a.turn(to: &b) {}
        #expect(b.exchange.rows[0].state == .received)
        // Three parts in all: the first was not sent twice.
        #expect(a.messages == 3)
    }

    @Test func failedPartWaitsForThePerson() {
        var (a, b) = Self.pair()
        expect(a.exchange.send(Self.picture(), precedingMessageCount: 0))
        expect(a.turn(to: &b, delivered: false))
        expect(!a.turn(to: &b))
        #expect(a.exchange.rows[0].state == .sending(.stalled))
        a.exchange.resume(a.exchange.rows[0].id)
        while a.turn(to: &b) {}
        #expect(b.exchange.rows[0].state == .received)
    }

    @Test func busyLinkIsTriedAgainThenStops() {
        var (a, _) = Self.pair()
        expect(a.exchange.send(Self.picture(), precedingMessageCount: 0))
        for _ in 0..<ChatPictureExchange.maxRefusals {
            expect(a.exchange.nextMessage(personWaiting: false, nowMs: 0) != nil)
            a.exchange.turnedAway()
        }
        #expect(a.exchange.rows[0].state == .sending(.stalled))
    }

    @Test func silenceAsksTwiceThenSaysUnconfirmed() {
        var (a, b) = Self.pair()
        expect(a.exchange.send(Self.picture(), precedingMessageCount: 0))
        for minute in 0...3 {
            a.nowMs = Int64(minute) * ChatPictureExchange.confirmationTimeoutMs
            while a.turn(to: &b) {}
        }
        #expect(a.messages == 5)
        #expect(a.exchange.rows[0].state == .sending(.unconfirmed))
    }

    @Test func cancelBeforeAndAfterTheLinkTookThePart() {
        var (a, _) = Self.pair()
        expect(a.exchange.send(Self.picture(1), precedingMessageCount: 0))
        expect(a.exchange.send(Self.picture(2), precedingMessageCount: 0))
        expect(a.exchange.nextMessage(personWaiting: false, nowMs: 0) != nil)
        expect(a.exchange.cancel(a.exchange.rows[0].id) == nil)
        expect(a.exchange.accepted(messageIdHex: "m1"))
        expect(a.exchange.nextMessage(personWaiting: false, nowMs: 0) == nil)
        expect(a.exchange.ended(messageIdHex: "m1", delivered: false))
        expect(a.exchange.nextMessage(personWaiting: false, nowMs: 0) != nil)
        expect(!a.exchange.accepted(messageIdHex: "m2"))
        expect(a.exchange.cancel(a.exchange.rows[1].id) == "m2")
        #expect(!a.exchange.isActive)
    }

    @Test func boundsHold() throws {
        var (a, b) = Self.pair()
        for id in 0..<UInt8(ChatPictureExchange.maxUnfinishedSends) {
            expect(a.exchange.send(Self.picture(id), precedingMessageCount: 0))
        }
        expect(!a.exchange.send(Self.picture(99), precedingMessageCount: 0))
        // Twenty pictures of about 60 KB: the oldest are let go, the rows stay.
        for id in 100..<UInt8(120) {
            let picture = Self.picture(id, padding: 60_000)
            let part = ChatPicturePart(
                pictureId: picture.id, digest: picture.digest, totalLength: picture.data.count, offset: 0, width: 16,
                height: 12, data: picture.data.prefix(32_000))
            var rest = part
            rest.offset = 32_000
            rest.data = Data(picture.data.dropFirst(32_000))
            expect(b.exchange.received(.picturePart(part), from: a.id, precedingMessageCount: 0) == nil)
            let assembled = b.exchange.received(.picturePart(rest), from: a.id, precedingMessageCount: 0)
            let whole = try #require(assembled)
            b.exchange.decoded(whole, shown: true)
        }
        #expect(b.exchange.rows.count == 20)
        #expect(b.exchange.rows.filter { $0.picture != nil }.count == ChatPictureExchange.maxKeptBytes / 60_646)
        #expect(b.exchange.rows.last?.picture != nil)
    }

    @Test func metadataIsStrippedBeforeSending() {
        let plain = padded(to: 646)
        let extra = Data([0xFF, 0xE1, 0x00, 0x05, 1, 2, 3, 0xFF, 0xFE, 0x00, 0x03, 9])
        #expect(ChatJPEG.stripped(plain.prefix(2) + extra + plain.dropFirst(2)) == plain)
        #expect(ChatJPEG.stripped(plain) == plain)
        #expect(ChatJPEG.stripped(plain.prefix(2) + Data([0xFF, 0xE1, 0xFF, 0xFF])) == nil)
        #expect(ChatJPEG.stripped(Data([0xFF, 0xD8, 0xFF])) == nil)
        #expect(ChatJPEG.stripped(plain.prefix(2) + Data([0xFF, 0xE1, 0, 0]) + plain.dropFirst(2)) == nil)
    }
}
