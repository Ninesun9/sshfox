import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 跨设备同步一旦出错就是**丢对话**,而且用户往往过很久才发现。值得穷举。
final class RemoteTaskStoreTests: XCTestCase {

    private func message(_ role: String, _ text: String) -> ProviderMessage {
        ProviderMessage(role: role, content: text)
    }

    private func makeRecord(messages: [ProviderMessage] = []) -> RemoteTaskStore.Record {
        RemoteTaskStore.Record(
            taskID: UUID(),
            title: "修一下登录跳转",
            status: TaskStatus.paused.rawValue,
            workspacePath: "/home/dev/api",
            workspaceName: "api",
            gitRoot: "/home/dev/api",
            tokensIn: 100,
            tokensOut: 20,
            enabledSkillKeys: ["local:x"],
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            deviceLabel: "iPhone-AAAA",
            messages: messages
        )
    }

    // MARK: - 编解码

    func testRecordRoundTrips() throws {
        let record = makeRecord(messages: [message("user", "你好"), message("assistant", "在")])
        let decoded = try RemoteTaskStore.decode(
            String(decoding: try RemoteTaskStore.encode(record), as: UTF8.self)
        )
        XCTAssertEqual(decoded, record)
    }

    /// 更新版本的 App 写的记录必须被明确拒绝,而不是当成缺字段的旧记录去解。
    func testNewerSchemaIsRejected() throws {
        var record = makeRecord()
        record.schema = RemoteTaskStore.currentSchema + 1
        let json = String(decoding: try RemoteTaskStore.encode(record), as: UTF8.self)
        XCTAssertThrowsError(try RemoteTaskStore.decode(json))
    }

    func testMetaDropsMessagesButKeepsCount() throws {
        let record = makeRecord(messages: [message("user", "a"), message("assistant", "b")])
        let meta = record.meta
        XCTAssertEqual(meta.messageCount, 2)
        XCTAssertEqual(meta.taskID, record.taskID)
        XCTAssertEqual(meta.workspacePath, record.workspacePath)
        // meta 是列表用的索引,不该把正文带上——否则列表就退化成拉全文。
        let json = String(decoding: try JSONEncoder().encode(meta), as: UTF8.self)
        XCTAssertFalse(json.contains("messages"))
    }

    // MARK: - 远端路径

    func testPathsLiveUnderHomeNotWorkspace() {
        let dir = RemoteTaskStore.directory(home: "/home/dev")
        XCTAssertEqual(dir, "/home/dev/.sshfox/tasks")
        let id = UUID()
        XCTAssertEqual(
            RemoteTaskStore.recordPath(home: "/home/dev/", taskID: id),
            "/home/dev/.sshfox/tasks/\(id.uuidString).json"
        )
        XCTAssertEqual(
            RemoteTaskStore.metaPath(home: "/home/dev", taskID: id),
            "/home/dev/.sshfox/tasks/\(id.uuidString).meta.json"
        )
    }

    /// 对话正文里有源码和命令输出,在多用户服务器上不能对别人可读。
    func testDirectoryIsCreatedWithRestrictivePermissions() {
        XCTAssertTrue(RemoteTaskStore.ensureDirectoryCommand.contains("mkdir -p -m 700"))
        XCTAssertTrue(RemoteTaskStore.ensureDirectoryCommand.contains("$HOME"))
    }

    // MARK: - 列表解析

    func testParseListReadsMultipleEntries() throws {
        let a = makeRecord().meta
        var b = makeRecord().meta
        b.title = "另一个任务"
        let encoder = JSONEncoder()
        let output = [a, b].map { meta -> String in
            "\n\(RemoteTaskStore.listMarker)\n" + String(decoding: try! encoder.encode(meta), as: UTF8.self)
        }.joined()

        let parsed = RemoteTaskStore.parseList(output)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(Set(parsed.map(\.taskID)), Set([a.taskID, b.taskID]))
    }

