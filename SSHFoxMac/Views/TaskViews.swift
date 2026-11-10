import SwiftUI

// MARK: - 从任务页打开终端

/// 由主窗口注入:在本窗口的标签页里打开某个工作区的终端。
struct OpenWorkspaceTerminalAction {
    let handler: (_ hostID: UUID, _ workspaceID: UUID) -> Void
    func callAsFunction(hostID: UUID, workspaceID: UUID) { handler(hostID, workspaceID) }
}

private struct OpenWorkspaceTerminalKey: EnvironmentKey {
    static let defaultValue: OpenWorkspaceTerminalAction? = nil
}

extension EnvironmentValues {
    var openWorkspaceTerminal: OpenWorkspaceTerminalAction? {
        get { self[OpenWorkspaceTerminalKey.self] }
        set { self[OpenWorkspaceTerminalKey.self] = newValue }
    }
}

/// 共享的任务对话页(`TaskChatView`)菜单里有「打开终端」,在 iPhone 上弹出 `ConsoleView`。
/// Mac 上不在弹窗里塞一个终端,而是把它作为一个标签页打开——和其它终端一样能分屏、能留着。
/// 这个同名视图只做转发:出现即请求主窗口开标签页,然后关掉自己所在的 sheet。
struct ConsoleView: View {
    let host: SSHHost
    var workspace: Workspace?

    @Environment(\.openWorkspaceTerminal) private var openWorkspaceTerminal
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ProgressView()
            .padding(40)
            .onAppear {
                if let workspace {
                    openWorkspaceTerminal?(hostID: host.id, workspaceID: workspace.id)
                }
                dismiss()
            }
    }
}

// MARK: - 任务窗格

/// 分屏树里的一个任务窗格:直接用与 iPhone 共享的 `TaskChatView`。
///
/// 包一层 NavigationStack:对话页里的 Diff、Skills 是 `.sheet` + `NavigationStack`,
/// 标题菜单是 `.toolbar`——它们在 Mac 上挂到窗口工具栏。
struct TaskPaneView: View {
    @EnvironmentObject private var db: AppDatabase
    @ObservedObject var workspace: TerminalWorkspace
    let paneID: UUID
    let taskID: UUID
    let isFocused: Bool
    let showsFocusRing: Bool

    var body: some View {
        Group {
            if let task = db.tasks.first(where: { $0.id == taskID }) {
                NavigationStack {
                    TaskChatView(task: task)
                }
                .environment(\.openWorkspaceTerminal, OpenWorkspaceTerminalAction { hostID, workspaceID in
                    workspace.openWorkspaceTerminal(hostID: hostID, workspaceID: workspaceID)
                })
            } else {
                ContentUnavailableView("任务已删除", systemImage: "trash")
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        // 点一下任务窗格就算聚焦(终端靠键盘焦点,这里没有统一的焦点来源)。
        .simultaneousGesture(TapGesture().onEnded { workspace.paneDidFocus(paneID) })
        .overlay {
            if showsFocusRing && isFocused {
                Rectangle()
                    .strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - 侧边栏任务分区

struct SidebarTaskSection: View {
    @EnvironmentObject private var db: AppDatabase
    @ObservedObject var workspace: TerminalWorkspace
    let onNewTask: () -> Void
    let onDeleteTask: (TaskRecord) -> Void

    /// 需要处理的(等待批准 / 失败)排在最前,其余按最近活动。与 iPhone 任务页一致。
    private var sortedTasks: [TaskRecord] {
        db.tasks.sorted { a, b in
            let aUrgent = a.status == .waitingApproval || a.status == .failed
            let bUrgent = b.status == .waitingApproval || b.status == .failed
            if aUrgent != bUrgent { return aUrgent }
            return a.updatedAt > b.updatedAt
        }
    }

    var body: some View {
        Section {
            if db.modelConfigs.isEmpty {
                SettingsLink {
                    Label("先配置模型(设置 → 模型)", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
            }
            ForEach(sortedTasks) { task in
                TaskLocationRowView(task: task)
                    .contentShape(Rectangle())
                    .onTapGesture { workspace.openTask(task.id) }
                    .contextMenu {
                        Button("打开") { workspace.openTask(task.id) }
                        Button("在右侧分屏打开") { workspace.openTask(task.id, splitting: .horizontal) }
                        Divider()
                        Button("删除…", role: .destructive) { onDeleteTask(task) }
                    }
            }
            Button(action: onNewTask) {
                Label("新建任务", systemImage: "plus")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        } header: {
            Text("AI 任务")
        }
    }
}

/// 新建任务向导:与 iPhone 共用 `NewTaskFlowView`(选服务器 → 选/建工作区),
/// 建好之后在当前窗口开一个任务标签页。
struct NewTaskSheet: View {
    let onCreated: (UUID) -> Void

    var body: some View {
        NewTaskFlowView(onCreated: onCreated)
            .frame(width: 520, height: 560)
    }
}
