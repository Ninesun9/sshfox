import SwiftUI

// MARK: - 剪贴板历史

struct ClipboardPanel: View {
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