    /// 一条坏记录不能让整个列表变空——那会让用户以为服务器上什么都没有。
    func testParseListSkipsGarbageEntries() throws {
        let good = makeRecord().meta
        let output = """

        \(RemoteTaskStore.listMarker)
        { 这不是 JSON

        \(RemoteTaskStore.listMarker)
        \(String(decoding: try JSONEncoder().encode(good), as: UTF8.self))
        """
        let parsed = RemoteTaskStore.parseList(output)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.taskID, good.taskID)
    }

    func testParseListIgnoresEmptyOutput() {
        XCTAssertTrue(RemoteTaskStore.parseList("").isEmpty)
    }

    /// 列表必须是一条命令。逐文件读会退化成 N 次网络往返。
    func testListIsASingleCommand() {
        XCTAssertTrue(RemoteTaskStore.listCommand.contains("meta.json"))
        XCTAssertFalse(RemoteTaskStore.listCommand.contains("\n\n"))
        XCTAssertTrue(RemoteTaskStore.listCommand.contains("head -c"))
    }

    // MARK: - 合并(最要紧的部分)

    func testMergeKeepsRemoteTailWhenLocalIsBehind() {
        let a = message("user", "1")
        let b = message("assistant", "2")
        let c = message("user", "3")
        let merged = RemoteTaskStore.mergeTranscripts(local: [a, b], remote: [a, b, c])
        XCTAssertEqual(merged.map(\.uid), [a.uid, b.uid, c.uid])
    }

    func testMergeKeepsLocalTailWhenRemoteIsBehind() {
        let a = message("user", "1")
        let b = message("assistant", "2")
        let merged = RemoteTaskStore.mergeTranscripts(local: [a, b], remote: [a])
        XCTAssertEqual(merged.map(\.uid), [a.uid, b.uid])
    }

    /// 两台设备各自往下聊过:**一条都不能丢**,交错可以接受。
    func testMergeLosesNothingWhenBothDiverged() {
        let shared = message("user", "共同前缀")
        let localOnly = message("assistant", "手机上说的")
        let remoteOnly = message("assistant", "平板上说的")

        let merged = RemoteTaskStore.mergeTranscripts(
            local: [shared, localOnly],
            remote: [shared, remoteOnly]
        )
        XCTAssertEqual(merged.count, 3)
        XCTAssertEqual(merged.first?.uid, shared.uid)
        XCTAssertTrue(merged.contains { $0.uid == localOnly.uid })
        XCTAssertTrue(merged.contains { $0.uid == remoteOnly.uid })
    }

    func testMergeIsIdempotent() {
        let msgs = [message("user", "1"), message("assistant", "2")]
        let once = RemoteTaskStore.mergeTranscripts(local: msgs, remote: msgs)
        let twice = RemoteTaskStore.mergeTranscripts(local: once, remote: msgs)
        XCTAssertEqual(once.map(\.uid), msgs.map(\.uid))
        XCTAssertEqual(twice.map(\.uid), msgs.map(\.uid))
    }

    func testMergeHandlesEmptySides() {
        let msgs = [message("user", "1")]
        XCTAssertEqual(RemoteTaskStore.mergeTranscripts(local: [], remote: msgs).map(\.uid), msgs.map(\.uid))
        XCTAssertEqual(RemoteTaskStore.mergeTranscripts(local: msgs, remote: []).map(\.uid), msgs.map(\.uid))
        XCTAssertTrue(RemoteTaskStore.mergeTranscripts(local: [], remote: []).isEmpty)
    }

    /// 合并有可能把 assistant.tool_calls 和它的结果拆开,
    /// 但发请求前的 repairingDanglingToolCalls 会补齐——这条确认那层兜底还在。
    func testMergedTranscriptWithSplitToolCallIsRepairable() {
        let call = ToolCallPayload(id: "call_1", function: .init(name: "read_file", arguments: "{}"))
        let assistant = ProviderMessage.assistant(nil, toolCalls: [call])
        let userNext = message("user", "继续")

        let merged = RemoteTaskStore.mergeTranscripts(
            local: [assistant, userNext],
            remote: [assistant]
        )
        let repaired = AgentRuntime.repairingDanglingToolCalls(merged)
        let toolResults = repaired.filter { $0.role == "tool" }
        XCTAssertEqual(toolResults.count, 1, "缺失的工具结果应被补齐")
        XCTAssertEqual(toolResults.first?.toolCallID, "call_1")
    }

    // MARK: - 开关

    /// 同步会把对话正文写到远端磁盘,必须是用户显式打开的。
    func testSyncIsOffByDefault() {
        let host = SSHHost(name: "a", hostname: "h", username: "u")
        XCTAssertFalse(host.syncsTasksToServer)
        XCTAssertNil(host.syncTasksToServer)
    }

    /// 老数据没有这个字段,必须还能解码(AGENTS.md 硬约束 2)。
    func testLegacyHostWithoutSyncFieldStillDecodes() throws {
        let json = """
        {"id":"\(UUID().uuidString)","name":"旧主机","hostname":"h","port":22,
         "username":"u","authMethod":"password"}
        """
        let host = try JSONDecoder().decode(SSHHost.self, from: Data(json.utf8))
        XCTAssertFalse(host.syncsTasksToServer)
    }

    /// 两台设备的 system 消息 uid 不同时,合并结果里只能有一条 system,而且在最前面。
    func testMergeKeepsSingleSystemMessage() {
        let shared = ProviderMessage.user("共同的第一句")
        let remote = [ProviderMessage.system("远端 prompt"), shared, .user("远端追加")]
        let local = [ProviderMessage.system("本地 prompt"), shared, .user("本地追加")]
        let merged = RemoteTaskStore.mergeTranscripts(local: local, remote: remote)
        XCTAssertEqual(merged.filter { $0.role == "system" }.count, 1)
        XCTAssertEqual(merged.first?.role, "system")
        XCTAssertEqual(merged.filter { $0.role == "user" }.count, 3, "非 system 消息一条都不能丢")
    }

    /// 首次连接采到指纹后数据库里的记录会变。旧快照和新记录必须算同一个端点,
    /// 否则指标轮询(旧快照)和终端(新记录)会每隔几秒互相顶掉对方的会话。
    func testSessionReuseIgnoresFingerprintAndTimestamps() {
        let snapshot = SSHHost(name: "mini", hostname: "10.0.0.2", username: "dev")
        var fresh = snapshot
        fresh.hostPublicKeys = ["ssh-ed25519 AAAA"]
        fresh.lastConnectedAt = Date()
        fresh.name = "改了名"
        XCTAssertTrue(SSHSessionManager.sameEndpoint(snapshot, fresh))

        fresh.hostname = "10.0.0.3"
        XCTAssertFalse(SSHSessionManager.sameEndpoint(snapshot, fresh), "换地址必须重建会话")
    }
}

