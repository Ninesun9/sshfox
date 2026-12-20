import SwiftUI

/// 一个窗口:左侧主机与任务,中间标签栏 + 当前标签页的分屏,右侧目录树 / 缓存文件夹 / 剪贴板等三段面板。
struct MainWindowView: View {
    @EnvironmentObject private var hosts: HostStore
    @EnvironmentObject private var appState: AppState
    /// 文件管理窗口(SFTP)。和 iPhone 共用 `FileBrowserView`,这里只是开个 sheet。
    @State private var browsingFiles: FileBrowseTarget?
    @EnvironmentObject private var db: AppDatabase
    @EnvironmentObject private var memos: MemoStore
    @StateObject private var workspace: TerminalWorkspace

    @State private var editingHost: HostEditorTarget?
    @State private var showsImport = false
    @State private var showsNewTask = false
    @State private var pendingHostDeletion: SSHHost?
    @State private var pendingTaskDeletion: TaskRecord?

    /// 右侧面板默认展开(用户 2026-11-17 要求);顶栏按钮仍可收起。
    @State private var showsToolPanel = true
    @State private var deskTools = false
    private var panel: Binding<Bool> {
        if let tab = workspace.selectedTab, let id = workspace.taskID(ofPane: tab.focusedPaneID),
           DeskPage.find(id) != nil { return $deskTools }
        return $showsToolPanel
    }
    @State private var showsSidebar = true
    @State private var toolPanelTab: ToolPanelTab = .clipboard
    @State private var memoHostOverride: UUID?

    init(hosts: HostStore) {
        _workspace = StateObject(wrappedValue: TerminalWorkspace(hosts: hosts))
    }

