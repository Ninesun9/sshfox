import SwiftUI

/// 一个窗口:左侧主机与任务,中间标签栏 + 当前标签页的分屏,右侧备忘录 / 剪贴板 / 片段面板。
struct MainWindowView: View {
    @EnvironmentObject private var hosts: HostStore
    @EnvironmentObject private var db: AppDatabase
    @EnvironmentObject private var memos: MemoStore
    @StateObject private var workspace: TerminalWorkspace

    @State private var editingHost: HostEditorTarget?
    @State private var showsImport = false
    @State private var showsNewTask = false
    @State private var pendingHostDeletion: SSHHost?
    @State private var pendingTaskDeletion: TaskRecord?

    @State private var showsToolPanel = false
    @State private var toolPanelTab: ToolPanelTab = .memos
    @State private var memoHostOverride: UUID?

    init(hosts: HostStore) {
        _workspace = StateObject(wrappedValue: TerminalWorkspace(hosts: hosts))
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(
                workspace: workspace,
                onAddHost: { editingHost = .new },
                onEditHost: { editingHost = .existing($0.id) },
                onDeleteHost: { pendingHostDeletion = $0 },
                onImport: { showsImport = true },
                onShowMemos: { hostID in
                    memoHostOverride = hostID
                    toolPanelTab = .memos
                    showsToolPanel = true
                },
                onNewTask: { showsNewTask = true },
                onDeleteTask: { pendingTaskDeletion = $0 }
            )
            .navigationSplitViewColumnWidth(min: 200, ideal: 250, max: 360)
        } detail: {
            VStack(spacing: 0) {
                if !workspace.tabs.isEmpty {
                    TabStripView(workspace: workspace)
                }
                tabArea
            }
            .background(Color(nsColor: TerminalTheme.pageBackground))
            .inspector(isPresented: $showsToolPanel) {
                ToolPanelView(workspace: workspace, tab: $toolPanelTab, memoHostOverride: $memoHostOverride)
                    .inspectorColumnWidth(min: 260, ideal: 300, max: 460)
            }
        }
        .navigationTitle("SSHFox 终端")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showsToolPanel.toggle()
                } label: {
                    Label("备忘录与剪贴板", systemImage: "sidebar.right")
                }
                .help("备忘录 / 剪贴板 / 常用片段 (⌥⌘0)")
            }
        }
        .focusedSceneObject(workspace)
        .focusedSceneValue(\.toolPanel, ToolPanelControl(isShown: $showsToolPanel, tab: $toolPanelTab))
        .onAppear {
            // 第一个窗口打开时直接给一个本机终端,和 Terminal.app 一样不让人面对空白。
            if workspace.tabs.isEmpty { workspace.openLocalTab() }
        }
        .onDisappear { workspace.closeAll() }
        .sheet(item: $editingHost) { target in
            HostEditorView(target: target)
        }
        .sheet(isPresented: $showsImport) {
            SSHConfigImportView()
        }
        .sheet(isPresented: $showsNewTask) {
            NewTaskSheet { taskID in workspace.openTask(taskID) }
        }
        .confirmationDialog(
            "删除服务器「\(pendingHostDeletion?.name ?? "")」?",
            isPresented: Binding(
                get: { pendingHostDeletion != nil },
                set: { if !$0 { pendingHostDeletion = nil } }
            ),
            presenting: pendingHostDeletion
        ) { host in
            Button("删除", role: .destructive) {
                for (paneID, taskID) in workspace.taskPanes
                where db.workspace(id: db.tasks.first { $0.id == taskID }?.workspaceID)?.hostID == host.id {
                    workspace.closePane(paneID)
                }
                hosts.delete(id: host.id)
                memos.detachMemos(fromMissingHosts: Set(hosts.hosts.map(\.id)))
            }
        } message: { host in
            Text(hostDeletionMessage(host))
        }
        .confirmationDialog(
            "删除任务「\(pendingTaskDeletion.map(taskTitle) ?? "")」?",
            isPresented: Binding(
                get: { pendingTaskDeletion != nil },
                set: { if !$0 { pendingTaskDeletion = nil } }
            ),
            presenting: pendingTaskDeletion
        ) { task in
            Button("删除", role: .destructive) {
                workspace.closeTaskPanes(taskID: task.id)
                db.deleteTask(task)
            }
        } message: { _ in
            Text("对话记录会一并删除,不可恢复。服务器上的文件改动不受影响。")
        }
        .overlay(alignment: .bottom) {
            if let warning = hosts.storageWarning ?? memos.storageWarning {
                Text(warning)
                    .font(.callout)
                    .padding(10)
                    .background(.orange.opacity(0.9), in: RoundedRectangle(cornerRadius: 8))
                    .padding()
            }
        }
    }

    /// 所有标签页都留在视图层级里,只显示选中的那个。
    ///
    /// 不能只渲染选中的标签页:任务对话页离开层级时会 `detach()` 掉 AgentRuntime(那是 iPhone
    /// 上「返回列表即结束本次会话」的语义),切去终端看一眼回来,任务就停了。Mac 上切标签页
    /// 是常态,所以未选中的标签页隐藏而不销毁;终端窗格本来就由 `TerminalPane` 持有,不受影响。
    @ViewBuilder
    private var tabArea: some View {
        if workspace.tabs.isEmpty {
            ContentUnavailableView {
                Label("没有打开的终端", systemImage: "terminal")
            } description: {
                Text("⌘T 打开本机终端,点左侧服务器打开 SSH 终端,或新建一个 AI 任务。")
            } actions: {
                Button("新建本机终端") { workspace.openLocalTab() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ZStack {
                ForEach(workspace.tabs) { tab in
                    let isSelected = tab.id == workspace.selectedTabID
                    SplitTreeView(workspace: workspace, tab: tab, node: tab.layout)
                        .opacity(isSelected ? 1 : 0)
                        .allowsHitTesting(isSelected)
                        .accessibilityHidden(!isSelected)
                        .zIndex(isSelected ? 1 : 0)
                }
            }
        }
    }

    private func hostDeletionMessage(_ host: SSHHost) -> String {
        let (workspaces, tasks) = hosts.dependents(of: host.id)
        var parts = ["会同时从钥匙串删除保存的密码或私钥。"]
        if workspaces > 0 || tasks > 0 {
            parts.append("它的 \(workspaces) 个工作区、\(tasks) 个任务和对话记录会一并删除,不可恢复。")
        }
        parts.append("这台服务器的备忘会转为全局备忘。已打开的终端不受影响。")
        return parts.joined()
    }

    private func taskTitle(_ task: TaskRecord) -> String {
        task.title.isEmpty ? "新对话" : task.title
    }
}

// MARK: - 工具面板的菜单控制

struct ToolPanelControl {
    var isShown: Binding<Bool>
    var tab: Binding<ToolPanelTab>

    func show(_ target: ToolPanelTab) {
        if isShown.wrappedValue && tab.wrappedValue == target {
            isShown.wrappedValue = false
        } else {
            tab.wrappedValue = target
            isShown.wrappedValue = true
        }
    }
}

private struct ToolPanelKey: FocusedValueKey {
    typealias Value = ToolPanelControl
}

extension FocusedValues {
    var toolPanel: ToolPanelControl? {
        get { self[ToolPanelKey.self] }
        set { self[ToolPanelKey.self] = newValue }
    }
}

// MARK: - 侧边栏

private struct SidebarView: View {
    @EnvironmentObject private var hosts: HostStore
    @ObservedObject var workspace: TerminalWorkspace
    let onAddHost: () -> Void
    let onEditHost: (SSHHost) -> Void
    let onDeleteHost: (SSHHost) -> Void
    let onImport: () -> Void
    let onShowMemos: (UUID) -> Void
    let onNewTask: () -> Void
    let onDeleteTask: (TaskRecord) -> Void

    var body: some View {
        List {
            Section("本机") {
                Button {
                    workspace.openLocalTab()
                } label: {
                    Label("新建本机终端", systemImage: "macbook")
                }
                .buttonStyle(.plain)
            }

            Section("服务器") {
                if hosts.hosts.isEmpty {
                    Text("还没有服务器。点下方「＋」添加,或从 ~/.ssh/config 导入。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(hosts.hosts) { host in
                    HostRow(host: host, openCount: openCount(for: host.id))
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { workspace.openSSHTab(hostID: host.id) }
                        .contextMenu {
                            Button("在新标签页打开") { workspace.openSSHTab(hostID: host.id) }
                            Button("在右侧分屏打开") {
                                workspace.splitFocused(.horizontal, kind: .ssh(hostID: host.id, slot: 0))
                            }
                            Button("在下方分屏打开") {
                                workspace.splitFocused(.vertical, kind: .ssh(hostID: host.id, slot: 0))
                            }
                            Divider()
                            Button("备忘录…") { onShowMemos(host.id) }
                            Button("编辑…") { onEditHost(host) }
                            Button("删除…", role: .destructive) { onDeleteHost(host) }
                        }
                }
            }

            SidebarTaskSection(workspace: workspace, onNewTask: onNewTask, onDeleteTask: onDeleteTask)
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 4) {
                Button(action: onAddHost) {
                    Image(systemName: "plus")
                }
                .help("添加服务器")
                Button(action: onImport) {
                    Image(systemName: "square.and.arrow.down")
                }
                .help("从 ~/.ssh/config 导入")
                Spacer()
                Button(action: onNewTask) {
                    Image(systemName: "sparkles")
                }
                .help("新建 AI 任务")
            }
            .buttonStyle(.borderless)
            .padding(8)
        }
    }

    private func openCount(for hostID: UUID) -> Int {
        workspace.panes.values.filter { $0.kind.hostID == hostID }.count
    }
}

private struct HostRow: View {
    let host: SSHHost
    let openCount: Int

    var body: some View {
        HStack {
            Image(systemName: "server.rack")
                .foregroundStyle(openCount > 0 ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(host.name).lineLimit(1)
                Text("\(host.username)@\(host.hostname)\(host.port == 22 ? "" : ":\(host.port)")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if openCount > 0 {
                Text("\(openCount)")
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 5)
                    .background(.quaternary, in: Capsule())
            }
        }
        .help("双击打开终端;右键查看更多操作")
    }
}

// MARK: - 标签栏

private struct TabStripView: View {
    @ObservedObject var workspace: TerminalWorkspace

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 1) {
                ForEach(Array(workspace.tabs.enumerated()), id: \.element.id) { index, tab in
                    let isSelected = tab.id == workspace.selectedTabID
                    let paneCount = tab.layout.leaves.count
                    Group {
                        if let pane = workspace.panes[tab.focusedPaneID] {
                            TerminalTabLabel(pane: pane, paneCount: paneCount)
                        } else if let taskID = workspace.taskID(ofPane: tab.focusedPaneID) {
                            TaskTabLabel(taskID: taskID, paneCount: paneCount)
                        }
                    }
                    .modifier(TabChrome(
                        number: index + 1,
                        isSelected: isSelected,
                        onSelect: { workspace.select(tabID: tab.id) },
                        onClose: { workspace.closeTab(tab.id) }
                    ))
                }
                Button {
                    workspace.openLocalTab()
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.borderless)
                .help("新建本机终端 (⌘T)")
            }
            .padding(.horizontal, 6)
        }
        .frame(height: 32)
        .background(.bar)
    }
}

