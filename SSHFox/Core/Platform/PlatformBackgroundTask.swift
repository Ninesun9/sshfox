import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// 后台任务的底层接口:生产用 `UIApplication`,测试注入替身。
///
/// 抽成协议只为两件事:macOS 上没有 UIKit 时可以是空实现;过期回调里「系统后台任务必须被结束」
/// 这件事能在单测里被断言——它没有 UIKit 就测不了,而它恰恰是 App 被系统终止的原因。
@MainActor
protocol BackgroundTaskBackend: AnyObject {
    /// 开始一个后台任务,返回它的标识(0 表示无效)。到期时由系统(或替身)调用 `expirationHandler`。
    func begin(name: String, expirationHandler: @escaping @MainActor () -> Void) -> Int
    func end(_ identifier: Int)
}

#if canImport(UIKit)
@MainActor
final class UIKitBackgroundTaskBackend: BackgroundTaskBackend {
    func begin(name: String, expirationHandler: @escaping @MainActor () -> Void) -> Int {
        UIApplication.shared.beginBackgroundTask(withName: name) {
            // 系统保证在主线程回调。
            MainActor.assumeIsolated { expirationHandler() }
        }.rawValue
    }

    func end(_ identifier: Int) {
        UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: identifier))
    }
}
#endif

/// 向系统多要一点后台时间,让切出 App 时正在进行的上传 / 下载有机会收尾。
///
/// iOS 上 App 退到后台几秒就会被挂起,SFTP 连接随之失效。这里只是 `beginBackgroundTask`
/// 能争取到的那半分钟左右,时间到了由 `onExpire` 取消传输——**不**声明后台模式
/// (理由同硬约束 5b:`UIBackgroundModes` 没有「让我一直跑」这一项)。
/// macOS 不挂起前台以外的 App,这里什么都不做。
///
/// ⚠️ 到期时**必须**结束系统后台任务,否则 iOS 会终止 App(而不是把它挂起)。
/// `onExpire` 里常常顺手把持有者置空(`TaskRunHub.backgroundTimeExpired` 就是),
/// 所以结束动作放在一个不依赖 `self` 的 token 上。
///
/// 平台差异收在这一处,共享页面里不散落 `#if os(...)`(硬约束 17)。
@MainActor
final class PlatformBackgroundTask {
    private let token: Token?

    init(name: String, onExpire: @escaping @MainActor () -> Void, backend: BackgroundTaskBackend? = nil) {
        guard let backend = backend ?? Self.systemBackend else {
            token = nil
            return
        }
        let token = Token(backend: backend)
        self.token = token
        token.identifier = backend.begin(name: name) { [token] in
            MainActor.assumeIsolated {
                // 先跑 onExpire(它可能把持有者置空,self 随之释放),再结束系统任务。
                // 顺序不能反:反了就是「任务被取消、系统后台任务却没人结束」。
                onExpire()
                token.end()
            }
        }
    }

    func end() { token?.end() }

    /// 持有系统任务标识与「是否已结束」。过期回调强持有它,所以即使
    /// `PlatformBackgroundTask` 自己已经被释放,系统任务照样能被结束,且只结束一次。
    @MainActor
    private final class Token {
        private let backend: BackgroundTaskBackend
        private var ended = false
        var identifier = 0

        init(backend: BackgroundTaskBackend) { self.backend = backend }

        func end() {
            guard !ended, identifier != 0 else { return }
            ended = true
            backend.end(identifier)
        }
    }

    private static var systemBackend: BackgroundTaskBackend? {
        #if canImport(UIKit)
        return UIKitBackgroundTaskBackend()
        #else
        return nil
        #endif
    }
}
