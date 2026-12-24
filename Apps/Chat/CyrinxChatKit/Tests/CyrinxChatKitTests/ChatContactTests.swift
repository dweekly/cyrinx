import Foundation
import Testing

@testable import CyrinxChatKit

/// Contact cards beyond the golden vectors: what the encoder refuses, the vCard handed to the
/// system's own contact screen, and a card carried end to end by the simulated transport.
@Suite("Contact cards")
struct ChatContactTests {
    static let full = ChatContact(
        name: "Zoë 山田", phones: ["+1 555 0100"], emails: ["zoe@example.com"], organization: "Example; Co",
        webAddresses: ["https://example.com/a,b;c"], note: "Back\\slash")

    @Test("the encoder refuses what the decoder would refuse")
    func encoderBounds() {
        let refused: [ChatContact] = [
            ChatContact(name: ""),
            ChatContact(name: String(repeating: "a", count: 256)),
            ChatContact(name: "two\nlines"),
            ChatContact(name: "a", phones: ["1", "2", "3", "4"]),
            ChatContact(name: "a", emails: [""]),
            ChatContact(name: "a", webAddresses: ["1", "2", "3"]),
            ChatContact(name: "a", organization: "x\u{2028}y")
        ]
        for contact in refused {
            #expect(throws: ChatEnvelopeError.malformed) { try contact.encoded() }
        }
        let long = String(repeating: "a", count: 255)
        #expect(throws: ChatEnvelopeError.oversizeBody) {
            try ChatContact(name: long, phones: [long, long, long]).encoded()
        }
    }

    @Test("a leading byte order mark survives the round trip, so the encoding stays canonical")
    func byteOrderMark() throws {
        let contact = ChatContact(name: "\u{FEFF}A")
        let bytes = try contact.encoded()
        #expect(bytes.count == 6)
        #expect(try ChatContact.decode(bytes).encoded() == bytes)
        let text = ChatEnvelope(
            messageId: Data(count: 16), senderId: Data([1]), sequence: 1, body: "\u{FEFF}hi")
        let encoded = try ChatEnvelopeCodec.encode(text)
        #expect(try ChatEnvelopeCodec.encode(ChatEnvelopeCodec.decode(encoded)) == encoded)
    }

    @Test("the vCard escapes the characters that have a meaning in one")
    func vCard() {
        #expect(
            Self.full.vCard == [
                "BEGIN:VCARD", "VERSION:3.0", "N:;Zoë 山田;;;", "FN:Zoë 山田", "TEL:+1 555 0100",
                "EMAIL:zoe@example.com", "ORG:Example\\; Co", "URL:https://example.com/a,b;c",
                "NOTE:Back\\\\slash", "END:VCARD", ""
            ].joined(separator: "\r\n"))
    }

    @Test("the simulated transport delivers a card whole, and refuses a bad one without using a sequence")
    func simulatedDelivery() async throws {
        let (clientA, clientB, clock) = try await connectedPair(seed: 7)
        clock.advance(toMs: 300)
        await #expect(throws: ChatEnvelopeError.malformed) {
            _ = try await clientA.send(content: .contact(ChatContact(name: "")))
        }
        let id = try await clientA.send(content: .contact(Self.full))
        clock.advance(toMs: 500)
        await clientA.stop()
        await clientB.stop()

        var received: [ChatMessage] = []
        for await event in clientB.events {
            if case .messageReceived(let message) = event.kind { received.append(message) }
        }
        #expect(received.map(\.content) == [.contact(Self.full)])
        #expect(received.first?.id.hexString == id)
        #expect(received.first?.sequence == 1)
        #expect(received.first?.body == "")
    }
}
