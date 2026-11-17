import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 公共文件夹扩大了 PathGuard 的可达范围,是安全边界的一部分,按 PathGuard 的标准穷举。
final class SharedFolderTests: XCTestCase {
    private let workspace = "/home/dev/project"
    private let shared = "~/sshfox-shared"
    private var guardWithShared: PathGuard { PathGuard(workspaceRoot: workspace, sharedRoot: shared) }

    // MARK: - 主机设置

    func testDefaultAndDisabledSettings() {
        // 默认关闭:它把 AI 自动可读的范围扩到工作区之外,必须由用户逐台开启。
        XCTAssertNil(SharedFolder.effectivePath(nil))
        XCTAssertNil(SharedFolder.effectivePath(""))
        XCTAssertEqual(SharedFolder.effectivePath("~/sshfox-shared"), "~/sshfox-shared")
        XCTAssertNil(SharedFolder.effectivePath("/"), "存了非法值也当关闭")
        XCTAssertNil(SharedFolder.effectivePath("   "))
        XCTAssertEqual(SharedFolder.effectivePath("/srv/share/"), "/srv/share")
    }

    func testValidationRejectsDangerousRoots() {
        for path in [
            "/", "~", "~/", "relative/dir", "~/a/../b", "/srv/./x", "~/.ssh", "~/.aws/x", "~user/x",
            // 系统目录本身
            "/etc", "/home", "/Users", "/tmp", "/usr/", "/var",
            // App 自己的数据目录与 git 目录:写保护只看根以下的部分,根本身不能设在这里面
            "~/.sshfox", "~/.sshfox/shared", "~/proj/.git", "/srv/x/.git/hooks",
        ] {
            XCTAssertNil(SharedFolder.validate(path), "应拒绝 \(path)")
        }
        XCTAssertEqual(SharedFolder.validate("~/drop"), "~/drop")
        XCTAssertEqual(SharedFolder.validate("/data/team"), "/data/team")
        XCTAssertEqual(SharedFolder.validate("/srv/team/"), "/srv/team")
        XCTAssertEqual(SharedFolder.validate("~/.local/share/drop"), "~/.local/share/drop")
    }

    func testSFTPPathDropsTilde() {
        XCTAssertEqual(SharedFolder.sftpPath("~/sshfox-shared"), "sshfox-shared")
        XCTAssertEqual(SharedFolder.sftpPath("~"), ".")
        XCTAssertEqual(SharedFolder.sftpPath("/abs/x"), "/abs/x")
    }

    func testHostWithoutFieldIsDisabled() throws {
        // 老数据里没有 sharedFolderPath 字段,解码要成功(硬约束 2),且公共文件夹保持关闭。
        let json = #"{"id":"6E2D1C7A-3E0B-4F39-9E43-7D6A1B2C3D4E","name":"m","hostname":"h","port":22,"username":"u","authMethod":"password"}"#
        let host = try JSONDecoder().decode(SSHHost.self, from: Data(json.utf8))
        XCTAssertNil(host.sharedFolderPath)
        XCTAssertNil(host.sharedFolder)
    }

    func testCanonicalRootRules() {
        let home = "/home/dev"
        XCTAssertTrue(SharedFolder.isAcceptableCanonicalRoot("/home/dev/sshfox-shared", home: home))
        XCTAssertTrue(SharedFolder.isAcceptableCanonicalRoot("/srv/team", home: home))
        for root in ["/", "/home/dev", "/home", "/etc", "relative", "/home/dev/.ssh/x", "/home/dev/.sshfox/jobs"] {
            XCTAssertFalse(SharedFolder.isAcceptableCanonicalRoot(root, home: home), "应拒绝 \(root)")
        }
        // 家目录名恰好是根的前缀但不是它的下级,不能误伤。
        XCTAssertTrue(SharedFolder.isAcceptableCanonicalRoot("/data/dev-shared", home: "/data/dev"))
    }

    // MARK: - 词法

    func testSharedReferenceResolvesUnderSharedRoot() throws {
        XCTAssertEqual(try guardWithShared.resolve("@shared"), "~/sshfox-shared")
        XCTAssertEqual(try guardWithShared.resolve("@shared/a.png"), "~/sshfox-shared/a.png")
        XCTAssertEqual(try guardWithShared.resolve("@shared/x/../y.txt"), "~/sshfox-shared/y.txt")
        XCTAssertEqual(
            try guardWithShared.resolveScoped("@shared/a").root, "~/sshfox-shared"
        )
    }

