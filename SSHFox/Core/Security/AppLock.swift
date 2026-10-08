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

    /// 是否要求生物识别解锁。
    ///
    /// ⚠️ 必须是 `@Published` + `didSet`,**不要**改回"computed property + 手动
    /// `objectWillChange.send()`"那种写法。那个版本的开关是**完全失效**的:
    /// `send()` 在值改变之前发出,于是 SwiftUI 在视图更新期间就被要求重绘,
    /// Toggle 读回旧值把自己复位,setter 的效果丢失——UserDefaults 里连键都不会出现。
    ///
    /// 原生写法不仅能用,代码还更少,而且和这一页另外两个开关(`@AppStorage` /
    /// `@Published`)保持一致。自己搓 Binding 去对抗 SwiftUI 的更新时序,
    /// 基本都是这个结局。
    @Published var requireUnlock: Bool {
        didSet {
            UserDefaults.standard.set(requireUnlock, forKey: Self.key)
            // 关掉开关时把当前的锁一起解开,否则用户会被一个"已经关掉的功能"锁在外面。
            if !requireUnlock { isLocked = false }
        }
    }

    init() {
        requireUnlock = UserDefaults.standard.bool(forKey: Self.key)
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

// MARK: - 覆盖窗口

/// 把锁屏与遮挡放进**独立的 UIWindow**,而不是根视图的 ZStack。
///
/// ## 为什么必须是一个独立窗口
///
/// SwiftUI 的 `.sheet` / `.fullScreenCover` / `.alert` 是独立的 presentation 层,
/// **不在根视图的 ZStack 里**。把遮挡挂在 ZStack 上,盖住的只有 sheet 底下那层,
/// sheet 本身照常显示、照常能操作——而这一页最敏感的东西恰恰都在 sheet 里:
/// 终端实时输出、代码 diff、主机编辑页。
///
/// 表现出来就是:切走再回来,先看到的是原来那个操作页面,把它操作完了才轮到解锁页。
/// 应用锁的全部意义就是"离开前台之后别人看不到也动不了",漏成这样等于没有。
///
/// ## 两个刻意的取舍
///
/// - **窗口层级用 `.normal + 1`,不是 `.alert`。** 这个高度足以盖住 App 内的所有
///   sheet 和 alert(它们都是在 `.normal` 那个窗口里模态弹出的),又**不会**盖住
///   系统 UI——尤其是 Face ID 的验证面板和系统权限弹窗。盖住 Face ID 面板会把
///   解锁这件事本身堵死。
/// - **只有真正上锁时才 `makeKey()`。** 仅遮挡(`.inactive`,比如下拉了控制中心)时
///   抢走 key,会把用户正在编辑的输入框焦点顶掉,回前台后光标就没了。
@MainActor
final class LockOverlayWindow {
    private var window: UIWindow?

    func sync(appLock: AppLock) {
        guard appLock.isLocked || appLock.isShielded else {
            dismiss()
            return
        }

        // 键盘窗口的层级远高于普通窗口,不收起来它会浮在遮挡层**上面**,
        // 把正在输入的内容连同候选词一起留在 App 切换器的快照里。
        KeyboardDismisser.dismiss()

        if window == nil {
            guard let scene = Self.hostScene() else { return }
            let host = UIHostingController(rootView: LockOverlayRoot(appLock: appLock))
            host.view.backgroundColor = .clear
            let window = UIWindow(windowScene: scene)
            window.rootViewController = host
            window.windowLevel = .normal + 1
            window.isHidden = false
            self.window = window
        }
        if appLock.isLocked {
            window?.makeKey()
        }
    }

    private func dismiss() {
        window?.isHidden = true
        // 不置空的话窗口会一直挂在 scene 上;虽然隐藏了不吃触摸,
        // 但每次前后台切换都留一个,属于慢性泄漏。
        window = nil
    }

    /// 找一个能挂窗口的 scene。
    ///
    /// 进后台时所有 scene 的 `activationState` 都是 background,所以**不能**按
    /// 活跃状态筛——那正是最需要遮挡的时刻。优先取当前有 key window 的那个。
    private static func hostScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.keyWindow != nil } ?? scenes.first
    }
}

/// 覆盖窗口的根视图。持有 `AppLock` 以便锁定/遮挡状态一变就自己重绘,
/// 这样 `LockOverlayWindow` 只需要管"有没有窗口",不用管窗口里画什么。
private struct LockOverlayRoot: View {
    @ObservedObject var appLock: AppLock

    var body: some View {
        if appLock.isLocked {
            LockScreenView(appLock: appLock)
        } else if appLock.isShielded {
            PrivacyShieldView()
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
