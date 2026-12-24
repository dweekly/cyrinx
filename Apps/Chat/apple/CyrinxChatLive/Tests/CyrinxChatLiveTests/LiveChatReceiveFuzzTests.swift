import CyrinxChatKit
import CyrinxChatLive
import Foundation
import Testing

/// Hostile bytes through the live adapter's receive path: whatever a peer puts in the link's
/// mailbox, the adapter must not crash, must deliver only what the envelope decoder accepts from
/// the connected peer, and must hand text over unchanged (rendering it safely is the UI's job).
@Suite("LiveChatTransportClient receive path under hostile input")
struct LiveChatReceiveFuzzTests {
    /// A small deterministic generator (64-bit LCG); the cases are reproducible from the seed.
    struct Generator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state
        }
        mutating func byte() -> UInt8 { UInt8(truncatingIfNeeded: next() >> 33) }
        mutating func below(_ n: Int) -> Int { Int(next() >> 33) % max(n, 1) }
    }

    @Test("random and mutated envelopes never crash and never deliver anything the decoder rejects")
    func fuzz() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        var generator = Generator(state: 0x5EED)
        var expected: [String] = []
        var lastSequence: UInt64 = 0
        var shownIds: Set<Data> = []
        let valid = Script.envelope(sequence: 1, body: "seed message", id: 0x11)
        for round in 0..<3000 {
            var bytes: [UInt8]
            switch round % 4 {
            case 0:
                bytes = (0..<generator.below(64)).map { _ in generator.byte() }
            case 1:
                bytes = valid
                for _ in 0..<(1 + generator.below(4)) {
                    bytes[generator.below(bytes.count)] ^= UInt8(1 << generator.below(8))
                }
            case 2:
                bytes = Array(valid.prefix(generator.below(valid.count + 1)))
            default:
                bytes = valid + (0..<(1 + generator.below(8))).map { _ in generator.byte() }
            }
            // What a correct receiver must do with these bytes, decided independently here.
            if let envelope = try? ChatEnvelopeCodec.decode(Data(bytes)),
                envelope.senderId == Data([0xB1, 0xA2, 0xC3, 0xD4]),
                !shownIds.contains(envelope.messageId)
            {
                if envelope.sequence > lastSequence && envelope.sequence - lastSequence <= 1024 {
                    lastSequence = envelope.sequence
                    shownIds.insert(envelope.messageId)
                    expected.append(envelope.body)
                }
            }
            port.mailbox.append((UInt64(round + 1), bytes))
            client.pumpOnce()
        }
        #expect(port.mailbox.isEmpty)
        await client.stop()
        let delivered = await allEvents(client).compactMap { kind -> String? in
            if case .messageReceived(let message) = kind { return message.body }
            return nil
        }
        #expect(delivered == expected)
        #expect(!expected.isEmpty)
        #expect(client.diagnostics().droppedEnvelopes.values.reduce(0, +) > 2000)
    }

    @Test("an oversize link message is dropped before decoding")
    func oversize() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        port.mailbox.append((1, [UInt8](repeating: 0x01, count: ChatEnvelope.maxAnyEncodedLength + 1)))
        client.pumpOnce()
        #expect(client.diagnostics().droppedEnvelopes == ["oversize": 1])
        await client.stop()
    }

    @Test("control characters, terminal escapes and bidi overrides arrive as the exact text sent")
    func hostileTextIsDataNotCommands() async throws {
        let port = ScriptedLinkPort()
        let client = try await connected(port)
        let body = "\u{1B}[2J\u{1B}]0;title\u{07}\u{202E}gnp.exe\u{9B}31m\r\n**bold** [link](http://x)"
        port.mailbox.append((1, Script.envelope(sequence: 1, body: body)))
        client.pumpOnce()
        await client.stop()
        let delivered = await allEvents(client).compactMap { kind -> String? in
            if case .messageReceived(let message) = kind { return message.body }
            return nil
        }
        #expect(delivered == [body])
    }
}
