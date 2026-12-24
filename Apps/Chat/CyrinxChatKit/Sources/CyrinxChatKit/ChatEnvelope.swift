import Foundation

/// Chat envelope v1 error taxonomy. Six cases, one per row of
/// Apps/Chat/ENVELOPE.md §5's error table, identical *names* to the Kotlin
/// sealed class and the Python oracle's `error_name` values (the three
/// implementations are checked against the same golden vectors, not against
/// each other directly -- see ENVELOPE.md's opening paragraph).
public enum ChatEnvelopeError: Error, Equatable {
    /// `version` byte is not `0x01` (ENVELOPE.md §1.1).
    case unknownVersion
    /// `kind` byte is not one this version defines (ENVELOPE.md §1.1).
    case unknownKind
    /// Undefined `flags` bit set; `senderIdLen` outside `1..32`; trailing
    /// bytes after a complete envelope (ENVELOPE.md §5).
    case malformed
    /// Buffer ends before a field (of any kind) can be fully read
    /// (ENVELOPE.md §5).
    case truncated
    /// `bodyLen` exceeds its kind's limit, checked before reading body bytes
    /// (ENVELOPE.md §5, §2 step 9).
    case oversizeBody
    /// `body` bytes, once fully read, do not form strict, valid UTF-8
    /// (ENVELOPE.md §5, §2 step 10).
    case invalidUtf8
}

/// Chat envelope v1 value type: the decoded/pre-encode form of the wire
/// layout pinned in Apps/Chat/ENVELOPE.md §1. `version` is not a stored
/// field: v1 defines exactly one value for it. The `kind` byte is `content`'s
/// case.
public struct ChatEnvelope: Equatable, Sendable {
    /// Wire `version` byte (ENVELOPE.md §1.1, offset 0). The only value v1
    /// accepts on decode or emits on encode.
    public static let version: UInt8 = 0x01
    /// Wire `kind` byte (ENVELOPE.md §1.1, offset 1): `0x01` = text.
    public static let kindText: UInt8 = 0x01
    /// `0x02` = a contact card (ENVELOPE.md §11).
    public static let kindContact: UInt8 = 0x02
    /// `0x03` = one part of a picture (ENVELOPE.md §12).
    public static let kindPicturePart: UInt8 = 0x03
    /// `0x04` = what the receiver kept of a picture (ENVELOPE.md §13).
    public static let kindPictureStatus: UInt8 = 0x04

    /// `messageId` width in bytes (ENVELOPE.md §1.1, offset 3): a 128-bit
    /// opaque ID, always present.
    public static let messageIdLength = 16
    /// `replyToId` width in bytes when `flags` bit0 is set (ENVELOPE.md
    /// §1.2): also 128-bit, same width as `messageId`.
    public static let replyToIdLength = 16
    /// `senderIdLen` valid range, inclusive (ENVELOPE.md §1.2): `0` or
    /// `>32` is `malformed`.
    public static let minSenderIdLength = 1
    public static let maxSenderIdLength = 32
    /// `sequence` width in bytes (ENVELOPE.md §1.2/§1.3): 8-byte
    /// big-endian `u64`, always present, immediately after `senderId` and
    /// before `bodyLen`.
    public static let sequenceLength = 8
    /// `sequence` valid range, inclusive (ENVELOPE.md §1.2): nonzero --
    /// `0` is `malformed`. The upper bound is `UInt64.max` itself (every
    /// nonzero `u64` is valid at the codec level; scope-exhaustion
    /// handling near that boundary is client-layer behavior, per
    /// ENVELOPE.md §10's `sequence_max_u64_accepted` note).
    public static let minSequence: UInt64 = 1
    /// `bodyLen` valid maximum of a text in bytes (ENVELOPE.md §1.2): `>2048` is
    /// `oversizeBody`. Matches the Phase F product-scope 2 KiB body cap
    /// (Apps/Chat/README.md "Scope").
    public static let maxBodyLength = 2048

