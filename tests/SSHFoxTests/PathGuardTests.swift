import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// PathGuard 是安全边界,值得穷举测试。
final class PathGuardTests: XCTestCase {
    private let guardUnderTest = PathGuard(workspaceRoot: "/home/dev/project")

    // MARK: - 词法解析

    func testEmptyPathResolvesToRoot() throws {
        XCTAssertEqual(try guardUnderTest.resolve(nil), "/home/dev/project")
        XCTAssertEqual(try guardUnderTest.resolve(""), "/home/dev/project")
        XCTAssertEqual(try guardUnderTest.resolve("."), "/home/dev/project")
    }

    func testRelativePathIsResolvedAgainstRoot() throws {
        XCTAssertEqual(try guardUnderTest.resolve("src/main.swift"), "/home/dev/project/src/main.swift")
        XCTAssertEqual(try guardUnderTest.resolve("./src/./a.txt"), "/home/dev/project/src/a.txt")
    }

    func testInnerDotDotIsAllowedWhenStillInsideRoot() throws {
        XCTAssertEqual(try guardUnderTest.resolve("src/../lib/a.swift"), "/home/dev/project/lib/a.swift")
    }

    func testDotDotEscapeIsRejected() {
        for path in ["../secrets", "src/../../etc/passwd", "/home/dev/other", "/etc/passwd"] {
            XCTAssertThrowsError(try guardUnderTest.resolve(path), "应拒绝越界路径 \(path)")
        }
    }

    /// 前缀相同但不是子目录的兄弟目录必须被拒绝(/home/dev/project-secrets)。
    func testSiblingDirectoryWithSharedPrefixIsRejected() {
        XCTAssertThrowsError(try guardUnderTest.resolve("/home/dev/project-secrets/a.txt"))
    }

    func testTrailingSlashRootIsNormalized() throws {
        let g = PathGuard(workspaceRoot: "/home/dev/project/")
        XCTAssertEqual(try g.resolve("a.txt"), "/home/dev/project/a.txt")
        XCTAssertThrowsError(try g.resolve("../a.txt"))
    }

    // MARK: - 敏感文件

    func testSensitiveFilesAreRejected() {
        for path in [
            ".env", ".env.production", "config/app.pem", "certs/server.key",
            "id_rsa", "id_ed25519", ".ssh/config", "sub/.aws/credentials",
        ] {
            XCTAssertThrowsError(try guardUnderTest.resolve(path), "应拒绝敏感文件 \(path)")
        }
    }

    func testOrdinaryFilesAreAllowed() throws {
        for path in ["README.md", "src/environment.swift", "keys.md", "docs/.envoy.txt"] {
            XCTAssertNoThrow(try guardUnderTest.resolve(path), "不应误判 \(path)")
        }
    }

    // MARK: - 符号链接(canonical)

    private let root = "/home/dev/project"

    func testCanonicalResolutionRejectsSymlinkEscape() async {
        let ssh = FakeSSHService()
        ssh.stubCanonicalize(root: root, target: root + "/link", canonicalTarget: "/etc")
        do {
            _ = try await guardUnderTest.resolveCanonical("link", ssh: ssh)
            XCTFail("指向工作区外的符号链接必须被拒绝")
        } catch {
            // 预期
        }
    }

    func testCanonicalResolutionAcceptsInsideSymlink() async throws {
        let ssh = FakeSSHService()
        ssh.stubCanonicalize(
            root: root, target: root + "/link", canonicalTarget: root + "/real/file.txt"
        )
        let resolved = try await guardUnderTest.resolveCanonical("link", ssh: ssh)
        XCTAssertEqual(resolved, "/home/dev/project/real/file.txt")
    }

    /// 工作区根本身是符号链接时,应以解析后的真实根为准。
    func testCanonicalResolutionUsesCanonicalRoot() async throws {
        let ssh = FakeSSHService()
        ssh.stubCanonicalize(
            root: root,
            target: root + "/a.txt",
            canonicalRoot: "/mnt/data/project",
            canonicalTarget: "/mnt/data/project/a.txt"
        )
        let resolved = try await guardUnderTest.resolveCanonical("a.txt", ssh: ssh)
        XCTAssertEqual(resolved, "/mnt/data/project/a.txt")
    }

