import XCTest
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 后台宽限期到期时,系统后台任务**必须**被结束。
///
/// 没有结束的话 iOS 会直接终止 App(而不是把它挂起)。到期回调里 `onExpire` 常常顺手
/// 把持有者置空(`TaskRunHub.backgroundTimeExpired` 就是),所以结束动作不能依赖 `self` 还活着。
@MainActor
final class PlatformBackgroundTaskTests: XCTestCase {

    /// 替身:记录 begin / end,并能手动触发过期回调。
    final class FakeBackend: BackgroundTaskBackend {
        private(set) var ended: [Int] = []
        private var handler: (@MainActor () -> Void)?

        func begin(name: String, expirationHandler: @escaping @MainActor () -> Void) -> Int {
            handler = expirationHandler
            return 7
        }

        func end(_ identifier: Int) { ended.append(identifier) }

        func fireExpiration() { handler?() }
    }

    func testExpirationEndsTheSystemTaskAfterOwnerIsReleased() {
        let backend = FakeBackend()
        var task: PlatformBackgroundTask?
        task = PlatformBackgroundTask(name: "t", onExpire: { task = nil }, backend: backend)
        XCTAssertNotNil(task)

        backend.fireExpiration()

        XCTAssertEqual(
            backend.ended, [7],
            "onExpire 把持有者释放之后,系统后台任务仍然必须被结束——否则 App 会被系统终止"
        )
    }

    func testExplicitEndEndsExactlyOnce() {
        let backend = FakeBackend()
        let task = PlatformBackgroundTask(name: "t", onExpire: {}, backend: backend)

        task.end()
        task.end()

        XCTAssertEqual(backend.ended, [7], "重复调用 end() 只结束一次")
    }

    func testExpirationAfterExplicitEndDoesNotEndTwice() {
        let backend = FakeBackend()
        var task: PlatformBackgroundTask?
        task = PlatformBackgroundTask(name: "t", onExpire: {}, backend: backend)

        task?.end()
        backend.fireExpiration()

        XCTAssertEqual(backend.ended, [7], "已经结束后再收到过期回调,不能再结束一次")
    }

    func testExpirationStillEndsWhenOnExpireKeepsTheOwner() {
        let backend = FakeBackend()
        let task = PlatformBackgroundTask(name: "t", onExpire: {}, backend: backend)

        backend.fireExpiration()

        XCTAssertEqual(backend.ended, [7])
        XCTAssertNotNil(task)
    }
}
