import CyrinxChatApp
import CyrinxChatKit
import SwiftUI

#if os(macOS)
    import Cyrinx
#endif

/// The chat sample's single root screen. Shows `PeerBrowserView` while
/// there is no active/attempted connection, `ConversationView` once the
/// user has asked to connect -- both wrapped in the persistent connection
/// banner (top) and unauthenticated-link notice (bottom), per the design
/// brief and Apps/Chat/README.md's security notice.
///
/// macOS keyboard: Return sends (handled inside `ComposerView`'s
/// `.onSubmit`); Cmd-N reconnects (disconnects the current session, if
/// any, returning to the peer browser so the user can pick again) --
/// bound here via a hidden button so it works regardless of which subview
/// currently has focus.
struct ChatRootView: View {
    @State private var session: ChatAppSession?
    @State private var showDiagnostics = false
    @State private var composerText = ""
    /// The session is saying goodbye, which takes a second or two as a rule.
    @State private var isEnding = false
    /// Goes back to the start screen, where there is one (iOS).
    private let onLeave: (() -> Void)?

    /// The simulated session is created here, as before. A live session opens the audio
    /// devices, and SwiftUI may run this initializer more than once, so it is created once, in
    /// `.task`, instead.
    init(session: ChatAppSession? = nil, onLeave: (() -> Void)? = nil) {
        self.onLeave = onLeave
        _session = State(initialValue: session ?? (ChatAppSession.liveRequested ? nil : ChatAppSession()))
    }

    var body: some View {
        if let session {
            content(session)
        } else {
            ProgressView()
                .task {
                    session = await ChatAppSession.makeLive()
                }
        }
    }

    private func content(_ session: ChatAppSession) -> some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let banner = session.model.banner {
                    ConnectionBannerView(text: banner)
                }
                Group {
                    if session.isLive && session.isOver && !isConversationActive(session) {
                        // The banner says why. No device can be connected to any more.
                        ContentUnavailableView {
                            Label("This session has ended", systemImage: "waveform.slash")
                        } actions: {
                            #if os(iOS)
                                if session.needsMicrophone,
                                    let settings = URL(string: UIApplication.openSettingsURLString)
                                {
                                    Link("Open Settings", destination: settings)
                                }
                            #endif
                            Button("Start again") { startAgain(session) }
                                .buttonStyle(.borderedProminent)
                                .disabled(session.isBench || isEnding)
                        }
                    } else if isConversationActive(session) {
                        ConversationView(
                            model: session.model, composerText: $composerText, isLive: session.isLive,
                            isOver: session.isOver)
                        if session.isLive && session.isOver {
                            Button("Start again") { startAgain(session) }
                                .buttonStyle(.borderedProminent)
                                .disabled(session.isBench || isEnding)
                                .padding(.bottom)
                        }
                    } else {
                        PeerBrowserView(model: session.model)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                UnauthenticatedNoticeView()
            }
            .navigationTitle("Cyrinx Chat")
            .toolbar {
                #if os(iOS)
                    if let onLeave {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(isEnding ? "Ending" : "End") {
                                isEnding = true
                                Task {
                                    await session.stop()
                                    isEnding = false
                                    onLeave()
                                }
                            }
                            .disabled(session.isBench || isEnding)
                        }
                    }
                #endif
                #if os(macOS)
                    if session.isLive {
                        ToolbarItem {
                            speakerMenu(session)
                        }
                    }
                #endif
                ToolbarItem {
                    Button {
                        showDiagnostics = true
                    } label: {
                        Label("Diagnostics", systemImage: "wrench.and.screwdriver")
                    }
                    .accessibilityIdentifier(ChatAccessibilityID.diagnosticsButton)
                }
            }
            .sheet(isPresented: $showDiagnostics) {
                DiagnosticsSheetView()
            }
            .background(reconnectShortcut(session))
        }
        .task { session.start() }
        #if os(iOS)
            .onChange(of: session.isOver) { session.letScreenLock() }
        #endif
    }

    private func isConversationActive(_ session: ChatAppSession) -> Bool {
        switch session.model.connection {
        // What was said by sound stays readable after the connection has ended.
        case .disconnected: return session.isLive && !session.model.conversationRows.isEmpty
        case .connecting, .connected, .degraded: return true
        }
    }

    #if os(macOS)
        /// Live mode: which Mac speaker plays. Changing it restarts the live session on the new
        /// route (the link and its audio are rebuilt; the conversation starts over).
        private func speakerMenu(_ session: ChatAppSession) -> some View {
            Menu {
                Picker(
                    "Speakers",
                    selection: Binding(
                        get: { session.speakers },
                        set: { choice in
                            guard choice != session.speakers, !session.isBench else { return }
                            ChatLiveLaunchArgs.chosenSpeakers = choice
                            UserDefaults.standard.set(choice.rawValue, forKey: ChatLiveLaunchArgs.speakersKey)
                            Task {
                                await session.stop()
                                // The placeholder's task creates the new session.
                                if self.session === session { self.session = nil }
                            }
                        })
                ) {
                    Label("Left", systemImage: "speaker.wave.1").tag(SpeakerRouting.left)
                    Label("Both", systemImage: "speaker.wave.2").tag(SpeakerRouting.both)
                    Label("Right", systemImage: "speaker.wave.3").tag(SpeakerRouting.right)
                }
                .pickerStyle(.inline)
            } label: {
                Label("Speakers", systemImage: "hifispeaker.2")
            }
            .disabled(session.isBench)
            .accessibilityIdentifier("chat.speakerMenu")
        }
    #endif

    /// Live mode: ends this session; the placeholder's task then creates a new one.
    private func startAgain(_ session: ChatAppSession) {
        guard !session.isBench, !isEnding else { return }
        isEnding = true
        Task {
            await session.stop()
            isEnding = false
            if self.session === session { self.session = nil }  // not a newer one, after a second press
        }
    }

    /// An invisible button carrying the Cmd-N keyboard shortcut so it
    /// fires regardless of which control currently has focus -- SwiftUI
    /// only routes a `.keyboardShortcut` to a button that is part of the
    /// active view hierarchy, so this cannot simply live as a dangling
    /// modifier with no view.
    private func reconnectShortcut(_ session: ChatAppSession) -> some View {
        Button("Reconnect") {
            if session.isLive {
                // A live disconnect ends the link for good: start a fresh session instead.
                startAgain(session)
            } else {
                Task { await session.model.disconnect() }
            }
        }
        .keyboardShortcut("n", modifiers: .command)
        .accessibilityHidden(true)
        .opacity(0)
        .frame(width: 0, height: 0)
    }
}

#Preview {
    ChatRootView(session: ChatAppSession(options: .init(scenario: .happyPair, seed: 1, simulated: true)))
}
