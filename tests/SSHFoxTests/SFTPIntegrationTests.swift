import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 对**真实** SSH 服务器跑文件管理(SFTP)与公共文件夹解析。
///
/// 单元测试喂的是手工构造的输入,验不出 Citadel 的 SFTP 在真服务器上跑不跑得通——
/// 分块读写、临时文件改名、`~` 展开、句柄回收这些只有连上去才知道。
///
/// 默认跳过。要跑的话起一个只监听本机的 sshd(见 `tests/run_sftp_integration.sh`),
/// 再通过环境变量把连接信息交给测试进程(xcodebuild 会把 `TEST_RUNNER_` 前缀去掉后传进来):
///
/// - `SSHFOX_IT_HOST` / `SSHFOX_IT_PORT` / `SSHFOX_IT_USER`
/// - `SSHFOX_IT_KEY`:私钥文件路径
/// - `SSHFOX_IT_HOSTKEY`:服务器公钥行(`ssh-ed25519 AAAA…`)。直接按已信任处理,
///   不走 TOFU——TOFU 读的是 `/etc/ssh` 下的系统 host key,和临时 sshd 的对不上。
///
/// 所有写操作都在家目录下一个随机命名的目录里进行,结束时删掉。
final class SFTPIntegrationTests: XCTestCase {
    private var credentials: SSHRoute.Hop!
    private var service: CitadelSSHService!
    /// 再开一条独立连接用:模拟「另一台服务器」。
    private var makeService: (() -> CitadelSSHService)!
    /// 本次测试专用目录,`~/` 形式。
    private var base: String!

    override func setUp() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let hostname = env["SSHFOX_IT_HOST"],
              let user = env["SSHFOX_IT_USER"],
              let keyPath = env["SSHFOX_IT_KEY"],
              let hostKey = env["SSHFOX_IT_HOSTKEY"]
        else {
            throw XCTSkip("未配置 SSHFOX_IT_*,跳过真实服务器集成测试。")
        }
        let key = try String(contentsOfFile: keyPath, encoding: .utf8)
        var host = SSHHost(name: "it", hostname: hostname, username: user)
        host.port = Int(env["SSHFOX_IT_PORT"] ?? "22") ?? 22
        host.authMethod = .privateKey
        host.hostPublicKeys = [hostKey.trimmingCharacters(in: .whitespacesAndNewlines)]
        credentials = SSHRoute.Hop(host: host, secret: key)
        service = CitadelSSHService(host: host, secret: key)
        makeService = { CitadelSSHService(host: host, secret: key) }

