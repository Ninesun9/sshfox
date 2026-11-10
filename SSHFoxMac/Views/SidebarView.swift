import SwiftUI

/// 侧边栏的一行。选中状态由「当前聚焦的窗格」反推,而不是另存一份——
/// 切标签页、点分屏时侧边栏的高亮自然跟着走,不会出现两边对不上。
enum SidebarItem: Hashable {
    case local
    case host(UUID)
    case task(UUID)
}

/// 原生 macOS 侧边栏:系统 sidebar 列表样式、分组标题右侧放「＋」,行内只放一个状态点。
struct SidebarView: View {
    @EnvironmentObject private var hosts: HostStore
    @EnvironmentObject private var db: AppDatabase
    @ObservedObject var workspace: TerminalWorkspace

    let onAddHost: () -> Void
    let onEditHost: (SSHHost) -> Void
    let onDeleteHost: (SSHHost) -> Void
    let onImport: () -> Void
    let onShowMemos: (UUID) -> Void
    let onNewTask: () -> Void
    let onDeleteTask: (TaskRecord) -> Void

    var body: some View {
        List(selection: selection) {
            Section {
                Label {
                    Text("本机终端")
                } icon: {
                    Image(systemName: "macbook")
                }
                .badge(count(of: { $0.kind == .local }))
                .tag(SidebarItem.local)
                .contextMenu {
                    Button("在新标签页打开") { workspace.openLocalTab() }
                    Button("在右侧分屏打开") { workspace.splitFocused(.horizontal, kind: .local) }
                }
            }

            Section {
                if hosts.hosts.isEmpty {
                    emptyHint("添加一台服务器,或从 ~/.ssh/config 导入。")
                }
                ForEach(hosts.hosts) { host in
                    HostRow(host: host, panes: panes(of: host.id))
                        .tag(SidebarItem.host(host.id))
                        .contextMenu { hostMenu(host) }
                }
            } header: {
                SectionHeader(title: "服务器") {
                    Menu {
                        Button("添加服务器…", action: onAddHost)
                        Button("从 ~/.ssh/config 导入…", action: onImport)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("添加服务器")
                }
            }

            Section {
                if db.modelConfigs.isEmpty {
                    SettingsLink {
                        Label("先在设置里配置模型", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Color.caution)
                    }
                    .buttonStyle(.plain)
                }
                if db.tasks.isEmpty {
                    emptyHint("让 AI 在服务器上读代码、改文件、跑命令。每一步写入都要你批准。")
                }
                ForEach(sortedTasks) { task in
                    TaskRow(task: task)
                        .tag(SidebarItem.task(task.id))
                        .contextMenu {
                            Button("打开") { workspace.openTask(task.id) }
                            Button("在右侧分屏打开") { workspace.openTask(task.id, splitting: .horizontal) }
                            Divider()
                            Button("删除…", role: .destructive) { onDeleteTask(task) }
                        }
                }
            } header: {
                SectionHeader(title: "AI 任务") {
                    Button(action: onNewTask) { Image(systemName: "plus") }
                        .buttonStyle(.hoverIcon)
                        .help("新建 AI 任务")
                }
            }
        }
        .listStyle(.sidebar)
    }

    // MARK: - 选中

    /// get:当前聚焦窗格对应的行。set:单击某行 = 切到它已有的窗格,没有就新开。
    private var selection: Binding<SidebarItem?> {
        Binding(
            get: { currentItem },
            set: { item in
                guard let item else { return }
                switch item {
                case .local: workspace.focusOrOpenLocal()
                case .host(let id): workspace.focusOrOpenSSH(hostID: id)
                case .task(let id): workspace.openTask(id)
                }
            }
        )
    }

    private var currentItem: SidebarItem? {
        guard let tab = workspace.selectedTab else { return nil }
        if let taskID = workspace.taskID(ofPane: tab.focusedPaneID) { return .task(taskID) }
        guard let pane = workspace.panes[tab.focusedPaneID] else { return nil }
        switch pane.kind {
        case .local: return .local
        case .ssh(let hostID, _), .workspace(let hostID, _): return .host(hostID)
        }
    }

    // MARK: - 数据

    /// 需要处理的(等待批准 / 失败)排在最前,其余按最近活动。与 iPhone 任务页一致。
    private var sortedTasks: [TaskRecord] {
        db.tasks.sorted { a, b in
            let aUrgent = a.status == .waitingApproval || a.status == .failed
            let bUrgent = b.status == .waitingApproval || b.status == .failed
            if aUrgent != bUrgent { return aUrgent }
            return a.updatedAt > b.updatedAt
        }
    }

    private func panes(of hostID: UUID) -> [TerminalPane] {
        workspace.panes.values.filter { $0.kind.hostID == hostID }
    }

    private func count(of predicate: (TerminalPane) -> Bool) -> Int {
        workspace.panes.values.filter(predicate).count
    }

    // MARK: - 菜单

    @ViewBuilder
    private func hostMenu(_ host: SSHHost) -> some View {
        Button("在新标签页打开") { workspace.openSSHTab(hostID: host.id) }
        Button("在右侧分屏打开") {
            workspace.splitFocused(.horizontal, kind: .ssh(hostID: host.id, slot: 0))
        }
        Button("在下方分屏打开") {
            workspace.splitFocused(.vertical, kind: .ssh(hostID: host.id, slot: 0))
        }
        Divider()
        Button("备忘录") { onShowMemos(host.id) }
        Button("编辑…") { onEditHost(host) }
        Divider()
        Button("删除…", role: .destructive) { onDeleteHost(host) }
    }

    private func emptyHint(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .selectionDisabled()
    }
}

// MARK: - 分组标题

/// 分组标题:左边是系统样式的标题,右边一个小操作按钮(悬停分组时才显眼)。
private struct SectionHeader<Accessory: View>: View {
    let title: String
    @ViewBuilder let accessory: () -> Accessory
    @State private var hovering = false

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            accessory()
                .opacity(hovering ? 1 : 0.55)
        }
        .onHover { hovering = $0 }
    }
}