    /// The largest encoded envelope of any kind: a picture part.
    public static let maxAnyEncodedLength =
        maxEncodedLength - maxBodyLength + ChatPicturePart.headerLength + ChatPicturePart.maxDataLength

    /// The largest encoded text, per ENVELOPE.md §4:
    /// `version(1) + kind(1) + flags(1) + messageId(16) + replyToId(16)
    /// + senderIdLen(1) + senderId(32 max) + sequence(8) + bodyLen(2)
    /// + body(2048 max) = 2126 bytes`. The `body_max_2048` golden vector
    /// is the concrete, hand-verifiable instance of this arithmetic.
    public static let maxEncodedLength =
        1 + 1 + 1 + messageIdLength + replyToIdLength + 1 + maxSenderIdLength + sequenceLength + 2
        + maxBodyLength

    /// 128-bit opaque message ID. Always exactly `messageIdLength` (16)
    /// bytes for a value produced by this package; the codec's encoder
    /// enforces this and throws `.malformed` otherwise (ENVELOPE.md §3).
    public var messageId: Data
    /// 128-bit opaque reply-target ID, present iff the wire `flags` bit0 is
    /// set. `nil` means "no replyTo" (`flags` bit0 clear); a non-nil value
    /// must be exactly `replyToIdLength` (16) bytes.
    public var replyToId: Data?
    /// Opaque, ephemeral transport peer ID of the sender (ENVELOPE.md
    /// §1.2). Length must be within `minSenderIdLength...maxSenderIdLength`
    /// (1..32).
    public var senderId: Data
    /// Sender-local sequence number (ENVELOPE.md §1.2/§1.3): nonzero,
    /// strictly increasing within the sender's current connection scope.
    /// This -- not any wall-clock field, since the envelope carries none
    /// (ENVELOPE.md §6) -- is the real cross-message ordering evidence a
    /// receiver uses to buffer bounded out-of-order arrivals and detect a
    /// skipped message (see `CONTRACT.md` §2's outgoing-sequence-
    /// assignment, reorder-window, and `messageGap` rules).
    public var sequence: UInt64
    /// The decoded/to-be-encoded body, by kind. A text's limit is on its UTF-8 bytes, not on
    /// `String.count`, which counts grapheme clusters.
    public var content: ChatContent

    /// The text of a text message; empty for every other kind.
    public var body: String {
        if case .text(let text) = content { return text }
        return ""
    }

    public init(
        messageId: Data, replyToId: Data? = nil, senderId: Data, sequence: UInt64, content: ChatContent
    ) {
        self.messageId = messageId
        self.replyToId = replyToId
        self.senderId = senderId
        self.sequence = sequence
        self.content = content
    }

    public init(messageId: Data, replyToId: Data? = nil, senderId: Data, sequence: UInt64, body: String) {
        self.init(
            messageId: messageId, replyToId: replyToId, senderId: senderId, sequence: sequence,
            content: .text(body))
    }
}