        base = "~/sshfox-it-" + UUID().uuidString.prefix(8).lowercased()
        try await service.createDirectory(base)
    }

    override func tearDown() async throws {
        if let service, let base {
            // SFTP 没有递归删除,用 exec 收尾。路径是自己生成的随机名,不会误删。
            _ = try? await service.run("rm -rf \(Self.homeRelative(base))", cwd: nil, timeout: 30)
            await service.disconnect()
        }
    }

    // MARK: - 工具

    private func localFile(_ bytes: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshfox-it-\(UUID().uuidString)")
        try bytes.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }

    private func names(in path: String) async throws -> [String] {
        try await service.listDirectory(path).map(\.name).sorted()
    }

    /// 线程安全地记录进度回调。
    private final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [UInt64] = []
        func append(_ value: UInt64) { lock.withLock { values.append(value) } }
        var all: [UInt64] { lock.withLock { values } }
    }

    // MARK: - 用例

    func testJumpAndPinnedTarget() async throws {
        let gateway = try XCTUnwrap(credentials)
        guard gateway.host.hostname == "127.0.0.1" else { throw XCTSkip("只测本机临时服务器") }
        var target = gateway.host
        target.id = UUID()
        target.jumpHostID = gateway.host.id
        let nested = CitadelSSHService(host: target, secret: gateway.secret, jumpResolver: { _ in [gateway] })
        addTeardownBlock { await nested.disconnect() }
        let result = try await nested.run("printf jump-ok", cwd: nil, timeout: 10)
        XCTAssertEqual(result.output.trimmingCharacters(in: .whitespacesAndNewlines), "jump-ok")
        let path = try await nested.realPath(base)
        XCTAssertTrue(path.hasSuffix(String(base.dropFirst())))
    }

    func testLoopbackForwardRoundTrip() async throws {
        try await checkForward(reverse: false)
    }

    func testReverseForwardRoundTrip() async throws {
        try await checkForward(reverse: true)
    }

    private func checkForward(reverse: Bool) async throws {
        let endpoint = try XCTUnwrap(credentials)
        guard endpoint.host.hostname == "127.0.0.1" else { throw XCTSkip("只测本机临时服务器") }
        let listenerPort = Int.random(in: 32000...47000)
        let rule = ForwardRule(hostID: endpoint.host.id, reverse: reverse, listenPort: listenerPort,
                               destination: "127.0.0.1", targetPort: endpoint.host.port)
        let forwarder = CitadelSSHService(host: endpoint.host, secret: endpoint.secret)
        let ready = expectation(description: "端口监听成功")
        let active = Task {
            try await forwarder.forward(rule) { ready.fulfill() }
        }
        defer { active.cancel() }
        await fulfillment(of: [ready], timeout: 8)
        var host = endpoint.host
        host.port = listenerPort
        let through = CitadelSSHService(host: host, secret: endpoint.secret)
        addTeardownBlock { await through.disconnect(); await forwarder.disconnect() }
        let payload = randomBytes(524_289)
        let destination = base + "/forward.bin"
        try await through.upload(from: localFile(payload), to: destination, overwrite: false) { _ in }
        let copy = try localFile(Data())
        try await through.download(destination, to: copy) { _ in }
        XCTAssertEqual(try Data(contentsOf: copy), payload)
        await through.disconnect()
        active.cancel()
        _ = await active.result
        await forwarder.disconnect()
        // 停止规则后同一回环端口可以立即重新绑定。
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return XCTFail("无法创建本机套接字") }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(listenerPort).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(result, 0)
    }

    func testRoundTripLargeFileWithProgress() async throws {
        // 跨越多个 256KB 块,且不是块大小的整数倍。
        let original = randomBytes(3 * 1024 * 1024 + 12_345)
        let source = try localFile(original)
        let remote = base + "/blob.bin"

        let up = ProgressLog()
        try await service.upload(from: source, to: remote, overwrite: false) { up.append($0) }
        XCTAssertEqual(up.all.last, UInt64(original.count))
        XCTAssertEqual(up.all, up.all.sorted(), "上传进度必须单调递增")

        // 改名式上传不能留下临时文件。
        let v1 = try await names(in: base)
        XCTAssertEqual(v1, ["blob.bin"])
        let entry = try await service.listDirectory(base).first
        XCTAssertEqual(entry?.size, UInt64(original.count))
        XCTAssertEqual(entry?.kind, .file)

        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshfox-it-down-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: target) }
        let down = ProgressLog()
        try await service.download(remote, to: target) { down.append($0) }
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertEqual(down.all.last, UInt64(original.count))
    }

    func testResumingBothDirectionsUsesVerifiedOffset() async throws {
        let bytes = Data((0..<850_123).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        let source = try localFile(bytes)
        let remote = try await service.realPath(base) + "/resume.bin"
        let service = self.service!
        let up = FileCheckpoint()
        let uploading = Task {
            try await service.resumeUpload(from: source, to: remote, checkpoint: up) { count in
                if count > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            try await uploading.value
            XCTFail("首块后应停止")
        } catch is CancellationError {}
        let files = try await names(in: base)
        XCTAssertEqual(files, [".sshfox-part-" + up.nonce])
        let upLog = ProgressLog()
        await service.disconnect()
        try await service.resumeUpload(from: source, to: remote, checkpoint: up) { upLog.append($0) }
        XCTAssertGreaterThan(upLog.all.first ?? 0, 0)
        let final = try await names(in: base)
        XCTAssertEqual(final, ["resume.bin"])

        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: output) }
        let down = FileCheckpoint()
        let downloading = Task {
            try await service.resumeDownload(remote, to: output, checkpoint: down) { count in
                if count > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            try await downloading.value
            XCTFail("首块后应停止")
        } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        await service.disconnect()
        let downLog = ProgressLog()
        try await service.resumeDownload(remote, to: output, checkpoint: down) { downLog.append($0) }
        XCTAssertGreaterThan(downLog.all.first ?? 0, 0)
        XCTAssertEqual(try Data(contentsOf: output), bytes)
    }

    func testTextEditorRejectsConflictAndCanShortenFile() async throws {
        let path = try await service.realPath(base) + "/notes.txt"
        let source = Data("原始内容".utf8)
        let changed = Data("其它修改".utf8)
        try await service.upload(from: try localFile(source), to: path, overwrite: false) { _ in }
        let initial = try await service.readEditableFile(path)
        XCTAssertEqual(initial, source)
        try await service.upload(from: try localFile(changed), to: path, overwrite: true) { _ in }
        do {
            try await service.saveEditableFile(path, original: source, replacement: Data())
            XCTFail("不能覆盖并发修改")
        } catch RemoteFileError.operationFailed {}
        let untouched = try await service.readEditableFile(path)
        XCTAssertEqual(untouched, changed)
        try await service.saveEditableFile(path, original: changed, replacement: Data())
        let empty = try await service.readEditableFile(path)
        XCTAssertEqual(empty, Data())
        let files = try await names(in: base)
        XCTAssertEqual(files, ["notes.txt"])
    }

    func testEmptyFileRoundTrip() async throws {
        let source = try localFile(Data())
        try await service.upload(from: source, to: base + "/empty", overwrite: false) { _ in }
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshfox-it-empty-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: target) }
        try await service.download(base + "/empty", to: target) { _ in }
        XCTAssertEqual(try Data(contentsOf: target), Data())
    }

    func testUploadConflictAndOverwrite() async throws {
        let remote = base + "/a.txt"
        try await service.upload(from: try localFile(Data("first".utf8)), to: remote, overwrite: false) { _ in }

        do {
            try await service.upload(from: try localFile(Data("second".utf8)), to: remote, overwrite: false) { _ in }
            XCTFail("目标已存在且未要求覆盖时必须拒绝")
        } catch RemoteFileError.alreadyExists {
        }

        // 覆盖成更短的内容:必须截断,不能留下旧内容的尾巴。
        try await service.upload(from: try localFile(Data("2".utf8)), to: remote, overwrite: true) { _ in }
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshfox-it-ow-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: target) }
        try await service.download(remote, to: target) { _ in }
        XCTAssertEqual(String(decoding: try Data(contentsOf: target), as: UTF8.self), "2")
        let v2 = try await names(in: base)
        XCTAssertEqual(v2, ["a.txt"])
    }

    func testDirectoryOperations() async throws {
        let dir = base + "/sub"
        try await service.createDirectory(dir, permissions: CacheFolder.directoryPermissions)
        let listed = try await service.listDirectory(base).first { $0.name == "sub" }
        XCTAssertEqual(listed?.kind, .directory)
        XCTAssertEqual(listed.flatMap(\.permissions).map { $0 & 0o777 }, 0o700, "公共文件夹必须只有自己可读写")

        try await service.upload(from: try localFile(Data("x".utf8)), to: dir + "/f", overwrite: false) { _ in }

        // 非空目录删不掉,且不能被当成连接故障。
        do {
            try await service.remove(dir, isDirectory: true)
            XCTFail("非空目录不应被删除")
        } catch RemoteFileError.connectionLost {
            XCTFail("服务器拒绝操作不能报成连接断开")
        } catch {}

        // 重命名到已存在的名字要拒绝;正常重命名成功。
        try await service.upload(from: try localFile(Data("y".utf8)), to: dir + "/g", overwrite: false) { _ in }
        do {
            try await service.rename(dir + "/f", to: dir + "/g")
            XCTFail("重命名不能覆盖已有文件")
        } catch RemoteFileError.alreadyExists {}
        try await service.rename(dir + "/f", to: dir + "/h")
        let v3 = try await names(in: dir)
        XCTAssertEqual(v3, ["g", "h"])

        try await service.remove(dir + "/g", isDirectory: false)
        try await service.remove(dir + "/h", isDirectory: false)
        try await service.remove(dir, isDirectory: true)
        let v4 = try await service.exists(dir)
        XCTAssertFalse(v4)
    }

    func testMissingPathIsNotFound() async throws {
        do {
            _ = try await service.listDirectory(base + "/nope")
            XCTFail("应报不存在")
        } catch RemoteFileError.notFound {
        } catch RemoteFileError.connectionLost {
            XCTFail("不存在不能报成连接断开")
        } catch {}
        let v5 = try await service.exists(base + "/nope")
        XCTAssertFalse(v5)
        // 连接依然可用。
        let v6 = try await names(in: base)
        XCTAssertEqual(v6, [])
    }

    func testTildeAndRealPath() async throws {
        let home = try await service.realPath("~")
        XCTAssertTrue(home.hasPrefix("/"))
        let resolved = try await service.realPath(base)
        XCTAssertEqual(resolved, home + "/" + String(base.dropFirst(2)))
    }

    /// 超过每会话 64 次列目录,触发 SFTP 会话回收,之后还要能正常工作。
    func testListingSurvivesSessionRecycling() async throws {
        for _ in 0..<70 {
            _ = try await service.listDirectory(base)
        }
        try await service.upload(from: try localFile(Data("z".utf8)), to: base + "/after", overwrite: false) { _ in }
        let v7 = try await names(in: base)
        XCTAssertEqual(v7, ["after"])
    }

    func testCancelledDownloadLeavesNoLocalFileAndKeepsConnection() async throws {
        let original = randomBytes(8 * 1024 * 1024)
        try await service.upload(from: try localFile(original), to: base + "/big", overwrite: false) { _ in }

        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshfox-it-cancel-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: target) }
        let service = self.service!
        let task = Task {
            try await service.download(self.base + "/big", to: target) { bytes in
                if bytes > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        // 进度回调不一定在同一个 Task 上,保险起见外面也取消一次。
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        do {
            try await task.value
            XCTFail("第一块进度回调里就取消了,下载不应完成")
        } catch is CancellationError {
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path), "取消后不能留下半截文件")
        }
        // 取消不是连接故障,连接要还能用。
        let v8 = try await names(in: base)
        XCTAssertEqual(v8, ["big"])
    }

    /// 上传中途取消:目标不能出现,临时的 `.名字.sshfox-part-*` 也要清掉。
    func testCancelledUploadLeavesNothingRemote() async throws {
        let source = try localFile(randomBytes(8 * 1024 * 1024))
        let service = self.service!
        let remote = base + "/partial.bin"
        let task = Task {
            try await service.upload(from: source, to: remote, overwrite: false) { bytes in
                if bytes > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            try await task.value
            XCTFail("第一块进度回调里就取消了,上传不应完成")
        } catch is CancellationError {}
        // 清理是在 catch 里尽力做的;给它一点时间落地再看。
        try await Task.sleep(nanoseconds: 300_000_000)
        let left = try await service.listDirectory(base).map(\.name)
        XCTAssertEqual(left, [], "取消后不能留下目标文件或临时文件")
    }

    // MARK: - 对话附件(传进工作区)

    /// 附件目录不存在时先建(0700)并放 `*` 的 .gitignore;同名不覆盖、自动改名,预留名字也要避开;
    /// 返回的相对路径能被 PathGuard 在工作区里解析回刚传的文件。
    func testMailBatchRollbackPreservesExistingFile() async throws {
        let root = try await service.realPath(base)
        let scratch = FileManager.default.temporaryDirectory
        let first = try localFile(Data("原件".utf8))
        let missing = scratch.appendingPathComponent(UUID().uuidString)
        let original = try await TaskMailCourier.uploadBatch([(first, "同名.txt")],
            workspace: root, destination: service, scratch: scratch)
        do {
            _ = try await TaskMailCourier.uploadBatch([(first, "同名.txt"), (missing, "失败.txt")],
                workspace: root, destination: service, scratch: scratch)
            XCTFail("缺失文件必须触发回滚")
        } catch {}
        let names = try await service.listDirectory(root + "/sshfox-attachments").map(\.name)
        XCTAssertEqual(names.filter { $0.hasSuffix(".txt") }, ["同名.txt"])
        XCTAssertEqual(original, ["sshfox-attachments/同名.txt"])
    }

    func testAttachmentUploadGoesIntoWorkspaceAndNeverOverwrites() async throws {
        try await service.createDirectory(base + "/ws")
        let workspace = try await service.realPath(base + "/ws")
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshfox-it-att-scratch-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }

        let first = try await ChatAttachmentModel.upload(
            try localFile(Data("one".utf8)), name: "log.txt", workspace: workspace, service: service, scratch: scratch
        ) { _ in }
        XCTAssertEqual(first, "sshfox-attachments/log.txt")
        let folder = try await service.listDirectory(workspace).first { $0.name == "sshfox-attachments" }
        XCTAssertEqual(folder.flatMap(\.permissions).map { $0 & 0o777 }, 0o700)

        let ignore = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshfox-it-gitignore-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: ignore) }
        try await service.download(workspace + "/sshfox-attachments/.gitignore", to: ignore) { _ in }
        XCTAssertEqual(String(decoding: try Data(contentsOf: ignore), as: UTF8.self), "*\n")

        let second = try await ChatAttachmentModel.upload(
            try localFile(Data("two".utf8)), name: "log.txt", workspace: workspace, service: service, scratch: scratch
        ) { _ in }
        XCTAssertEqual(second, "sshfox-attachments/log (1).txt")

        let third = try await ChatAttachmentModel.upload(
            try localFile(Data("three".utf8)), name: "log.txt", workspace: workspace, service: service,
            scratch: scratch, reserved: ["log (2).txt"]
        ) { _ in }
        XCTAssertEqual(third, "sshfox-attachments/log (3).txt")

        // 第一份内容没被覆盖。
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshfox-it-att-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: target) }
        try await service.download(workspace + "/sshfox-attachments/log.txt", to: target) { _ in }
        XCTAssertEqual(String(decoding: try Data(contentsOf: target), as: UTF8.self), "one")

        // AI 拿到的相对路径,PathGuard 在工作区里能解析回去。
        let resolved = try await PathGuard(workspaceRoot: workspace).resolveCanonical(second, ssh: service)
        XCTAssertEqual(resolved, workspace + "/sshfox-attachments/log (1).txt")
    }

    // MARK: - 发送到另一台服务器(App 中转)

    func testRelayToAnotherServerNeverOverwrites() async throws {
        // 「另一台服务器」用一条独立连接模拟;它的缓存文件夹还不存在,中转时会建出来。
        let other = makeService()
        let otherCache = base + "/other-cache"
        try await service.createDirectory(base + "/src")
        let payload = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try await service.upload(
            from: try localFile(payload), to: base + "/src/build.log", overwrite: false
        ) { _ in }
        let entry = try await service.listDirectory(base + "/src").first { $0.name == "build.log" }!

        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshfox-it-relay-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }
        let sawUpload = ProgressFlag()
        let first = try await FileBrowserModel.relay(
            entry, from: service, to: other, directory: otherCache,
            createWith: CacheFolder.directoryPermissions, scratch: scratch
        ) { uploading, _ in if uploading { sawUpload.set() } }
        XCTAssertEqual(first, "build.log")
        XCTAssertTrue(sawUpload.value)
        let made = try await other.listDirectory(base).first { $0.name == "other-cache" }
        XCTAssertEqual(made.flatMap(\.permissions).map { $0 & 0o777 }, 0o700)

        // 再发一次:对方已有同名文件,必须改名,原文件不动。
        let second = try await FileBrowserModel.relay(
            entry, from: service, to: other, directory: otherCache, createWith: nil, scratch: scratch
        ) { _, _ in }
        XCTAssertEqual(second, "build (1).log")

        let back = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshfox-it-relay-back-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: back) }
        try await other.download(otherCache + "/build.log", to: back) { _ in }
        XCTAssertEqual(try Data(contentsOf: back), payload)

        // 发到用户选的目录:目录必须已存在,不替用户在对方机器上造目录。
        do {
            _ = try await FileBrowserModel.relay(
                entry, from: service, to: other, directory: base + "/no-such-dir", createWith: nil, scratch: scratch
            ) { _, _ in }
            XCTFail("目标目录不存在时应该失败")
        } catch RemoteFileError.notFound {
        }

        // 本机中转副本不留。
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty, "中转临时文件没清掉:\(leftovers)")
        await other.disconnect()
    }

    /// `~/x` 写成 `"$HOME"/'x'`,让远端 shell 展开家目录。
    private static func homeRelative(_ path: String) -> String {
        path.hasPrefix("~/") ? "\"$HOME\"/" + shellQuoted(String(path.dropFirst(2))) : shellQuoted(path)
    }
}

