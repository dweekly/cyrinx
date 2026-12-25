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
            guard let next = exchange.nextMessage(personWaiting: false, nowMs: nowMs) else { return false }
            messages += 1
            #expect(next.peerIdHex == other.id)
            expect(!exchange.accepted(messageIdHex: "\(messages)"))
            if delivered {
                other.exchange.received(next.content, from: id, at: .init(messages: 0))
                if let whole = other.exchange.nextUndecoded() { other.exchange.decoded(whole, shown: shown) }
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
        expect(a.exchange.send(picture, to: "bbbbbbbb", at: .init(messages: 3)))
        while a.turn(to: &b) {}
        #expect(a.exchange.rows[0].state == .sending(.awaitingConfirmation))
        #expect(b.exchange.rows[0].state == .received)
        #expect(b.exchange.rows[0].picture == picture)
        expect(b.turn(to: &a))
        #expect(a.exchange.rows[0].state == .sending(.confirmed))
        #expect(a.exchange.rows[0].place == .init(messages: 3))
        #expect(!a.exchange.isActive && !b.exchange.isActive)
    }

    @Test func personGoesFirstButAnswersDoNotWait() {
        var (a, b) = Self.pair()
        expect(a.exchange.send(Self.picture(padding: 0), to: "bbbbbbbb", at: .init(messages: 0)))
        expect(a.exchange.nextMessage(personWaiting: true, nowMs: 0) == nil)
        expect(a.turn(to: &b))
        let answer = b.exchange.nextMessage(personWaiting: true, nowMs: 0)
        guard case .pictureStatus(let status)? = answer?.content else {
            Issue.record("no answer")
            return
        }
        #expect(status.state == .complete)
    }

    @Test func undecodablePictureIsRefused() {
        var (a, b) = Self.pair()
        expect(a.exchange.send(Self.picture(), to: "bbbbbbbb", at: .init(messages: 0)))
        while a.turn(to: &b, shown: false) {}
        #expect(b.exchange.rows[0].state == .refused && b.exchange.rows[0].picture == nil)
        expect(b.turn(to: &a))
        #expect(a.exchange.rows[0].state == .sending(.refused))
    }

    @Test func resumesWithTheSamePeerAndAsksForAnother() {
        var (a, b) = Self.pair()
        expect(a.exchange.send(Self.picture(), to: "bbbbbbbb", at: .init(messages: 0)))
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
        expect(a.exchange.send(Self.picture(), to: "bbbbbbbb", at: .init(messages: 0)))
        expect(a.turn(to: &b, delivered: false))
        expect(!a.turn(to: &b))
        #expect(a.exchange.rows[0].state == .sending(.stalled))
        a.exchange.resume(a.exchange.rows[0].id)
        while a.turn(to: &b) {}
        #expect(b.exchange.rows[0].state == .received)
    }

    @Test func busyLinkIsTriedAgainThenStops() {
        var (a, _) = Self.pair()
        expect(a.exchange.send(Self.picture(), to: "bbbbbbbb", at: .init(messages: 0)))
        for _ in 0..<ChatPictureExchange.maxRefusals {
            expect(a.exchange.nextMessage(personWaiting: false, nowMs: 0) != nil)
            a.exchange.turnedAway()
        }
        #expect(a.exchange.rows[0].state == .sending(.stalled))
    }

    @Test func silenceAsksTwiceThenSaysUnconfirmed() {
        var (a, b) = Self.pair()
        expect(a.exchange.send(Self.picture(), to: "bbbbbbbb", at: .init(messages: 0)))
        for minute in 0...3 {
            a.nowMs = Int64(minute) * ChatPictureExchange.confirmationTimeoutMs
            while a.turn(to: &b) {}
        }
        #expect(a.messages == 5)
        #expect(a.exchange.rows[0].state == .sending(.unconfirmed))
    }

    @Test func cancelBeforeAndAfterTheLinkTookThePart() {
        var (a, _) = Self.pair()
        expect(a.exchange.send(Self.picture(1), to: "bbbbbbbb", at: .init(messages: 0)))
        expect(a.exchange.send(Self.picture(2), to: "bbbbbbbb", at: .init(messages: 0)))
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
            expect(a.exchange.send(Self.picture(id), to: "bbbbbbbb", at: .init(messages: 0)))
        }
        expect(!a.exchange.send(Self.picture(99), to: "bbbbbbbb", at: .init(messages: 0)))
        // Twenty pictures of about 60 KB: the oldest are let go, the rows stay.
        for id in 100..<UInt8(120) {
            let picture = Self.picture(id, padding: 60_000)
            let part = ChatPicturePart(
                pictureId: picture.id, digest: picture.digest, totalLength: picture.data.count, offset: 0, width: 16,
                height: 12, data: picture.data.prefix(32_000))
            var rest = part
            rest.offset = 32_000
            rest.data = Data(picture.data.dropFirst(32_000))
            b.exchange.received(.picturePart(part), from: a.id, at: .init(messages: 0))
            expect(b.exchange.nextUndecoded() == nil)
            b.exchange.received(.picturePart(rest), from: a.id, at: .init(messages: 0))
            let assembled = b.exchange.nextUndecoded()
            let whole = try #require(assembled)
            b.exchange.decoded(whole, shown: true)
        }
        #expect(b.exchange.rows.count == 20)
        #expect(b.exchange.rows.filter { $0.picture != nil }.count == ChatPictureExchange.maxKeptBytes / 60_646)
        #expect(b.exchange.rows.last?.picture != nil)
    }

    @Test func onlyThePeerThePersonChoseGetsIt() {
        var (a, b) = Self.pair()
        // The person chose while `b` was connected; by the time the picture is ready, another device is.
        a.exchange.connected(to: "cccccccc")
        expect(a.exchange.send(Self.picture(), to: b.id, at: .init(messages: 0)))
        #expect(a.exchange.rows[0].state == .sending(.otherPeer))
        expect(a.exchange.nextMessage(personWaiting: false, nowMs: 0) == nil)
        a.exchange.disconnected()
        // The same when the other device comes after a pause.
        expect(a.exchange.send(Self.picture(8), to: b.id, at: .init(messages: 0)))
        a.exchange.connected(to: "cccccccc")
        #expect(a.exchange.rows[1].state == .sending(.otherPeer))
        a.exchange.connected(to: b.id)
        while a.turn(to: &b) {}
        #expect(b.exchange.rows.map(\.state) == [.received, .received])
    }

    @Test func lostEventsReleaseTheMessageOnItsWay() {
        var (a, b) = Self.pair()
        expect(a.exchange.send(Self.picture(), to: b.id, at: .init(messages: 0)))
        expect(a.exchange.nextMessage(personWaiting: false, nowMs: 0) != nil)
        expect(!a.exchange.accepted(messageIdHex: "m1"))
        a.exchange.eventsLost()
        #expect(a.exchange.rows[0].state == .sending(.stalled))
        expect(!a.exchange.ended(messageIdHex: "m1", delivered: true))
        a.exchange.resume(a.exchange.rows[0].id)
        while a.turn(to: &b) {}
        #expect(b.exchange.rows[0].state == .received)
        // An answer is sent again, in case it was lost too.
        expect(b.exchange.nextMessage(personWaiting: false, nowMs: 0) != nil)
        expect(!b.exchange.accepted(messageIdHex: "n1"))
        b.exchange.eventsLost()
        expect(b.turn(to: &a))
        #expect(a.exchange.rows[0].state == .sending(.confirmed))
    }

    @Test func anAnswerOutlivesTheConnectionButOnlyForItsDevice() {
        for lost in ["waiting", "on its way", "failed", "not decoded yet"] {
            var (a, b) = Self.pair()
            expect(a.exchange.send(Self.picture(), to: b.id, at: .init(messages: 0)))
            if lost == "not decoded yet" {
                var whole: ChatPictureReceiver.Assembled?
                while whole == nil, let next = a.exchange.nextMessage(personWaiting: false, nowMs: 0) {
                    expect(!a.exchange.accepted(messageIdHex: "m"))
                    b.exchange.received(next.content, from: a.id, at: .init(messages: 0))
                    expect(a.exchange.ended(messageIdHex: "m", delivered: true))
                    whole = b.exchange.nextUndecoded()
                }
                b.exchange.disconnected()
                if let whole { b.exchange.decoded(whole, shown: true) }
            } else {
                while a.turn(to: &b) {}
                if lost != "waiting" {
                    expect(b.exchange.nextMessage(personWaiting: false, nowMs: 0) != nil)
                    expect(!b.exchange.accepted(messageIdHex: "n1"))
                }
                if lost == "failed" { expect(b.exchange.ended(messageIdHex: "n1", delivered: false)) }
                b.exchange.disconnected()
            }
            a.exchange.disconnected()
            #expect(!b.exchange.isActive)
            b.exchange.connected(to: "cccccccc")
            #expect(!b.exchange.isActive)
            expect(b.exchange.nextMessage(personWaiting: false, nowMs: 0) == nil)
            a.exchange.connected(to: b.id)
            b.exchange.connected(to: a.id)
            expect(b.turn(to: &a))
            #expect(a.exchange.rows[0].state == .sending(.confirmed), "\(lost)")
            #expect(!b.exchange.isActive)
        }
    }

    @Test func theWordOnAnUnfinishedPictureIsNotRepeated() {
        for ending in ["failed", "events lost", "disconnected", "never sent", "waiting", "turned away"] {
            var (a, b) = Self.pair()
            expect(a.exchange.send(Self.picture(), to: b.id, at: .init(messages: 0)))
            // The first part arrives, its receipt does not: the person tries again, and `b` says how much it holds.
            let first = a.exchange.nextMessage(personWaiting: false, nowMs: 0)
            expect(!a.exchange.accepted(messageIdHex: "m"))
            b.exchange.received(first!.content, from: a.id, at: .init(messages: 0))
            expect(a.exchange.ended(messageIdHex: "m", delivered: false))
            a.exchange.resume(a.exchange.rows[0].id)
            expect(a.turn(to: &b))
            if ending == "turned away" {
                expect(b.exchange.nextMessage(personWaiting: false, nowMs: 0) != nil)
            } else if ending != "never sent" && ending != "waiting" {
                let answer = b.exchange.nextMessage(personWaiting: false, nowMs: 0)
                expect(!b.exchange.accepted(messageIdHex: "n"))
                a.exchange.received(answer!.content, from: b.id, at: .init(messages: 0))
            }
            expect(a.turn(to: &b))
            #expect(a.exchange.rows[0].length == 2048)
            switch ending {
            case "failed": expect(b.exchange.ended(messageIdHex: "n", delivered: false))
            case "events lost": b.exchange.eventsLost()
            case "waiting": break
            case "turned away": b.exchange.turnedAway()
            default: b.exchange.disconnected()
            }
            b.exchange.connected(to: a.id)
            expect(b.exchange.nextMessage(personWaiting: false, nowMs: 0) == nil)
        }
    }

    @Test func aWaitingPictureGoesBetweenTheTriesOfAnAnswer() {
        var (a, b) = Self.pair()
        expect(a.exchange.send(Self.picture(1, padding: 0), to: b.id, at: .init(messages: 0)))
        expect(a.turn(to: &b))
        expect(b.exchange.send(Self.picture(2), to: a.id, at: .init(messages: 0)))
        expect(b.turn(to: &a, delivered: false))
        #expect(b.exchange.rows[1].length == 0)
        expect(b.turn(to: &a))
        #expect(b.exchange.rows[1].length == 1024)
        #expect(a.exchange.rows[0].state == .sending(.awaitingConfirmation))
        expect(b.turn(to: &a))
        #expect(a.exchange.rows[0].state == .sending(.confirmed))
    }

    @Test func answersForDevicesThatAreGoneGiveWayFirst() {
        var b = Side(id: "bbbbbbbb")
        func arrives(_ id: UInt8, from peer: String) {
            var sender = ChatPictureSender(picture: Self.picture(id, padding: 0), partLength: 1024, to: b.id)
            sender.connected(to: b.id)
            b.exchange.received(.picturePart(sender.nextPart()!), from: peer, at: .init(messages: 0))
            if let whole = b.exchange.nextUndecoded() { b.exchange.decoded(whole, shown: true) }
        }
        b.exchange.connected(to: "aaaaaaaa")
        arrives(1, from: "aaaaaaaa")
        b.exchange.connected(to: "cccccccc")
        for id in 0..<UInt8(ChatPictureExchange.maxAnswers) { arrives(id, from: "cccccccc") }
        // Nor does one for a device that is not here push out any for the one that is.
        arrives(2, from: "aaaaaaaa")
        var answered = 0
        while let next = b.exchange.nextMessage(personWaiting: false, nowMs: 0) {
            #expect(next.peerIdHex == "cccccccc")
            expect(!b.exchange.accepted(messageIdHex: "\(answered)"))
            expect(b.exchange.ended(messageIdHex: "\(answered)", delivered: true))
            answered += 1
        }
        #expect(answered == ChatPictureExchange.maxAnswers)
        b.exchange.connected(to: "aaaaaaaa")
        #expect(!b.exchange.isActive)
    }

    @Test func aFinalWordCountsJustAfterTheConnection() {
        var (a, b) = Self.pair()
        expect(a.exchange.send(Self.picture(), to: b.id, at: .init(messages: 0)))
        while a.turn(to: &b) {}
        a.exchange.disconnected()
        expect(b.turn(to: &a))
        #expect(a.exchange.rows[0].state == .sending(.confirmed))
    }

    @Test func anAnswerThatNeverGetsThroughIsGivenUp() {
        var (a, b) = Self.pair()
        expect(a.exchange.send(Self.picture(), to: b.id, at: .init(messages: 0)))
        while a.turn(to: &b) {}
        var tries = 0
        while b.turn(to: &a, delivered: false) {
            tries += 1
            guard tries == 5 else { continue }
            // The question brings the same answer, which does not start its count again.
            a.nowMs = ChatPictureExchange.confirmationTimeoutMs
            expect(a.turn(to: &b))
        }
        #expect(tries == ChatPictureExchange.maxRefusals)
    }

    @Test func onlyConnectedSilenceCounts() {
        var (a, b) = Self.pair()
        expect(a.exchange.send(Self.picture(), to: b.id, at: .init(messages: 0)))
        while a.turn(to: &b) {}
        a.exchange.disconnected()
        a.exchange.connected(to: b.id)
        a.nowMs = 10 * ChatPictureExchange.confirmationTimeoutMs
        expect(!a.turn(to: &b))
        a.nowMs += ChatPictureExchange.confirmationTimeoutMs
        expect(a.turn(to: &b))
    }

    @Test func refusalsCountForEachMessage() {
        var (a, b) = Self.pair()
        expect(b.exchange.send(Self.picture(1), to: a.id, at: .init(messages: 0)))
        for _ in 1..<ChatPictureExchange.maxRefusals {
            expect(b.exchange.nextMessage(personWaiting: false, nowMs: 0) != nil)
            b.exchange.turnedAway()
        }
        // An answer that the link takes does not start the picture's count again, nor use it up.
        expect(a.exchange.send(Self.picture(2, padding: 0), to: b.id, at: .init(messages: 0)))
        expect(a.turn(to: &b))
        expect(b.exchange.nextMessage(personWaiting: false, nowMs: 0) != nil)
        b.exchange.turnedAway()
        #expect(b.exchange.rows[0].state == .sending(.sending))
        expect(b.turn(to: &a))
        #expect(a.exchange.rows.last { $0.direction == .outgoing }?.state == .sending(.confirmed))
        expect(b.exchange.nextMessage(personWaiting: false, nowMs: 0) != nil)
        b.exchange.turnedAway()
        #expect(b.exchange.rows[0].state == .sending(.stalled))
    }

    @Test func picturesWaitForTheDecoderOneAtATimeAndEvictedOnesAreSkipped() throws {
        var (a, b) = Self.pair()
        for id in UInt8(1)...6 {
            let picture = Self.picture(id, padding: 0)
            let part = ChatPicturePart(
                pictureId: picture.id, digest: picture.digest, totalLength: picture.data.count, offset: 0, width: 16,
                height: 12, data: picture.data)
            b.exchange.received(.picturePart(part), from: a.id, at: .init(messages: 0))
        }
        // The receiver holds four: the first two are gone.
        #expect(b.exchange.rows.map(\.state) == [.abandoned, .abandoned, .checking, .checking, .checking, .checking])
        for id in UInt8(3)...6 {
            let next = b.exchange.nextUndecoded()
            let whole = try #require(next)
            #expect(whole.key.pictureId == Data(repeating: id, count: 16))
            expect(b.exchange.nextUndecoded() == nil)
            b.exchange.decoded(whole, shown: true)
        }
        expect(b.exchange.nextUndecoded() == nil)
        a.exchange.disconnected()
    }

    @Test func anIdUsedTwiceDoesNotTakeOverARow() {
        var (a, b) = Self.pair()
        func arrives(_ id: UInt8, padding: Int) {
            let picture = Self.picture(id, padding: padding)
            let part = ChatPicturePart(
                pictureId: picture.id, digest: picture.digest, totalLength: picture.data.count, offset: 0, width: 16,
                height: 12, data: picture.data)
            b.exchange.received(.picturePart(part), from: a.id, at: .init(messages: 0))
            if let whole = b.exchange.nextUndecoded() { b.exchange.decoded(whole, shown: true) }
        }
        arrives(1, padding: 0)
        // Enough others for the receiver to forget the first.
        for id in 2..<UInt8(3 + ChatPictureReceiver.maxFinished) { arrives(id, padding: 0) }
        while b.exchange.nextMessage(personWaiting: false, nowMs: 0) != nil {
            _ = b.exchange.accepted(messageIdHex: "x")
            _ = b.exchange.ended(messageIdHex: "x", delivered: true)
        }
        let rows = b.exchange.rows
        arrives(1, padding: 10)
        #expect(b.exchange.rows == rows)
        #expect(!b.exchange.isActive)
        // The same picture again is confirmed again, without a second row.
        arrives(1, padding: 0)
        #expect(b.exchange.rows == rows)
        #expect(b.exchange.isActive)
        a.exchange.disconnected()
    }

    @Test func anotherDeviceGetsAFreshCountOfRefusals() {
        var (a, b) = Self.pair()
        expect(a.exchange.send(Self.picture(), to: b.id, at: .init(messages: 0)))
        for _ in 1..<ChatPictureExchange.maxRefusals {
            expect(a.exchange.nextMessage(personWaiting: false, nowMs: 0) != nil)
            a.exchange.turnedAway()
        }
        a.exchange.connected(to: "cccccccc")
        a.exchange.sendToCurrentPeer(a.exchange.rows[0].id)
        expect(a.exchange.nextMessage(personWaiting: false, nowMs: 0)?.peerIdHex == "cccccccc")
        a.exchange.turnedAway()
        #expect(a.exchange.rows[0].state == .sending(.sending))
        b.exchange.disconnected()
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
