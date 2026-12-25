import CyrinxChatApp
import CyrinxChatKit
import PhotosUI
import SwiftUI

/// One picture in the message list. A received one stays covered until it is tapped: the sender is
/// unauthenticated, and could be anyone in earshot.
struct PictureRowView: View {
    let row: ChatPictureExchange.Row
    let model: ChatModel

    private var isOutgoing: Bool { row.direction == .outgoing }

    var body: some View {
        HStack {
            if isOutgoing { Spacer(minLength: 32) }
            VStack(alignment: isOutgoing ? .trailing : .leading, spacing: 4) {
                if let picture = row.picture {
                    PictureView(picture: picture, isOutgoing: isOutgoing)
                }
                if row.isMoving {
                    ProgressView(value: Double(row.length), total: Double(row.totalLength))
                        .accessibilityHidden(true)
                }
                Text(row.statusText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(ChatAccessibilityID.pictureStatus)
                if let sending = row.unfinishedSend {
                    HStack {
                        if sending == .stalled {
                            Button("Continue") { model.resumePicture(row.id) }
                                .accessibilityIdentifier(ChatAccessibilityID.pictureContinueButton)
                        } else if sending == .otherPeer {
                            Button("Send to this device") { model.sendPictureToCurrentPeer(row.id) }
                                .accessibilityIdentifier(ChatAccessibilityID.pictureContinueButton)
                        }
                        Button("Stop") { Task { await model.cancelPicture(row.id) } }
                            .accessibilityIdentifier(ChatAccessibilityID.pictureStopButton)
                    }
                    .font(.callout)
                }
            }
            .frame(width: 240)
            if !isOutgoing { Spacer(minLength: 32) }
        }
        .accessibilityIdentifier(ChatAccessibilityID.pictureRow)
    }
}

private struct PictureView: View {
    let picture: ChatPicture
    let isOutgoing: Bool
    @State private var isUncovered = false
    @State private var image: CGImage?

    private var isShown: Bool { isOutgoing || isUncovered }

    var body: some View {
        ZStack {
            Color.secondary.opacity(0.14)
            if !isShown {
                Button("Show picture") { isUncovered = true }
            } else if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .accessibilityHidden(false)
                    .accessibilityLabel(isOutgoing ? "Picture you sent" : "Picture from peer")
            }
        }
        // A very long or very wide picture gets a frame it does not fill.
        .aspectRatio(min(max(CGFloat(picture.width) / CGFloat(picture.height), 0.5), 2), contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .task(id: isShown) {
            guard isShown else { return }
            let picture = picture
            image = await Task.detached { ChatPictureImages.decode(picture) }.value
        }
    }
}

/// The composer's button: a size, then the system's own photo picker, which needs no permission.
struct PictureButton: View {
    let model: ChatModel
    let canSend: Bool
    @State private var size = ChatPictureImages.Size.small
    /// The device that was connected when the person began to choose.
    @State private var recipient: String?
    @State private var showsPicker = false
    @State private var chosen: PhotosPickerItem?

    var body: some View {
        Menu {
            Button("Small picture") { pick(.small) }
            Button("Medium picture, up to twice the sound") { pick(.medium) }
            #if os(macOS)
                Button("Large picture, up to 3 times the sound") { pick(.large) }
            #else
                Button("Large picture, up to 6 times the sound") { pick(.large) }
            #endif
        } label: {
            Image(systemName: "photo").accessibilityHidden(true)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!canSend)
        .accessibilityIdentifier(ChatAccessibilityID.pictureButton)
        .accessibilityLabel("Send a picture")
        .photosPicker(isPresented: $showsPicker, selection: $chosen, matching: .images)
        .onChange(of: chosen) {
            guard let item = chosen else { return }
            chosen = nil
            guard let recipient else { return }
            let size = size
            Task {
                let original = (try? await item.loadTransferable(type: Data.self)) ?? Data()
                await model.sendPicture(original, size: size, to: recipient)
            }
        }
    }

    private func pick(_ size: ChatPictureImages.Size) {
        self.size = size
        recipient = model.pictureRecipient
        showsPicker = true
    }
}
