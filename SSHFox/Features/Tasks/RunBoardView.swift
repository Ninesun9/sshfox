import SwiftUI

/// 「运行中」看板(任务页顶部切换过来)。按服务器列出:AI 任务、外部 agent、后台 Job、tmux 会话。
///
/// 刷新时机(docs/CONTROL_PLANE.md §4,同硬约束 4c / 6c 的精神,**不轮询**):
/// 进入看板时只刷最近用过的主机、下拉刷全部、节头按钮刷单台、App 回到前台时刷一次。
/// 看板里点 AI 任务时怎么打开它。iPhone 上不设,走所在导航栈的 `NavigationLink`;
/// Mac 上看板是一个标签页,由主窗口注入「开成另一个标签页」。
struct RunBoardOpenTaskAction {
    let handler: (UUID) -> Void
    func callAsFunction(_ taskID: UUID) { handler(taskID) }
}

private struct RunBoardOpenTaskKey: EnvironmentKey {
    static let defaultValue: RunBoardOpenTaskAction? = nil
}

extension EnvironmentValues {
    var runBoardOpenTask: RunBoardOpenTaskAction? {
        get { self[RunBoardOpenTaskKey.self] }
        set { self[RunBoardOpenTaskKey.self] = newValue }
    }
}

struct RunBoardView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.runBoardOpenTask) private var openTask
    /// 状态必须在页面上用 @StateObject 持有(硬约束 5、4c):放进视图 @State 或当参数传,
    /// 刷新状态不会触发重绘,「刷新中」会卡住不动。
    @StateObject private var model: RunBoardModel
    @State private var resourcesOpen = false
    @State private var terminal: TerminalTarget?
    @State private var expandedAgents: Set<String> = []

    init(appState: AppState) {
        _model = StateObject(wrappedValue: RunBoardModel(appState: appState))
    }

    struct TerminalTarget: Identifiable {
        let host: SSHHost
        let sessionName: String
        var id: String { host.id.uuidString + "/" + sessionName }
    }

    private var sections: [RunBoard.HostSection] {
        RunBoard.sections(
            hosts: db.agentHosts, workspaces: db.workspaces, tasks: db.tasks,
            jobs: db.jobs, probes: db.probes, now: Date()
        )
    }

    var body: some View {
        List {
            Button { resourcesOpen = true } label: { Label("资源中心", systemImage: "cpu") }
                .sheet(isPresented: $resourcesOpen) { ResourceCenter() }
            // 嵌在 Mac 标签页里时没有下拉刷新这个手势,给一个显式的「全部刷新」。
            if openTask != nil, !db.agentHosts.isEmpty {
                Section {
                    Button {
                        Task { await model.refresh(hostIDs: db.agentHosts.map(\.id)) }
                    } label: {
                        Label("刷新全部服务器", systemImage: "arrow.clockwise")
                    }
                    .disabled(db.agentHosts.contains { model.isRefreshing($0.id) })
                }
            }
            if db.agentHosts.isEmpty {
                Section {
                    ContentUnavailableView(
                        "还没有服务器",
                        systemImage: "server.rack",
                        description: Text("先在「服务器」页添加一台,这里会列出它上面在跑的东西。")
                    )
                }
            } else if sections.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("还没有采集过", systemImage: "waveform.path.ecg")
                    } description: {
                        Text((openTask == nil ? "下拉刷新" : "点上面的「刷新全部服务器」")
                             + ",查看各台服务器上的后台 Job、tmux 会话,以及在 tmux 里运行的 Claude Code、Codex 等工具。")
                    }
                }
            }
            ForEach(sections) { section in
                hostSection(section)
            }
        }
        .refreshable {
            await model.refresh(hostIDs: db.agentHosts.map(\.id))
        }
        .task { await autoRefresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await autoRefresh() } }
        }
        .sheet(item: $terminal) { target in
            NavigationStack {
                ConsoleView(host: target.host, sessionName: target.sessionName)
            }
        }
    }

    private func autoRefresh() async {
        await model.refresh(hostIDs: RunBoard.autoRefreshHostIDs(
            hosts: db.agentHosts, workspaces: db.workspaces, tasks: db.tasks, now: Date()
        ))
    }

    // MARK: - 一台主机

    @ViewBuilder
    private func hostSection(_ section: RunBoard.HostSection) -> some View {
        Section {
            if section.isEmpty {
                Text("没有在跑的东西")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            ForEach(section.tasks) { task in
                if let openTask {
                    Button { openTask(task.id) } label: { TaskLocationRowView(task: task) }
                        .buttonStyle(.plain)
                } else {
                    NavigationLink(value: task.id) {
                        TaskLocationRowView(task: task)
                    }
                }
            }
            ForEach(section.agents) { agent in
                agentRow(agent, host: section.host)
            }
            ForEach(section.jobs) { job in
                JobRowView(job: job, isKilling: model.killingJobID == job.id) {
                    Task { await model.kill(job, hostID: section.host.id) }
                }
            }
            if !section.sessions.isEmpty {
                DisclosureGroup("tmux 会话 \(section.sessions.count) 个") {
                    ForEach(section.sessions) { session in
                        sessionRow(session, host: section.host)
                    }
                }
                .font(.subheadline)
            }
        } header: {
            hostHeader(section)
        } footer: {
            hostFooter(section)
        }
    }

    private func hostHeader(_ section: RunBoard.HostSection) -> some View {
        HStack(spacing: 6) {
            Text(section.host.name)
            if section.attentionCount > 0 {
                Text("\(section.attentionCount)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.caution))
            }
            Spacer()
            if model.isRefreshing(section.host.id) {
                ProgressView().controlSize(.small)
            } else {
                Button {
                    Task { await model.refresh(hostIDs: [section.host.id]) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("刷新 \(section.host.name)")
            }
        }
    }

    @ViewBuilder
    private func hostFooter(_ section: RunBoard.HostSection) -> some View {
        let refresh = model.refresh[section.host.id]
        if case .failed(let reason) = refresh {
            Text("连不上:\(reason)。下面是上次已知的状态。")
                .foregroundStyle(.red)
        } else if let snapshot = section.snapshot {
            Text(footerText(snapshot))
        } else {
            Text("还没采集过这台服务器;AI 任务是实时的。")
        }
    }

    private func footerText(_ snapshot: ProbeSnapshot) -> String {
        var parts = ["采集于 " + snapshot.checkedAt.formatted(.relative(presentation: .named).locale(.app))]
        if !snapshot.complete { parts.append("上次采集不完整,列表可能缺项") }
        if !snapshot.tmuxAvailable { parts.append("服务器上没有 tmux") }
        return parts.joined(separator: " · ")
    }

    // MARK: - 行

    private func agentRow(_ agent: ExternalAgentInfo, host: SSHHost) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "terminal")
                    .foregroundStyle(.secondary)
                Text(agent.kind.displayName)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                // 「看起来…」:状态是从屏幕文字猜的,不能写成事实(硬约束 5f)。
                Text(agent.state.displayName)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(tint(agent.state))
            }
            Text("tmux 会话 \(agent.sessionName) · 窗格 \(agent.paneIndex)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if expandedAgents.contains(agent.id), !agent.screenTail.isEmpty {
                Text(agent.screenTail.joined(separator: "\n"))
                    .font(.caption2.monospaced())
                    .lineLimit(nil)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(.secondarySystemBackground)))
                    .textSelection(.enabled)
            }
            HStack(spacing: 10) {
                if !agent.screenTail.isEmpty {
                    Button(expandedAgents.contains(agent.id) ? "收起屏幕" : "看屏幕") {
                        if expandedAgents.contains(agent.id) {
                            expandedAgents.remove(agent.id)
                        } else {
                            expandedAgents.insert(agent.id)
                        }
                    }
                }
                Button("在终端里接上") {
                    terminal = TerminalTarget(host: host, sessionName: agent.sessionName)
                }
            }
            .font(.caption.weight(.medium))
            .buttonStyle(.bordered)
        }
        .padding(.vertical, 3)
    }

    private func sessionRow(_ session: TmuxSessionInfo, host: SSHHost) -> some View {
        Button {
            terminal = TerminalTarget(host: host, sessionName: session.name)
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.name)
                        .font(.subheadline.monospaced())
                        .lineLimit(1)
                    Text(sessionDetail(session))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .foregroundStyle(.primary)
    }

    private func sessionDetail(_ session: TmuxSessionInfo) -> String {
        var parts = ["\(session.windows) 个窗口"]
        if session.attachedClients > 0 { parts.append("\(session.attachedClients) 处连着") }
        if let last = session.lastActivity {
            parts.append("活动于 " + last.formatted(.relative(presentation: .named).locale(.app)))
        }
        if session.isSSHFox { parts.append("SSHFox 开的") }
        return parts.joined(separator: " · ")
    }

    private func tint(_ state: ExternalAgentState) -> Color {
        switch state {
        case .waitingInput: return .caution
        case .working: return .blue
        case .idle, .unknown: return .secondary
        }
    }
}
