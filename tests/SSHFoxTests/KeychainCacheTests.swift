import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests)。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 凭据读取有进程内缓存(为了不让 macOS 每读一次就弹钥匙串密码框)。
/// 这里守的是另一面:改密码、删凭据之后绝不能再读到旧值(硬约束 4b)。
final class KeychainCacheTests: XCTestCase {
    func testCacheFollowsSaveAndDelete() throws {
        let store = KeychainStore(service: "dev.ninesun.SSHFox.tests.\(UUID().uuidString)")
        let key = SecretKey.host(UUID())
        defer { store.delete(key: key) }
        guard store.save(key: key, value: "old") else {
            throw XCTSkip("测试环境没有可写的钥匙串")
        }
        XCTAssertEqual(store.read(key: key), "old")
        XCTAssertEqual(store.read(key: key), "old")  // 第二次走缓存

        XCTAssertTrue(store.save(key: key, value: "new"))
        XCTAssertEqual(store.read(key: key), "new")

        // 另一个实例(同一个 service)看到的也是新值:缓存不能跨实例串味。
        let other = KeychainStore(service: store.service)
        XCTAssertEqual(other.read(key: key), "new")

        store.delete(key: key)
        XCTAssertNil(store.read(key: key))
    }
}
