import XCTest
@testable import SSHFoxMac

/// 「本机」执行通道:在真 shell、真文件系统上跑(同 shell 测试的理由:手工构造的字符串验不出命令在真 shell 上跑不跑得通)。
final class LocalExecServiceTests: XCTestCase {
    private let service = LocalExecService()
    private var dir: String!

    override func setUpWithError() throws {
        // 测试宿主读不了 ~/Desktop(TCC),用临时目录;realpath 一次,/var → /private/var。
        let raw = NSTemporaryDirectory() + "sshfox-local-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        // 不能用 resolvingSymlinksInPath:Foundation 会把 /private 前缀反过来去掉。
        guard let resolved = realpath(raw, nil) else { throw XCTSkip("临时目录不可用") }
        dir = String(cString: resolved)
        free(resolved)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: dir)
    }

    func testRunsWithExitCodeAndMergedOutput() async throws {
        let result = try await service.run("echo out; echo err >&2; exit 3", cwd: nil, timeout: 10)
        XCTAssertEqual(result.exitCode, 3, "命令里的 exit 只退子 shell,退出码如实带回(硬约束 8f)")
        XCTAssertTrue(result.output.contains("out"))
        XCTAssertTrue(result.output.contains("err"))
    }

    func testCwdAndHomeDefault() async throws {
        let inDir = try await service.run("pwd -P", cwd: dir, timeout: 10)
        XCTAssertEqual(inDir.output, dir)
        let home = try await service.run("pwd", cwd: nil, timeout: 10)
        XCTAssertEqual(home.output, NSHomeDirectory(), "不给 cwd 时同 SSH exec,落在家目录")
        let missing = try await service.run("pwd", cwd: dir + "/nope", timeout: 10)
        XCTAssertNotEqual(missing.exitCode, 0)
    }

    func testTimeoutKillsTheWholeGroup() async throws {
        let marker = dir + "/survived"
        let start = Date()
        do {
            _ = try await service.run("sleep 5 | cat; touch \(shellQuoted(marker))", cwd: nil, timeout: 1)
            XCTFail("应当超时")
        } catch SSHServiceError.commandTimedOut {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 4.5)
        try await Task.sleep(for: .seconds(5))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker), "超时后命令的后半段不该再执行")
    }

    func testCancellationStopsTheCommand() async throws {
        let task = Task { try await service.run("sleep 30", cwd: nil, timeout: 60) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let start = Date()
        do {
            _ = try await task.value
            XCTFail("应当被取消")
        } catch is CancellationError {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    /// 后台进程没重定向输出、一直攥着管道时,工具调用不能跟着挂住(同 nohup 起 Job 的场景)。
    func testBackgroundProcessHoldingPipeDoesNotHang() async throws {
        let start = Date()
        let result = try await service.run("echo started; sleep 20 &", cwd: nil, timeout: 30)
        XCTAssertEqual(result.output, "started")
        XCTAssertLessThan(Date().timeIntervalSince(start), LocalExecService.drainGrace + 2)
    }

    /// 后台进程**一直往管道里写**时也不能挂住。
    ///
    /// `testBackgroundProcessHoldingPipeDoesNotHang` 覆盖的是「攥着管道但不出声」;
    /// 这一条是「持续出声」——只要写端一直有数据,readLoop 就再也不会去看停止标志。
    func testBackgroundProcessWritingForeverDoesNotHang() async throws {
        let command = "echo started; (end=$(( $(date +%s) + 8 ));"
            + " while [ \"$(date +%s)\" -lt \"$end\" ]; do echo x; sleep 0.05; done) &"
        let start = Date()
        let result = try await service.run(command, cwd: nil, timeout: 30)
        XCTAssertTrue(result.output.contains("started"))
        XCTAssertLessThan(
            Date().timeIntervalSince(start), LocalExecService.drainGrace + 2,
            "进程退出后最多再等 drainGrace,不能被后台进程的持续输出拖住"
        )
    }

    func testLongOutputIsTruncated() async throws {
        let result = try await service.run("yes x | head -c 600000", cwd: nil, timeout: 20)
        XCTAssertLessThan(result.output.utf8.count, LocalExecService.maxOutputBytes)
        XCTAssertTrue(result.output.hasSuffix("[输出过长,已截断]"))
    }

    /// 防符号链接逃逸的 realpath 校验在本机同样生效(硬约束 3)。
    func testPathGuardCanonicalCheckWorksLocally() async throws {
        let root = dir + "/project"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try "hi".write(toFile: root + "/a.txt", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: root + "/escape", withDestinationPath: "/etc")

        let guardian = PathGuard(workspaceRoot: root)
        let ok = try await guardian.resolveCanonical("a.txt", ssh: service)
        XCTAssertEqual(ok, root + "/a.txt")
        do {
            _ = try await guardian.resolveCanonical("escape/hosts", ssh: service)
            XCTFail("符号链接逃出工作区必须被拒")
        } catch {}
    }

    // MARK: - 文件

    func testFileOperationsMatchSFTPSemantics() async throws {
        let source = URL(fileURLWithPath: dir + "/src.txt")
        try "hello".write(to: source, atomically: true, encoding: .utf8)
        let target = dir + "/up.txt"

        try await service.upload(from: source, to: target, overwrite: false) { _ in }
        do {
            try await service.upload(from: source, to: target, overwrite: false) { _ in }
            XCTFail("不覆盖时同名必须报错")
        } catch RemoteFileError.alreadyExists {}

        // 覆盖是原地截断,保留原权限。
        chmod(target, 0o640)
        try "bye".write(to: source, atomically: true, encoding: .utf8)
        try await service.upload(from: source, to: target, overwrite: true) { _ in }
        XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8), "bye")
        let mode = (try FileManager.default.attributesOfItem(atPath: target)[.posixPermissions] as? Int) ?? 0
        XCTAssertEqual(mode, 0o640)

        let back = URL(fileURLWithPath: dir + "/down.txt")
        try await service.download(target, to: back) { _ in }
        XCTAssertEqual(try String(contentsOf: back, encoding: .utf8), "bye")

        do {
            try await service.rename(target, to: back.path)
            XCTFail("改名到已有文件必须报错,不能静默覆盖")
        } catch RemoteFileError.alreadyExists {}

        try await service.createDirectory(dir + "/sub", permissions: 0o700)
        try await service.upload(from: source, to: dir + "/sub/f", overwrite: false) { _ in }
        do {
            try await service.remove(dir + "/sub", isDirectory: true)
            XCTFail("不做递归删除")
        } catch {}

        let names = try await service.listDirectory(dir).map(\.name).sorted()
        XCTAssertEqual(names, ["down.txt", "src.txt", "sub", "up.txt"])
        let kind = try await service.itemKind(dir + "/sub")
        XCTAssertEqual(kind, .directory)

        do {
            _ = try await service.realPath(dir + "/missing")
            XCTFail()
        } catch RemoteFileError.notFound {}
        let exists = try await service.exists(dir + "/missing")
        XCTAssertFalse(exists)
    }

    func testTildeExpansion() async throws {
        let home = try await service.realPath("~")
        let expected = realpath(NSHomeDirectory(), nil).map { p in defer { free(p) }; return String(cString: p) }
        XCTAssertEqual(home, expected)
    }

    // MARK: - 上传 / 下载的原子性(硬约束 6c)

    /// 新文件必须先写同目录的临时名、传完再改名:工作区里的附件随时可能被 AI 读,
    /// 不能让它读到一个传了一半的文件。
    func testUploadToNewPathNeverExposesAPartialFile() async throws {
        let source = URL(fileURLWithPath: dir + "/big.bin")
        let payload = Data(repeating: 0x41, count: 6 << 20)
        try payload.write(to: source)
        let target = dir + "/up.bin"
        let observer = DirectoryObserver(directory: dir, targetName: "up.bin")

        try await service.upload(from: source, to: target, overwrite: false) { _ in observer.observe() }

        XCTAssertTrue(observer.sawStaging, "上传过程中应该存在 .名字.sshfox-part-xxx 临时文件")
        XCTAssertFalse(observer.sawTarget, "传完之前不能以最终名字出现——AI 可能正在读它")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: target)), payload)
        XCTAssertTrue(partFiles(in: dir).isEmpty, "临时文件必须改名或清理掉")
    }

    func testCancelledUploadLeavesNothingBehind() async throws {
        let source = URL(fileURLWithPath: dir + "/big.bin")
        try Data(repeating: 0x41, count: 6 << 20).write(to: source)
        let target = dir + "/cancelled.bin"
        let service = self.service

        let task = Task {
            try await service.upload(from: source, to: target, overwrite: false) { done in
                if done >= 1 << 20 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            _ = try await task.value
            XCTFail("应当被取消")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target), "取消后不能留下半截的目标文件")
        XCTAssertTrue(partFiles(in: dir).isEmpty, "取消后必须清掉临时文件")
    }

    /// 覆盖已有文件是原地截断写入(保留权限与属主),不经过临时名——已有测试守着权限。
    func testOverwriteKeepsWritingInPlace() async throws {
        let source = URL(fileURLWithPath: dir + "/src.txt")
        try "first".write(to: source, atomically: true, encoding: .utf8)
        let target = dir + "/keep.txt"
        try await service.upload(from: source, to: target, overwrite: false) { _ in }
        chmod(target, 0o600)
        try "second".write(to: source, atomically: true, encoding: .utf8)
        let observer = DirectoryObserver(directory: dir, targetName: "keep.txt")

        try await service.upload(from: source, to: target, overwrite: true) { _ in observer.observe() }

        XCTAssertFalse(observer.sawStaging, "覆盖走原地截断,不该出现临时文件")
        XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8), "second")
        let mode = (try FileManager.default.attributesOfItem(atPath: target)[.posixPermissions] as? Int) ?? 0
        XCTAssertEqual(mode, 0o600, "覆盖必须保留原文件的权限")
    }

    /// 半截的文件比没有更糟——用户可能当它是完整的去打开(SFTP 版同样会删)。
    func testCancelledDownloadLeavesNoPartialFile() async throws {
        let source = dir + "/src.bin"
        try Data(repeating: 0x42, count: 6 << 20).write(to: URL(fileURLWithPath: source))
        let destination = URL(fileURLWithPath: dir + "/down.bin")
        let service = self.service

        let task = Task {
            try await service.download(source, to: destination) { done in
                if done >= 1 << 20 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            _ = try await task.value
            XCTFail("应当被取消")
        } catch {}
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: destination.path),
            "取消 / 失败后必须删掉半截文件"
        )
    }

    private func partFiles(in directory: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return names.filter { $0.contains("sshfox-part") }
    }
}

