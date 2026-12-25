import Foundation
import Testing

@testable import CyrinxChatKit

/// A stand-in for SHA-256: these tests need a digest that changes with the bytes, not a secure one,
/// and the package has no cryptography of its own.
private let testDigest: @Sendable (Data) -> Data = { data in
    var out = Data()
    for lane in UInt64(0)..<4 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325 &+ lane
        for byte in data { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01B3 }
        out.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: hash >> (8 * $0)) })
    }
    return out
}

private let jpeg: Data = {
    let url = GoldenFixture.fixtureURL().deletingLastPathComponent().appendingPathComponent("picture-16x12.jpg")
    return try! Data(contentsOf: url)
}()

/// The fixture with its entropy-coded data padded to `length`, which is still a well-formed file.
func padded(to length: Int) -> Data {
    jpeg.dropLast(2) + Data(repeating: 0x55, count: length - jpeg.count) + jpeg.suffix(2)
}

private func picture(_ length: Int, id: UInt8 = 1) -> ChatPicture {
    let data = padded(to: length)
    return ChatPicture(
        id: Data(repeating: id, count: 16), digest: testDigest(data), width: 16, height: 12, data: data)
}

@Suite("Picture parts and statuses")
struct ChatPictureCodecTests {
    static let part = ChatPicturePart(
        pictureId: Data(repeating: 1, count: 16), digest: Data(repeating: 2, count: 32), totalLength: 5000,
        offset: 1024, width: 640, height: 480, data: Data(repeating: 7, count: 1024))

    @Test("a part and a status survive the envelope byte for byte")
    func roundTrip() throws {
        let status = ChatPictureStatus(pictureId: Self.part.pictureId, state: .holding, held: 2048)
        for content in [ChatContent.picturePart(Self.part), .pictureStatus(status)] {
            let envelope = ChatEnvelope(messageId: Data(count: 16), senderId: Data(count: 4), sequence: 1, content: content)
            let bytes = try ChatEnvelopeCodec.encode(envelope)
            #expect(try ChatEnvelopeCodec.decode(bytes) == envelope)
        }
    }

    @Test("one turn of a phone and of a Mac hold exactly the planned parts")
    func partSizes() throws {
        for (data, segments) in [(10_817, 44), (10_321, 42), (20_737, 84), (31_153, 126)] {
            var part = Self.part
            part.totalLength = 65_536
            part.data = Data(count: data)
            let envelope = ChatEnvelope(
                messageId: Data(count: 16), senderId: Data(count: 4), sequence: 1, content: .picturePart(part))
            #expect(try ChatEnvelopeCodec.encode(envelope).count == segments * 248)
        }
    }

    @Test("fields outside their limits are refused by the encoder and the decoder")
    func limits() throws {
        let changes: [(String, (inout ChatPicturePart) -> Void)] = [
            ("total 0", { $0.totalLength = 0 }), ("total over", { $0.totalLength = 65_537 }),
            ("offset past the end", { $0.offset = 5000 }), ("data past the end", { $0.offset = 4000 }),
            ("width 0", { $0.width = 0 }), ("height over", { $0.height = 1025 }),
            ("no data", { $0.data = Data() }), ("a small part that is not the last", { $0.data = Data(count: 1023) })
        ]
        for (name, change) in changes {
            var part = Self.part
            change(&part)
            #expect(throws: ChatEnvelopeError.malformed, "\(name)") { try part.encoded() }
        }
        var bytes = try Self.part.encoded()
        bytes.replaceSubrange(52..<56, with: [0xFF, 0xFF, 0xFF, 0xFF])
        #expect(throws: ChatEnvelopeError.malformed) { try ChatPicturePart.decode(bytes) }
        bytes = try Self.part.encoded()
        bytes[56] = 2
        #expect(throws: ChatEnvelopeError.malformed) { try ChatPicturePart.decode(bytes) }
        #expect(throws: ChatEnvelopeError.truncated) { try ChatPicturePart.decode([UInt8](repeating: 0, count: 60)) }
        #expect(throws: ChatEnvelopeError.truncated) { try ChatPictureStatus.decode([UInt8](repeating: 1, count: 20)) }
        #expect(throws: ChatEnvelopeError.malformed) { try ChatPictureStatus.decode([UInt8](repeating: 1, count: 21)) }
        let id = Data(count: 16)
        #expect(throws: ChatEnvelopeError.malformed) { try ChatPictureStatus(pictureId: id, state: .complete, held: 0).encoded() }
        #expect(throws: ChatEnvelopeError.malformed) { try ChatPictureStatus(pictureId: id, state: .refused, held: 1).encoded() }
    }
}

