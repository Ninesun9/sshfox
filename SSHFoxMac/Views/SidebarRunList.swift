import SwiftUI

/// 服务器行右侧的展开箭头。
struct DisclosureChevron: View {
    let isExpanded: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Palette.textTertiary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isExpanded ? "收起" : "展开:这台机器上在运行的东西")
    }
}

/// 侧边栏里一台服务器展开后的「正在运行」列表:AI 任务(实时)+ 看板的最后已知快照
/// (后台 Job、tmux 会话、外部 agent)。数据来源与「运行中」看板完全相同(`RunBoard.section`),
/// 这里只是换个地方、换个密度显示。
///
/// 刷新规则同看板(硬约束 5h):**不轮询**。展开时如果快照缺失或超过一分钟才刷这一台——
/// 展开本身就是「我要看这台在跑什么」;此外只有行尾的刷新按钮。收起即销毁,刷新状态随之丢弃。
struct HostRunList: View {
    @EnvironmentObject private var db: AppDatabase
    @ObservedObject var workspace: TerminalWorkspace
    let host: SSHHost
    @StateObject private var model: RunBoardModel

    static let refreshOnExpandAfter: TimeInterval = 60

    init(appState: AppState, host: SSHHost, workspace: TerminalWorkspace) {
        self.host = host
        self.workspace = workspace
        _model = StateObject(wrappedValue: RunBoardModel(appState: appState))
    }

    private var section: RunBoard.HostSection {
        RunBoard.section(
            for: host, workspaces: db.workspaces, tasks: db.tasks,
            jobs: db.jobs, snapshot: db.probes[host.id], now: Date()
        )
    }

    var body: some View {
        let section = section
        let openHere = workspace.openTmuxSessionNames(hostID: host.id)
        VStack(alignment: .leading, spacing: 1) {
            ForEach(section.tasks) { task in
                RunListRow(
                    symbol: task.status == .waitingApproval ? "hand.raised.fill" : "sparkles",
                    tint: task.status.color,
                    title: task.title.isEmpty ? "新对话" : task.title,
                    detail: task.status.displayName
                ) { workspace.openTask(task.id) }
                .help("AI 任务 · 单击打开")
            }
            ForEach(section.agents) { agent in
                RunListRow(
                    symbol: "terminal.fill",
                    tint: agent.state == .waitingInput ? Color.caution : Palette.textSecondary,
                    title: agent.kind.displayName,
                    // 状态是从屏幕末尾文字猜的,文案里的「看起来」不能去掉(硬约束 5f)。
                    detail: agent.state.displayName
                ) { workspace.openTmuxSession(hostID: host.id, session: agent.sessionName) }
                .help("在 tmux 会话「\(agent.sessionName)」里 · 单击在终端里接上")
            }
            ForEach(section.jobs) { job in
                RunListRow(
                    symbol: "gearshape.2",
                    tint: job.didFail ? Color.red : (job.state.isActive ? Color.green : Palette.textTertiary),
                    title: job.command,
                    detail: job.didFail ? "失败(退出码 \(job.exitCode ?? -1))" : job.state.displayName
                ) { workspace.openRunBoard() }
                .help("后台 Job · 单击打开「运行中」查看日志")
            }
            ForEach(section.sessions.filter { session in
                // 外部 agent 已经按会话列过了,同一个会话不再重复一行;
                // 本窗口里正开着的终端窗格(自己的 tmux 会话)也不列——那是眼前的窗格,不是「在跑的东西」。
                !section.agents.contains { $0.sessionName == session.name }
                    && !openHere.contains(session.name)
            }) { session in
                RunListRow(
                    symbol: "rectangle.split.3x1",
                    tint: Palette.textSecondary,
                    title: session.name,
                    detail: session.attachedClients > 0 ? "有人连着" : "\(session.windows) 个窗口"
                ) { workspace.openTmuxSession(hostID: host.id, session: session.name) }
                .help("tmux 会话 · 单击在终端里接上")
            }
            if section.isEmpty {
                Text(section.snapshot == nil && !model.isRefreshing(host.id) ? "还没采集过" : "没有在运行的")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.textTertiary)
                    .padding(.leading, 26)
                    .padding(.vertical, 3)
            }
            footer(section)
        }
        .padding(.leading, 18)
        .padding(.bottom, 4)
        .task { await refreshIfStale() }
    }

    private func footer(_ section: RunBoard.HostSection) -> some View {
        HStack(spacing: 4) {
            Group {
                if model.isRefreshing(host.id) {
                    Text("正在采集…")
                } else if case .failed(let reason) = model.refresh[host.id] {
                    Text("连不上:\(reason)").foregroundStyle(Color.caution)
                } else if let checked = section.snapshot?.checkedAt {
                    Text("采集于 \(checked.formatted(.relative(presentation: .named).locale(.app)))")
                } else {
                    Text("Job / tmux 未采集")
                }
            }
            .font(.system(size: 10))
            .foregroundStyle(Palette.textTertiary)
            .lineLimit(1)
            Spacer(minLength: 4)
            if model.isRefreshing(host.id) {
                ProgressView().controlSize(.mini)
            } else {
                Button {
                    Task { await model.refresh(hostIDs: [host.id]) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(HoverIconButtonStyle(size: 18))
                .help("重新采集这台机器上的 Job、tmux 会话与外部 agent")
            }
        }
        .padding(.leading, 26)
        .padding(.trailing, 4)
        .padding(.top, 2)
    }

    private func refreshIfStale() async {
        if let checked = db.probes[host.id]?.checkedAt,
           Date().timeIntervalSince(checked) < Self.refreshOnExpandAfter {
            return
        }
        await model.refresh(hostIDs: [host.id])
    }
}

private struct RunListRow: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 18)
            Text(title)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Text(detail)
                .font(.system(size: 10))
                .foregroundStyle(Palette.textTertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(hovering ? Palette.hover : .clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .onHover { hovering = $0 }
    }
}
