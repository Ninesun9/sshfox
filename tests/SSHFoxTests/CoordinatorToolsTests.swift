import XCTest
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 总管 C1:四个只读工具的输出、截断与红线。
final class CoordinatorToolsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func task(
        _ title: String, _ status: TaskStatus, host: String = "mini", ws: String = "api",
        minutesAgo: Double = 5, mail: Int = 0, approval: String? = nil
    ) -> CoordinatorSnapshot.TaskInfo {
        .init(id: UUID(), title: title, status: status, hostName: host, workspaceName: ws,
              updatedAt: now.addingTimeInterval(-minutesAgo * 60), pendingMail: mail, approvalTool: approval)
    }

    private func snapshot(_ tasks: [CoordinatorSnapshot.TaskInfo], hosts: [CoordinatorSnapshot.HostInfo] = []) -> CoordinatorSnapshot {
        CoordinatorSnapshot(now: now, tasks: tasks, hosts: hosts)
    }

    func testListTasksSortsAndFilters() {
        let old = task("旧的", .completed, minutesAgo: 600)
        let new = task("新的", .running, host: "vps", ws: "web", minutesAgo: 1)
        let snap = snapshot([old, new])
        let all = CoordinatorTools.listTasks(snap, args: [:])
        XCTAssertLessThan(all.range(of: "新的")!.lowerBound, all.range(of: "旧的")!.lowerBound)
        XCTAssertTrue(all.contains(new.id.uuidString))

        let active = CoordinatorTools.listTasks(snap, args: ["status": "active"])
        XCTAssertTrue(active.contains("新的"))
        XCTAssertFalse(active.contains("旧的"))

        XCTAssertFalse(CoordinatorTools.listTasks(snap, args: ["host": "VPS"]).contains("旧的"))
        XCTAssertEqual(CoordinatorTools.listTasks(snap, args: ["workspace": "nope"]), "没有符合条件的任务。")
    }

    func testListTasksRespectsLimit() {
        let tasks = (0..<5).map { task("t\($0)", .paused, minutesAgo: Double($0)) }
        let text = CoordinatorTools.listTasks(snapshot(tasks), args: ["limit": 2])
        XCTAssertTrue(text.contains("另有 3 个未列出"))
    }

    func testAttentionGivesActionCategoryNotCommand() {
        let waiting = task("部署", .waitingApproval, approval: "run_command")
        let text = CoordinatorTools.listAttention(snapshot([waiting, task("挂了", .failed), task("有信", .paused, mail: 2)]))
        XCTAssertTrue(text.contains("需要批准:运行命令"))
        XCTAssertTrue(text.contains("你不能代批"))
        XCTAssertTrue(text.contains("挂了"))
        XCTAssertTrue(text.contains("2 封"))
        XCTAssertEqual(CoordinatorTools.listAttention(snapshot([task("好的", .completed)])), "目前没有需要用户处理的任务。")
    }

    func testSummaryDropsToolOutputAndTruncates() {
        let info = task("前端", .paused)
        let long = String(repeating: "长", count: 800)
        let transcript: [ProviderMessage] = [
            .user("第一句"),
            .toolResult(callID: "c1", name: "read_file", output: "SECRET=abc"),
            ProviderMessage(role: "assistant", content: long),
            ProviderMessage(role: "assistant", content: "   "),
        ]
        let text = CoordinatorTools.taskSummary(info, transcript: transcript, last: 6, now: now)
        XCTAssertFalse(text.contains("SECRET"))
        XCTAssertTrue(text.contains("[用户] 第一句"))
        XCTAssertTrue(text.contains("已截断"))
        XCTAssertTrue(text.contains("共 2 条"))
    }

    func testSummaryHonoursLast() {
        let transcript = (1...5).map { ProviderMessage.user("消息\($0)") }
        let text = CoordinatorTools.taskSummary(task("x", .paused), transcript: transcript, last: 2, now: now)
        XCTAssertFalse(text.contains("消息3"))
        XCTAssertTrue(text.contains("消息4"))
        XCTAssertTrue(text.contains("消息5"))
    }

    func testRunBoardStatesWhenCollected() {
        let never = CoordinatorSnapshot.HostInfo(name: "新机", checkedAt: nil, complete: false, tmuxAvailable: false, jobs: [], agents: [], sessionCount: 0)
        let seen = CoordinatorSnapshot.HostInfo(name: "mini", checkedAt: now.addingTimeInterval(-7200), complete: true, tmuxAvailable: true,
                                                jobs: ["make test(运行中)"], agents: ["Claude Code · 看起来在等输入"], sessionCount: 2)
        let text = CoordinatorTools.runBoard(snapshot([], hosts: [never, seen]))
        XCTAssertTrue(text.contains("还没采集过"))
        XCTAssertTrue(text.contains("采集于2 小时前"))
        XCTAssertTrue(text.contains("make test"))
        XCTAssertTrue(text.contains("猜的"))
    }

    func testClampedCount() {
        XCTAssertEqual(CoordinatorTools.clampedCount(nil, default: 6, max: 20), 6)
        XCTAssertEqual(CoordinatorTools.clampedCount(500, default: 6, max: 20), 20)
        XCTAssertEqual(CoordinatorTools.clampedCount(0, default: 6, max: 20), 1)
        XCTAssertEqual(CoordinatorTools.clampedCount("3", default: 6, max: 20), 3)
    }

    // MARK: - 红线

    func testToolboxHasNoWriteOrApprovalTools() {
        let names = CoordinatorToolbox.toolSchemas.compactMap { $0["name"] as? String }
        XCTAssertEqual(Set(names), ["list_tasks", "task_summary", "list_attention", "run_board"])
        // 全部只读:不会弹审批,也不存在「批准」类工具。
        for name in names {
            XCTAssertTrue(PolicyEngine.readOnlyTools.contains(name), name)
        }
    }

    func testToolboxRejectsTaskTools() async {
        let box = CoordinatorToolbox(data: CoordinatorData(
            snapshot: { CoordinatorSnapshot(now: Date(), tasks: [], hosts: []) },
            transcript: { _ in [] }
        ))
        do {
            _ = try await box.execute(name: "run_command", argumentsJSON: #"{"command":"ls"}"#)
            XCTFail("总管不应能运行命令")
        } catch ToolError.unknownTool {
        } catch {
            XCTFail("意外错误 \(error)")
        }
    }

    func testCoordinatorStateDecodesEmptyFile() throws {
        let state = try JSONDecoder().decode(CoordinatorState.self, from: Data("{}".utf8))
        XCTAssertNil(state.modelConfigID)
        XCTAssertEqual(state.displayName, "总管")
    }

    func testCustomNameFallsBackWhenBlank() {
        var state = CoordinatorState()
        state.name = "  小管家 "
        XCTAssertEqual(state.displayName, "小管家")
        state.name = "   "
        XCTAssertEqual(state.displayName, "总管")
        XCTAssertTrue(CoordinatorTools.systemPrompt(now: Date(), name: "小管家").contains("「小管家」"))
    }
}
