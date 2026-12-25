import SwiftUI

/// The first screen, unless a computer or a test started the app with chat arguments: says what the app
/// does before anything listens or plays. The Android app's `StartScreen` says the same.
struct StartScreenView: View {
    let onSound: () -> Void
    let onDemo: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Cyrinx Chat")
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(
                    "Send messages, contact cards and small pictures to a device beside you, using only sound. "
                        + "No internet, no Bluetooth, no account.")
                Text(
                    "The other device needs Cyrinx Chat too: an iPhone or Android phone with this same version, or "
                        + "a Mac in live mode. Both have to be chatting by sound at the same time.")
                Text(
                    "Turn the volume up, disconnect headphones and keep the two close together. You will hear "
                        + "chirps. Leaving the app ends the chat.")
                Text(
                    "Anyone in earshot can receive what you send, and nothing proves who sent what you receive. "
                        + "Don't send secrets.")
                Text("This is an experiment. Its sound has not been tried on an iPhone yet.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(24)
        }
        // Always in sight, also when large text fills the screen.
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 12) {
                Button(action: onSound) {
                    Text("Chat by sound").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("chat.start.sound")
                Button(action: onDemo) {
                    Text("Try a demo without sound").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("chat.start.demo")
            }
            .controlSize(.large)
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .background(.bar)
        }
    }
}

#Preview {
    StartScreenView(onSound: {}, onDemo: {})
}