/// 标签的外壳:背景、关闭按钮、点击选中。终端与任务两种标签共用。
private struct TabChrome: ViewModifier {
    let number: Int
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    @State private var hovering = false

    func body(content: Content) -> some View {
        HStack(spacing: 6) {
            content
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
            }
            .buttonStyle(.borderless)
            .opacity(hovering || isSelected ? 1 : 0)
            .help("关闭标签页")
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? Color.primary.opacity(0.12) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering = $0 }
        .help(number <= 9 ? "⌘\(number)" : "")
    }
}

private struct TerminalTabLabel: View {
    /// 单独观察窗格,终端标题(OSC 0/2)变化时只重绘这一个标签。
    @ObservedObject var pane: TerminalPane
    let paneCount: Int

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: pane.kind.hostID == nil ? "terminal" : "server.rack")
                .font(.caption)
                .foregroundStyle(statusColor)
            Text(pane.displayTitle + (paneCount > 1 ? " · \(paneCount)" : ""))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 180, alignment: .leading)
        }
    }

    private var statusColor: Color {
        switch pane.status {
        case .starting: return .orange
        case .running: return pane.kind.hostID == nil ? .secondary : .green
        case .ended: return .red
        }
    }
}

private struct TaskTabLabel: View {
    @EnvironmentObject private var db: AppDatabase
    let taskID: UUID
    let paneCount: Int

    var body: some View {
        let task = db.tasks.first { $0.id == taskID }
        HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .font(.caption)
                .foregroundStyle(task?.status.color ?? .secondary)
            Text(((task?.title).flatMap { $0.isEmpty ? nil : $0 } ?? "新对话")
                 + (paneCount > 1 ? " · \(paneCount)" : ""))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 180, alignment: .leading)
            // 隐藏的标签页里有任务在等批准:不提示的话 AgentRuntime 会一直挂着,看起来像假死。
            if task?.status == .waitingApproval {
                Circle().fill(.orange).frame(width: 6, height: 6)
                    .help("等待你批准")
            }
        }
    }
}
