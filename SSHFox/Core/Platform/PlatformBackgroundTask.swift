import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// 向系统多要一点后台时间,让切出 App 时正在进行的上传 / 下载有机会收尾。
///
/// iOS 上 App 退到后台几秒就会被挂起,SFTP 连接随之失效。这里只是 `beginBackgroundTask`
/// 能争取到的那半分钟左右,时间到了由 `onExpire` 取消传输——**不**声明后台模式
/// (理由同硬约束 5b:`UIBackgroundModes` 没有「让我一直跑」这一项)。
/// macOS 不挂起前台以外的 App,这里什么都不做。
///
/// 平台差异收在这一处,共享页面里不散落 `#if os(...)`(硬约束 17)。
@MainActor
final class PlatformBackgroundTask {
    #if canImport(UIKit)
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    #endif

    init(name: String, onExpire: @escaping @MainActor () -> Void) {
        #if canImport(UIKit)
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated {
                onExpire()
                self?.end()
            }
        }
        #endif
    }

    func end() {
        #if canImport(UIKit)
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
        #endif
    }
}
