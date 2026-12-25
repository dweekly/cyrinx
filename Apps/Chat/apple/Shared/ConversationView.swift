import CyrinxChatApp
import CyrinxChatKit
import SwiftUI

/// The conversation screen (design brief: "conversation screen"): message
/// list, link-budget badge, eventSeq-gap caption, transient composer error,
/// and the composer.
///
/// The message list itself renders `model.conversationRows`, not
/// `model.messages` directly -- the C3-29 sequence amendment interleaves
/// `messageGap` captions (`MessageGapNoticeRowView`) among the message
/// bubbles at the point in the timeline where the missing messages would
/// have appeared. This is unrelated to the `eventSeqGapDetected` caption
/// below: that one is this section's OWN `eventSeq` bounded-buffer-drop
/// contract (CONTRACT.md §1.7), not a `messageGap` `ChatEvent`
/// (CONTRACT.md §1.7/§2's "Gap surfacing (pinned)") -- see `ChatEvent
/// .Kind`'s own doc comment for the distinction between the two.
struct ConversationView: View {
    let model: ChatModel
    @Binding var composerText: String
    /// Live mode hides the budget badge until the transport reports a budget (the live link
    /// reports none); the simulated scenarios always show it.
    var isLive = false
    /// The session is over: nothing connects any more.
    var isOver = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if !isLive || model.budgetObserved {
                    LinkBudgetBadgeView(budget: model.budget)
                }
                if model.connection == .connecting {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Connecting")
                }
                Spacer()
            }
            .padding(.horizontal)
            .padding(.top, 6)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(model.conversationRows) { row in
                            switch row {
                            case .message(let message):
                                MessageRowView(message: message)
                                    .id(row.id)
                            case .messageGapNotice(let notice):
                                MessageGapNoticeRowView(notice: notice)
                                    .id(row.id)
                            case .picture(let picture):
                                PictureRowView(row: picture, model: model)
                                    .id(row.id)
                            }
                        }
                    }
                    .padding()
                }
                .accessibilityIdentifier(ChatAccessibilityID.messageList)
                .onChange(of: model.conversationRows.count) {
                    guard let last = model.conversationRows.last else { return }
                    withAnimation {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }

            if model.eventSeqGapDetected {
                Text("Some events were dropped.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
            }

            if let composerError = model.composerError {
                Text(composerError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .accessibilityIdentifier(ChatAccessibilityID.errorBanner)
            }

            if let device = model.otherDeviceIdHex {
                HStack {
                    Text(
                        "Another device is connected now, or the same one after a restart. Do you want to write to it?"
                    )
                    .font(.callout)
                    Spacer()
                    Button("Write to it") { model.write(to: device) }
                }
                .padding(.horizontal)
                .padding(.bottom, 6)
            }

            if isLive, !isOver, case .disconnected(let reason) = model.connection,
                reason != "userInitiated", reason != "stopped"
            {
                Text("Listening for a nearby device. It connects by itself.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
            }

            Divider()
            ComposerView(model: model, text: $composerText)
        }
    }
}

#Preview {
    ConversationView(model: ChatModel(transport: PreviewTransport()), composerText: .constant(""))
}
