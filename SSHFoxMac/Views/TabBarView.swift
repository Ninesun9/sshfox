import SwiftUI

/// 标签栏:Terminal.app / Safari 的样式——标签等宽铺满,选中的标签与内容区同色、其余略暗,
/// 关闭按钮在标签左侧、悬停才出现(macOS 的惯例,和 iOS 的右上角 × 相反)。
struct TabBarView: View {
    @ObservedObject var workspace: TerminalWorkspace

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(workspace.tabs.enumerated()), id: \.element.id) { index, tab in
                let isSelected = tab.id == workspace.selectedTabID
                let nextIsSelected = workspace.tabs.indices.contains(index + 1)
                    && workspace.tabs[index + 1].id == workspace.selectedTabID

                TabItemView(
                    workspace: workspace,
                    tab: tab,
                    number: index + 1,
                    isSelected: isSelected
                )

                // 选中标签两侧不画分隔线,让它和内容区连成一片。
                if index < workspace.tabs.count - 1 {
                    Rectangle()
                        .fill(Color.primary.opacity(isSelected || nextIsSelected ? 0 : 0.12))
                        .frame(width: 1, height: 16)
                }
            }

            Button {
                workspace.openLocalTab()
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(HoverIconButtonStyle(size: 24))
            .help("新建本机终端 (⌘T)")
            .padding(.horizontal, 6)
        }
        .frame(height: MacStyle.tabBarHeight)
        .background(Color.primary.opacity(0.045))
        .overlay(alignment: .bottom) { Divider() }
    }
}

private struct TabItemView: View {
    @ObservedObject var workspace: TerminalWorkspace
    let tab: TerminalTab
    let number: Int
    let isSelected: Bool

    @State private var hovering = false

    var body: some View {
        ZStack {
            // 标题居中,不随关闭按钮的出现而跳动。
            label
                .padding(.horizontal, 26)

            HStack {
                Button {
                    workspace.closeTab(tab.id)
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(HoverIconButtonStyle(size: 16))
                .opacity(hovering ? 1 : 0)
                .help("关闭标签页")
                Spacer()
                if tab.layout.leaves.count > 1 {
                    Text("\(tab.layout.leaves.count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                        .help("这个标签页里有 \(tab.layout.leaves.count) 个分屏")
                }
            }
            .padding(.horizontal, 6)
        }
        .frame(minWidth: 110, maxWidth: 260)
        .frame(maxHeight: .infinity)
        .background(background)
        .contentShape(Rectangle())
        .onTapGesture { workspace.select(tabID: tab.id) }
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
            Button("关闭标签页") { workspace.closeTab(tab.id) }
            Button("关闭其他标签页") { workspace.closeOtherTabs(keeping: tab.id) }
                .disabled(workspace.tabs.count < 2)
        }
    }

    @ViewBuilder
    private var label: some View {
        if let pane = workspace.panes[tab.focusedPaneID] {
            TerminalTabLabel(pane: pane, isSelected: isSelected)
        } else if let taskID = workspace.taskID(ofPane: tab.focusedPaneID) {
            TaskTabLabel(taskID: taskID, isSelected: isSelected)
        }
    }

    private var background: some View {
        Group {
            if isSelected {
                Color(nsColor: .windowBackgroundColor)
            } else if hovering {
                Color.primary.opacity(0.04)
            } else {
                Color.clear
            }
        }
    }
}

private struct TerminalTabLabel: View {
    /// 单独观察窗格,终端标题(OSC 0/2)变化时只重绘这一个标签。
    @ObservedObject var pane: TerminalPane
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: pane.symbolName)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(pane.displayTitle)
                .lineLimit(1)
                .truncationMode(.middle)
            // 本机终端正常运行时不画点:那是常态,点多了反而是噪音。
            if pane.kind.hostID != nil || pane.status != .running {
                StatusDot(color: pane.statusColor, size: 6)
                    .help(pane.statusHelp)
            }
        }
        .font(.system(size: 12, weight: isSelected ? .medium : .regular))
        .foregroundStyle(isSelected ? .primary : .secondary)
    }
}

private struct TaskTabLabel: View {
    @EnvironmentObject private var db: AppDatabase
    let taskID: UUID
    let isSelected: Bool

    var body: some View {
        let task = db.tasks.first { $0.id == taskID }
        HStack(spacing: 5) {
            Image(systemName: "sparkles")
                .font(.system(size: 11))
                .foregroundStyle(Color.accentColor)
            Text(task.map { $0.title.isEmpty ? "新对话" : $0.title } ?? "已删除的任务")
                .lineLimit(1)
                .truncationMode(.middle)
            // 隐藏标签页里的任务在等批准:不提示的话 AgentRuntime 会一直挂着,看起来像假死。
            if let task, task.status == .waitingApproval || task.status == .running || task.status == .failed {
                StatusDot(color: task.status.color, size: 6)
                    .help(task.status.displayName)
            }
        }
        .font(.system(size: 12, weight: isSelected ? .medium : .regular))
        .foregroundStyle(isSelected ? .primary : .secondary)
    }
}