/// 进度回调是 @Sendable 的,测试里用它记一下「上传阶段有没有回调过」。
private final class ProgressFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}

extension SFTPIntegrationTests {
    private final class RelaySSH: SSHService {
        let home: String
        let ssh: SSHService
        init(home: String, ssh: SSHService) { self.home = home; self.ssh = ssh }
        func run(_ command: String, cwd: String?, timeout: TimeInterval) async throws -> CommandResult {
            try await ssh.run("export HOME=\(shellQuoted(home)) && (\n\(command)\n)", cwd: cwd, timeout: timeout)
        }
        func runTerminal(inputs: AsyncStream<TerminalInput>, onOutput: @escaping @Sendable (Data) async -> Void) async throws {}
        func disconnect() async {}
    }

    func testControlCheckpointOverSSH() async throws {
        let relay = RelaySSH(home: try await service.realPath(base), ssh: service)
        let store = ControlStore(ssh: relay, channel: String(repeating: "ab", count: 32))
        let id = UUID(), run = UUID(), rev = UUID()
        let bytes = Data(repeating: 42, count: 72000)
        try await store.claim(id, previous: nil, run: run, revision: rev, bytes: bytes)
        let entry = try await store.read(id)
        XCTAssertEqual(entry?.bytes, bytes)
        XCTAssertEqual(entry?.active, true)
        try await store.publish(id, run: run, revision: UUID(), bytes: Data("完成".utf8), release: true)
        let end = try await store.read(id)
        XCTAssertEqual(end?.active, false)
    }
}
