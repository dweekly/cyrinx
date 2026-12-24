import CyrinxChatKit
import Foundation
import Testing

#if canImport(ImageIO)
    import CoreGraphics
    import ImageIO
#endif

@testable import CyrinxChatApp

/// Two `ChatModel`s with a pretend link between them. The Android twin is `ChatPicturesTest`.
@Suite("ChatModel: pictures", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct ChatModelPictureTests {
    /// Delivers every message to `other` after a moment, one at a time, as the live link does.
    @MainActor
    final class JoinedTransport: ChatTransportClient {
        nonisolated let events: AsyncStream<ChatEvent>
        private let continuation: AsyncStream<ChatEvent>.Continuation
        private let id: String
        weak var other: JoinedTransport?
        private(set) var sent: [ChatContent] = []
        private(set) var cancelled: [String] = []
        private var seq: UInt64 = 0
        private var line: Task<Void, Never>?
        nonisolated let connectedPeerIdHex: String?

        init(id: String, peer: String) {
            self.id = id
            connectedPeerIdHex = peer
            (events, continuation) = AsyncStream.makeStream(of: ChatEvent.self)
        }

        func emit(_ kind: ChatEvent.Kind) {
            continuation.yield(ChatEvent(eventSeq: seq, kind: kind))
            seq += 1
        }

        nonisolated func start() async throws {}
        nonisolated func stop() async {}
        nonisolated func connect(toPeer idHex: String) async throws {}
        nonisolated func disconnect() async {}
        nonisolated func cancelSend(messageIdHex: String) async { await cancel(messageIdHex) }
        nonisolated func send(content: ChatContent) async throws -> String { await accept(content) }

        private func cancel(_ messageIdHex: String) { cancelled.append(messageIdHex) }

        private func accept(_ content: ChatContent) -> String {
            sent.append(content)
            let messageId = id + String(format: "%024x", sent.count)
            emit(.messageStatusChanged(messageIdHex: messageId, status: .queued))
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

    /// Two or three parts, by platform.
    private func picture() -> ChatPicture {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../fixtures/picture-16x12.jpg").standardized
        let jpeg = try! Data(contentsOf: fixture)
        let data = jpeg.dropLast(2) + Data(repeating: 0x55, count: 25_000) + jpeg.suffix(2)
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
        await wait { two.a.picturesConnected && two.b.picturesConnected }
        let picture = picture()
        two.a.sendPicture(picture)
        await wait { two.transportA.sent.count == 1 }
        await two.a.send("hello")
        await wait { two.a.pictures.rows[0].state == .sending(.confirmed) }
        #expect(two.a.pictures.rows[0].state == .sending(.confirmed))
        #expect(two.b.pictures.rows.map(\.state) == [.received])
        #expect(two.b.pictures.rows[0].picture == picture)
        #expect(two.a.messages.map(\.body) == ["hello"])
        #expect(two.b.messages.map(\.body) == ["hello"])
        #expect(two.transportA.sent[1] == .text("hello"))
        #expect(two.b.conversationRows.count == 2)
        #expect(two.a.droppedStatusUpdates == 0)
        await wait { two.a.pictureTurns == nil && two.b.pictureTurns == nil }
        #expect(two.a.pictureTurns == nil && two.b.pictureTurns == nil)
    }

    @Test("a picture the system cannot decode is refused at both ends")
    func refused() async throws {
        let two = Two(canDecode: false)
        two.a.sendPicture(picture())
        await wait { two.a.pictures.rows[0].state == .sending(.refused) }
        #expect(two.a.pictures.rows[0].state == .sending(.refused))
        #expect(two.b.pictures.rows.map(\.state) == [.refused])
        #expect(two.b.pictures.rows[0].picture == nil)
    }

    @Test("a lost connection pauses a picture, and the same peer resumes it")
    func resumes() async throws {
        let two = Two()
        two.a.sendPicture(picture())
        await wait { two.a.pictures.rows[0].length > 0 }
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

    @Test("stopping a picture cancels the part on its way")
    func stops() async throws {
        let two = Two()
        two.a.sendPicture(picture())
        await wait { two.a.pictureMessageIds.count == 1 }
        await two.a.cancelPicture(two.a.pictures.rows[0].id)
        await wait { two.a.pictureTurns == nil }
        try await Task.sleep(for: .milliseconds(400))
        #expect(two.a.pictures.rows[0].state == .sending(.cancelled))
        #expect(two.transportA.cancelled.count == 1)
        #expect(two.transportA.sent.count == 1)
        #expect(two.b.pictures.rows.isEmpty)
    }

    #if canImport(ImageIO)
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
            for size in [ChatPictureImages.Size.small, .large] {
                let picture = try #require(ChatPictureImages.encode(png as Data, size: size))
                #expect(picture.data.count <= size.rawValue * ChatPictureImages.phonePartLength)
                #expect(ChatJPEG.check(picture.data)! == (picture.width, picture.height))
                #expect(ChatPictureImages.decode(picture) != nil)
                #expect(abs(picture.width - 2 * picture.height) <= 1)
            }
            #expect(ChatPictureImages.encode(Data("not a picture".utf8), size: .small) == nil)
        }
    #endif
}
