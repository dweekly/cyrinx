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
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
