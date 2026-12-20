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

/// 面板里分组的小标题(与 Finder 侧边栏分组标题同一个样式)。
private struct PanelSectionHeader<Accessory: View>: View {
    let title: String
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
            accessory()
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }
}

extension PanelSectionHeader where Accessory == EmptyView {
    init(title: String) {
        self.title = title
        self.accessory = { EmptyView() }
    }
}

/// 面板底部的操作条。
private struct PanelFooter<Content: View>: View {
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

private struct PanelEmptyState: View {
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

// MARK: - 备忘录

private struct MemoPanel: View {
    @EnvironmentObject private var memos: MemoStore
    @EnvironmentObject private var hosts: HostStore
    @ObservedObject var workspace: TerminalWorkspace
    @Binding var hostOverride: UUID?

    @State private var query = ""
    @State private var editingID: UUID?

    /// 当前关心的主机:右键菜单指定的,否则是聚焦终端所在的主机。
    private var contextHost: SSHHost? {
        (hostOverride ?? workspace.focusedPane?.kind.hostID)
            .flatMap { $0 == SSHHost.localID ? nil : hosts.host(id: $0) }
    }

    var body: some View {
        if let editingID, let memo = memos.memos.first(where: { $0.id == editingID }) {
            MemoEditor(memo: memo, workspace: workspace, onClose: { self.editingID = nil })
                .id(memo.id)
        } else {
            list
        }
    }

    private var list: some View {
        VStack(spacing: 0) {
            PanelSearchField(text: $query, placeholder: "搜索备忘")
                .padding(.horizontal, 12)
                .padding(.bottom, 4)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !query.isEmpty {
                        let results = memos.search(query)
                        PanelSectionHeader(title: "搜索结果 · \(results.count)")
                        ForEach(results) { row($0, showsScope: true) }
                    } else {
                        if let host = contextHost {
                            PanelSectionHeader(title: host.name) {
                                HStack(spacing: 2) {
                                    if hostOverride != nil {
                                        Button("跟随终端") { hostOverride = nil }
                                            .buttonStyle(.borderless)
                                            .font(.caption)
                                            .help("改为显示当前终端所在服务器的备忘")
                                    }
                                    Button {
                                        editingID = memos.create(hostID: host.id).id
                                    } label: { Image(systemName: "plus") }
                                    .buttonStyle(.hoverIcon)
                                    .help("为 \(host.name) 新建备忘")
                                }
                            }
                            let list = memos.memos(hostID: host.id)
                            if list.isEmpty {
                                hint("记下这台服务器的常用路径、端口、注意事项。打开它的终端时会显示在这里。")
                            }
                            ForEach(list) { row($0, showsScope: false) }
                        }

                        PanelSectionHeader(title: "全局") {
                            Button {
                                editingID = memos.create(hostID: nil).id
                            } label: { Image(systemName: "plus") }
                            .buttonStyle(.hoverIcon)
                            .help("新建全局备忘")
                        }
                        let global = memos.memos(hostID: nil)
                        if global.isEmpty { hint("和具体服务器无关的笔记放这里。") }
                        ForEach(global) { row($0, showsScope: false) }
                    }
                }
                .padding(.bottom, 12)
            }
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ memo: Memo, showsScope: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                if memo.pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.orange)
                }
                Text(memo.displayTitle)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(memo.updatedAt.formatted(.relative(presentation: .named).locale(.app)))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            let preview = previewText(memo)
            if !preview.isEmpty {
                Text(preview)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if showsScope {
                Text(memo.hostID.flatMap { hosts.host(id: $0)?.name } ?? "全局")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .hoverHighlight()
        .padding(.horizontal, 4)
        .onTapGesture { editingID = memo.id }
        .contextMenu {
            Button(memo.pinned ? "取消置顶" : "置顶") {
                var m = memo
                m.pinned.toggle()
                memos.update(m)
            }
            Button("复制正文") { copyToPasteboard(memo.body) }
            Button("粘贴到终端") { workspace.pasteTarget?.paste(memo.body) }
                .disabled(workspace.pasteTarget == nil || memo.body.isEmpty)
            Divider()
            Button("删除", role: .destructive) { memos.delete(memo.id) }
        }
    }

    /// 预览跳过已经用作标题的第一行。
    private func previewText(_ memo: Memo) -> String {
        var lines = memo.body.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        if memo.title.trimmingCharacters(in: .whitespaces).isEmpty, !lines.isEmpty { lines.removeFirst() }
        return lines.joined(separator: " ")
    }
}

private struct MemoEditor: View {
    @EnvironmentObject private var memos: MemoStore
    @EnvironmentObject private var hosts: HostStore
    @State var memo: Memo
    @ObservedObject var workspace: TerminalWorkspace
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button(action: onClose) {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.hoverIcon)
                .keyboardShortcut(.cancelAction)
                .help("返回列表 (Esc)")

