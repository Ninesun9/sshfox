import SwiftUI

/// 右侧工具面板:备忘录 / 剪贴板历史 / 常用片段。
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
    /// 从主机右键菜单「备忘录…」进来时指定的主机;为 nil 时跟随当前聚焦的终端。
    @Binding var memoHostOverride: UUID?

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                ForEach(ToolPanelTab.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(10)
            Divider()
            switch tab {
            case .memos:
                MemoPanel(workspace: workspace, hostOverride: $memoHostOverride)
            case .clipboard:
                ClipboardPanel(workspace: workspace)
            case .snippets:
                SnippetPanel(workspace: workspace)
            }
        }
        .frame(minWidth: 260)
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
    private var contextHostID: UUID? {
        hostOverride ?? workspace.focusedPane?.kind.hostID
    }

    var body: some View {
        if let editingID, let memo = memos.memos.first(where: { $0.id == editingID }) {
            MemoEditor(memo: memo, onClose: { self.editingID = nil })
                .id(memo.id)
        } else {
            list
        }
    }

    private var list: some View {
        VStack(spacing: 0) {
            TextField("搜索备忘", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            List {
                if !query.isEmpty {
                    Section("搜索结果") {
                        ForEach(memos.search(query)) { row($0, showsScope: true) }
                    }
                } else {
                    if let hostID = contextHostID, let host = hosts.host(id: hostID) {
                        Section {
                            ForEach(memos.memos(hostID: hostID)) { row($0, showsScope: false) }
                            Button {
                                editingID = memos.create(hostID: hostID).id
                            } label: {
                                Label("为 \(host.name) 新建备忘", systemImage: "plus")
                            }
                            .buttonStyle(.borderless)
                        } header: {
                            HStack {
                                Text("当前服务器 · \(host.name)")
                                Spacer()
                                if hostOverride != nil {
                                    Button("跟随当前终端") { hostOverride = nil }
                                        .buttonStyle(.borderless)
                                        .font(.caption)
                                }
                            }
                        }
                    }
                    Section("全局") {
                        ForEach(memos.memos(hostID: nil)) { row($0, showsScope: false) }
                        Button {
                            editingID = memos.create(hostID: nil).id
                        } label: {
                            Label("新建全局备忘", systemImage: "plus")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            .listStyle(.sidebar)
        }
    }

    private func row(_ memo: Memo, showsScope: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                if memo.pinned {
                    Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.orange)
                }
                Text(memo.displayTitle).lineLimit(1)
            }
            Text(scopeText(memo, showsScope: showsScope))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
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

    private func scopeText(_ memo: Memo, showsScope: Bool) -> String {
        let time = memo.updatedAt.formatted(.relative(presentation: .named))
        guard showsScope else { return time }
        let scope = memo.hostID.flatMap { hosts.host(id: $0)?.name } ?? "全局"
        return "\(scope) · \(time)"
    }
}

private struct MemoEditor: View {
    @EnvironmentObject private var memos: MemoStore
    @EnvironmentObject private var hosts: HostStore
    @State var memo: Memo
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    onClose()
                } label: {
                    Label("返回", systemImage: "chevron.left")
                }
                .buttonStyle(.borderless)
                Spacer()
                Text(memo.hostID.flatMap { hosts.host(id: $0)?.name } ?? "全局")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            TextField("标题", text: $memo.title)
                .textFieldStyle(.plain)
                .font(.headline)
            Divider()
            TextEditor(text: $memo.body)
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
        }
        .padding(10)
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
            HStack {
                TextField("搜索剪贴板", text: $query)
                    .textFieldStyle(.roundedBorder)
                Toggle(isOn: $clipboard.isPaused) {
                    Image(systemName: clipboard.isPaused ? "pause.circle.fill" : "pause.circle")
                }
                .toggleStyle(.button)
                .buttonStyle(.borderless)
                .help(clipboard.isPaused ? "已暂停记录,点击恢复" : "暂停记录(复制敏感内容前)")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            let items = clipboard.filtered(query)
            if items.isEmpty {
                ContentUnavailableView(
                    "还没有记录",
                    systemImage: "doc.on.clipboard",
                    description: Text("App 运行期间复制的文本会出现在这里。密码管理器标记为敏感的内容不会记录;未置顶的历史退出后即清空。")
                )
            } else {
                List(items) { entry in
                    ClipboardRow(entry: entry)
                        .contentShape(Rectangle())
                        // 双击:直接粘贴到当前终端,这是最常用的动作。
                        .onTapGesture(count: 2) { pasteIntoTerminal(entry) }
                        .contextMenu {
                            Button("粘贴到终端") { pasteIntoTerminal(entry) }
                                .disabled(workspace.pasteTarget == nil)
                            Button("复制") { clipboard.copy(entry) }
                            Button(entry.pinned ? "取消置顶" : "置顶") { clipboard.togglePin(entry.id) }
                            Divider()
                            Button("删除", role: .destructive) { clipboard.delete(entry.id) }
                        }
                }
                .listStyle(.inset)
            }

            Divider()
            HStack {
                Text("双击粘贴到当前终端")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("清空未置顶") { clipboard.clearUnpinned() }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
            .padding(8)
        }
    }

    private func pasteIntoTerminal(_ entry: ClipboardEntry) {
        workspace.pasteTarget?.paste(entry.text)
    }
}

private struct ClipboardRow: View {
    let entry: ClipboardEntry

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            if entry.pinned {
                Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.orange)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.text.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(3)
                Text(entry.copiedAt.formatted(date: .omitted, time: .shortened)
                     + (entry.text.contains("\n") ? " · \(entry.text.split(separator: "\n").count) 行" : ""))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

// MARK: - 常用片段

private struct SnippetPanel: View {
    @EnvironmentObject private var snippets: SnippetStore
    @ObservedObject var workspace: TerminalWorkspace
    @State private var editing: Snippet?

    var body: some View {
        VStack(spacing: 0) {
            if snippets.snippets.isEmpty {
                ContentUnavailableView(
                    "没有常用片段",
                    systemImage: "text.badge.plus",
                    description: Text("把常敲的命令存成片段,一键送进当前终端。")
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
                .listStyle(.inset)
            }
            Divider()
            HStack {
                Button {
                    editing = Snippet(title: "", text: "")
                } label: {
                    Label("新建片段", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                Spacer()
            }
            .padding(8)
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

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(snippet.title.isEmpty ? "未命名" : snippet.title).lineLimit(1)
                Text(snippet.text)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            Button(action: onInsert) { Image(systemName: "text.insert") }
                .help("插入到当前终端(不执行)")
                .disabled(!canSend)
            Button(action: onRun) { Image(systemName: "play.fill") }
                .help("插入并回车执行")
                .disabled(!canSend)
        }
        .buttonStyle(.borderless)
    }
}

private struct SnippetEditor: View {
    @EnvironmentObject private var snippets: SnippetStore
    @Environment(\.dismiss) private var dismiss
    @State var snippet: Snippet

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(snippets.snippets.contains { $0.id == snippet.id } ? "编辑片段" : "新建片段")
                .font(.headline)
            TextField("名称", text: $snippet.title, prompt: Text("例如 查看磁盘占用"))
            TextEditor(text: $snippet.text)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 120)
                .border(Color.secondary.opacity(0.3))
            Text("「运行」会在末尾补一个回车直接执行;「插入」只放进命令行,不执行。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    snippets.upsert(snippet)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(snippet.text.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

@MainActor
func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}
