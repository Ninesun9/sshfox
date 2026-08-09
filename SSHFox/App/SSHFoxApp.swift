import SwiftUI

@main
struct SSHFoxApp: App {
    @StateObject private var appState = AppState()
    @StateObject private var appLock = AppLock()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ZStack {
                RootTabView()
                    .environmentObject(appState)
                    .environmentObject(appState.database)
                    .environmentObject(appLock)

                if appLock.isShielded && !appLock.isLocked {
                    PrivacyShieldView()
                }
                if appLock.isLocked {
                    LockScreenView(appLock: appLock)
                }
            }
            .onChange(of: scenePhase) {
                appLock.handleScenePhase(scenePhase)
            }
            .onAppear {
                appLock.lockOnLaunchIfNeeded()
            }
        }
    }
}
