import CyrinxChatKit
import Foundation

/// What the "Your contact card" form holds: one text field for each kind of value. The card format
/// allows more phones, addresses and links than the form offers.
public struct ChatContactDraft: Codable, Equatable, Sendable {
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
            organization: Self.list(organization).first, webAddresses: Self.list(webAddress),
            note: Self.list(note).first)
        return (try? card.encoded()) == nil ? nil : card
    }

    /// True when there is a name and the card still cannot be sent.
    public var isTooLong: Bool { !Self.clean(name).isEmpty && contact == nil }

    private static let storageKey = "chat.contactCard"

    /// The card as last sent, or an empty form.
    public static func saved(in defaults: UserDefaults = .standard) -> ChatContactDraft {
        defaults.data(forKey: storageKey).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? .init()
    }

    public func save(in defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.storageKey)
    }

    private static func list(_ value: String) -> [String] {
        let cleaned = clean(value)
        return cleaned.isEmpty ? [] : [cleaned]
    }

    private static func clean(_ value: String) -> String {
        let scalars = value.unicodeScalars.map { scalar -> Unicode.Scalar in
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return " "
            default: return scalar
            }
        }
        // Spaces of every kind go from the ends only. `CharacterSet.whitespaces` would also take a
        // zero-width space, which Kotlin keeps.
        func isSpace(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.generalCategory == .spaceSeparator }
        guard let first = scalars.firstIndex(where: { !isSpace($0) }),
            let last = scalars.lastIndex(where: { !isSpace($0) })
        else { return "" }
        return String(String.UnicodeScalarView(scalars[first...last]))
    }
}

extension ChatDisplayText {
    /// A card with every value as `visible(_:)` shows it. What a person saves to their contacts is
    /// then exactly what they saw.
    public static func visible(_ contact: ChatContact) -> ChatContact {
        ChatContact(
            name: visible(contact.name), phones: contact.phones.map(visible),
            emails: contact.emails.map(visible),
            organization: contact.organization.map(visible), webAddresses: contact.webAddresses.map(visible),
            note: contact.note.map(visible))
    }
}

extension ChatContact {
    /// Every value but the name, with what it is, in display order. The label matters: nothing checks
    /// that a "phone" looks like one, and saving puts each value in the field named here.
    public var labeledLines: [(label: String, value: String)] {
        (organization.map { [("Organization", $0)] } ?? []) + phones.map { ("Phone", $0) }
            + emails.map { ("Email", $0) } + webAddresses.map { ("Web address", $0) }
            + (note.map { [("Note", $0)] } ?? [])
    }
}
