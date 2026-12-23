import SwiftUI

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

// MARK: - 备忘录

struct MemoPanel: View {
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
            Button("复制正文") { PlatformClipboard.copy(memo.body) }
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
                    Button("复制正文") { PlatformClipboard.copy(memo.body) }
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