// MARK: - 行

private struct HostRow: View {
    let host: SSHHost
    let panes: [TerminalPane]

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(host.name)
                    .lineLimit(1)
                Text(address)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        } icon: {
            Image(systemName: "server.rack")
        }
        .badge(panes.count > 1 ? panes.count : 0)
        .overlay(alignment: .trailing) {
            if let color = statusColor, panes.count <= 1 {
                StatusDot(color: color)
                    .help(statusHelp)
            }
        }
        .help("单击打开或切到它的终端;右键查看更多")
    }

    private var address: String {
        "\(host.username)@\(host.hostname)" + (host.port == 22 ? "" : ":\(host.port)")
    }

    /// 汇总这台主机所有窗格的状态:有一个连着就算绿,全在连就橙,全断了才红。
    private var statusColor: Color? {
        guard !panes.isEmpty else { return nil }
        if panes.contains(where: { $0.status == .running }) { return .green }
        if panes.contains(where: { $0.status == .starting }) { return .orange }
        return .red
    }

    private var statusHelp: String {
        switch statusColor {
        case .some(.green): return "已连接"
        case .some(.orange): return "正在连接"
        default: return "连接已断开"
        }
    }
}

private struct TaskRow: View {
    @EnvironmentObject private var db: AppDatabase
    let task: TaskRecord

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(task.title.isEmpty ? "新对话" : task.title)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(task.updatedAt.formatted(.relative(presentation: .named)))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                HStack(spacing: 4) {
                    if task.status == .waitingApproval || task.status == .running || task.status == .failed {
                        Text(task.status.displayName)
                            .foregroundStyle(task.status.color)
                        Text("·").foregroundStyle(.tertiary)
                    }
                    Text(location)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.caption)
            }
        } icon: {
            Image(systemName: icon)
                .foregroundStyle(task.status == .paused || task.status == .completed
                                 ? Color.secondary : task.status.color)
        }
    }

    private var location: String {
        guard let workspace = db.workspace(id: task.workspaceID) else { return "工作区已删除" }
        let host = db.host(id: workspace.hostID)?.name ?? "未知服务器"
        return "\(host) · \(workspace.name)"
    }

    private var icon: String {
        switch task.status {
        case .running: return "sparkles"
        case .waitingApproval: return "hand.raised.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .completed: return "checkmark.circle"
        case .paused: return "bubble.left.and.text.bubble.right"
        }
    }
}