    /// 符号链接指向工作区内的敏感文件同样要拦住。
    func testCanonicalResolutionRejectsSymlinkToSensitiveFile() async {
        let ssh = FakeSSHService()
        ssh.stubCanonicalize(
            root: root, target: root + "/notes.txt", canonicalTarget: root + "/.env"
        )
        do {
            _ = try await guardUnderTest.resolveCanonical("notes.txt", ssh: ssh)
            XCTFail("指向敏感文件的符号链接必须被拒绝")
        } catch {
            // 预期
        }
    }

    // MARK: - 单次往返的 canonical 解析

    /// 根与目标必须在**一条**命令里解析完。回到两条 realpath 就等于
    /// 把每个文件工具的往返次数翻倍(蜂窝网下用户能直接感觉到)。
    func testCanonicalResolutionUsesOneRoundTrip() async throws {
        let ssh = FakeSSHService()
        ssh.stubCanonicalize(
            root: root, target: root + "/a.txt", canonicalTarget: root + "/a.txt"
        )
        _ = try await guardUnderTest.resolveCanonical("a.txt", ssh: ssh)
        XCTAssertEqual(ssh.executed.count, 1, "根与目标解析必须合并成一次往返")
    }

    /// 目标就是工作区根时只需要解析一次。
    func testCanonicalResolutionOfRootResolvesOnlyOnce() async throws {
        let ssh = FakeSSHService()
        ssh.stubCanonicalize(root: root, target: root, canonicalTarget: root)
        let resolved = try await guardUnderTest.resolveCanonical(nil, ssh: ssh)
        XCTAssertEqual(resolved, root)
        XCTAssertEqual(ssh.executed.count, 1)
        XCTAssertFalse(
            PathGuard.canonicalizeCommand(root: root, target: root).contains(";"),
            "目标即根时不应发出第二条 realpath"
        )
    }

    /// 远端 realpath 失败时用哨兵回报,不能把哨兵当成一个合法路径继续往下走。
    func testUnresolvedMarkerIsRejected() async {
        let ssh = FakeSSHService(responses: [
            PathGuard.canonicalizeCommand(root: root, target: root + "/ghost"):
                "\(root)\n\(PathGuard.unresolvedMarker)",
        ])
        do {
            _ = try await guardUnderTest.resolveCanonical("ghost", ssh: ssh)
            XCTFail("解析失败的路径必须报错")
        } catch {
            // 预期
        }
    }

    /// 输出行数对不上(连接中断截断了输出)时必须报错而不是猜。
    func testTruncatedCanonicalOutputIsRejected() async {
        let ssh = FakeSSHService(responses: [
            PathGuard.canonicalizeCommand(root: root, target: root + "/a.txt"): root,
        ])
        do {
            _ = try await guardUnderTest.resolveCanonical("a.txt", ssh: ssh)
            XCTFail("输出不完整时不能推断路径")
        } catch {
            // 预期
        }
    }

    /// 工作区根选成 "/" 会让去掉尾斜杠后变成空串,必须给出可操作的报错,
    /// 而不是让每个文件工具都报「路径不存在」。
    func testRootWorkspaceIsRejectedWithActionableError() async {
        let g = PathGuard(workspaceRoot: "/")
        let ssh = FakeSSHService()
        do {
            _ = try await g.resolveCanonical("a.txt", ssh: ssh)
            XCTFail("工作区根为 / 时必须报错")
        } catch let error as PathGuardError {
            guard case .invalidWorkspaceRoot = error else {
                return XCTFail("应报 invalidWorkspaceRoot,实际:\(error)")
            }
            XCTAssertTrue(ssh.executed.isEmpty, "不该为此发出任何 SSH 命令")
        } catch {
            XCTFail("意外错误:\(error)")
        }
    }

    // MARK: - 新建文件的路径解析

    func testNewFilePathResolvesAgainstCanonicalParent() async throws {
        let ssh = FakeSSHService()
        ssh.stubCanonicalize(
            root: root, target: root + "/src", canonicalTarget: root + "/src"
        )
        let resolved = try await guardUnderTest.resolveCanonicalForNewFile(
            "src/New.swift", ssh: ssh
        )
        XCTAssertEqual(resolved, "/home/dev/project/src/New.swift")
    }

    /// 父目录是指向工作区外的符号链接时,新建也必须被拒绝。
    func testNewFileRejectsParentOutsideWorkspace() async {
        let ssh = FakeSSHService()
        ssh.stubCanonicalize(root: root, target: root + "/link", canonicalTarget: "/etc")
        do {
            _ = try await guardUnderTest.resolveCanonicalForNewFile("link/passwd", ssh: ssh)
            XCTFail("父目录越界时必须拒绝")
        } catch {
            // 预期
        }
    }

