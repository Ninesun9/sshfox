import XCTest
import SwiftUI
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 应用锁的状态机测试。
///
/// 这一组是对着一个真实 bug 写的:「解锁需要 Face ID」这个开关**点了没反应**。
/// 根因是它当初写成了 computed property + 手动 `objectWillChange.send()` + 手搓
/// `Binding(get:set:)`——`send()` 在值改变**之前**发出,SwiftUI 在视图更新期间被要求
/// 重绘,Toggle 读回旧值把自己复位。换成 `@Published` + `didSet` 就好了,代码还更少。
///
/// UI 刷新那部分测不到(那是 SwiftUI 的行为),但这里能钉住模型侧的全部不变式:
/// 持久化、关开关时解锁、以及 `.inactive` 与 `.background` 的分工。
@MainActor
final class AppLockTests: XCTestCase {

    private let key = "sshfox.requireUnlock"

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: key)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: key)
        super.tearDown()
    }

    // MARK: - 持久化

    func testDefaultsToOff() {
        XCTAssertFalse(AppLock().requireUnlock, "默认不该要求解锁")
    }

    func testEnablingPersists() {
        let lock = AppLock()
        lock.requireUnlock = true
        XCTAssertTrue(
            UserDefaults.standard.bool(forKey: key),
            "开关没落盘 —— 这正是那个 bug 的表现"
        )
    }

    /// 用户报的就是「关不掉」,所以关闭方向单独钉一条。
    func testDisablingPersists() {
        UserDefaults.standard.set(true, forKey: key)
        let lock = AppLock()
        XCTAssertTrue(lock.requireUnlock)

        lock.requireUnlock = false
        XCTAssertFalse(UserDefaults.standard.bool(forKey: key), "关闭没落盘")
    }

    func testInitReadsPersistedValue() {
        UserDefaults.standard.set(true, forKey: key)
        XCTAssertTrue(AppLock().requireUnlock, "重启后应该读回上次的设置")
    }

    // MARK: - 关掉开关必须同时解锁

    /// 否则用户会被一个**已经关掉的功能**锁在门外:锁屏还在,而关掉它的开关
    /// 恰好在锁屏后面。这是个能把人彻底挡在外面的死锁。
    func testDisablingClearsCurrentLock() {
        let lock = AppLock()
        lock.requireUnlock = true
        lock.isLocked = true

        lock.requireUnlock = false
        XCTAssertFalse(lock.isLocked, "关掉开关必须同时解开当前的锁,否则用户被锁死在外面")
    }

    func testEnablingDoesNotLockImmediately() {
        let lock = AppLock()
        lock.requireUnlock = true
        XCTAssertFalse(lock.isLocked, "刚打开开关不该当场把用户锁在外面")
    }

    // MARK: - scenePhase 的分工

    /// `.inactive` **只遮挡不上锁**。它是个很吵的状态:下拉控制中心、系统弹窗、
    /// 甚至 Face ID 自己的验证面板都会触发。在这里上锁会让用户被反复要求验证。
    /// 而 App 切换器的快照是在 `.inactive` 拍的,所以遮挡必须留在这一档。
    func testInactiveOnlyShields() {
        let lock = AppLock()
        lock.requireUnlock = true

        lock.handleScenePhase(.inactive)
        XCTAssertTrue(lock.isShielded, "App 切换器快照在 .inactive 拍,必须遮挡")
        XCTAssertFalse(lock.isLocked, ".inactive 不该上锁,否则会被反复要求验证")
    }

    func testBackgroundLocksWhenRequired() {
        let lock = AppLock()
        lock.requireUnlock = true

        lock.handleScenePhase(.background)
        XCTAssertTrue(lock.isShielded)
        XCTAssertTrue(lock.isLocked)
    }

    /// 没开开关时,进后台只遮挡、不上锁——遮挡是无条件的隐私保护,上锁才是可选项。
    func testBackgroundDoesNotLockWhenNotRequired() {
        let lock = AppLock()
        lock.requireUnlock = false

        lock.handleScenePhase(.background)
        XCTAssertTrue(lock.isShielded, "遮挡与是否开锁无关,始终生效")
        XCTAssertFalse(lock.isLocked)
    }

    func testActiveClearsShield() {
        let lock = AppLock()
        lock.handleScenePhase(.background)
        lock.handleScenePhase(.active)
        XCTAssertFalse(lock.isShielded)
    }

    /// 回到前台**不会**自动解锁——必须走 `unlock()` 的生物识别。
    /// 如果 `.active` 顺手把 `isLocked` 清掉,这把锁就等于不存在。
    func testActiveDoesNotUnlock() {
        let lock = AppLock()
        lock.requireUnlock = true
        lock.handleScenePhase(.background)
        XCTAssertTrue(lock.isLocked)

        lock.handleScenePhase(.active)
        XCTAssertTrue(lock.isLocked, "回前台不能自动解锁,否则这把锁形同虚设")
    }
}
