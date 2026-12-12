import Foundation

// MARK: - 看板内容(纯逻辑,可测)

/// 「运行中」看板:按服务器列出正在你机器上跑的东西(docs/CONTROL_PLANE.md §4)。
///
/// 四类来源,可信度不同,UI 要如实区分:
/// - **AI 任务**来自本机(`TaskRunHub` 托管),是实时的;
/// - **Job / tmux / 外部 agent** 来自 `ProbeSnapshot`,是**最后已知**的,带采集时间。
enum RunBoard {
    /// 一台主机在看板上的一节。
    /// Mac 上看板作为一个标签页打开时用的固定窗格 id(借用任务窗格的机制,同总管)。
    static let paneID = UUID(uuidString: "C0000000-0000-4000-8000-000000000002")!

    struct HostSection: Identifiable, Equatable {
        let host: SSHHost
        var tasks: [TaskRecord]
        var agents: [ExternalAgentInfo]
        var jobs: [JobRecord]
        var sessions: [TmuxSessionInfo]
        /// 没有快照 = 还没采集过。
        var snapshot: ProbeSnapshot?

        var id: UUID { host.id }
        var isEmpty: Bool { tasks.isEmpty && agents.isEmpty && jobs.isEmpty && sessions.isEmpty }
        /// 需要人处理的条数:等审批的 AI 任务 + 看起来在等输入的外部 agent。
        var attentionCount: Int {
            tasks.filter { $0.status == .waitingApproval }.count
                + agents.filter { $0.state == .waitingInput }.count
        }
    }

    /// 已结束的 Job 在看板上留多久。看板管的是「在跑的」,但刚跑完(尤其是刚失败)
    /// 的那一个正是用户回来想看的,一刀切掉反而要去服务器页找。
    static let finishedJobWindow: TimeInterval = 24 * 3600

    /// 进入看板时自动刷新哪些主机:**最近 10 分钟用过的**,外加有 AI 任务正在跑的。
    ///
    /// 不是全部刷新:一台连不上就是一个 20 秒超时,十台主机进一次页面就是十条 SSH——
    /// 下拉才刷全部,那是用户明确要的。同硬约束 4c 的精神:不为「顺手看一眼」发请求。
    static let autoRefreshWindow: TimeInterval = 10 * 60

    static func autoRefreshHostIDs(
        hosts: [SSHHost], workspaces: [Workspace], tasks: [TaskRecord], now: Date
    ) -> [UUID] {
        let busyWorkspaces = Set(tasks.filter { $0.status.isActive }.map(\.workspaceID))
        let busyHosts = Set(workspaces.filter { busyWorkspaces.contains($0.id) }.map(\.hostID))
        return hosts.filter { host in
            if busyHosts.contains(host.id) { return true }
            guard let last = host.lastConnectedAt else { return false }
            return now.timeIntervalSince(last) < autoRefreshWindow
        }.map(\.id)
    }

    /// 组装各主机的一节。没有任何东西、也从没采集过的主机不出现;
    /// 采集过但空着的主机保留一节(「没有在跑的东西 · 3 分钟前」本身就是信息)。
    static func sections(
        hosts: [SSHHost],
        workspaces: [Workspace],
        tasks: [TaskRecord],
        jobs: [JobRecord],
        probes: [UUID: ProbeSnapshot],
        now: Date
    ) -> [HostSection] {
        hosts.compactMap { host in
            let section = section(for: host, workspaces: workspaces, tasks: tasks, jobs: jobs,
                                  snapshot: probes[host.id], now: now)
            return section.isEmpty && section.snapshot == nil ? nil : section
        }
        .sorted { lhs, rhs in
            // 有事要你处理的主机排最前,其次是有东西在跑的,空的垫底;同档保持主机列表顺序。
            let l = (lhs.attentionCount > 0 ? 0 : lhs.isEmpty ? 2 : 1)
            let r = (rhs.attentionCount > 0 ? 0 : rhs.isEmpty ? 2 : 1)
            return l < r
        }
    }

    /// 一台主机的一节,空的也返回。Mac 侧边栏每台服务器的下拉直接用它(看板用上面的 `sections`)。
    static func section(
        for host: SSHHost,
        workspaces: [Workspace],
        tasks: [TaskRecord],
        jobs: [JobRecord],
        snapshot: ProbeSnapshot?,
        now: Date
    ) -> HostSection {
        let hostWorkspaces = Set(workspaces.filter { $0.hostID == host.id }.map(\.id))
        let hostTasks = tasks
            .filter { $0.status.isActive && hostWorkspaces.contains($0.workspaceID) }
            .sorted { lhs, rhs in
                if lhs.status != rhs.status { return lhs.status == .waitingApproval }
                return lhs.updatedAt > rhs.updatedAt
            }
        let hostJobs = jobs
            .filter { hostWorkspaces.contains($0.workspaceID) && isWorthShowing($0, now: now) }
            .sorted { lhs, rhs in
                if lhs.state.isActive != rhs.state.isActive { return lhs.state.isActive }
                return lhs.startedAt > rhs.startedAt
            }
        let agents = (snapshot?.agents ?? []).sorted { lhs, rhs in
            rank(lhs.state) < rank(rhs.state)
        }
        let sessions = (snapshot?.sessions ?? []).sorted { lhs, rhs in
            (lhs.lastActivity ?? .distantPast) > (rhs.lastActivity ?? .distantPast)
        }
        return HostSection(
            host: host, tasks: hostTasks, agents: agents,
            jobs: hostJobs, sessions: sessions, snapshot: snapshot
        )
    }

