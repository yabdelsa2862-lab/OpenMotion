import SwiftUI
import UIKit

@main
struct OsmoAIDirectorApp: App {
    @StateObject private var coordinator = DirectorCoordinator()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            if UIDevice.current.userInterfaceIdiom == .pad {
                iPadDirectorStudioView(coordinator: coordinator)
            } else {
                MainCameraDirectorView(coordinator: coordinator)
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            CommandBus.shared.coordinator = coordinator
            // A camera operator must never fall asleep: keep the screen on while the app is open.
            UIApplication.shared.isIdleTimerDisabled = (phase == .active)
        }
    }
}
