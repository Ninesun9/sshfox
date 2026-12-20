import SwiftUI

/// 顶栏:与红绿灯同一行,左边是标签,右边是新建 / 分屏 / 面板开关。
///
/// 标签是「胶囊」而不是 Safari 那种铺满等宽:选中的抬起一档(`Palette.raised`),其余平铺在外壳上;
/// 关闭按钮在标签右侧、悬停才出现。顶栏的空白处可以拖动窗口(标题栏已隐藏)。
struct TabBarView: View {
    @EnvironmentObject private var hosts: HostStore
    @ObservedObject var workspace: TerminalWorkspace
    @State private var searching = false
    let height: CGFloat
    /// 侧边栏收起时,给左上角的红绿灯让出位置。
    let leadingInset: CGFloat
    let showsSidebar: Bool
    let showsToolPanel: Bool
    let onToggleSidebar: () -> Void
    let onToggleToolPanel: () -> Void
    let onNewTask: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if !showsSidebar {
                Button(action: onToggleSidebar) { Image(systemName: "sidebar.left") }
                    .buttonStyle(HoverIconButtonStyle(size: 26))
                    .help("显示侧边栏 (⌃⌘S)")
            }

            HStack(spacing: 4) {
                ForEach(Array(workspace.tabs.enumerated()), id: \.element.id) { index, tab in
                    TabItemView(
                        workspace: workspace,
                        tab: tab,
                        number: index + 1,
                        isSelected: tab.id == workspace.selectedTabID,
                        height: height - 10
                    )
                }
            }

            newMenu

            // 空白处:拖动窗口、双击缩放。
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .windowDragArea()

            HStack(spacing: 2) {
                Button { searching = true } label: {
                    Image(systemName: "magnifyingglass")
                }
                .help("查找当前终端输出 (⌘F)")
                .keyboardShortcut("f", modifiers: .command)
                .disabled(workspace.focusedPane == nil)
                .sheet(isPresented: $searching) {
                    if let pane = workspace.focusedPane {
                        TerminalSearchView(terminal: pane.container.terminal)
                            .frame(width: 620, height: 440)
                    }
                }
                Button { workspace.splitFocused(.horizontal) } label: {
                    Image(systemName: "rectangle.split.2x1")
                }
                .help("向右分屏 (⌘D)")
                Button { workspace.splitFocused(.vertical) } label: {
                    Image(systemName: "rectangle.split.1x2")
                }
                .help("向下分屏 (⇧⌘D)")
                Hairline(axis: .vertical).frame(height: 14).padding(.horizontal, 4)
                Button(action: onToggleToolPanel) {
                    Image(systemName: "sidebar.right")
                        .foregroundStyle(showsToolPanel ? Color.accentColor : Palette.textSecondary)
                }
                .help("备忘录 / 剪贴板 / 常用片段 (⌥⌘0)")
            }
            .buttonStyle(HoverIconButtonStyle(size: 26))
            .disabled(workspace.tabs.isEmpty)
        }
        .padding(.leading, 8 + leadingInset)
        .padding(.trailing, 8)
        .frame(height: height)
        .background(Palette.chrome)
    }

    /// 「＋」:单击开本机终端,长按 / 点箭头选服务器或 AI 任务。
    private var newMenu: some View {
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
            Button("AI 任务…", action: onNewTask)
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Palette.textSecondary)
        } primaryAction: {
            workspace.openLocalTab()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 26, height: 26)
        .fixedSize()
        .help("新建本机终端 (⌘T);长按选择服务器或 AI 任务")
    }
}

private struct TabItemView: View {
    @ObservedObject var workspace: TerminalWorkspace
    let tab: TerminalTab
    let number: Int
    let isSelected: Bool
    let height: CGFloat

    @State private var hovering = false
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    private var isRenaming: Bool { workspace.renamingTabID == tab.id }

