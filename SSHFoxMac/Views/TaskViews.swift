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

/// 由主窗口注入:在本窗口的标签页里接上某台服务器上已有的 tmux 会话(「运行中」看板)。
struct OpenTmuxSessionAction {
    let handler: (_ hostID: UUID, _ session: String) -> Void
    func callAsFunction(hostID: UUID, session: String) { handler(hostID, session) }
}

private struct OpenTmuxSessionKey: EnvironmentKey {
    static let defaultValue: OpenTmuxSessionAction? = nil
}

extension EnvironmentValues {
    var openWorkspaceTerminal: OpenWorkspaceTerminalAction? {
        get { self[OpenWorkspaceTerminalKey.self] }
        set { self[OpenWorkspaceTerminalKey.self] = newValue }
    }
    var openTmuxSession: OpenTmuxSessionAction? {
        get { self[OpenTmuxSessionKey.self] }
        set { self[OpenTmuxSessionKey.self] = newValue }
    }
}

/// 共享的任务对话页(`TaskChatView`)菜单里有「打开终端」,在 iPhone 上弹出 `ConsoleView`。
/// Mac 上不在弹窗里塞一个终端,而是把它作为一个标签页打开——和其它终端一样能分屏、能留着。
/// 这个同名视图只做转发:出现即请求主窗口开标签页,然后关掉自己所在的 sheet。
struct ConsoleView: View {
    let host: SSHHost
    var workspace: Workspace?
    /// 「运行中」看板里「在终端里接上」:接已有的 tmux 会话。
    var sessionName: String? = nil

    @Environment(\.openWorkspaceTerminal) private var openWorkspaceTerminal
    @Environment(\.openTmuxSession) private var openTmuxSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ProgressView()
            .padding(40)
            .onAppear {
                if let sessionName {
                    openTmuxSession?(hostID: host.id, session: sessionName)
                } else if let workspace {
                    openWorkspaceTerminal?(hostID: host.id, workspaceID: workspace.id)
                }
                dismiss()
            }
    }
}

// MARK: - 任务窗格

/// 分屏树里的一个任务窗格:直接用与 iPhone 共享的 `TaskChatView`。
///
/// 顶部的工作区菜单与 Skills / Diff 按钮由 `taskChatChrome` 的 Mac 实现放在窗格自己的头部栏里,
/// 不进窗口工具栏(见 `SSHFoxMac/Compat/TaskChatChrome+Mac.swift`)。
struct TaskPaneView: View {
    @EnvironmentObject private var db: AppDatabase
    @EnvironmentObject private var appState: AppState
    @ObservedObject var workspace: TerminalWorkspace
    let paneID: UUID
    let taskID: UUID
    let isFocused: Bool
    let isSplit: Bool

    var body: some View {
        Group {
            if let page = DeskPage.find(taskID) {
                DeskView(page: page, workspace: workspace)
                    .environment(\.colorScheme, .dark)
            } else if taskID == CoordinatorState.id {
                NavigationStack { CoordinatorView() }
            } else if taskID == RunBoard.paneID {
                NavigationStack {
                    RunBoardView(appState: appState)
                        .environment(\.runBoardOpenTask, RunBoardOpenTaskAction { workspace.openTask($0) })
                        .taskChatChrome(
                            titleMenu: { Text("运行中").font(.headline) },
                            trailing: { EmptyView() }
                        )
                }
                .environment(\.openTmuxSession, OpenTmuxSessionAction { hostID, session in
                    workspace.openTmuxSession(hostID: hostID, session: session)
                })
            } else if let task = db.tasks.first(where: { $0.id == taskID }) {
                NavigationStack {
                    VStack(spacing: 0) {
                        if let target = task.lockedConnection {
                            HStack {
                                Image(systemName: "lock.fill").foregroundStyle(.mint)
                                Text(target.name).fontWeight(.medium)
                                Text(target.username + "@" + target.hostname + ":" + String(target.port))
                                    .foregroundStyle(.secondary).lineLimit(1)
                                Spacer()
                                Button("新对话") { workspace.openTask(DeskPage.chat.id) }
                            }.font(.caption).padding(.horizontal, 14).padding(.vertical, 7).background(Palette.chrome)
                        }
                        TaskChatView(task: task)
                    }
                }
                .environment(\.openWorkspaceTerminal, OpenWorkspaceTerminalAction { hostID, workspaceID in
                    workspace.openWorkspaceTerminal(hostID: hostID, workspaceID: workspaceID)
                })
            } else {
                ContentUnavailableView("任务已删除", systemImage: "trash")
            }
        }
        .background(Palette.canvas)
        // 点一下任务窗格就算聚焦(终端靠键盘焦点,这里没有统一的焦点来源)。
        .simultaneousGesture(TapGesture().onEnded { workspace.paneDidFocus(paneID) })
        // 与终端窗格同一套焦点提示:分屏时非当前窗格轻微压暗。
        .overlay {
            if isSplit && !isFocused {
                Color.black.opacity(0.07).allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.12), value: isFocused)
    }
}

/// 新建任务向导:与 iPhone 共用 `NewTaskFlowView`(选服务器 → 选/建工作区),
/// 建好之后在当前窗口开一个任务标签页。
struct NewTaskSheet: View {
    @Binding var isPresented: Bool
    let onCreated: (UUID) -> Void

    var body: some View {
        // 关闭由这里直接改 sheet 状态,不靠工具栏里的 `dismiss`(见 `NewTaskFlowView.onCancel`)。
        NewTaskFlowView(
            onCreated: { taskID in
                isPresented = false
                onCreated(taskID)
            },
            onCancel: { isPresented = false }
        )
        .frame(width: 520, height: 560)
        .onExitCommand { isPresented = false }
    }
}
