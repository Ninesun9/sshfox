import XCTest
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 删除主机的两个后果:级联删数据、丢弃 SSH 会话(硬约束 4b 的同一类问题)。
///
/// 审阅发现 iOS 服务器列表的滑动删除直接调 `database.deleteHost`:既没有确认框,
/// 也不丢会话——删完之后连接还活着、还握着旧凭据。
@MainActor
final class HostDeletionTests: XCTestCase {
    private var originalDirectory: URL!
    private var tempDirectory: URL!

    #if os(macOS)
    func testSkillCacheDoesNotCrossWorkspaceRoots() async throws {
        let app = AppState()
        let loader = TaskSkillLoader()
        let path = ".agents/skills/demo/SKILL.md"
        for name in ["first", "second"] {
            let root = tempDirectory.appendingPathComponent(name)
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try name.write(to: file, atomically: true, encoding: .utf8)
            let workspace = Workspace(hostID: SSHHost.localID, name: name, remotePath: root.path)
            let result = await loader.load(taskKeys: ["ws:" + path], host: .local, workspace: workspace, appState: app)
            XCTAssertNil(result.warning)
            XCTAssertEqual(result.snippets.first?.body, name)
        }
    }
    #endif

    override func setUpWithError() throws {
        originalDirectory = JSONStore.baseDirectory
        tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sshfox-host-deletion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        JSONStore.baseDirectory = tempDirectory
    }

    override func tearDownWithError() throws {
        JSONStore.baseDirectory = originalDirectory
        try? FileManager.default.removeItem(at: tempDirectory)
    }

    private func makeDatabase() -> AppDatabase {
        AppDatabase(keychain: KeychainStore(service: "dev.ninesun.SSHFox.tests.\(UUID().uuidString)"))
    }

    func testDependentsCountsWorkspacesAndTasksOfThatHostOnly() {
        let db = makeDatabase()
        let mine = SSHHost(name: "mini", hostname: "10.0.0.2", username: "me")
        let other = SSHHost(name: "vps", hostname: "10.0.0.3", username: "me")
        db.upsertHost(mine)
        db.upsertHost(other)
        let wsA = Workspace(hostID: mine.id, name: "api", remotePath: "/srv/api")
        let wsB = Workspace(hostID: mine.id, name: "web", remotePath: "/srv/web")
        let wsC = Workspace(hostID: other.id, name: "docs", remotePath: "/srv/docs")
        for ws in [wsA, wsB, wsC] { db.upsertWorkspace(ws) }
        db.upsertTask(TaskRecord(workspaceID: wsA.id, title: "一"))
        db.upsertTask(TaskRecord(workspaceID: wsB.id, title: "二"))
        db.upsertTask(TaskRecord(workspaceID: wsC.id, title: "别人的"))

        let counts = db.dependents(ofHostID: mine.id)

        XCTAssertEqual(counts.workspaces, 2)
        XCTAssertEqual(counts.tasks, 2, "别的机器上的任务不算")
        XCTAssertEqual(db.dependents(ofHostID: other.id).tasks, 1)
    }

    func testDeleteHostDropsItsSessionAndCascades() async throws {
        let appState = AppState()
        let db = appState.database
        let host = SSHHost(name: "mini", hostname: "10.0.0.2", username: "me")
        db.upsertHost(host)
        let ws = Workspace(hostID: host.id, name: "api", remotePath: "/srv/api")
        db.upsertWorkspace(ws)
        let task = TaskRecord(workspaceID: ws.id, title: "跑测试")
        db.upsertTask(task)
        db.saveTranscript([.user("hi")], taskID: task.id)

        // 先让会话管理器缓存这台主机的 exec 通道(不建连接,只是拿着 service 与凭据)。
        _ = await appState.sshSessions.service(for: host, secret: "s3cret")
        let cachedBefore = await appState.sshSessions.hasSession(hostID: host.id)
        XCTAssertTrue(cachedBefore)

        appState.deleteHost(host)

        var dropped = false
        for _ in 0..<100 where !dropped {
            dropped = await appState.sshSessions.hasSession(hostID: host.id) == false
            if !dropped { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertTrue(dropped, "删除主机必须丢弃它的 SSH 会话,否则旧连接与旧凭据继续存活")

        XCTAssertTrue(db.hosts.isEmpty)
        XCTAssertTrue(db.workspaces.isEmpty, "工作区随主机级联删除")
        XCTAssertTrue(db.tasks.isEmpty, "任务随工作区级联删除")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: tempDirectory.appendingPathComponent("transcript-\(task.id.uuidString).json").path
            ),
            "对话转录一并删除,不可恢复"
        )
    }

    func testDeletionMessageNamesTheConsequences() {
        let withData = AppState.hostDeletionMessage(workspaces: 2, tasks: 5)
        XCTAssertTrue(withData.contains("2 个工作区"))
        XCTAssertTrue(withData.contains("5 个任务"))
        XCTAssertTrue(withData.contains("不可恢复"))
        XCTAssertTrue(withData.contains("钥匙串"))

        let empty = AppState.hostDeletionMessage(workspaces: 0, tasks: 0)
        XCTAssertTrue(empty.contains("不可恢复"))
        XCTAssertFalse(empty.contains("0 个工作区"), "没有数据时不要报一串零")
    }
}
