import SwiftUI

/// 右侧面板:目录树 / 缓存文件夹 / (剪贴板 · 备忘录 · 片段)三段。
enum ToolPanelTab: String, CaseIterable, Identifiable {
    case memos, clipboard, snippets
    var id: String { rawValue }

    var title: String {
        switch self {
        case .memos: return "备忘录"
        case .clipboard: return "剪贴板"
        case .snippets: return "片段"
        }
    }
}

struct ToolPanelView: View {
    @ObservedObject var workspace: TerminalWorkspace
    @Binding var tab: ToolPanelTab
    /// 从主机右键菜单「备忘录」进来时指定的主机;为 nil 时跟随当前聚焦的终端。
    @Binding var memoHostOverride: UUID?
    /// 与顶栏同高,三栏的上沿对齐成一条线。
    var headerHeight: CGFloat = MacStyle.minimumBarHeight
    /// 「在文件管理中打开」:弹出完整的文件管理窗口。
    var onBrowseFiles: (SSHHost, FileBrowserModel.Start) -> Void = { _, _ in }

    @EnvironmentObject private var hosts: HostStore
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @StateObject private var files = FilePanelState()
    /// 目录树 / 缓存文件夹显示哪台服务器;空串 = 不显示(不建文件连接)。
    /// 跟随左侧当前聚焦的窗格(见 `focusedHostID`):服务器终端 / 任务 → 那台服务器,本机终端 → 不显示。
    /// 面板顶部可以手动换,保留到左侧下次切换为止。不跨启动记住——刚打开时左侧是本机终端,
    /// 右侧若还连着上次的服务器,就是凭空多建一条 SFTP 连接(用户报过这个 bug)。
    @State private var fileHostID = ""

    /// 三段:目录树 | 缓存文件夹 | 剪贴板·备忘录·片段。段间可拖动调整高度。
    var body: some View {
        VStack(spacing: 0) {
            FilePanelHostBar(hostID: $fileHostID, height: headerHeight)
            Hairline()
            VSplitView {
                if let host = selectedHost {
                    let models = files.models(for: host, appState: appState)
                    RemoteTreeSection(model: models.tree) { onBrowseFiles(host, $0) }
                        .id(host.id)
                        .frame(minHeight: 96, idealHeight: 280, maxHeight: .infinity)
                    CacheFolderPanelSection(model: models.cache) { onBrowseFiles(host, $0) }
                        .id(host.id)
                        .frame(minHeight: 80, idealHeight: 180, maxHeight: .infinity)
                } else {
                    Text(hosts.hosts.isEmpty
                         ? "添加服务器后,可以在这里看它的目录和缓存文件夹。"
                         : "切到一台服务器的终端或任务,或在上方选择服务器,这里显示它的目录树和缓存文件夹。")
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.textTertiary)
                        .multilineTextAlignment(.center)
                        .padding(16)
                        .frame(maxWidth: .infinity, minHeight: 60, idealHeight: 80, maxHeight: .infinity)
                }
                toolSection
                    .frame(minHeight: 140, idealHeight: 300, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 260)
        .background(Palette.chrome)
        // 左侧切换时右侧跟过去(本机终端 → 不显示)。只在「左侧的服务器变了」时改,
        // 所以手动选的会一直保留到下次切换。
        .onChange(of: focusedHostID, initial: true) { _, hostID in
            fileHostID = hostID?.uuidString ?? ""
        }
        .onChange(of: hosts.hosts.map(\.id)) { _, ids in
            files.prune(keeping: Set(ids))
            if !fileHostID.isEmpty, !ids.contains(where: { $0.uuidString == fileHostID }) {
                fileHostID = ""
            }
        }
    }

    private var selectedHost: SSHHost? {
        hosts.hosts.first { $0.id.uuidString == fileHostID }
    }

    /// 左侧当前聚焦的窗格对应的服务器:SSH 终端取它的主机,AI 任务取任务工作区的主机,本机终端为 nil。
    /// 本机工作区的任务 / 终端同样为 nil:访达就是本机的文件管理,这里不再做一份。
    private var focusedHostID: UUID? {
        rawFocusedHostID.flatMap { $0 == SSHHost.localID ? nil : $0 }
    }

    private var rawFocusedHostID: UUID? {
        guard let tab = workspace.selectedTab else { return nil }
        if let taskID = workspace.taskID(ofPane: tab.focusedPaneID) {
            guard let task = db.tasks.first(where: { $0.id == taskID }) else { return nil }
            return db.workspace(id: task.workspaceID)?.hostID
        }
        return workspace.panes[tab.focusedPaneID]?.kind.hostID
    }

    private var toolSection: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(ToolPanelTab.allCases) { item in
                    PanelTabButton(title: item.title, isSelected: tab == item) { tab = item }
                }
                Spacer()
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            Hairline()

            switch tab {
            case .memos:
                MemoPanel(workspace: workspace, hostOverride: $memoHostOverride)
            case .clipboard:
                ClipboardPanel(workspace: workspace)
            case .snippets:
                SnippetPanel(workspace: workspace)
            }
        }
    }
}

/// 面板顶部的分页按钮:文字标签 + 选中抬起,与顶栏的标签同一种语言,不用系统分段控件。
private struct PanelTabButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Palette.textPrimary : Palette.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isSelected ? Palette.raised : (hovering ? Palette.hover : .clear))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: - 通用小件


/// 面板底部的操作条。
struct PanelFooter<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            Hairline()
            HStack(spacing: 8, content: content)
                .padding(.horizontal, 10)
                .frame(height: 34)
        }
        .background(Palette.chrome)
    }
}

struct PanelEmptyState: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Text(message)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