/// Strict sequential codec for chat envelope v1, implementing the parse
/// order pinned in Apps/Chat/ENVELOPE.md §2 field for field (including the
/// two "range check before availability" rules for `senderIdLen` and
/// `bodyLen`, §2 steps 6 and 8) and the canonical-encoding guarantee of §3:
/// re-encoding any successfully decoded value reproduces the original bytes
/// exactly. Validated against every vector in
/// Apps/Chat/fixtures/chat-envelope-golden.json (the same fixture the
/// Python oracle in fixtures/tools/generate_golden.py self-tests against;
/// all three implementations are checked against that fixture, not against
/// each other -- ENVELOPE.md's opening paragraph).
public enum ChatEnvelopeCodec {
    /// Encodes `envelope` to its canonical wire form. Throws `.malformed` if
    /// `messageId`/`replyToId` are the wrong width or `senderId` is outside
    /// `1..32` bytes or a contact card breaks its own rules, and
    /// `.oversizeBody` if the body exceeds its kind's limit.
    /// `.unknownVersion`/`.unknownKind`/`.invalidUtf8` are listed by
    /// ENVELOPE.md §3 as errors an encoder must be able to raise in
    /// principle, but are unreachable through this API: the version is a
    /// constant, the kind is an enum case, and a Swift `String` is always
    /// valid Unicode.
    public static func encode(_ envelope: ChatEnvelope) throws -> Data {
        guard envelope.messageId.count == ChatEnvelope.messageIdLength else {
            throw ChatEnvelopeError.malformed
        }
        if let replyToId = envelope.replyToId, replyToId.count != ChatEnvelope.replyToIdLength {
            throw ChatEnvelopeError.malformed
        }
        guard
            (ChatEnvelope.minSenderIdLength...ChatEnvelope.maxSenderIdLength)
                .contains(envelope.senderId.count)
        else {
            throw ChatEnvelopeError.malformed
        }
        guard envelope.sequence >= ChatEnvelope.minSequence else {
            throw ChatEnvelopeError.malformed
        }
        let bodyBytes = try envelope.content.encodedBody()

        let hasReplyTo = envelope.replyToId != nil
        var out = [UInt8]()
        out.reserveCapacity(
            3 + ChatEnvelope.messageIdLength
                + (hasReplyTo ? ChatEnvelope.replyToIdLength : 0)
                + 1 + envelope.senderId.count + ChatEnvelope.sequenceLength + 2 + bodyBytes.count
        )
        out.append(ChatEnvelope.version)
        out.append(envelope.content.kindByte)
        out.append(hasReplyTo ? 0x01 : 0x00)
        out.append(contentsOf: envelope.messageId)
        if let replyToId = envelope.replyToId {
            out.append(contentsOf: replyToId)
        }
        out.append(UInt8(envelope.senderId.count))
        out.append(contentsOf: envelope.senderId)
        out.append(contentsOf: bigEndianBytes(envelope.sequence))
        let bodyLen = UInt16(bodyBytes.count)
        out.append(UInt8(bodyLen >> 8))
        out.append(UInt8(bodyLen & 0x00FF))
        out.append(contentsOf: bodyBytes)
        return Data(out)
    }

    /// Big-endian byte decomposition of a `UInt64`, most-significant byte
    /// first -- used to write the wire `sequence` field (ENVELOPE.md
    /// §1.2/§1.3).
    private static func bigEndianBytes(_ value: UInt64) -> [UInt8] {
        (0..<8).map { index in UInt8((value >> (56 - 8 * UInt64(index))) & 0xFF) }
    }

