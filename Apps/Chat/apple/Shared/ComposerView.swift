import CyrinxChatApp
import CyrinxChatKit
import SwiftUI

/// The message composer. macOS keyboard: Return sends (via `.onSubmit`,
/// which SwiftUI wires to the physical Return key on macOS and the
/// software keyboard's Send/Return key on iOS identically -- no
/// platform-conditional code needed for this one).
struct ComposerView: View {
    let model: ChatModel
    @Binding var text: String
    @FocusState private var isFocused: Bool
    @State private var showsContactForm = false

    /// Sends are accepted only while connected; a live handshake takes seconds, so the draft
    /// stays in the field until then.
    private var canSend: Bool {
        if model.otherDeviceIdHex != nil || model.hasFailed { return false }
        switch model.connection {
        case .connected, .degraded: return true
        case .connecting, .disconnected: return false
        }
    }

    private var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Button {
                showsContactForm = true
            } label: {
                Image(systemName: "person.crop.circle.badge.plus")
                    .accessibilityHidden(true)
            }
            .disabled(!canSend)
            .accessibilityIdentifier(ChatAccessibilityID.contactButton)
            .accessibilityLabel("Send your contact card")
            PictureButton(model: model, canSend: canSend)
            TextField("Message", text: $text, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...5)
                .focused($isFocused)
                .onSubmit(send)
                .submitLabel(.send)
                .accessibilityIdentifier(ChatAccessibilityID.composerField)
                .accessibilityLabel("Message")
            Button(action: send) {
                Image(systemName: "paperplane.fill")
                    .accessibilityHidden(true)
            }
            .disabled(trimmedText.isEmpty || !canSend)
            .accessibilityIdentifier(ChatAccessibilityID.sendButton)
            .accessibilityLabel("Send")
        }
        .padding(12)
        .sheet(isPresented: $showsContactForm) {
            ContactFormView(canSend: canSend) { contact in
                Task { await model.send(content: .contact(contact)) }
            }
        }
    }

    private func send() {
        let body = trimmedText
        guard !body.isEmpty, canSend else { return }
        text = ""
        Task { await model.send(body) }
    }
}

#Preview {
    ComposerView(model: ChatModel(transport: PreviewTransport()), text: .constant(""))
}