    static func isWorthShowing(_ job: JobRecord, now: Date) -> Bool {
        switch job.state {
        case .running, .zombie, .unknown:
            return true
        case .finished:
            // 没有结束时间,用最后一次确认状态的时间近似。
            let reference = job.checkedAt ?? job.startedAt
            return now.timeIntervalSince(reference) < finishedJobWindow
        case .gone:
            return false
        }
    }

    private static func rank(_ state: ExternalAgentState) -> Int {
        switch state {
        case .waitingInput: return 0
        case .working: return 1
        case .idle: return 2
        case .unknown: return 3
        }
    }
}

// MARK: - 刷新

/// 看板的刷新状态。由看板页 `@StateObject` 持有(硬约束 5),随页面消失而停。
///
/// 每台主机一条 `RemoteProbe` 命令,多台并发,各自超时、各自失败:
/// 一台连不上不拖累别的,失败的那台保留上次已知的快照、只在节头标出「连不上」。
@MainActor
final class RunBoardModel: ObservableObject {
    enum HostRefresh: Equatable {
        case refreshing
        case failed(String)
    }

    /// 只记进行中与失败的;成功就移除(时间看快照里的 `checkedAt`)。
    @Published private(set) var refresh: [UUID: HostRefresh] = [:]
    @Published private(set) var killingJobID: String?

    /// 单台主机的总时限:建连 + 采集。`RemoteProbe` 自己的命令超时是 20 秒,
    /// 这里再兜一层,防止建连阶段卡住让「刷新中」转个不停。
    static let hostTimeout: Duration = .seconds(30)

    private let appState: AppState

    init(appState: AppState) {
        self.appState = appState
    }

    func isRefreshing(_ hostID: UUID) -> Bool { refresh[hostID] == .refreshing }

    /// 刷新一组主机,全部结束后返回(下拉刷新的转圈要等到这时才收)。
    func refresh(hostIDs: [UUID]) async {
        let targets = hostIDs.filter { refresh[$0] != .refreshing }
        guard !targets.isEmpty else { return }
        for id in targets { refresh[id] = .refreshing }

        await withTaskGroup(of: Void.self) { group in
            for hostID in targets {
                group.addTask { await self.refreshOne(hostID) }
            }
        }
    }

    private func refreshOne(_ hostID: UUID) async {
        let db = appState.database
        guard let host = db.host(id: hostID) else {
            refresh[hostID] = nil
            return
        }
        guard let secret = appState.hostSecret(for: host) else {
            refresh[hostID] = .failed("缺少凭据")
            return
        }
        let ssh = await appState.sshSessions.service(for: host, secret: secret)
        do {
            let snapshot = try await withThrowingTaskGroup(of: ProbeSnapshot.self) { group in
                group.addTask { try await RemoteProbe.fetch(ssh: ssh) }
                group.addTask {
                    try await Task.sleep(for: Self.hostTimeout)
                    throw SSHServiceError.connectionFailed("超时")
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else { throw CancellationError() }
                return first
            }
            db.recordProbe(snapshot, hostID: hostID)
            refresh[hostID] = nil
        } catch is CancellationError {
            // 页面走了,不算失败。
            refresh[hostID] = nil
        } catch {
            refresh[hostID] = .failed(Self.shortReason(error))
        }
    }

    /// 节头只有一行地方,只放一句短话;完整错误在服务器详情页连一次就能看到。
    static func shortReason(_ error: Error) -> String {
        let text = error.localizedDescription
        if text.count <= 40 { return text }
        return String(text.prefix(40)) + "…"
    }

    /// 终止一个 Job(整棵进程树),然后重采这台主机。
    func kill(_ job: JobRecord, hostID: UUID) async {
        let db = appState.database
        guard let host = db.host(id: hostID), let secret = appState.hostSecret(for: host) else { return }
        killingJobID = job.id
        defer { killingJobID = nil }
        let ssh = await appState.sshSessions.service(for: host, secret: secret)
        do {
            _ = try await ssh.run(JobTools.killScript(jobID: job.id), cwd: nil, timeout: 15)
        } catch {
            refresh[hostID] = .failed(Self.shortReason(error))
            return
        }
        await refresh(hostIDs: [hostID])
    }
}
