import AppKit
import SwiftUI

/// One window: a live session owns the Mac's audio devices, so a second window would be a second
/// acoustic endpoint. Closing the window quits the app, which releases the microphone and speaker.
@main
struct CyrinxChatMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Cyrinx Chat", id: "chat") {
            ChatRootView()
        }
        .defaultSize(width: 420, height: 640)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var isQuitting = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Quits once a live session has told the other device, which takes a second or two as a rule.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isQuitting { return .terminateLater }
        guard let session = ChatAppSession.live else { return .terminateNow }
        isQuitting = true
        Task { @MainActor in
            await session.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
