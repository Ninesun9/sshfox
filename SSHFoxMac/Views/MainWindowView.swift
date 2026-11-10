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
                    TabBarView(workspace: workspace)
                }
                tabArea
            }
            .background(Color(nsColor: TerminalTheme.background))
            .inspector(isPresented: $showsToolPanel) {
                ToolPanelView(workspace: workspace, tab: $toolPanelTab, memoHostOverride: $memoHostOverride)
                    .inspectorColumnWidth(min: 260, ideal: 300, max: 460)
            }
        }
        // 标题栏显示当前窗格:标题是名字,副标题是它在哪(user@host、服务器 · 工作区)。
        .navigationTitle(windowTitle.title)
        .navigationSubtitle(windowTitle.subtitle)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Button("本机终端") { workspace.openLocalTab() }
                    if !hosts.hosts.isEmpty {
                        Section("服务器") {
                            ForEach(hosts.hosts) { host in
                                Button(host.name) { workspace.openSSHTab(hostID: host.id) }
                            }
                        }
                    }
                    Divider()
                    Button("AI 任务…") { showsNewTask = true }
                } label: {
                    Label("新建", systemImage: "plus")
                } primaryAction: {
                    workspace.openLocalTab()
                }
                .help("新建本机终端;点箭头选择服务器或 AI 任务")

                Button {
                    workspace.splitFocused(.horizontal)
                } label: {
                    Label("向右分屏", systemImage: "rectangle.split.2x1")
                }
                .help("向右分屏 (⌘D)")

                Button {
                    workspace.splitFocused(.vertical)
                } label: {
                    Label("向下分屏", systemImage: "rectangle.split.1x2")
                }
                .help("向下分屏 (⇧⌘D)")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showsToolPanel.toggle()
                } label: {
                    Label("备忘录与剪贴板", systemImage: "sidebar.trailing")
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
            .background(Color(nsColor: .windowBackgroundColor))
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
        if let taskID = workspace.taskID(ofPane: tab.focusedPaneID) {
            guard let task = db.tasks.first(where: { $0.id == taskID }) else { return ("AI 任务", "") }
            let ws = db.workspace(id: task.workspaceID)
            let host = ws.flatMap { db.host(id: $0.hostID) }
            return (task.title.isEmpty ? "新对话" : task.title,
                    [host?.name, ws?.remotePath].compactMap { $0 }.joined(separator: " · "))
        }
        guard let pane = workspace.panes[tab.focusedPaneID] else { return ("SSHFox", "") }
        guard let hostID = pane.kind.hostID, let host = hosts.host(id: hostID) else {
            return (pane.displayTitle, "本机")
        }
        return (pane.displayTitle, "\(host.username)@\(host.hostname)")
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
