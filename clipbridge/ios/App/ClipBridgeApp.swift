// ClipBridge for iPhone: the test app of the iOS plan's first step. It answers one question before anything else is
// built: can one hold of the Action button copy across without leaving the app on screen?
import SwiftUI

@main
struct ClipBridgeApp: App {
    @Environment(\.scenePhase) private var phase

    init() {
        if ProcessInfo.processInfo.arguments.contains("--selftest") { SelfTest.run() }      // doesn't return
        _ = Phone.shared
        #if targetEnvironment(simulator)
        Drive.start()
        #endif
    }

    var body: some Scene {
        WindowGroup { MainPage() }
            .onChange(of: phase) { p in
                if p == .active { Phone.shared.cameToFront(); Pages.shared.onScreen() }
                if p == .background { Pages.shared.away = true; Phone.shared.leftFront() }
            }
    }
}
