import SwiftUI

// MARK: - 常用片段

struct SnippetPanel: View {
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
                            Button("复制") { PlatformClipboard.copy(snippet.text) }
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