                Label(memo.hostID.flatMap { hosts.host(id: $0)?.name } ?? "全局",
                      systemImage: memo.hostID == nil ? "globe" : "server.rack")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .labelStyle(.titleAndIcon)

                Spacer()

                Button {
                    memo.pinned.toggle()
                } label: {
                    Image(systemName: memo.pinned ? "pin.fill" : "pin")
                }
                .buttonStyle(.hoverIcon)
                .help(memo.pinned ? "取消置顶" : "置顶")

                Menu {
                    Button("复制正文") { copyToPasteboard(memo.body) }
                    Button("粘贴到终端") { workspace.pasteTarget?.paste(memo.body) }
                        .disabled(workspace.pasteTarget == nil || memo.body.isEmpty)
                    Divider()
                    Button("删除备忘", role: .destructive) {
                        memos.delete(memo.id)
                        onClose()
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            .padding(.horizontal, 10)
            .frame(height: 30)

            TextField("标题", text: $memo.title)
                .textFieldStyle(.plain)
                .font(.title3.weight(.semibold))
                .padding(.horizontal, 14)
                .padding(.top, 6)
                .padding(.bottom, 4)

            TextEditor(text: $memo.body)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 9)

            PanelFooter {
                Text("自动保存 · 修改于 \(memo.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
            }
        }
        // 边写边存:备忘录是随手记的东西,不该有「忘了点保存」这回事。
        .onChange(of: memo) { _, newValue in memos.update(newValue) }
    }
}

// MARK: - 剪贴板历史

private struct ClipboardPanel: View {
    @EnvironmentObject private var clipboard: ClipboardHistory
    @ObservedObject var workspace: TerminalWorkspace
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            if let warning = clipboard.storageWarning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange).padding(10)
            }
            PanelSearchField(text: $query, placeholder: "搜索剪贴板")
                .padding(.horizontal, 12)
                .padding(.bottom, 8)

            let items = clipboard.filtered(query)
            if items.isEmpty {
                PanelEmptyState(
                    symbol: "doc.on.clipboard",
                    title: query.isEmpty ? "还没有记录" : "没有匹配的内容",
                    message: "App 运行期间复制的文本会出现在这里。密码管理器标记为敏感的内容不会记录;未置顶的历史退出后即清空。"
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { entry in
                            ClipboardRow(
                                entry: entry,
                                canPaste: workspace.pasteTarget != nil,
                                onPaste: { workspace.pasteTarget?.paste(entry.text) },
                                onCopy: { clipboard.copy(entry) },
                                onPin: { clipboard.togglePin(entry.id) },
                                onDelete: { clipboard.delete(entry.id) }
                            )
                            Divider().padding(.leading, 14)
                        }
                    }
                }
            }

            PanelFooter {
                Button {
                    clipboard.isPaused.toggle()
                } label: {
                    Label(clipboard.isPaused ? "已暂停" : "记录中",
                          systemImage: clipboard.isPaused ? "pause.circle.fill" : "record.circle")
                        .foregroundStyle(clipboard.isPaused ? Color.orange : Color.secondary)
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .help(clipboard.isPaused ? "点击恢复记录" : "暂停记录(复制密码等敏感内容前)")
                Spacer()
                Button("清空") { clipboard.clearUnpinned() }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("清空未置顶的历史")
            }
        }
    }
}