    /// 布局:侧边栏 | 顶栏 + 标签页内容 | 右侧面板,三栏都顶到窗口上沿。
    ///
    /// 不用 `NavigationSplitView` + 窗口工具栏:系统侧边栏是半透明材质(透出桌面,
    /// 和终端底色对不上),工具栏按钮在新系统上是大号玻璃胶囊,和标签栏各占一行,
    /// 顶部白白多出一条。自己排三栏,顶栏高度取系统标题栏的高度,红绿灯正好落在侧边栏顶上。
    var body: some View {
        GeometryReader { proxy in
            let barHeight = max(proxy.safeAreaInsets.top, MacStyle.minimumBarHeight)
            HStack(spacing: 0) {
                if showsSidebar {
                    SidebarView(
                        workspace: workspace,
                        barHeight: barHeight,
                        onToggleSidebar: toggleSidebar,
                        onAddHost: { editingHost = .new },
                        onEditHost: { editingHost = .existing($0.id) },
                        onDeleteHost: { pendingHostDeletion = $0 },
                        onImport: { showsImport = true },
                        onShowMemos: { hostID in
                            memoHostOverride = hostID
                            toolPanelTab = .memos
                            panel.wrappedValue = true
                        },
                        onBrowseFiles: { host, start in
                            browsingFiles = FileBrowseTarget(host: host, start: start)
                        },
                        onNewTask: { showsNewTask = true },
                        onDeleteTask: { pendingTaskDeletion = $0 }
                    )
                    .frame(width: MacStyle.sidebarWidth)
                    .transition(.move(edge: .leading))
                    Hairline(axis: .vertical)
                }

                VStack(spacing: 0) {
                    TabBarView(
                        workspace: workspace,
                        height: barHeight,
                        leadingInset: showsSidebar ? 0 : MacStyle.trafficLightWidth,
                        showsSidebar: showsSidebar,
                        showsToolPanel: panel.wrappedValue,
                        onToggleSidebar: toggleSidebar,
                        onToggleToolPanel: { withAnimation(.easeOut(duration: 0.18)) { panel.wrappedValue.toggle() } },
                        onNewTask: { showsNewTask = true }
                    )
                    Hairline()
                    tabArea
                }
                .frame(maxWidth: .infinity)
                .background(Palette.canvas)

                if panel.wrappedValue {
                    Hairline(axis: .vertical)
                    ToolPanelView(
                        workspace: workspace,
                        tab: $toolPanelTab,
                        memoHostOverride: $memoHostOverride,
                        headerHeight: barHeight,
                        onBrowseFiles: { host, start in
                            browsingFiles = FileBrowseTarget(host: host, start: start)
                        }
                    )
                    .frame(width: MacStyle.toolPanelWidth)
                    .transition(.move(edge: .trailing))
                }
            }
            .ignoresSafeArea()
        }
        .background(Palette.chrome)
        .foregroundStyle(Palette.textPrimary)
        .tint(Color.accentColor)
        // 标题栏隐藏了,但标题仍用于「窗口」菜单与调度中心。
        .navigationTitle(windowTitle.title)
        .focusedSceneObject(workspace)
        .focusedSceneValue(\.toolPanel, ToolPanelControl(
            isShown: panel, tab: $toolPanelTab, isSidebarShown: $showsSidebar
        ))
        .onAppear {
            // 首屏直接输入任务，终端仍可从节点或标签栏打开。
            if workspace.tabs.isEmpty { workspace.openTask(DeskPage.chat.id) }
        }
        .onDisappear { workspace.closeAll() }
        .sheet(item: $editingHost) { target in
            HostEditorView(target: target)
        }
        .sheet(item: $browsingFiles) { target in
            NavigationStack {
                FileBrowserView(host: target.host, appState: appState, start: target.start)
            }
            .frame(minWidth: 640, idealWidth: 720, minHeight: 520, idealHeight: 640)
        }
        .sheet(isPresented: $showsImport) {
            SSHConfigImportView()
        }
        .sheet(isPresented: $showsNewTask) {
            NewTaskSheet(isPresented: $showsNewTask) { taskID in workspace.openTask(taskID) }
        }
        // 别处要求打开某个任务(目前是点了任务通知):开成标签页,已开着就切过去。
        // Mac 没有底部标签页,`selectedTab` 在这里没有意义,只消费 pendingTaskID。
        // onAppear 那次是给「从通知冷启动」的:请求可能在窗口建出来之前就到了。
        .onChange(of: appState.pendingTaskID) { _, taskID in consumePendingTask(taskID) }
        .onAppear { consumePendingTask(appState.pendingTaskID) }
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
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.orange.opacity(0.92), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
                    .padding()
            }
        }
    }

    /// 所有标签页都留在视图层级里,只显示选中的那个。
    ///
    /// 当初这么做是因为任务对话页离开层级会停掉 AgentRuntime。任务改由 `TaskRunHub` 托管后
    /// 那个理由已经不在了,但叠放仍然保留:切回标签页时滚动位置、输入框草稿、附件状态都还在,
    /// 而且隐藏标签页里等审批的任务要在标签上亮橙点。终端窗格本来就由 `TerminalPane` 持有,不受影响。
    @ViewBuilder
    private var tabArea: some View {
        if workspace.tabs.isEmpty {
            EmptyWorkspaceView(
                onLocal: { workspace.openLocalTab() },
                onNewTask: { showsNewTask = true }
            )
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

    /// 标题栏文字:随当前聚焦的窗格变化。
    private var windowTitle: (title: String, subtitle: String) {
        guard let tab = workspace.selectedTab else { return ("SSHFox", "") }
        if let custom = tab.customTitle { return (custom, "") }
        if let taskID = workspace.taskID(ofPane: tab.focusedPaneID) {
            if let page = DeskPage.find(taskID) { return (page.rawValue, "SSHFox") }
            if taskID == CoordinatorState.id { return (db.coordinator.displayName, "全部任务") }
            if taskID == RunBoard.paneID { return ("运行中", "各台服务器的最后已知状态") }
            guard let task = db.tasks.first(where: { $0.id == taskID }) else { return ("AI 任务", "") }
            let ws = db.workspace(id: task.workspaceID)
            let host = ws.flatMap { db.host(id: $0.hostID) }
            return (task.title.isEmpty ? "新对话" : task.title,
                    [host?.name, ws?.remotePath].compactMap { $0 }.joined(separator: " · "))
        }
        guard let pane = workspace.panes[tab.focusedPaneID] else { return ("SSHFox", "") }
        guard let hostID = pane.kind.hostID, hostID != SSHHost.localID, let host = hosts.host(id: hostID) else {
            return (pane.displayTitle, "本机")
        }
        return (pane.displayTitle, "\(host.username)@\(host.hostname)")
    }

    private func toggleSidebar() {
        withAnimation(.easeOut(duration: 0.18)) { showsSidebar.toggle() }
    }

    private func consumePendingTask(_ taskID: UUID?) {
        guard let taskID else { return }
        appState.pendingTaskID = nil
        guard db.tasks.contains(where: { $0.id == taskID }) else { return }
        workspace.openTask(taskID)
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
    var isSidebarShown: Binding<Bool>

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

// MARK: - 空白页

/// 一个标签页都没有时:两个大按钮,而不是一行说明文字。
private struct EmptyWorkspaceView: View {
    let onLocal: () -> Void
    let onNewTask: () -> Void

    var body: some View {
        VStack(spacing: 22) {
            VStack(spacing: 6) {
                Text("没有打开的会话")
                    .font(.system(size: 18, weight: .semibold))
                Text("从左侧选择一台服务器,或者从这里开始")
                    .font(.callout)
                    .foregroundStyle(Palette.textSecondary)
            }
            HStack(spacing: 12) {
                EmptyActionCard(symbol: "terminal", color: Palette.hostColors[0],
                                title: "本机终端", shortcut: "⌘T", action: onLocal)
                EmptyActionCard(symbol: "sparkles", color: Palette.hostColors[2],
                                title: "AI 任务", shortcut: nil, action: onNewTask)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.canvas)
    }
}

private struct EmptyActionCard: View {
    let symbol: String
    let color: Color
    let title: String
    let shortcut: String?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 14) {
                IconTile(symbol: symbol, color: color, size: 30)
                HStack {
                    Text(title).font(.system(size: 13, weight: .medium))
                    Spacer()
                    if let shortcut {
                        Text(shortcut)
                            .font(.system(size: 11, design: .rounded))
                            .foregroundStyle(Palette.textTertiary)
                    }
                }
            }
            .padding(14)
            .frame(width: 168)
            .background(hovering ? Palette.raised : Palette.chrome,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.hairline))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// 文件管理 sheet 的目标。
private struct FileBrowseTarget: Identifiable {
    let id = UUID()
    let host: SSHHost
    let start: FileBrowserModel.Start
}