    /// 即使父目录合法,敏感文件名依然不能创建。
    func testNewFileRejectsSensitiveFilename() async {
        let ssh = FakeSSHService()
        ssh.stubCanonicalize(root: root, target: root, canonicalTarget: root)
        for name in [".env", "id_rsa", "server.key"] {
            do {
                _ = try await guardUnderTest.resolveCanonicalForNewFile(name, ssh: ssh)
                XCTFail("不应允许创建敏感文件 \(name)")
            } catch {
                // 预期
            }
        }
    }

    func testNewFileRejectsWorkspaceRootItself() async {
        let ssh = FakeSSHService()
        do {
            _ = try await guardUnderTest.resolveCanonicalForNewFile(".", ssh: ssh)
            XCTFail("工作区根不是可创建的文件路径")
        } catch {
            // 预期
        }
    }

    // MARK: - search_files 敏感内容过滤

    func testIsSensitivePathCoversEnvAndKeys() {
        XCTAssertTrue(PathGuard.isSensitivePath("/home/dev/project/.env"))
        XCTAssertTrue(PathGuard.isSensitivePath("config/.env.local"))
        XCTAssertTrue(PathGuard.isSensitivePath("certs/server.pem"))
        XCTAssertTrue(PathGuard.isSensitivePath(".ssh/id_ed25519"))
        XCTAssertTrue(PathGuard.isSensitivePath("sub/.aws/credentials"))
        XCTAssertFalse(PathGuard.isSensitivePath("src/environment.swift"))
        XCTAssertFalse(PathGuard.isSensitivePath("docs/keys.md"))
    }

    /// grep 输出里即使扫到 .env,本地也必须丢掉,不能进模型上下文。
    func testFilterGrepOutputDropsSensitiveHits() {
        let raw = """
        src/main.swift:1:let x = 1
        .env:2:API_KEY=super-secret
        config/.env.production:1:TOKEN=abc
        README.md:3:hello
        .ssh/config:1:Host *
        """
        let filtered = PathGuard.filterGrepOutput(raw)
        XCTAssertTrue(filtered.contains("src/main.swift:1:let x = 1"))
        XCTAssertTrue(filtered.contains("README.md:3:hello"))
        XCTAssertFalse(filtered.contains("API_KEY"))
        XCTAssertFalse(filtered.contains(".env"))
        XCTAssertFalse(filtered.contains(".ssh"))
    }

    func testGrepExcludeArgumentsIncludeSensitiveRules() {
        let args = PathGuard.grepExcludeArguments
        XCTAssertTrue(args.contains("--exclude-dir=.ssh"))
        XCTAssertTrue(args.contains("--exclude-dir=.aws"))
        XCTAssertTrue(args.contains("--exclude=.env"))
        XCTAssertTrue(args.contains("--exclude=*.pem"))
        XCTAssertTrue(args.contains("--exclude=id_ed25519*"))
    }

    /// search_files 组装的命令必须带 exclude,且结果再滤一遍。
    func testSearchFilesExcludesSensitiveAndFiltersOutput() async throws {
        let path = "/home/dev/project"
        let query = "secret"
        // 与 FileTools.searchFiles 拼接方式一致,供 FakeSSH 命中。
        let expectedCmd = "grep -rIn \(PathGuard.grepExcludeArguments) -m 5 -e \(shellQuoted(query)) \(shellQuoted(path)) | head -c \(FileTools.maxResultChars)"
        let ssh = FakeSSHService(responses: [
            expectedCmd: """
            src/a.swift:1:let secret = 1
            .env:1:secret=leaked
            """,
        ])
        ssh.stubCanonicalize(root: path, target: path, canonicalTarget: path)
        let context = ToolContext(ssh: ssh, workspaceRoot: path)
        let output = try await FileTools.searchFiles(
            args: ["query": query],
            context: context
        )
        XCTAssertTrue(output.contains("src/a.swift:1:let secret = 1"))
        XCTAssertFalse(output.contains("leaked"))
        XCTAssertFalse(output.contains(".env"))
        // 确认发出的是带 exclude 的命令,而不是旧的裸 grep。
        XCTAssertTrue(ssh.executed.contains(where: { $0.contains("--exclude-dir=.ssh") }))
        XCTAssertTrue(ssh.executed.contains(where: { $0.contains("--exclude=.env") }))
    }
}