@Suite("The app's own JPEG check")
struct ChatJPEGTests {
    @Test("the plain form passes, also with restart markers and stuffed bytes in its data")
    func plain() throws {
        let size = try #require(ChatJPEG.check(jpeg))
        #expect(size == (16, 12))
        let extra = jpeg.dropLast(2) + Data([0xFF, 0x00, 0xFF, 0xD0, 0x12, 0xFF, 0xD9])
        #expect(ChatJPEG.check(extra) != nil)
    }

    @Test("anything cut short, extended or with one other marker is refused")
    func refused() {
        for length in 0..<jpeg.count { #expect(ChatJPEG.check(jpeg.prefix(length)) == nil) }
        #expect(ChatJPEG.check(jpeg + Data([0])) == nil)
        #expect(ChatJPEG.check(jpeg + jpeg) == nil)
        let comment = jpeg.prefix(2) + Data([0xFF, 0xFE, 0, 3, 65]) + jpeg.dropFirst(2)
        #expect(ChatJPEG.check(comment) == nil)
        let secondScan = jpeg.dropLast(2) + Data([0xFF, 0xDA, 0, 2, 1, 0xFF, 0xD9])
        #expect(ChatJPEG.check(secondScan) == nil)
        var progressive = jpeg
        let frame = progressive.firstRange(of: Data([0xFF, 0xC0]))!.lowerBound
        progressive[frame + 1] = 0xC2
        #expect(ChatJPEG.check(progressive) == nil)
        var twelveBit = jpeg
        twelveBit[frame + 4] = 12
        #expect(ChatJPEG.check(twelveBit) == nil)
    }

    @Test("a table or restart interval whose inside does not fit its length is refused")
    func tables() {
        func bytes(_ parts: [UInt8]...) -> [UInt8] { Array(parts.joined()) }
        func with(_ marker: UInt8, _ content: [UInt8]) -> Data {
            let length = content.count + 2
            return jpeg.prefix(2) + Data(bytes([0xFF, marker, 0, UInt8(length)], content)) + jpeg.dropFirst(2)
        }
        let counts = bytes([1], [UInt8](repeating: 0, count: 15))
        func values(_ count: Int) -> [UInt8] { [UInt8](repeating: 1, count: count) }
        #expect(ChatJPEG.check(with(0xDD, [0, 4])) != nil)
        #expect(ChatJPEG.check(with(0xDD, [0])) == nil)
        #expect(ChatJPEG.check(with(0xDD, [0, 4, 0])) == nil)
        #expect(ChatJPEG.check(with(0xDB, bytes([3], values(64)))) != nil)
        #expect(ChatJPEG.check(with(0xDB, [])) == nil)
        #expect(ChatJPEG.check(with(0xDB, bytes([3], values(63)))) == nil)
        // A table number over 3, and a 16-bit table.
        // A zero in the table.
        #expect(ChatJPEG.check(with(0xDB, bytes([3], values(63), [0]))) == nil)
        #expect(ChatJPEG.check(with(0xDB, bytes([4], values(64)))) == nil)
        #expect(ChatJPEG.check(with(0xDB, bytes([0x10], values(128)))) == nil)
        #expect(ChatJPEG.check(with(0xC4, bytes([0x11], counts, [5]))) != nil)
        #expect(ChatJPEG.check(with(0xC4, bytes([0x11], counts, [5, 0x01], counts, [5]))) != nil)
        #expect(ChatJPEG.check(with(0xC4, [])) == nil)
        #expect(ChatJPEG.check(with(0xC4, bytes([0x11], counts))) == nil)
        #expect(ChatJPEG.check(with(0xC4, bytes([0x11], counts, [5, 6]))) == nil)
        // Two codes of one bit, which use up the reserved one of all ones, and three.
        #expect(ChatJPEG.check(with(0xC4, bytes([0x11, 2], [UInt8](repeating: 0, count: 15), [1, 2]))) == nil)
        #expect(ChatJPEG.check(with(0xC4, bytes([0x11, 3], [UInt8](repeating: 0, count: 15), [1, 2, 3]))) == nil)
        #expect(ChatJPEG.check(with(0xC4, bytes([0x21], counts, [5]))) == nil)
        #expect(ChatJPEG.check(with(0xC4, bytes([0x02], counts, [5]))) == nil)
        #expect(ChatJPEG.check(with(0xC4, bytes([0x11], [UInt8](repeating: 0, count: 16)))) == nil)
    }

    @Test("no changed byte makes the check trap")
    func fuzz() {
        var random = SplitMix64(seed: 5)
        for _ in 0..<20_000 {
            var bytes = jpeg
            for _ in 0..<(1 + Int(random.next() % 4)) {
                bytes[Int(random.next() % UInt64(bytes.count))] = UInt8(truncatingIfNeeded: random.next())
            }
            if let size = ChatJPEG.check(bytes) { #expect(size.width <= 1024 && size.height <= 1024) }
        }
    }
}

@Suite("Sending and receiving a picture")
struct ChatPictureTransferTests {
    /// Runs parts from `sender` to `receiver` until the sender has nothing to send. `shown` is what
    /// the system decoder says.
    private func run(
        _ sender: inout ChatPictureSender, _ receiver: inout ChatPictureReceiver, shown: Bool = true,
        limit: Int = 100, answers: Bool = true
    ) -> Int {
        var sent = 0
        while sent < limit, let part = sender.nextPart() {
            sent += 1
            let result = receiver.receive(part, from: "a")
            var answer = result.answer
            if let assembled = result.assembled {
                #expect(assembled.picture.data == sender.picture.data)
                answer = receiver.finish(assembled, shown: shown)
            }
            sender.partAccepted()
            sender.partEnded(delivered: true)
            if answers, let answer { sender.received(answer, from: "b") }
        }
        return sent
    }

    @Test("a picture in three parts arrives whole and is confirmed by the other app, not by the link")
    func wholePicture() {
        var sender = ChatPictureSender(picture: picture(30_000), partLength: 10_817, to: "b")
        var receiver = ChatPictureReceiver(sha256: testDigest)
        #expect(sender.nextPart() == nil)
        sender.connected(to: "b")
        #expect(run(&sender, &receiver, answers: false) == 3)
        #expect(sender.state == .awaitingConfirmation)
        // The answer was lost: asking again brings it without a second picture.
        sender.confirmationOverdue()
        #expect(run(&sender, &receiver) == 1)
        #expect(sender.state == .confirmed)
        #expect(sender.nextPart() == nil)
    }

    @Test("after a lost connection the same peer gets the rest, starting with the unconfirmed part")
    func reconnect() {
        var sender = ChatPictureSender(picture: picture(30_000), partLength: 10_817, to: "b")
        var receiver = ChatPictureReceiver(sha256: testDigest)
        sender.connected(to: "b")
        #expect(run(&sender, &receiver, limit: 1) == 1)
        #expect(sender.nextPart() != nil)
        sender.disconnected()
        #expect(sender.state == .disconnected)
        #expect(sender.nextPart() == nil)
        sender.connected(to: "b")
        #expect(sender.sentLength == 10_817)
        #expect(run(&sender, &receiver) == 2)
        #expect(sender.state == .confirmed)
    }

    @Test("a receiver that lost its bytes says so, and the sender starts over")
    func receiverLostPartial() {
        var sender = ChatPictureSender(picture: picture(30_000), partLength: 10_817, to: "b")
        var receiver = ChatPictureReceiver(sha256: testDigest)
        sender.connected(to: "b")
        #expect(run(&sender, &receiver, limit: 1) == 1)
        receiver = ChatPictureReceiver(sha256: testDigest)
        #expect(run(&sender, &receiver) == 4)
        #expect(sender.state == .confirmed)
    }

    @Test("a receiver that keeps losing its bytes is given up on")
    func hopelessReceiver() {
        var sender = ChatPictureSender(picture: picture(30_000), partLength: 10_817, to: "b")
        sender.connected(to: "b")
        var sent = 0
        while let part = sender.nextPart(), sent < 50 {
            sent += 1
            sender.partAccepted()
            sender.partEnded(delivered: true)
            sender.received(.init(pictureId: part.pictureId, state: .holding, held: 0), from: "b")
        }
        #expect(sender.state == .refused)
        #expect(sent == 4)
    }

    @Test("another peer gets nothing until the person says so, and then from the start")
    func otherPeer() {
        var sender = ChatPictureSender(picture: picture(30_000), partLength: 10_817, to: "b")
        var receiver = ChatPictureReceiver(sha256: testDigest)
        sender.connected(to: "b")
        #expect(run(&sender, &receiver, limit: 1) == 1)
        sender.disconnected()
        sender.connected(to: "c")
        #expect(sender.state == .otherPeer)
        #expect(sender.nextPart() == nil)
        sender.received(.init(pictureId: sender.picture.id, state: .refused, held: 0), from: "c")
        #expect(sender.state == .otherPeer)
        sender.sendToCurrentPeer()
        #expect(sender.nextPart()?.offset == 0)
    }

    @Test("an app that never answers ends as unconfirmed, after two questions")
    func silentReceiver() {
        var sender = ChatPictureSender(picture: picture(5000), partLength: 10_817, to: "b")
        sender.connected(to: "b")
        var parts = 0
        while !sender.state.isFinal, parts < 10 {
            while sender.nextPart() != nil {
                parts += 1
                sender.partEnded(delivered: true)
            }
            sender.confirmationOverdue()
        }
        #expect(sender.state == .unconfirmed)
        #expect(parts == 3)
    }

    @Test("cancelling is final, whatever arrives later")
    func cancel() {
        var sender = ChatPictureSender(picture: picture(30_000), partLength: 10_817, to: "b")
        sender.connected(to: "b")
        #expect(sender.nextPart() != nil)
        sender.cancel()
        sender.partEnded(delivered: true)
        sender.received(.init(pictureId: sender.picture.id, state: .holding, held: 0), from: "b")
        sender.disconnected()
        sender.connected(to: "b")
        sender.resume()
        #expect(sender.state == .cancelled)
        #expect(sender.nextPart() == nil)
    }

    @Test("a failed part waits for the person, and an early or foreign confirmation is ignored")
    func stalledAndForged() throws {
        var sender = ChatPictureSender(picture: picture(30_000), partLength: 10_817, to: "b")
        sender.connected(to: "b")
        let next = sender.nextPart()
        let part = try #require(next)
        // The link has not taken the part: even a refusal cannot be about it.
        sender.received(.init(pictureId: part.pictureId, state: .refused, held: 0), from: "b")
        #expect(sender.state == .sending)
        sender.partAccepted()
        sender.received(.init(pictureId: part.pictureId, state: .complete, held: 30_000), from: "b")
        sender.received(.init(pictureId: part.pictureId, state: .refused, held: 0), from: "z")
        sender.received(.init(pictureId: part.pictureId, state: .holding, held: 20_000), from: "b")
        sender.partEnded(delivered: false)
        #expect(sender.state == .stalled)
        #expect(sender.nextPart() == nil)
        sender.resume()
        #expect(sender.nextPart() == part)
    }

    @Test("changed bytes, a bad form and a picture the system cannot show are all refused, once and for all")
    func refusals() throws {
        var receiver = ChatPictureReceiver(sha256: testDigest)
        func whole(_ picture: ChatPicture) -> ChatPicturePart {
            ChatPicturePart(
                pictureId: picture.id, digest: picture.digest, totalLength: picture.data.count, offset: 0,
                width: picture.width, height: picture.height, data: picture.data)
        }
        var changed = whole(picture(5000, id: 1))
        changed.data[3000] = 0x56
        #expect(receiver.receive(changed, from: "a").answer?.state == .refused)
        #expect(receiver.receive(changed, from: "a").answer?.state == .refused)

        var wrongSize = whole(picture(5000, id: 2))
        wrongSize.width = 17
        #expect(receiver.receive(wrongSize, from: "a").answer?.state == .refused)

        let unshowable = whole(picture(5000, id: 3))
        let received = receiver.receive(unshowable, from: "a").assembled
        let assembled = try #require(received)
        #expect(receiver.finish(assembled, shown: false)?.state == .refused)
        #expect(receiver.finish(assembled, shown: true) == nil)
        // The answer is for this picture only, not for another one under its id.
        var other = unshowable
        other.width = 17
        #expect(receiver.receive(other, from: "a") == ChatPictureReceiver.Result())
        #expect(receiver.receive(unshowable, from: "a").answer?.state == .refused)
    }

    @Test("a confirmation counts only for the whole length, once every byte went out")
    func falseConfirmation() {
        var sender = ChatPictureSender(picture: picture(5000), partLength: 10_817, to: "b")
        sender.connected(to: "b")
        #expect(sender.nextPart() != nil)
        sender.partAccepted()
        sender.received(.init(pictureId: sender.picture.id, state: .complete, held: 4999), from: "b")
        #expect(sender.state == .sending)
        sender.received(.init(pictureId: sender.picture.id, state: .complete, held: 5000), from: "b")
        #expect(sender.state == .confirmed)
    }

    @Test("a question repeats the part that was last, wherever it began")
    func questionRepeatsLastPart() {
        var sender = ChatPictureSender(picture: picture(12_000), partLength: 5_000, to: "b")
        sender.connected(to: "b")
        #expect(sender.nextPart() != nil)
        sender.partAccepted()
        sender.partEnded(delivered: true)
        sender.received(.init(pictureId: sender.picture.id, state: .holding, held: 3_000), from: "b")
        var last: ChatPicturePart?
        while let part = sender.nextPart() {
            last = part
            sender.partAccepted()
            sender.partEnded(delivered: true)
        }
        #expect(last?.offset == 8_000)
        sender.confirmationOverdue()
        #expect(sender.nextPart() == last)
    }

    @Test("a late decoder verdict cannot finish a picture that started again under the same id")
    func staleVerdict() throws {
        var receiver = ChatPictureReceiver(sha256: testDigest)
        func parts(_ id: UInt8) -> [ChatPicturePart] {
            var sender = ChatPictureSender(picture: picture(12_000, id: id), partLength: 10_000, to: "b")
            sender.connected(to: "b")
            var parts: [ChatPicturePart] = []
            while let part = sender.nextPart() {
                parts.append(part)
                sender.partEnded(delivered: true)
            }
            return parts
        }
        let first = parts(1)
        _ = receiver.receive(first[0], from: "a")
        let result = receiver.receive(first[1], from: "a").assembled
        let stale = try #require(result)
        for id in UInt8(2)...5 { _ = receiver.receive(parts(id)[0], from: "a") }
        #expect(receiver.receive(first[0], from: "a").held == 10_000)
        #expect(receiver.finish(stale, shown: true) == nil)
        #expect(receiver.receive(first[1], from: "a").assembled != nil)
    }

    @Test("another sender cannot touch a partial, and a fifth one evicts the oldest")
    func bounds() throws {
        var receiver = ChatPictureReceiver(sha256: testDigest)
        func first(_ id: UInt8) throws -> ChatPicturePart {
            var sender = ChatPictureSender(picture: picture(30_000, id: id), partLength: 10_817, to: "b")
            sender.connected(to: "b")
            let next = sender.nextPart()
            return try #require(next)
        }
        #expect(receiver.receive(try first(1), from: "a").held == 10_817)
        var second = try first(1)
        second.offset = 10_817
        // From another sender this is an unknown picture: nothing is stored.
        let foreign = receiver.receive(second, from: "z")
        #expect(foreign.answer?.held == 0 && foreign.held == nil)
        // Other values under the same id are dropped without an answer.
        var other = second
        other.digest = Data(count: 32)
        #expect(receiver.receive(other, from: "a") == ChatPictureReceiver.Result())
        for id in UInt8(2)...4 { #expect(receiver.receive(try first(id), from: "a").evicted.isEmpty) }
        let evicted = receiver.receive(try first(5), from: "a").evicted
        #expect(evicted.map(\.pictureId) == [Data(repeating: 1, count: 16)])
        #expect(receiver.receive(second, from: "a").answer?.held == 0)
    }

    @Test("under random loss of parts, answers and connections, a picture is confirmed only if it was shown")
    func randomLoss() {
        for seed in UInt64(0)..<300 {
            var random = SplitMix64(seed: seed)
            func chance(_ percent: UInt64) -> Bool { random.next() % 100 < percent }
            var sender = ChatPictureSender(picture: picture(12_000), partLength: 2_000, to: "b")
            var receiver = ChatPictureReceiver(sha256: testDigest)
            var shown = 0
            var steps = 0
            sender.connected(to: "b")
            while !sender.state.isFinal, steps < 1000 {
                steps += 1
                if chance(5) {
                    sender.disconnected()
                    sender.connected(to: "b")
                }
                if chance(1) { receiver = ChatPictureReceiver(sha256: testDigest) }
                if let part = sender.nextPart() {
                    sender.partAccepted()
                    let arrives = chance(85)
                    if arrives {
                        let result = receiver.receive(part, from: "a")
                        var answer = result.answer
                        if let whole = result.assembled {
                            shown += 1
                            answer = receiver.finish(whole, shown: true)
                        }
                        if let answer, chance(80) { sender.received(answer, from: "b") }
                    }
                    // A receipt can be lost although the part arrived, never the other way round.
                    sender.partEnded(delivered: arrives && chance(90))
                    sender.resume()
                } else {
                    sender.confirmationOverdue()
                }
            }
            #expect(sender.state.isFinal, "seed \(seed)")
            if sender.state == .confirmed { #expect(shown > 0, "seed \(seed)") }
        }
    }
}