/// 进度回调里看到的目录状态。回调是 `@Sendable`,不能直接改局部变量。
private final class DirectoryObserver: @unchecked Sendable {
    private let lock = NSLock()
    private let directory: String
    private let targetName: String
    private var target = false
    private var staging = false

    init(directory: String, targetName: String) {
        self.directory = directory
        self.targetName = targetName
    }

    func observe() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        lock.withLock {
            if names.contains(targetName) { target = true }
            if names.contains(where: { $0.hasPrefix(".\(targetName).sshfox-part-") }) { staging = true }
        }
    }

    var sawTarget: Bool { lock.withLock { target } }
    var sawStaging: Bool { lock.withLock { staging } }
}

/// 本机是虚拟主机:能查到、能列进任务相关的主机列表,但不进 hosts.json。
@MainActor
final class LocalHostTests: XCTestCase {
    func testLocalHostIsVirtual() {
        let local = SSHHost.local
        XCTAssertTrue(local.isLocal)
        XCTAssertEqual(local.id, SSHHost.localID)
        XCTAssertFalse(SSHHost(name: "a", hostname: "h", username: "u").isLocal)
    }

    func testDropdownSectionIncludesEmptyHosts() {
        let host = SSHHost.local
        let section = RunBoard.section(
            for: host, workspaces: [], tasks: [], jobs: [], snapshot: nil, now: Date()
        )
        XCTAssertTrue(section.isEmpty)
        XCTAssertTrue(RunBoard.sections(
            hosts: [host], workspaces: [], tasks: [], jobs: [], probes: [:], now: Date()
        ).isEmpty, "看板仍然隐藏从没采集过的空主机")
    }

    func testLocalServiceIsRoutedWithoutConnection() async {
        let sessions = SSHSessionManager()
        let service = await sessions.service(for: .local, secret: "")
        XCTAssertTrue(service is LocalExecService)
        let lane = await sessions.agentService(for: .local, secret: "", taskID: UUID())
        XCTAssertTrue(lane is LocalExecService)
        let files = await sessions.fileService(for: .local, secret: "")
        XCTAssertTrue(files is LocalExecService)
    }
}
