import CoreTransferable
import CyrinxChatApp
import CyrinxChatKit
import SwiftUI
import UniformTypeIdentifiers

/// A contact card in the message list. Every value is plain text: nothing here dials, opens a link or
/// saves by itself, because the sender is unauthenticated. "Save" on a received card opens the share
/// sheet with a vCard built on this device, and the system's own contact screen asks before adding.
struct ContactCardView: View {
    let contact: ChatContact
    let isIncoming: Bool

    var body: some View {
        // As shown is also as saved: see `ChatDisplayText.visible(_: ChatContact)`.
        let shown = ChatDisplayText.visible(contact)
        VStack(alignment: .leading, spacing: 4) {
            VStack(alignment: .leading, spacing: 4) {
                Label {
                    Text(verbatim: shown.name).font(.headline)
                } icon: {
                    Image(systemName: "person.crop.circle").accessibilityHidden(true)
                }
                ForEach(Array(Self.lines(shown).enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line).font(.callout)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                (isIncoming ? "Peer" : "You") + ": contact card. "
                    + ([shown.name] + Self.lines(shown)).joined(separator: ", ")
            )
            .accessibilityIdentifier(ChatAccessibilityID.contactCard)
            if isIncoming {
                ShareLink(
                    item: VCardFile(contact: shown), preview: SharePreview(Text(verbatim: shown.name))
                ) {
                    Label("Save contact", systemImage: "square.and.arrow.up")
                }
                .font(.callout)
                .accessibilityIdentifier(ChatAccessibilityID.contactSaveButton)
            }
        }
    }

    private static func lines(_ contact: ChatContact) -> [String] {
        [contact.organization].compactMap { $0 } + contact.phones + contact.emails + contact.webAddresses
            + [contact.note].compactMap { $0 }
    }
}

/// The card as a `.vcf` for the share sheet.
private struct VCardFile: Transferable {
    let contact: ChatContact

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .vCard) { Data($0.contact.vCard.utf8) }
            .suggestedFileName("contact.vcf")
    }
}

/// "Your contact card": filled in once, kept on this device, sent when the person taps Send.
struct ContactFormView: View {
    let canSend: Bool
    let onSend: (ChatContact) -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage("card.name") private var name = ""
    @AppStorage("card.phone") private var phone = ""
    @AppStorage("card.email") private var email = ""
    @AppStorage("card.organization") private var organization = ""
    @AppStorage("card.webAddress") private var webAddress = ""
    @AppStorage("card.note") private var note = ""

    private var draft: ChatContactDraft {
        var draft = ChatContactDraft()
        draft.name = name
        draft.phone = phone
        draft.email = email
        draft.organization = organization
        draft.webAddress = webAddress
        draft.note = note
        return draft
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .accessibilityIdentifier(ChatAccessibilityID.contactNameField)
                    TextField("Phone", text: $phone)
                    TextField("Email", text: $email)
                    TextField("Organization", text: $organization)
                    TextField("Web address", text: $webAddress)
                    TextField("Note", text: $note)
                } footer: {
                    Text(
                        draft.isTooLong
                            ? "This card is too long to send. Shorten a line."
                            : "The card is sent as sound without encryption: any device in earshot can receive it. "
                                + "Leave out anything you would not say aloud. It is kept on this device."
                    )
                    .foregroundStyle(draft.isTooLong ? Color.red : Color.secondary)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Your contact card")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        guard let contact = draft.contact else { return }
                        onSend(contact)
                        dismiss()
                    }
                    .disabled(draft.contact == nil || !canSend)
                    .accessibilityIdentifier(ChatAccessibilityID.contactSendButton)
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 380, minHeight: 420)
        #endif
    }
}

#Preview {
    ContactCardView(
        contact: ChatContact(name: "Ada Lovelace", phones: ["+1 555 0100"], emails: ["ada@example.com"]),
        isIncoming: true
    )
    .padding()
}