private struct ClipboardRow: View {
    let entry: ClipboardEntry
    let canPaste: Bool
    let onPaste: () -> Void
    let onCopy: () -> Void
    let onPin: () -> Void
    let onDelete: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.text.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 4) {
                    if entry.pinned {
                        Image(systemName: "pin.fill").foregroundStyle(.orange)
                    }
                    Text(meta)
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
            // 悬停才出现的行内操作,和「访达」列表里的悬停按钮一个思路:平时不占视觉。
            if hovering {
                HStack(spacing: 2) {
                    Button(action: onPaste) { Image(systemName: "arrow.down.to.line") }
                        .disabled(!canPaste)
                        .help("粘贴到当前终端")
                    Button(action: onCopy) { Image(systemName: "doc.on.doc") }
                        .help("复制")
                    Button(action: onPin) { Image(systemName: entry.pinned ? "pin.slash" : "pin") }
                        .help(entry.pinned ? "取消置顶" : "置顶")
                }
                .buttonStyle(.hoverIcon)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(hovering ? 0.05 : 0))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        // 双击:直接粘贴到当前终端,这是最常用的动作。
        .onTapGesture(count: 2, perform: onPaste)
        .help("双击粘贴到当前终端")
        .contextMenu {
            Button("粘贴到终端", action: onPaste).disabled(!canPaste)
            Button("复制", action: onCopy)
            Button(entry.pinned ? "取消置顶" : "置顶", action: onPin)
            Divider()
            Button("删除", role: .destructive, action: onDelete)
        }
    }

    private var meta: String {
        let time = entry.copiedAt.formatted(date: .omitted, time: .shortened)
        let lines = entry.text.split(separator: "\n").count
        return lines > 1 ? "\(time) · \(lines) 行" : time
    }
}

// MARK: - 常用片段

private struct SnippetPanel: View {
    @EnvironmentObject private var snippets: SnippetStore
    @ObservedObject var workspace: TerminalWorkspace
    @State private var editing: Snippet?

    var body: some View {
        VStack(spacing: 0) {
            if let warning = snippets.storageWarning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange).padding(10)
            }
            if snippets.snippets.isEmpty {
                PanelEmptyState(
                    symbol: "text.badge.plus",
                    title: "没有常用片段",
                    message: "把常敲的命令存成片段,一键送进当前终端。"
                )
            } else {
                List {
                    ForEach(snippets.snippets) { snippet in
                        SnippetRow(
                            snippet: snippet,
                            canSend: workspace.pasteTarget != nil,
                            onInsert: { workspace.pasteTarget?.paste(snippet.text) },
                            onRun: { workspace.pasteTarget?.paste(snippet.text, run: true) }
                        )
                        .contextMenu {
                            Button("编辑…") { editing = snippet }
                            Button("复制") { copyToPasteboard(snippet.text) }
                            Divider()
                            Button("删除", role: .destructive) { snippets.delete(snippet.id) }
                        }
                    }
                    .onMove { snippets.move(from: $0, to: $1) }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
            PanelFooter {
                Button {
                    editing = Snippet(title: "", text: "")
                } label: {
                    Label("新建片段", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .font(.caption)
                Spacer()
                if !snippets.snippets.isEmpty {
                    Text("拖动排序")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .sheet(item: $editing) { snippet in
            SnippetEditor(snippet: snippet)
        }
    }
}

private struct SnippetRow: View {
    let snippet: Snippet
    let canSend: Bool
    let onInsert: () -> Void
    let onRun: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(snippet.title.isEmpty ? "未命名" : snippet.title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text(snippet.text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            HStack(spacing: 2) {
                Button(action: onInsert) { Image(systemName: "text.insert") }
                    .help("插入到当前终端(不执行)")
                Button(action: onRun) { Image(systemName: "play.fill") }
                    .help("插入并回车执行")
            }
            .buttonStyle(.hoverIcon)
            .disabled(!canSend)
            .opacity(hovering ? 1 : 0.35)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

private struct SnippetEditor: View {
    @EnvironmentObject private var snippets: SnippetStore
    @Environment(\.dismiss) private var dismiss
    @State var snippet: Snippet

    private var isNew: Bool { !snippets.snippets.contains { $0.id == snippet.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                TextField("名称", text: $snippet.title, prompt: Text("例如 查看磁盘占用"))
                VStack(alignment: .leading, spacing: 6) {
                    Text("内容")
                    TextEditor(text: $snippet.text)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 120)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                        .background(Color(nsColor: .textBackgroundColor),
                                    in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color.primary.opacity(0.12)))
                    Text("「运行」会在末尾补一个回车直接执行;「插入」只放进命令行,不执行。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "添加" : "保存") {
                    snippets.upsert(snippet)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(snippet.text.isEmpty)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 480)
        .navigationTitle(isNew ? "新建片段" : "编辑片段")
    }
}

@MainActor
func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}
