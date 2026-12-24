import Foundation

/// A contact card: the body of an envelope of kind `0x02` (Apps/Chat/ENVELOPE.md §11).
///
/// Everything here came from, or goes to, an unauthenticated peer. A value that decodes holds only
/// bounded, single-line text; it says nothing about who sent it. The apps show it as plain text and
/// never dial, open or save anything by themselves.
public struct ChatContact: Equatable, Sendable {
    public var name: String
    public var phones: [String]
    public var emails: [String]
    public var organization: String?
    public var webAddresses: [String]
    public var note: String?

    public init(
        name: String, phones: [String] = [], emails: [String] = [], organization: String? = nil,
        webAddresses: [String] = [], note: String? = nil
    ) {
        self.name = name
        self.phones = phones
        self.emails = emails
        self.organization = organization
        self.webAddresses = webAddresses
        self.note = note
    }

    /// The largest encoded card, in bytes.
    public static let maxEncodedLength = 1024
    /// The largest single value, in UTF-8 bytes: its length travels in one byte.
    public static let maxValueLength = 255

    /// The fields in wire order. The raw value is the tag byte.
    enum Field: UInt8, CaseIterable {
        case name = 1
        case phone = 2
        case email = 3
        case organization = 4
        case webAddress = 5
        case note = 6

        var maxCount: Int {
            switch self {
            case .name, .organization, .note: return 1
            case .webAddress: return 2
            case .phone, .email: return 3
            }
        }
    }

    private var fields: [(Field, String)] {
        [(.name, name)] + phones.map { (.phone, $0) } + emails.map { (.email, $0) }
            + (organization.map { [(.organization, $0)] } ?? [])
            + webAddresses.map { (.webAddress, $0) }
            + (note.map { [(.note, $0)] } ?? [])
    }

    /// The canonical bytes. Throws `.oversizeBody` over 1,024 bytes and `.malformed` for a value or a
    /// count the decoder would refuse.
    public func encoded() throws -> Data {
        var out = Data()
        var counts: [Field: Int] = [:]
        for (field, value) in fields {
            counts[field, default: 0] += 1
            let bytes = Data(value.utf8)
            guard counts[field, default: 0] <= field.maxCount,
                (1...Self.maxValueLength).contains(bytes.count),
                Self.isSingleLine(value)
            else { throw ChatEnvelopeError.malformed }
            out.append(field.rawValue)
            out.append(UInt8(bytes.count))
            out.append(bytes)
        }
        guard out.count <= Self.maxEncodedLength else { throw ChatEnvelopeError.oversizeBody }
        return out
    }

    /// Decodes a complete body, stopping at the first violation (ENVELOPE.md §11 has the order).
    public static func decode(_ body: some Collection<UInt8>) throws -> ChatContact {
        let bytes = [UInt8](body)
        guard bytes.count <= maxEncodedLength else { throw ChatEnvelopeError.oversizeBody }
        var values: [Field: [String]] = [:]
        var last: UInt8 = 0
        var position = 0
        while position < bytes.count {
            let tag = bytes[position]
            guard let field = Field(rawValue: tag), tag >= last,
                values[field, default: []].count < field.maxCount
            else { throw ChatEnvelopeError.malformed }
            last = tag
            guard position + 1 < bytes.count else { throw ChatEnvelopeError.truncated }
            let length = Int(bytes[position + 1])
            guard length > 0 else { throw ChatEnvelopeError.malformed }
            position += 2
            guard bytes.count - position >= length else { throw ChatEnvelopeError.truncated }
            let value = try strictUTF8(bytes[position..<(position + length)])
            guard isSingleLine(value) else { throw ChatEnvelopeError.malformed }
            values[field, default: []].append(value)
            position += length
        }
        guard let name = values[.name]?.first else { throw ChatEnvelopeError.malformed }
        return ChatContact(
            name: name, phones: values[.phone] ?? [], emails: values[.email] ?? [],
            organization: values[.organization]?.first, webAddresses: values[.webAddress] ?? [],
            note: values[.note]?.first)
    }

    /// No C0 or C1 control, DEL, line separator or paragraph separator. This is also what keeps a
    /// value from adding a line of its own to `vCard`.
    static func isSingleLine(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { scalar in
            !(scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) || scalar.value == 0x2028
                || scalar.value == 0x2029)
        }
    }

    /// The card as a vCard 3.0 file (RFC 2426), for the system's own "add contact" screen. Built here
    /// from the checked fields; no vCard ever crosses the air. Lines are not folded: the RFC says
    /// they should be, not that they must.
    public var vCard: String {
        func escape(_ value: String) -> String {
            var out = ""
            for scalar in value.unicodeScalars {
                if scalar == "\\" || scalar == ";" || scalar == "," { out.unicodeScalars.append("\\") }
                out.unicodeScalars.append(scalar)
            }
            return out
        }
        var lines = ["BEGIN:VCARD", "VERSION:3.0", "N:;\(escape(name));;;", "FN:\(escape(name))"]
        lines += phones.map { "TEL:\(escape($0))" }
        lines += emails.map { "EMAIL:\(escape($0))" }
        if let organization { lines.append("ORG:\(escape(organization))") }
        // A URI value, not text: a comma or a semicolon in it is part of the address.
        lines += webAddresses.map { "URL:\($0)" }
        if let note { lines.append("NOTE:\(escape(note))") }
        lines.append("END:VCARD")
        return lines.map { $0 + "\r\n" }.joined()
    }
}

/// What a message carries. The envelope's `kind` byte says which (ENVELOPE.md §1.1).
public enum ChatContent: Equatable, Sendable {
    case text(String)
    case contact(ChatContact)
    case picturePart(ChatPicturePart)
    case pictureStatus(ChatPictureStatus)

    /// The envelope `kind` byte.
    var kindByte: UInt8 {
        switch self {
        case .text: return ChatEnvelope.kindText
        case .contact: return ChatEnvelope.kindContact
        case .picturePart: return ChatEnvelope.kindPicturePart
        case .pictureStatus: return ChatEnvelope.kindPictureStatus
        }
    }

    /// The largest body the kind allows; nil for a kind this version does not know.
    static func maxBodyLength(kindByte: UInt8) -> Int? {
        switch kindByte {
        case ChatEnvelope.kindText: return ChatEnvelope.maxBodyLength
        case ChatEnvelope.kindContact: return ChatContact.maxEncodedLength
        case ChatEnvelope.kindPicturePart: return ChatPicturePart.headerLength + ChatPicturePart.maxDataLength
        case ChatEnvelope.kindPictureStatus: return ChatPictureStatus.encodedLength
        default: return nil
        }
    }

    /// The envelope body, checked against every limit of its kind.
    func encodedBody() throws -> [UInt8] {
        switch self {
        case .text(let text):
            let bytes = [UInt8](text.utf8)
            guard bytes.count <= ChatEnvelope.maxBodyLength else { throw ChatEnvelopeError.oversizeBody }
            return bytes
        case .contact(let contact):
            return [UInt8](try contact.encoded())
        case .picturePart(let part):
            return try part.encoded()
        case .pictureStatus(let status):
            return try status.encoded()
        }
    }
}