    /// Decodes `data` per the strict sequential parse order in
    /// Apps/Chat/ENVELOPE.md §2 (steps 1-12), stopping at the first
    /// violation encountered -- no lookahead, no partial recovery.
    public static func decode(_ data: Data) throws -> ChatEnvelope {
        let bytes = [UInt8](data)
        var pos = 0

        func takeByte() throws -> UInt8 {
            guard pos < bytes.count else { throw ChatEnvelopeError.truncated }
            defer { pos += 1 }
            return bytes[pos]
        }
        func take(_ n: Int) throws -> [UInt8] {
            guard bytes.count - pos >= n else { throw ChatEnvelopeError.truncated }
            let slice = Array(bytes[pos..<(pos + n)])
            pos += n
            return slice
        }

        // Step 1: version (ENVELOPE.md §2.1).
        let version = try takeByte()
        guard version == ChatEnvelope.version else { throw ChatEnvelopeError.unknownVersion }

        // Step 2: kind (ENVELOPE.md §2.2).
        let kind = try takeByte()
        guard let maxBodyLength = ChatContent.maxBodyLength(kindByte: kind) else {
            throw ChatEnvelopeError.unknownKind
        }

        // Step 3: flags; any bit outside bit0 set is malformed (ENVELOPE.md §2.3).
        let flags = try takeByte()
        guard flags & ~0x01 == 0 else { throw ChatEnvelopeError.malformed }
        let replyToPresent = flags & 0x01 != 0

        // Step 4: messageId, fixed 16 bytes (ENVELOPE.md §2.4).
        let messageId = try take(ChatEnvelope.messageIdLength)

        // Step 5: replyToId, present iff flags bit0 (ENVELOPE.md §2.5).
        var replyToId: [UInt8]?
        if replyToPresent {
            replyToId = try take(ChatEnvelope.replyToIdLength)
        }

        // Step 6: senderIdLen, range-checked BEFORE reading senderId bytes
        // (ENVELOPE.md §2.6 -- the "range before availability" rule that
        // makes senderIdLen=33 with zero trailing bytes `malformed`, not
        // `truncated`).
        let senderIdLen = try takeByte()
        guard
            (ChatEnvelope.minSenderIdLength...ChatEnvelope.maxSenderIdLength)
                .contains(Int(senderIdLen))
        else {
            throw ChatEnvelopeError.malformed
        }

        // Step 7: senderId (ENVELOPE.md §2.7).
        let senderId = try take(Int(senderIdLen))

        // Step 8: sequence (8 bytes, big-endian u64), range-checked
        // IMMEDIATELY after the 8 bytes are read -- not a length prefix
        // like senderIdLen/bodyLen, but checked under the same
        // immediate-range-check discipline as steps 6 and 9 (ENVELOPE.md
        // §2.8): reject an invalid field value as soon as it is fully
        // read, before parsing advances to bodyLen.
        let sequenceBytes = try take(ChatEnvelope.sequenceLength)
        var sequence: UInt64 = 0
        for byte in sequenceBytes {
            sequence = (sequence << 8) | UInt64(byte)
        }
        guard sequence >= ChatEnvelope.minSequence else { throw ChatEnvelopeError.malformed }

        // Step 9: bodyLen (big-endian u16), range-checked BEFORE reading
        // body bytes -- same "range before availability" rule as step 6
        // (ENVELOPE.md §2.9; the bodyLen=2049 golden vector supplies zero
        // body bytes and must still be oversizeBody, not truncated).
        let bodyLenHi = try takeByte()
        let bodyLenLo = try takeByte()
        let bodyLen = (Int(bodyLenHi) << 8) | Int(bodyLenLo)
        guard bodyLen <= maxBodyLength else { throw ChatEnvelopeError.oversizeBody }

        // Step 10: body bytes (ENVELOPE.md §2.10).
        let bodyBytes = try take(bodyLen)

        // Step 11: the body by kind (ENVELOPE.md §2.11).
        let content: ChatContent
        switch kind {
        case ChatEnvelope.kindContact: content = .contact(try ChatContact.decode(bodyBytes))
        case ChatEnvelope.kindPicturePart: content = .picturePart(try ChatPicturePart.decode(bodyBytes))
        case ChatEnvelope.kindPictureStatus: content = .pictureStatus(try ChatPictureStatus.decode(bodyBytes))
        default: content = .text(try strictUTF8(bodyBytes))
        }

        // Step 12: no trailing bytes (ENVELOPE.md §2.12).
        guard pos == bytes.count else { throw ChatEnvelopeError.malformed }

        return ChatEnvelope(
            messageId: Data(messageId),
            replyToId: replyToId.map { Data($0) },
            senderId: Data(senderId),
            sequence: sequence,
            content: content
        )
    }
}

/// Strict UTF-8 decoding that keeps every scalar. `String(decoding:as:)` replaces invalid input with
/// U+FFFD instead of failing, so the result is accepted only when its bytes are the input's.
/// Foundation's `String(bytes:encoding: .utf8)` is strict too, but some versions drop a leading byte
/// order mark, and the value would then encode to other bytes than it came from (seen on Linux,
/// 2026-12-24). `String(validating:as:)` needs macOS 15 and iOS 18.
func strictUTF8(_ bytes: some Collection<UInt8>) throws -> String {
    let text = String(decoding: bytes, as: UTF8.self)
    guard text.utf8.elementsEqual(bytes) else { throw ChatEnvelopeError.invalidUtf8 }
    return text
}
