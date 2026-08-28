import Foundation
import SwiftUI
import LocalAuthentication

/// 应用锁与隐私遮挡:
/// - 开启「解锁需要 Face ID」后,启动与回到前台都要求生物识别(失败可回退设备密码)。
/// - 无论是否开锁,离开前台时都用遮挡层盖住内容,避免 App 切换器快照泄露代码与终端输出。
@MainActor
final class AppLock: ObservableObject {
    @Published var isLocked = false
    @Published var isShielded = false
    @Published var unlocking = false

    private static let key = "sshfox.requireUnlock"

    var requireUnlock: Bool {
        get { UserDefaults.standard.bool(forKey: Self.key) }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: Self.key)
            if !newValue { isLocked = false }
        }
    }

    func lockOnLaunchIfNeeded() {
        if requireUnlock { isLocked = true }
    }

    /// `.inactive` 只遮挡,`.background` 才上锁。
    ///
    /// `.inactive` 是个很吵的状态:下拉控制中心、来一个系统弹窗、甚至 Face ID
    /// 自己的验证面板都会触发它。在那里上锁会让用户被反复要求验证。
    /// 而 App 切换器快照是在 `.inactive` 拍的,所以遮挡必须留在这一档。
    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            isShielded = false
        case .inactive:
            isShielded = true
        case .background:
            isShielded = true
            if requireUnlock { isLocked = true }
        @unknown default:
            break
        }
    }

    func unlock() async {
        guard isLocked else { return }
        guard requireUnlock else {
            isLocked = false
            return
        }
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            // 设备没有任何锁屏保护时不做二次拦截。
            isLocked = false
            return
        }
        unlocking = true
        defer { unlocking = false }
        do {
            let ok = try await context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: "解锁 SSHFox 以访问你的主机与任务"
            )
            if ok { isLocked = false }
        } catch {
            // 用户取消或失败:保持锁定,等待再次点击。
        }
    }
}

// MARK: - 遮挡层与锁屏视图

struct PrivacyShieldView: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            Image(systemName: "lock.shield")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
        }
        .ignoresSafeArea()
    }
}

struct LockScreenView: View {
    @ObservedObject var appLock: AppLock

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            VStack(spacing: 20) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 52))
                    .foregroundStyle(Color.accentColor)
                Text("SSHFox 已锁定")
                    .font(.title3.weight(.semibold))
                Text("你的主机凭据与任务记录受本机保护")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    Task { await appLock.unlock() }
                } label: {
                    if appLock.unlocking {
                        ProgressView()
                    } else {
                        Label("解锁", systemImage: "faceid")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(appLock.unlocking)
            }
        }
        .task { await appLock.unlock() }
    }
}
