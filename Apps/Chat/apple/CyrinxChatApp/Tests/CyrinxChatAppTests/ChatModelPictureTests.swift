import CyrinxChatKit
import Foundation
import Testing

#if canImport(ImageIO)
    import CoreGraphics
    import ImageIO
#endif

@testable import CyrinxChatApp

/// A value behind a lock.
private final class Guarded<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Two `ChatModel`s with a pretend link between them. The Android twin is `ChatPicturesTest`.
@Suite("ChatModel: pictures", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct ChatModelPictureTests {
    /// Delivers every message to `other` after a moment, one at a time, as the live link does.
    @MainActor
    final class JoinedTransport: ChatTransportClient {
        nonisolated let events: AsyncStream<ChatEvent>
        private let continuation: AsyncStream<ChatEvent>.Continuation
        let id: String
        weak var other: JoinedTransport?
        private(set) var sent: [ChatContent] = []
        private(set) var cancelled: [String] = []
        private var seq: UInt64 = 0
        private var line: Task<Void, Never>?
        private nonisolated let peer = Guarded<String?>(nil)
        /// The peer of the connection, which another device can replace at any moment.
        nonisolated var connectedPeerIdHex: String? { peer.value }
        /// Commands that began while another was running, which no transport allows.
        private(set) var overlaps = 0
        private var isBusy = false
        /// Runs while a message is being taken, before its id is known.
        var whileTaking: (() async -> Void)?
        /// What happens to messages: nothing more after they are taken, when true.
        var isSilent = false

        init(id: String, peer: String) {
            self.id = id
            self.peer.value = peer
            (events, continuation) = AsyncStream.makeStream(of: ChatEvent.self)
        }

        func emit(_ kind: ChatEvent.Kind) {
            continuation.yield(ChatEvent(eventSeq: seq, kind: kind))
            seq += 1
        }

        nonisolated func start() async throws {}
        nonisolated func stop() async {}
        nonisolated func connect(toPeer idHex: String) async throws {}
        func disconnect() async { await command {} }
        func cancelSend(messageIdHex: String) async { await command { cancelled.append(messageIdHex) } }
        func send(content: ChatContent) async throws -> String { await command { accept(content) } }
        func send(content: ChatContent, onlyTo peerIdHex: String) async throws -> String {
            guard connectedPeerIdHex == peerIdHex else { throw ChatSimulatedTransportError.notConnected }
            await whileTaking?()
            return await command { accept(content) }
        }

        /// Loses the next event.
        func loseEvent() { seq += 1 }

        /// The connection is now with `peer`, although no event has said so yet.
        func becomeConnected(to peer: String) { self.peer.value = peer }

        /// Takes a moment, as a real command can.
        private func command<T: Sendable>(_ body: @MainActor () -> T) async -> T {
            if isBusy { overlaps += 1 }
            isBusy = true
            try? await Task.sleep(for: .milliseconds(3))
            isBusy = false
            return body()
        }

        private func accept(_ content: ChatContent) -> String {
            sent.append(content)
            let messageId = id + String(format: "%024x", sent.count)
            emit(.messageStatusChanged(messageIdHex: messageId, status: .queued))
            if isSilent { return messageId }
            let previous = line
            line = Task {
                await previous?.value
                try? await Task.sleep(for: .milliseconds(150))
                if cancelled.contains(messageId) {
                    emit(.messageStatusChanged(messageIdHex: messageId, status: .failed(reason: "cancelled")))
                    return
                }
                other?.emit(
                    .messageReceived(
                        ChatMessage(
                            id: Data(hexString: messageId)!, sequence: 1, direction: .incoming, content: content,
                            senderPeerIdHex: id, sentAtWallClockMs: 0, status: .delivered)))
                emit(.messageStatusChanged(messageIdHex: messageId, status: .delivered))
            }
            return messageId
        }
    }

    @MainActor
    private struct Two {
        let transportA = JoinedTransport(id: "aaaaaaaa", peer: "bbbbbbbb")
        let transportB = JoinedTransport(id: "bbbbbbbb", peer: "aaaaaaaa")
        let a: ChatModel
        let b: ChatModel

        init(canDecode: Bool = true) {
            a = ChatModel(transport: transportA, now: { 0 }, canDecodePicture: { _ in canDecode })
            b = ChatModel(transport: transportB, now: { 0 }, canDecodePicture: { _ in canDecode })
            transportA.other = transportB
            transportB.other = transportA
            for (model, transport) in [(a, transportA), (b, transportB)] {
                model.start()
                transport.emit(.connectionChanged(.connected))
            }
        }
    }

    /// Two parts from a Mac, four from a phone.
    private func picture() -> ChatPicture {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../fixtures/picture-16x12.jpg").standardized
        let jpeg = try! Data(contentsOf: fixture)
        let data = jpeg.dropLast(2) + Data(repeating: 0x55, count: 32_000) + jpeg.suffix(2)
        return ChatPicture(
            id: Data(repeating: 9, count: 16), digest: ChatPictureImages.sha256(data), width: 16, height: 12, data: data)
    }

    private func wait(until condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    }

    @Test("a picture crosses without message rows, and a text goes between its parts")
    func crosses() async throws {
        let two = Two()
        await wait { two.a.pictureRecipient != nil && two.b.pictureRecipient != nil }
        let picture = picture()
        two.a.sendPicture(picture, to: two.transportB.id)
        await wait { two.transportA.sent.count == 1 }
        await two.a.send("hello")
        await wait { two.a.pictures.rows[0].state == .sending(.confirmed) }
        #expect(two.a.pictures.rows[0].state == .sending(.confirmed))
        #expect(two.b.pictures.rows.map(\.state) == [.received])
        #expect(two.b.pictures.rows[0].picture == picture)
        #expect(two.a.messages.map(\.body) == ["hello"])
        #expect(two.b.messages.map(\.body) == ["hello"])
        #expect(two.transportA.sent[1] == .text("hello"))
        let parts = two.transportA.sent.compactMap { if case .picturePart(let part) = $0 { part.offset } else { nil } }
        #expect(parts == Array(stride(from: 0, to: picture.data.count, by: ChatPictureImages.partLength)))
        #expect(parts.count > 1)
        #expect(two.b.conversationRows.count == 2)
        #expect(two.a.droppedStatusUpdates == 0)
        await wait { two.a.pictureTurns == nil && two.b.pictureTurns == nil }
        #expect(two.a.pictureTurns == nil && two.b.pictureTurns == nil)
    }

    @Test("a picture the system cannot decode is refused at both ends")
    func refused() async throws {
        let two = Two(canDecode: false)
        two.a.sendPicture(picture(), to: two.transportB.id)
        await wait { two.a.pictures.rows[0].state == .sending(.refused) }
        #expect(two.a.pictures.rows[0].state == .sending(.refused))
        #expect(two.b.pictures.rows.map(\.state) == [.refused])
        #expect(two.b.pictures.rows[0].picture == nil)
    }

    @Test("a lost connection pauses a picture, and the same peer resumes it")
    func resumes() async throws {
        let two = Two()
        // The connection breaks while the second part is on its way.
        var taken = 0
        two.transportA.whileTaking = {
            taken += 1
            two.transportA.isSilent = taken == 2
        }
        two.a.sendPicture(picture(), to: two.transportB.id)
        await wait { two.transportA.sent.count == 2 }
        #expect(two.a.pictures.rows[0].length == ChatPictureImages.partLength)
        for transport in [two.transportA, two.transportB] {
            transport.emit(.connectionChanged(.disconnected(reason: "timeout")))
        }
        await wait { two.a.pictures.rows[0].state == .sending(.disconnected) }
        #expect(two.a.pictures.rows[0].state == .sending(.disconnected))
        for transport in [two.transportA, two.transportB] { transport.emit(.connectionChanged(.connected)) }
        await wait { two.a.pictures.rows[0].state == .sending(.confirmed) }
        #expect(two.a.pictures.rows[0].state == .sending(.confirmed))
        #expect(two.b.pictures.rows.map(\.state) == [.received])
    }

    @Test("a message begun for one device does not go to another unasked")
    func anotherDevice() async throws {
        let two = Two()
        await wait { two.a.pictureRecipient != nil }
        await two.a.send("for b")
        two.transportA.emit(.connectionChanged(.disconnected(reason: "remoteClose")))
        await wait { two.a.pictureRecipient == nil }
        #expect(two.a.otherDeviceIdHex == nil)
        two.transportA.becomeConnected(to: "cccccccc")
        two.transportA.emit(.connectionChanged(.connected))
        await wait { two.a.pictureRecipient != nil }
        #expect(two.a.otherDeviceIdHex == "cccccccc")
        #expect(two.a.messageGapNotices.map(\.text) == ["Another device connected"])
        await two.a.send("still for b")
        #expect(two.transportA.sent.count == 1)
        two.a.write(to: "cccccccc")
        #expect(two.a.otherDeviceIdHex == nil)
        await two.a.send("for c")
        #expect(two.transportA.sent.last == .text("for c"))
    }

    @Test("stopping a picture cancels the part on its way")
    func stops() async throws {
        let two = Two()
        two.a.sendPicture(picture(), to: two.transportB.id)
        await wait { two.a.pictureMessageIds.count == 1 }
        await two.a.cancelPicture(two.a.pictures.rows[0].id)
        await wait { two.a.pictureTurns == nil }
        try await Task.sleep(for: .milliseconds(400))
        #expect(two.a.pictures.rows[0].state == .sending(.cancelled))
        #expect(two.transportA.cancelled.count == 1)
        #expect(two.transportA.sent.count == 1)
        #expect(two.b.pictures.rows.isEmpty)
    }

    @Test("a picture stays with the device it was chosen for, also when no event has told of another yet")
    func staysWithItsPeer() async throws {
        let two = Two()
        await wait { two.a.pictureRecipient != nil }
        let recipient = try #require(two.a.pictureRecipient)
        two.transportA.becomeConnected(to: "cccccccc")
        two.a.sendPicture(picture(), to: recipient)
        await two.a.send("hello")
        await wait { two.a.pictures.rows[0].state == .sending(.otherPeer) }
        #expect(two.a.pictures.rows[0].state == .sending(.otherPeer))
        #expect(two.transportA.sent.isEmpty)
        #expect(two.a.messages.isEmpty && two.a.composerError != nil)
    }

    @Test("the transport gets one command at a time, whatever the person does meanwhile")
    func oneCommandAtATime() async throws {
        let two = Two()
        await wait { two.a.pictureRecipient != nil }
        two.a.sendPicture(picture(), to: two.transportB.id)
        await wait { two.a.pictureMessageIds.count == 1 }
        async let first: Void = two.a.send("one")
        async let stop: Void = two.a.cancelPicture(two.a.pictures.rows[0].id)
        async let second: Void = two.a.send("two")
        async let end: Void = two.a.disconnect()
        _ = await (first, stop, second, end)
        #expect(two.transportA.overlaps == 0)
        #expect(two.transportA.cancelled.count == 1)
        #expect(Set(two.a.messages.map(\.body)) == ["one", "two"])
        #expect(two.a.messages.map(\.sequence) == [2, 3])
    }

    @Test("a text whose end was lost does not hold up pictures")
    func textEndLost() async throws {
        let two = Two()
        await wait { two.a.pictureRecipient != nil }
        two.transportA.isSilent = true
        await two.a.send("hello")
        two.transportA.isSilent = false
        two.a.sendPicture(picture(), to: two.transportB.id)
        try await Task.sleep(for: .milliseconds(300))
        // The text may still be on its way, so the picture waits.
        #expect(two.transportA.sent.count == 1)
        two.transportA.loseEvent()
        two.transportA.emit(.connectionChanged(.connected))
        await wait { two.a.pictures.rows[0].state == .sending(.confirmed) }
        #expect(two.a.pictures.rows[0].state == .sending(.confirmed))
    }

    @Test("a text whose end was lost before it was in the list does not hold up pictures")
    func textEndLostEarly() async throws {
        let two = Two()
        await wait { two.a.pictureRecipient != nil }
        two.transportA.isSilent = true
        two.transportA.whileTaking = { [weak transport = two.transportA, weak model = two.a] in
            transport?.whileTaking = nil
            transport?.loseEvent()
            transport?.emit(.connectionChanged(.connected))
            while model?.eventGaps == 0 { try? await Task.sleep(for: .milliseconds(1)) }
        }
        await two.a.send("hello")
        two.transportA.isSilent = false
        two.a.sendPicture(picture(), to: two.transportB.id)
        await wait { two.a.pictures.rows[0].state == .sending(.confirmed) }
        #expect(two.a.pictures.rows[0].state == .sending(.confirmed))
    }

    @Test("events lost while a part is being taken stop the picture instead of blocking it")
    func partEndLost() async throws {
        let two = Two()
        await wait { two.a.pictureRecipient != nil }
        two.transportA.isSilent = true
        two.transportA.whileTaking = { [weak transport = two.transportA, weak model = two.a] in
            transport?.whileTaking = nil
            transport?.loseEvent()
            transport?.emit(.connectionChanged(.connected))
            while model?.eventGaps == 0 { try? await Task.sleep(for: .milliseconds(1)) }
        }
        two.a.sendPicture(picture(), to: two.transportB.id)
        await wait { two.a.pictures.rows[0].state == .sending(.stalled) }
        #expect(two.a.pictures.rows[0].state == .sending(.stalled))
        two.transportA.isSilent = false
        two.a.resumePicture(two.a.pictures.rows[0].id)
        await wait { two.a.pictures.rows[0].state == .sending(.confirmed) }
        #expect(two.a.pictures.rows[0].state == .sending(.confirmed))
    }

    @Test("a model that is torn down sends nothing more, also when a part waits for its turn")
    func tornDown() async throws {
        let two = Two()
        await wait { two.a.pictureRecipient != nil }
        async let slow: Void = two.a.command { try? await Task.sleep(for: .milliseconds(300)) }
        try await Task.sleep(for: .milliseconds(20))
        two.a.sendPicture(picture(), to: two.transportB.id)
        try await Task.sleep(for: .milliseconds(50))
        await two.a.teardown()
        _ = await slow
        try await Task.sleep(for: .milliseconds(100))
        #expect(two.transportA.sent.isEmpty)
    }

    @Test("a caption and a picture at one position keep the order they came in")
    func rowOrder() {
        let model = ChatModel(transport: JoinedTransport(id: "aaaaaaaa", peer: "bbbbbbbb"), now: { 0 })
        var sequence: UInt64 = 0
        func apply(_ kind: ChatEvent.Kind) {
            model.apply(ChatEvent(eventSeq: sequence, kind: kind))
            sequence += 1
        }
        apply(.messageGap(fromSequence: 1, toSequence: 1))
        model.sendPicture(picture(), to: "bbbbbbbb")
        apply(.messageGap(fromSequence: 3, toSequence: 3))
        #expect(
            model.conversationRows.map { row in
                if case .picture = row { return "picture" }
                return "caption"
            } == ["caption", "picture", "caption"])
    }

    #if canImport(ImageIO)
        @Test("each size fills whole sound frames of this platform")
        func sizes() {
            #if os(macOS)
                let (frame, parts) = (42, [1, 2, 3])
                #expect(ChatPictureImages.partLength == ChatPictureImages.Size.large.maxLength)
            #else
                let (frame, parts) = (11, [2, 4])
                #expect(ChatPictureImages.partLength == ChatPictureImages.Size.medium.maxLength)
                #expect(ChatPictureImages.Size.large.maxLength == 3 * ChatPictureImages.partLength)
            #endif
            // 248 bytes in a segment; 95 of the message are the headers of the envelope and the part.
            for (size, frames) in zip([ChatPictureImages.Size.small, .medium, .large], parts) {
                #expect(size.maxLength == frames * frame * 248 - 95)
            }
        }

        @Test("a large, see-through picture is made small enough, plain, and decodes at its stated size")
        func encodes() throws {
            let side = 1500
            let context = try #require(
                CGContext(
                    data: nil, width: side, height: side / 2, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.displayP3)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            // Noise in blocks: hard to compress, so the first size and quality do not fit.
            var state: UInt32 = 7
            for x in stride(from: 0, to: side, by: 6) {
                for y in stride(from: 0, to: side / 2, by: 6) {
                    state = state &* 1_664_525 &+ 1_013_904_223
                    context.setFillColor(red: Double(state >> 24) / 255, green: Double(state >> 16 & 255) / 255, blue: 0.4, alpha: 0.9)
                    context.fill(CGRect(x: x, y: y, width: 6, height: 6))
                }
            }
            let png = NSMutableData()
            let destination = try #require(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
            #expect(CGImageDestinationFinalize(destination))
            for size in [ChatPictureImages.Size.small, .medium, .large] {
                let picture = try #require(ChatPictureImages.encode(png as Data, size: size))
                #expect(picture.data.count <= size.maxLength)
                #expect(ChatJPEG.check(picture.data)! == (picture.width, picture.height))
                #expect(ChatPictureImages.decode(picture) != nil)
                #expect(abs(picture.width - 2 * picture.height) <= 1)
            }
            #expect(ChatPictureImages.encode(Data("not a picture".utf8), size: .small) == nil)
        }
    #endif
}