    func testSharedReferenceCannotClimbOut() {
        for path in ["@shared/..", "@shared/../.ssh/id_rsa", "@shared/a/../../b"] {
            XCTAssertThrowsError(try guardWithShared.resolve(path), "应拒绝 \(path)")
        }
    }

    func testSharedReferenceRejectsSensitiveFiles() {
        XCTAssertThrowsError(try guardWithShared.resolve("@shared/.env"))
        XCTAssertThrowsError(try guardWithShared.resolve("@shared/keys/server.pem"))
    }

    func testSharedReferenceWithoutSharedFolderIsRejected() {
        let noShared = PathGuard(workspaceRoot: workspace)
        XCTAssertThrowsError(try noShared.resolve("@shared/a.txt")) { error in
            guard case PathGuardError.sharedFolderUnavailable = error else {
                return XCTFail("应提示公共文件夹未开启,实际 \(error)")
            }
        }
    }

    /// `@sharedX` 不是公共文件夹引用,是工作区里一个普通名字。
    func testLookalikePrefixStaysInWorkspace() throws {
        XCTAssertEqual(try guardWithShared.resolve("@sharedfoo/a"), "/home/dev/project/@sharedfoo/a")
    }

    /// 工作区路径仍然只能在工作区里,公共文件夹不放宽它。
    func testWorkspacePathsUnchanged() {
        XCTAssertThrowsError(try guardWithShared.resolve("../x"))
        XCTAssertThrowsError(try guardWithShared.resolve("/home/dev/sshfox-shared/a"))
    }

    // MARK: - 远端 realpath

