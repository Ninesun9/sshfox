import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 缓存文件夹:服务器之间收发文件的落脚点。AI 不会自动读它。
final class CacheFolderTests: XCTestCase {
    func testDefaultAndCustomLocation() {
        XCTAssertEqual(CacheFolder.effectivePath(nil), CacheFolder.defaultPath)
        XCTAssertEqual(CacheFolder.effectivePath(""), CacheFolder.defaultPath)
        XCTAssertEqual(CacheFolder.effectivePath("   "), CacheFolder.defaultPath)
        XCTAssertEqual(CacheFolder.effectivePath("/"), CacheFolder.defaultPath, "存了非法值就用默认位置")
        // 早先开过「公共文件夹」的用户:原来的目录就是现在的缓存文件夹。
        XCTAssertEqual(CacheFolder.effectivePath("~/sshfox-shared"), "~/sshfox-shared")
        XCTAssertEqual(CacheFolder.effectivePath("/srv/share/"), "/srv/share")
    }

    func testValidationRejectsDangerousRoots() {
        for path in [
            "/", "~", "~/", "relative/dir", "~/a/../b", "/srv/./x", "~/.ssh", "~/.aws/x", "~user/x",
            "/etc", "/home", "/Users", "/tmp", "/usr/", "/var",
            "~/.sshfox", "~/.sshfox/cache", "~/proj/.git", "/srv/x/.git/hooks",
        ] {
            XCTAssertNil(CacheFolder.validate(path), "应拒绝 \(path)")
        }
        XCTAssertEqual(CacheFolder.validate("~/drop"), "~/drop")
        XCTAssertEqual(CacheFolder.validate("/data/team"), "/data/team")
        XCTAssertEqual(CacheFolder.validate("~/.local/share/drop"), "~/.local/share/drop")
        XCTAssertNil(CacheFolderSettingsSection.problem(in: nil))
        XCTAssertNil(CacheFolderSettingsSection.problem(in: ""))
        XCTAssertNotNil(CacheFolderSettingsSection.problem(in: "/etc"))
    }

    func testSFTPPathDropsTilde() {
        XCTAssertEqual(CacheFolder.sftpPath("~/sshfox-cache"), "sshfox-cache")
        XCTAssertEqual(CacheFolder.sftpPath("~"), ".")
        XCTAssertEqual(CacheFolder.sftpPath("/abs/x"), "/abs/x")
    }

    func testOldHostWithoutFieldUsesDefault() throws {
        // 老数据里没有 sharedFolderPath 字段,解码要成功(硬约束 2)。
        let json = #"{"id":"6E2D1C7A-3E0B-4F39-9E43-7D6A1B2C3D4E","name":"m","hostname":"h","port":22,"username":"u","authMethod":"password"}"#
        let host = try JSONDecoder().decode(SSHHost.self, from: Data(json.utf8))
        XCTAssertNil(host.sharedFolderPath)
        XCTAssertEqual(host.cacheFolder, CacheFolder.defaultPath)
    }

    func testSendTargetsAreAllOtherHostsSortedByName() {
        let me = SSHHost(name: "me", hostname: "h", username: "u")
        let beta = SSHHost(name: "beta", hostname: "h2", username: "u")
        let alpha = SSHHost(name: "Alpha", hostname: "h3", username: "u")
        let targets = CacheFolder.sendTargets(from: [me, beta, alpha], excluding: me.id)
        XCTAssertEqual(targets.map(\.name), ["Alpha", "beta"])
    }

    // MARK: - AI 碰不到工作区以外

    func testSharedPrefixNoLongerReachesOutsideWorkspace() throws {
        // 早先的 `@shared/…` 能把 AI 带出工作区;现在它只是工作区里一个普通的相对路径。
        let guardian = PathGuard(workspaceRoot: "/home/dev/project")
        XCTAssertEqual(try guardian.resolve("@shared/x.txt"), "/home/dev/project/@shared/x.txt")
        // `~` 不会被展开:它同样只是工作区里一个叫 `~` 的目录。
        XCTAssertEqual(try guardian.resolve("~/sshfox-cache/x.txt"), "/home/dev/project/~/sshfox-cache/x.txt")
        XCTAssertThrowsError(try guardian.resolve("/home/dev/sshfox-cache/x.txt"))
    }

    func testSystemPromptDoesNotMentionCacheOrShared() {
        let ws = Workspace(hostID: UUID(), name: "p", remotePath: "/home/dev/project")
        var host = SSHHost(name: "m", hostname: "h", username: "u")
        host.sharedFolderPath = "~/sshfox-shared"
        let prompt = SystemPrompt.build(workspace: ws, host: host)
        XCTAssertFalse(prompt.contains("@shared"))
        XCTAssertFalse(prompt.contains("公共文件夹"))
        XCTAssertFalse(prompt.contains("sshfox-shared"))
    }
}
