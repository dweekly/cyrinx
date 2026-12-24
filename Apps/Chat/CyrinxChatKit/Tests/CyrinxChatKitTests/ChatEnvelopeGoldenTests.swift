import Foundation
import Testing

@testable import CyrinxChatKit

/// Golden-vector conformance for the envelope v1 codec, parameterized over
/// every vector in Apps/Chat/fixtures/chat-envelope-golden.json (63
/// vectors: 15 decode, 48 error -- ENVELOPE.md §10's traceability table). Checks:
/// decode-field equality, canonical re-encode byte-identity (ENVELOPE.md
/// §3), and exact error case per vector (ENVELOPE.md §5).
@Suite("Chat envelope golden vectors")
struct ChatEnvelopeGoldenTests {
    static let allVectors = GoldenFixture.loadVectors()
    static let decodeVectors = allVectors.filter { $0.expect == "decode" }
    static let errorVectors = allVectors.filter { $0.expect == "error" }

    @Test("fixture has the documented vector counts (63 total: 15 decode, 48 error)")
    func fixtureShape() {
        #expect(Self.allVectors.count == 63)
        #expect(Self.decodeVectors.count == 15)
        #expect(Self.errorVectors.count == 48)
    }

    @Test(
        "decode vector: field equality and canonical re-encode byte-identity",
        arguments: decodeVectors
    )
    func decodeVectorRoundTrips(_ vector: GoldenVectorJSON) throws {
        let bytes = Data(hexString: vector.bytesHex)
        guard let decodedFields = vector.decoded else {
            Issue.record("vector \(vector.name): expect=decode but no 'decoded' object present")
            return
        }

        let envelope = try ChatEnvelopeCodec.decode(bytes)

        #expect(decodedFields.version == 1, "vector \(vector.name)")
        switch envelope.content {
        case .text(let text):
            #expect(decodedFields.kind == "text", "vector \(vector.name)")
            #expect(text == decodedFields.body, "vector \(vector.name)")
        case .contact(let contact):
            #expect(decodedFields.kind == "contact", "vector \(vector.name)")
            #expect(contact == decodedFields.contact?.value, "vector \(vector.name)")
        case .picturePart(let part):
            #expect(decodedFields.kind == "picturePart", "vector \(vector.name)")
            #expect(part == decodedFields.picturePart?.value, "vector \(vector.name)")
        case .pictureStatus(let status):
            #expect(decodedFields.kind == "pictureStatus", "vector \(vector.name)")
            #expect(status.pictureId.hexString == decodedFields.pictureStatus?.pictureIdHex, "vector \(vector.name)")
            #expect("\(status.state)" == decodedFields.pictureStatus?.state, "vector \(vector.name)")
            #expect(status.held == decodedFields.pictureStatus?.held, "vector \(vector.name)")
        }
        #expect(envelope.messageId.hexString == decodedFields.messageIdHex, "vector \(vector.name)")
        #expect(envelope.replyToId?.hexString == decodedFields.replyToIdHex, "vector \(vector.name)")
        #expect(envelope.senderId.hexString == decodedFields.senderIdHex, "vector \(vector.name)")
        #expect(envelope.sequence == decodedFields.sequence, "vector \(vector.name)")
        #expect(envelope.body == decodedFields.body, "vector \(vector.name)")

        // Canonical encoding (ENVELOPE.md §3): re-encoding the decoded
        // value must reproduce the input bytes exactly.
        let reencoded = try ChatEnvelopeCodec.encode(envelope)
        #expect(reencoded == bytes, "vector \(vector.name): re-encode is not byte-identical")
    }

    @Test("error vector: decode raises exactly the named error", arguments: errorVectors)
    func errorVectorRaisesExactCase(_ vector: GoldenVectorJSON) {
        let bytes = Data(hexString: vector.bytesHex)
        guard let errorName = vector.error else {
            Issue.record("vector \(vector.name): expect=error but no 'error' field present")
            return
        }
        let expectedError = GoldenFixture.envelopeError(named: errorName)

        do {
            _ = try ChatEnvelopeCodec.decode(bytes)
            Issue.record("vector \(vector.name): expected \(expectedError), decode succeeded")
        } catch let actual as ChatEnvelopeError {
            #expect(actual == expectedError, "vector \(vector.name)")
        } catch {
            Issue.record("vector \(vector.name): threw non-ChatEnvelopeError \(error)")
        }
    }
}
