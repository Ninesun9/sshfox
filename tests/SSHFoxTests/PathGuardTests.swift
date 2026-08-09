import XCTest
@testable import SSHFox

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

    func testCanonicalResolutionRejectsSymlinkEscape() async {
        let ssh = FakeSSHService(responses: [
            "realpath '/home/dev/project'": "/home/dev/project",
            "realpath '/home/dev/project/link'": "/etc",
        ])
        do {
            _ = try await guardUnderTest.resolveCanonical("link", ssh: ssh)
            XCTFail("指向工作区外的符号链接必须被拒绝")
        } catch {
            // 预期
        }
    }

    func testCanonicalResolutionAcceptsInsideSymlink() async throws {
        let ssh = FakeSSHService(responses: [
            "realpath '/home/dev/project'": "/home/dev/project",
            "realpath '/home/dev/project/link'": "/home/dev/project/real/file.txt",
        ])
        let resolved = try await guardUnderTest.resolveCanonical("link", ssh: ssh)
        XCTAssertEqual(resolved, "/home/dev/project/real/file.txt")
    }

    /// 工作区根本身是符号链接时,应以解析后的真实根为准。
    func testCanonicalResolutionUsesCanonicalRoot() async throws {
        let ssh = FakeSSHService(responses: [
            "realpath '/home/dev/project'": "/mnt/data/project",
            "realpath '/home/dev/project/a.txt'": "/mnt/data/project/a.txt",
        ])
        let resolved = try await guardUnderTest.resolveCanonical("a.txt", ssh: ssh)
        XCTAssertEqual(resolved, "/mnt/data/project/a.txt")
    }

    /// 符号链接指向工作区内的敏感文件同样要拦住。
    func testCanonicalResolutionRejectsSymlinkToSensitiveFile() async {
        let ssh = FakeSSHService(responses: [
            "realpath '/home/dev/project'": "/home/dev/project",
            "realpath '/home/dev/project/notes.txt'": "/home/dev/project/.env",
        ])
        do {
            _ = try await guardUnderTest.resolveCanonical("notes.txt", ssh: ssh)
            XCTFail("指向敏感文件的符号链接必须被拒绝")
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
            "realpath '/home/dev/project'": path,
            expectedCmd: """
            src/a.swift:1:let secret = 1
            .env:1:secret=leaked
            """,
        ])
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
