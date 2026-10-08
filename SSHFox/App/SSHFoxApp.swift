import SwiftUI

@main
struct SSHFoxApp: App {
    @StateObject private var appState = AppState()
    @StateObject private var appLock = AppLock()
    @Environment(\.scenePhase) private var scenePhase

    /// 锁屏/遮挡走独立窗口,**不要**放回根视图的 ZStack。
    ///
    /// 曾经是 `ZStack { RootTabView(); if isShielded { ... }; if isLocked { ... } }`,
    /// 漏得很彻底:`.sheet` / `.fullScreenCover` / `.alert` 不在这个 ZStack 的层级里,
    /// 所以任何 sheet 开着的时候(终端、diff、付费墙、主机编辑),遮挡只盖住它**底下**
    /// 那层,sheet 本身照常显示、照常能点。用户切走再回来,先看到的是原来的操作页面,
    /// 操作完才轮到解锁页——应用锁形同虚设。详见 `LockOverlayWindow` 的注释。
    @State private var overlay = LockOverlayWindow()

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(appState)
                .environmentObject(appState.database)
                .environmentObject(appState.store)
                .environmentObject(appLock)
                .onChange(of: scenePhase) {
                    appLock.handleScenePhase(scenePhase)
                    overlay.sync(appLock: appLock)
                }
                // 上锁与解锁都要同步窗口。解锁那一下尤其要紧:
                // 漏掉就是一个盖住全屏、又不显示任何内容的透明窗口,App 直接点不动了。
                .onChange(of: appLock.isLocked) { overlay.sync(appLock: appLock) }
                .onChange(of: appLock.isShielded) { overlay.sync(appLock: appLock) }
                .onAppear {
                    appLock.lockOnLaunchIfNeeded()
                    overlay.sync(appLock: appLock)
                }
        }
    }
}
