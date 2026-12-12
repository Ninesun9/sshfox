import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 「运行中」看板的内容组装(docs/CONTROL_PLANE.md §4)。
final class RunBoardTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func host(_ name: String, lastConnected: TimeInterval? = nil) -> SSHHost {
        var h = SSHHost(name: name, hostname: name + ".example", username: "u")
        h.lastConnectedAt = lastConnected.map { now.addingTimeInterval(-$0) }
        return h
    }

    private func snapshot(
        jobs: [JobStatusEntry] = [], agents: [ExternalAgentInfo] = [],
        sessions: [TmuxSessionInfo] = [], complete: Bool = true
    ) -> ProbeSnapshot {
        ProbeSnapshot(checkedAt: now, jobs: jobs, tmuxAvailable: true,
                      sessions: sessions, agents: agents, complete: complete)
    }

    private func agent(_ id: String, _ state: ExternalAgentState) -> ExternalAgentInfo {
        ExternalAgentInfo(paneID: id, sessionName: "s", paneIndex: "0.0",
                          kind: .claude, state: state, screenTail: ["x"])
    }

    // MARK: - 自动刷新范围

    func testAutoRefreshOnlyRecentOrBusyHosts() {
        let recent = host("recent", lastConnected: 60)
        let stale = host("stale", lastConnected: 3600)
        let never = host("never")
        let busy = host("busy", lastConnected: 86_400)
        let ws = Workspace(hostID: busy.id, name: "w", remotePath: "/w")
        let running = TaskRecord(workspaceID: ws.id, title: "t", status: .waitingApproval)

        let ids = RunBoard.autoRefreshHostIDs(
            hosts: [recent, stale, never, busy], workspaces: [ws], tasks: [running], now: now
        )
        XCTAssertEqual(Set(ids), [recent.id, busy.id], "进页面不能把所有主机都连一遍")
    }

    // MARK: - 组装

    func testSectionsGroupByHostAndHideUnprobedEmptyHosts() {
        let a = host("a")
        let b = host("b")
        let c = host("c")
        let wsA = Workspace(hostID: a.id, name: "wa", remotePath: "/a")
        let wsB = Workspace(hostID: b.id, name: "wb", remotePath: "/b")
        let tasks = [
            TaskRecord(workspaceID: wsA.id, title: "跑着", status: .running),
            TaskRecord(workspaceID: wsA.id, title: "完成了", status: .completed),
        ]
        let jobs = [JobRecord(id: "j1", taskID: UUID(), workspaceID: wsB.id, command: "make", cwd: "/b")]

        let sections = RunBoard.sections(
            hosts: [a, b, c], workspaces: [wsA, wsB], tasks: tasks, jobs: jobs,
            probes: [b.id: snapshot()], now: now
        )
        XCTAssertEqual(sections.map(\.host.name), ["a", "b"], "没采集过且没东西的 c 不出现")
        XCTAssertEqual(sections[0].tasks.map(\.title), ["跑着"], "只列活跃的 AI 任务")
        XCTAssertEqual(sections[1].jobs.map(\.id), ["j1"])
    }

    func testProbedButEmptyHostKeepsSection() {
        let a = host("a")
        let sections = RunBoard.sections(
            hosts: [a], workspaces: [], tasks: [], jobs: [], probes: [a.id: snapshot()], now: now
        )
        XCTAssertEqual(sections.count, 1)
        XCTAssertTrue(sections[0].isEmpty, "「没有在跑的东西 · 3 分钟前」本身就是信息")
    }

    func testHostsNeedingAttentionComeFirst() {
        let quiet = host("quiet")
        let busy = host("busy")
        let urgent = host("urgent")
        let sections = RunBoard.sections(
            hosts: [quiet, busy, urgent], workspaces: [], tasks: [], jobs: [],
            probes: [
                quiet.id: snapshot(),
                busy.id: snapshot(agents: [agent("%1", .working)]),
                urgent.id: snapshot(agents: [agent("%2", .idle), agent("%3", .waitingInput)]),
            ],
            now: now
        )
        XCTAssertEqual(sections.map(\.host.name), ["urgent", "busy", "quiet"])
        XCTAssertEqual(sections[0].agents.map(\.paneID), ["%3", "%2"], "等输入的 agent 排最前")
        XCTAssertEqual(sections[0].attentionCount, 1)
    }

    func testFinishedJobsStayForADay() {
        var recent = JobRecord(id: "r", taskID: UUID(), workspaceID: UUID(), command: "c", cwd: "/")
        recent.state = .finished
        recent.exitCode = 1
        recent.checkedAt = now.addingTimeInterval(-3600)
        var old = recent
        old.checkedAt = now.addingTimeInterval(-3 * 86_400)
        var gone = recent
        gone.state = .gone

        XCTAssertTrue(RunBoard.isWorthShowing(recent, now: now))
        XCTAssertFalse(RunBoard.isWorthShowing(old, now: now))
        XCTAssertFalse(RunBoard.isWorthShowing(gone, now: now))
    }

    // MARK: - 快照回写 Job 状态

    func testOnlyCompleteSnapshotMayMarkJobsGone() {
        let onHost: Set<String> = ["a", "b", "c"]
        let mentioned = [JobStatusEntry(id: "a", state: .running, exitCode: nil)]
        XCTAssertEqual(AppDatabase.probeJobScope(snapshot(jobs: mentioned, complete: true), onHost: onHost),
                       onHost, "完整快照没提到的 Job 才能判成已清理")
        XCTAssertEqual(AppDatabase.probeJobScope(snapshot(jobs: mentioned, complete: false), onHost: onHost),
                       ["a"], "截断的快照没读到不代表不存在")
    }
}
