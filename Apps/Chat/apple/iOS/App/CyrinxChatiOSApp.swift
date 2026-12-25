import Foundation
import SwiftUI

@main
struct CyrinxChatiOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    /// Chat arguments choose for the person, who then sees no start screen.
    @State private var hasStarted = CommandLine.arguments.contains { $0.hasPrefix("-chat.") }

    var body: some Scene {
        WindowGroup {
            if hasStarted {
                ChatRootView(onLeave: { hasStarted = false })
            } else {
                StartScreenView(onSound: { start(bySound: true) }, onDemo: { start(bySound: false) })
            }
        }
        .onChange(of: scenePhase) {
            if scenePhase == .background { ChatAppSession.live?.leave() }
        }
    }

    private func start(bySound: Bool) {
        ChatAppSession.choseSound = bySound
        hasStarted = true
    }
}
