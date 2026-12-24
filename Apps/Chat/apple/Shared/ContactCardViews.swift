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
                ForEach(Array(shown.labeledLines.enumerated()), id: \.offset) { _, line in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(line.label).font(.caption2).foregroundStyle(.secondary)
                        Text(verbatim: line.value).font(.callout)
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                (isIncoming ? "Peer" : "You") + ": contact card. "
                    + ([shown.name] + shown.labeledLines.map { "\($0.label) \($0.value)" }).joined(separator: ", ")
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
}

/// The card as a `.vcf` for the share sheet.
private struct VCardFile: Transferable {
    let contact: ChatContact

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .vCard) { Data($0.contact.vCard.utf8) }
            .suggestedFileName("contact.vcf")
    }
}

/// "Your contact card": sent, and remembered for next time, when the person taps Send.
struct ContactFormView: View {
    let canSend: Bool
    let onSend: (ChatContact) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ChatContactDraft.saved()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $draft.name)
                        .accessibilityIdentifier(ChatAccessibilityID.contactNameField)
                    TextField("Phone", text: $draft.phone)
                    TextField("Email", text: $draft.email)
                    TextField("Organization", text: $draft.organization)
                    TextField("Web address", text: $draft.webAddress)
                    TextField("Note", text: $draft.note)
                } footer: {
                    Text(
                        draft.isTooLong
                            ? "This card is too long to send. Shorten a line."
                            : "The card is sent as sound without encryption: any device in earshot "
                                + "can receive it. "
                                + "Leave out anything you would not say aloud. This app remembers the card after you send it."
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
                        draft.save()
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