extension RemoteTaskStoreTests {
    func testRejectsStaleOrDivergentUploads() {
        let shared = message("user", "初始")
        let base = makeRecord(messages: [.system("旧"), shared])
        var newer = base
        newer.messages = [.system("新"), shared, .assistant("进展")]
        XCTAssertTrue(RemoteTaskStore.canPush(newer, over: base))
        XCTAssertFalse(RemoteTaskStore.canPush(base, over: newer))
        var fork = base
        fork.messages.append(.assistant("另一条分支"))
        XCTAssertFalse(RemoteTaskStore.canPush(fork, over: newer))
        fork.messages = RemoteTaskStore.mergeTranscripts(local: fork.messages, remote: newer.messages)
        XCTAssertTrue(RemoteTaskStore.canPush(fork, over: newer))
        fork.workspacePath = "/other"
        XCTAssertFalse(RemoteTaskStore.canPush(fork, over: newer))
    }

    func testSnapshotIdentityAndApprovalProtection() throws {
        var record = makeRecord(messages: [.user("任务")])
        try RemoteTaskStore.validate(record, expectedID: record.taskID)
        XCTAssertThrowsError(try RemoteTaskStore.validate(record, expectedID: UUID()))
        for status in [TaskStatus.running, .waitingApproval] {
            record.status = status.rawValue
            XCTAssertThrowsError(try RemoteTaskStore.validate(record, expectedID: record.taskID))
        }
        record.status = TaskStatus.paused.rawValue
        record.taskID = CoordinatorState.id
        XCTAssertThrowsError(try RemoteTaskStore.validate(record, expectedID: record.taskID))
        record.taskID = UUID()
        record.messages.removeAll()
        XCTAssertThrowsError(try RemoteTaskStore.validate(record, expectedID: record.taskID))
    }

    @MainActor
    func testTerminalSearchAndSplitNames() {
        let lines = ["中文 Error", "日志", "error 42"]
        XCTAssertEqual(TerminalSearchView.matchingRows(lines, query: "Error"), [0, 2])
        XCTAssertEqual(TerminalSearchView.matchingRows(lines, query: "中文"), [0])
        XCTAssertEqual(TerminalSearchView.matchingRows(lines, query: ""), [])
        let id = UUID()
        let second = TerminalSession.secondaryName(workspaceID: id, original: nil)
        XCTAssertNotEqual(second, TerminalSession.name(workspaceID: id))
        XCTAssertEqual(second, TerminalSession.secondaryName(workspaceID: id, original: nil))
        XCTAssertNotEqual(second, TerminalSession.secondaryName(workspaceID: id, original: second))
    }

    #if os(macOS)
    /// 把 HOME 指向临时目录；只在其中验证真实 shell 的发布、分块读取和冲突保护。
    private final class IsolatedHome: SSHService {
        init(home: String) { self.home = home }
        let home: String
        let service = LocalExecService()

        func run(_ command: String, cwd: String?, timeout: TimeInterval) async throws -> CommandResult {
            try await service.run("export HOME=\(shellQuoted(home)) && (\n\(command)\n)", cwd: cwd, timeout: timeout)
        }
        func runTerminal(inputs: AsyncStream<TerminalInput>, onOutput: @escaping @Sendable (Data) async -> Void) async throws {}
        func disconnect() async {}
    }

    func testHandoffRoundTripAcrossExecSizeLimit() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let service = IsolatedHome(home: home.path)
        let initial = makeRecord(messages: [.user(String(repeating: "你", count: 80_000))])
        try await RemoteTaskStore.push(initial, ssh: service)
        let list = try await RemoteTaskStore.list(ssh: service)
        XCTAssertEqual(list, [initial.meta])
        let read = try await RemoteTaskStore.pull(taskID: initial.taskID, ssh: service)
        XCTAssertEqual(read, initial)
        var next = initial
        next.messages.append(.assistant("已完成"))
        try await RemoteTaskStore.push(next, ssh: service)
        do {
            try await RemoteTaskStore.push(initial, ssh: service)
            XCTFail("旧快照不能覆盖新进度")
        } catch RemoteTaskStore.StoreError.conflict {}
        let final = try await RemoteTaskStore.pull(taskID: initial.taskID, ssh: service)
        XCTAssertEqual(final, next)
    }
    #endif
}