    func testTildeIsExpandedByRemoteShell() {
        let command = PathGuard.canonicalizeCommand(root: "~/sshfox-shared", target: "~/sshfox-shared/a b")
        XCTAssertTrue(command.contains(#"realpath "$HOME"/'sshfox-shared' "#))
        XCTAssertTrue(command.contains(#"realpath "$HOME"/'sshfox-shared/a b' "#))
        // 绝对路径的形状不变。
        XCTAssertEqual(PathGuard.shellPathArgument("/a'b"), shellQuoted("/a'b"))
    }

    func testCanonicalSharedPathAccepted() async throws {
        let ssh = FakeSSHService()
        ssh.stubCanonicalize(
            root: "~/sshfox-shared", target: "~/sshfox-shared/a.png",
            canonicalRoot: "/home/dev/sshfox-shared",
            canonicalTarget: "/home/dev/sshfox-shared/a.png",
            home: "/home/dev"
        )
        let resolved = try await guardWithShared.resolveCanonical("@shared/a.png", ssh: ssh)
        XCTAssertEqual(resolved, "/home/dev/sshfox-shared/a.png")
    }

    func testCanonicalSharedSymlinkEscapeRejected() async {
        let ssh = FakeSSHService()
        ssh.stubCanonicalize(
            root: "~/sshfox-shared", target: "~/sshfox-shared/link",
            canonicalRoot: "/home/dev/sshfox-shared", canonicalTarget: "/home/dev/project",
            home: "/home/dev"
        )
        do {
            _ = try await guardWithShared.resolveCanonical("@shared/link", ssh: ssh)
            XCTFail("公共文件夹里指向别处的链接必须拒绝,哪怕指向的是工作区")
        } catch {}
    }

    func testMissingSharedRootGivesActionableError() async {
        let ssh = FakeSSHService()
        ssh.responses[PathGuard.canonicalizeCommand(
            root: "~/sshfox-shared", target: "~/sshfox-shared/a", includeHome: true
        )] = "/home/dev\n\(PathGuard.unresolvedMarker)\n\(PathGuard.unresolvedMarker)"
        do {
            _ = try await guardWithShared.resolveCanonical("@shared/a", ssh: ssh)
            XCTFail("应报错")
        } catch PathGuardError.sharedFolderMissing {
            // 预期
        } catch {
            XCTFail("应提示公共文件夹不存在,实际 \(error)")
        }
    }

    func testNewFileInSharedFolder() async throws {
        let ssh = FakeSSHService()
        ssh.stubCanonicalize(
            root: "~/sshfox-shared", target: "~/sshfox-shared",
            canonicalTarget: "/home/dev/sshfox-shared",
            home: "/home/dev"
        )
        let resolved = try await guardWithShared.resolveCanonicalForNewFile("@shared/out.md", ssh: ssh)
        XCTAssertEqual(resolved, "/home/dev/sshfox-shared/out.md")
    }

    func testNewFileInSharedFolderRespectsWriteProtection() async {
        let ssh = FakeSSHService()
        for path in ["@shared/.git/config", "@shared/.sshfox/x", "@shared/.git"] {
            do {
                _ = try await guardWithShared.resolveCanonicalForNewFile(path, ssh: ssh)
                XCTFail("应拒绝写入 \(path)")
            } catch {}
        }
    }

    /// `~/drop` 词法上合法,但它是指向家目录的符号链接——真实路径落在家目录上,必须拒绝。
    func testSharedRootThatResolvesToHomeIsRejected() async {
        let ssh = FakeSSHService()
        ssh.stubCanonicalize(
            root: "~/sshfox-shared", target: "~/sshfox-shared/.bash_history",
            canonicalRoot: "/home/dev", canonicalTarget: "/home/dev/.bash_history",
            home: "/home/dev"
        )
        do {
            _ = try await guardWithShared.resolveCanonical("@shared/.bash_history", ssh: ssh)
            XCTFail("根解析到家目录时必须拒绝")
        } catch PathGuardError.sharedFolderRejected {
            // 预期
        } catch {
            XCTFail("应报公共文件夹被拒绝,实际 \(error)")
        }
    }

    /// 根写成绝对路径、恰好是家目录的上层,同样拒绝。
    func testSharedRootAboveHomeIsRejected() async {
        let guardAbsolute = PathGuard(workspaceRoot: workspace, sharedRoot: "/data")
        let ssh = FakeSSHService()
        ssh.stubCanonicalize(
            root: "/data", target: "/data/a", canonicalRoot: "/data",
            canonicalTarget: "/data/a", home: "/data/dev"
        )
        do {
            _ = try await guardAbsolute.resolveCanonical("@shared/a", ssh: ssh)
            XCTFail("家目录的上层不能当公共文件夹")
        } catch PathGuardError.sharedFolderRejected {
        } catch {
            XCTFail("应报公共文件夹被拒绝,实际 \(error)")
        }
    }

    /// 工作区路径的命令形状不变:不多带 `$HOME`,老的往返次数与测试替身都不受影响。
    func testWorkspaceCanonicalizeHasNoHomeLine() {
        let command = PathGuard.canonicalizeCommand(root: "/w", target: "/w/a")
        XCTAssertFalse(command.contains("$HOME"))
        XCTAssertTrue(
            PathGuard.canonicalizeCommand(root: "~/s", target: "~/s/a", includeHome: true)
                .hasPrefix(#"{ realpath "$HOME""#)
        )
    }

    // MARK: - 审批卡片

    func testApprovalDetailFlagsSharedWrites() {
        let shared = AgentRuntime.approvalDetail(
            toolName: "create_file", args: ["path": "@shared/out.md", "content": "hi"]
        )
        XCTAssertEqual(shared?.hasPrefix(AgentRuntime.sharedWriteNotice), true)
        let local = AgentRuntime.approvalDetail(
            toolName: "create_file", args: ["path": "out.md", "content": "hi"]
        )
        XCTAssertEqual(local, "hi")
    }

    // MARK: - System prompt

    func testSystemPromptMentionsSharedFolderOnlyWhenEnabled() {
        let ws = Workspace(hostID: UUID(), name: "p", remotePath: workspace)
        var host = SSHHost(name: "m", hostname: "h", username: "u")
        XCTAssertFalse(SystemPrompt.build(workspace: ws, host: host).contains("@shared"), "默认关闭")
        host.sharedFolderPath = "~/sshfox-shared"
        XCTAssertTrue(SystemPrompt.build(workspace: ws, host: host).contains("@shared/"))
        host.sharedFolderPath = ""
        XCTAssertFalse(SystemPrompt.build(workspace: ws, host: host).contains("@shared"))
    }

    func testSendTargetsExcludeSelfAndDisabledSortedByName() {
        var me = SSHHost(name: "me", hostname: "h", username: "u")
        me.sharedFolderPath = "~/sshfox-shared"
        var beta = SSHHost(name: "beta", hostname: "h2", username: "u")
        beta.sharedFolderPath = "~/sshfox-shared"
        var alpha = SSHHost(name: "Alpha", hostname: "h3", username: "u")
        alpha.sharedFolderPath = "/srv/drop"
        var off = SSHHost(name: "off", hostname: "h4", username: "u")
        off.sharedFolderPath = ""
        let none = SSHHost(name: "none", hostname: "h5", username: "u")
        let targets = SharedFolder.sendTargets(from: [me, beta, off, alpha, none], excluding: me.id)
        XCTAssertEqual(targets.map(\.name), ["Alpha", "beta"])
    }
}
