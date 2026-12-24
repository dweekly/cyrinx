import CyrinxChatKit
import Foundation

/// What the "Your contact card" form holds: one text field for each kind of value. The card format
/// allows more phones, addresses and links than the form offers.
public struct ChatContactDraft: Equatable, Sendable {
    public var name = ""
    public var phone = ""
    public var email = ""
    public var organization = ""
    public var webAddress = ""
    public var note = ""

    public init() {}

    /// The card to send, or nil while the name is empty or a value is too long to send. Line breaks
    /// and other controls become spaces, because a card holds single lines only.
    public var contact: ChatContact? {
        let card = ChatContact(
            name: Self.clean(name), phones: Self.list(phone), emails: Self.list(email),
            organization: Self.list(organization).first, webAddresses: Self.list(webAddress), note: Self.list(note).first)
        return (try? card.encoded()) == nil ? nil : card
    }

    /// True when there is a name and the card still cannot be sent.
    public var isTooLong: Bool { !Self.clean(name).isEmpty && contact == nil }

    private static func list(_ value: String) -> [String] {
        let cleaned = clean(value)
        return cleaned.isEmpty ? [] : [cleaned]
    }

    private static func clean(_ value: String) -> String {
        let scalars = value.unicodeScalars.map { scalar -> Unicode.Scalar in
            let breaksLine = scalar.properties.generalCategory == .control || scalar == "\u{2028}" || scalar == "\u{2029}"
            return breaksLine ? " " : scalar
        }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
    }
}

extension ChatDisplayText {
    /// A card with every value as `visible(_:)` shows it. What a person saves to their contacts is
    /// then exactly what they saw.
    public static func visible(_ contact: ChatContact) -> ChatContact {
        ChatContact(
            name: visible(contact.name), phones: contact.phones.map(visible), emails: contact.emails.map(visible),
            organization: contact.organization.map(visible), webAddresses: contact.webAddresses.map(visible),
            note: contact.note.map(visible))
    }
}