    var body: some View {
        HStack(spacing: 6) {
            if isRenaming {
                renameField
            } else {
                label
            }
            Spacer(minLength: 2)
            if tab.layout.leaves.count > 1 {
                Text("\(tab.layout.leaves.count)")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(Palette.textSecondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .help("这个标签页里有 \(tab.layout.leaves.count) 个分屏")
            }
            Button {
                workspace.closeTab(tab.id)
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(HoverIconButtonStyle(size: 16))
            .opacity(hovering || isSelected ? 1 : 0)
            .help("关闭标签页")
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .frame(minWidth: 96, idealWidth: 180, maxWidth: 200)
        .frame(height: height)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isSelected ? Palette.raised : (hovering ? Palette.hover : .clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isSelected ? Color.white.opacity(0.06) : .clear)
        )
        .contentShape(Rectangle())
        // 单击立即切换;双击改名用并行手势,单击不用等双击判定超时。
        .onTapGesture { workspace.select(tabID: tab.id) }
        .simultaneousGesture(TapGesture(count: 2).onEnded { beginRename() })
        .onHover { hovering = $0 }
        .help(number <= 9 ? "⌘\(number)" : "")
        .contextMenu {
            Button("向右分屏") {
                workspace.select(tabID: tab.id)
                workspace.splitFocused(.horizontal)
            }
            Button("向下分屏") {
                workspace.select(tabID: tab.id)
                workspace.splitFocused(.vertical)
            }
            Divider()
            Button("重命名…") { beginRename() }
            if tab.customTitle != nil {
                Button("恢复默认名称") { workspace.renameTab(tab.id, to: nil) }
            }
            Divider()
            Button("关闭标签页") { workspace.closeTab(tab.id) }
            Button("关闭其他标签页") { workspace.closeOtherTabs(keeping: tab.id) }
                .disabled(workspace.tabs.count < 2)
        }
    }

    @ViewBuilder
    private var label: some View {
        if let pane = workspace.panes[tab.focusedPaneID] {
            TerminalTabLabel(pane: pane, customTitle: tab.customTitle, isSelected: isSelected)
        } else if let taskID = workspace.taskID(ofPane: tab.focusedPaneID) {
            TaskTabLabel(taskID: taskID, customTitle: tab.customTitle, isSelected: isSelected)
        }
    }

    /// 内联编辑:回车确认,Esc 取消,点别处(失去焦点)也算确认——和 Finder 改名一致。
    private var renameField: some View {
        TextField("标签页名称", text: $draft)
            .textFieldStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .focused($fieldFocused)
            .onSubmit(commitRename)
            .onExitCommand { workspace.renamingTabID = nil }
            .onChange(of: fieldFocused) { _, focused in
                if !focused && isRenaming { commitRename() }
            }
            .onAppear {
                draft = tab.customTitle ?? currentTitle
                DispatchQueue.main.async { fieldFocused = true }
            }
    }

    private var currentTitle: String {
        workspace.panes[tab.focusedPaneID]?.displayTitle ?? ""
    }

    private func beginRename() {
        workspace.select(tabID: tab.id)
        workspace.renamingTabID = tab.id
    }

    private func commitRename() {
        guard isRenaming else { return }
        // 改成和默认标题一模一样等于没起名:存 nil,之后继续跟随终端标题变化。
        workspace.renameTab(tab.id, to: draft == currentTitle && tab.customTitle == nil ? nil : draft)
        workspace.panes[tab.focusedPaneID]?.requestFocus()
    }
}

private struct TerminalTabLabel: View {
    /// 单独观察窗格,终端标题(OSC 0/2)变化时只重绘这一个标签。
    @ObservedObject var pane: TerminalPane
    let customTitle: String?
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: pane.symbolName)
                .font(.system(size: 11))
                .foregroundStyle(pane.kind.hostID.map(Palette.hostColor) ?? Palette.textSecondary)
            Text(customTitle ?? pane.displayTitle)
                .lineLimit(1)
                .truncationMode(.middle)
            // 本机终端正常运行时不画点:那是常态,点多了反而是噪音。
            if pane.kind.hostID != nil || pane.status != .running {
                StatusDot(color: pane.statusColor, size: 6)
                    .help(pane.statusHelp)
            }
        }
        .font(.system(size: 12, weight: isSelected ? .medium : .regular))
        .foregroundStyle(isSelected ? Palette.textPrimary : Palette.textSecondary)
    }
}

private struct TaskTabLabel: View {
    @EnvironmentObject private var db: AppDatabase
    let taskID: UUID
    let customTitle: String?
    let isSelected: Bool

    var body: some View {
        let task = db.tasks.first { $0.id == taskID }
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .foregroundStyle(Color.accentColor)
            Text(customTitle ?? specialTitle ?? task.map { $0.title.isEmpty ? "新对话" : $0.title } ?? "已删除的任务")
                .lineLimit(1)
                .truncationMode(.middle)
            // 隐藏标签页里的任务在等批准:不提示的话 AgentRuntime 会一直挂着,看起来像假死。
            if let task, task.status == .waitingApproval || task.status == .running || task.status == .failed {
                StatusDot(color: task.status.color, size: 6)
                    .help(task.status.displayName)
            } else if db.pendingMails(for: taskID).count > 0 {
                Image(systemName: "envelope.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(Color.accentColor)
                    .help("收件箱里有信")
            }
        }
        .font(.system(size: 12, weight: isSelected ? .medium : .regular))
        .foregroundStyle(isSelected ? Palette.textPrimary : Palette.textSecondary)
    }

    /// 总管与「运行中」看板借用任务窗格,标题不在任务库里。
    private var specialTitle: String? {
        if let page = DeskPage.find(taskID) { return page.rawValue }
        if taskID == CoordinatorState.id { return db.coordinator.displayName }
        if taskID == RunBoard.paneID { return "运行中" }
        return nil
    }

    private var symbol: String {
        if let page = DeskPage.find(taskID) { return page.symbol }
        if taskID == CoordinatorState.id { return "binoculars.fill" }
        if taskID == RunBoard.paneID { return "waveform.path.ecg" }
        return "sparkles"
    }
}
