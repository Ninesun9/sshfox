import SwiftUI

/// 一个窗口:左侧主机列表,右侧标签栏 + 当前标签页的分屏。
struct MainWindowView: View {
    @EnvironmentObject private var hosts: HostStore
    @StateObject private var workspace: TerminalWorkspace

    @State private var editingHost: HostEditorTarget?
    @State private var showsImport = false
    @State private var pendingDeletion: SSHHost?

    init(hosts: HostStore) {
        _workspace = StateObject(wrappedValue: TerminalWorkspace(hosts: hosts))
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(
                workspace: workspace,
                onAddHost: { editingHost = .new },
                onEditHost: { editingHost = .existing($0.id) },
                onDeleteHost: { pendingDeletion = $0 },
                onImport: { showsImport = true }
            )
            .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 320)
        } detail: {
            VStack(spacing: 0) {
                if !workspace.tabs.isEmpty {
                    TabStripView(workspace: workspace)
                }
                terminalArea
            }
            .background(Color(nsColor: TerminalTheme.pageBackground))
        }
        .navigationTitle(workspace.focusedPane?.displayTitle ?? "SSHFox 终端")
        .focusedSceneObject(workspace)
        .onAppear {
            // 第一个窗口打开时直接给一个本机终端,和 Terminal.app 一样不让人面对空白。
            if workspace.tabs.isEmpty { workspace.openLocalTab() }
        }
        .onDisappear { workspace.closeAll() }
        .sheet(item: $editingHost) { target in
            HostEditorView(target: target)
        }
        .sheet(isPresented: $showsImport) {
            SSHConfigImportView()
        }
        .confirmationDialog(
            "删除主机「\(pendingDeletion?.name ?? "")」?",
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            ),
            presenting: pendingDeletion
        ) { host in
            Button("删除", role: .destructive) { hosts.delete(id: host.id) }
        } message: { _ in
            Text("会同时从钥匙串删除保存的密码或私钥。已打开的终端不受影响。")
        }
        .overlay(alignment: .bottom) {
            if let warning = hosts.storageWarning {
                Text(warning)
                    .font(.callout)
                    .padding(10)
                    .background(.orange.opacity(0.9), in: RoundedRectangle(cornerRadius: 8))
                    .padding()
            }
        }
    }

    @ViewBuilder
    private var terminalArea: some View {
        if let tab = workspace.selectedTab {
            SplitTreeView(workspace: workspace, tab: tab, node: tab.layout)
                // 换标签页时整棵树换掉,不让 SwiftUI 拿上一个标签页的视图状态去复用。
                .id(tab.id)
        } else {
            ContentUnavailableView {
                Label("没有打开的终端", systemImage: "terminal")
            } description: {
                Text("⌘T 打开本机终端,或在左侧双击一台服务器。")
            } actions: {
                Button("新建本机终端") { workspace.openLocalTab() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - 侧边栏

private struct SidebarView: View {
    @EnvironmentObject private var hosts: HostStore
    @ObservedObject var workspace: TerminalWorkspace
    let onAddHost: () -> Void
    let onEditHost: (SSHHost) -> Void
    let onDeleteHost: (SSHHost) -> Void
    let onImport: () -> Void

    var body: some View {
        List {
            Section("本机") {
                Button {
                    workspace.openLocalTab()
                } label: {
                    Label("新建本机终端", systemImage: "macbook")
                }
                .buttonStyle(.plain)
            }

            Section("服务器") {
                if hosts.hosts.isEmpty {
                    Text("还没有服务器。点下方「＋」添加,或从 ~/.ssh/config 导入。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(hosts.hosts) { host in
                    HostRow(host: host, openCount: openCount(for: host.id))
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { workspace.openSSHTab(hostID: host.id) }
                        .contextMenu {
                            Button("在新标签页打开") { workspace.openSSHTab(hostID: host.id) }
                            Button("在右侧分屏打开") {
                                workspace.splitFocused(.horizontal, kind: .ssh(hostID: host.id, slot: 0))
                            }
                            Button("在下方分屏打开") {
                                workspace.splitFocused(.vertical, kind: .ssh(hostID: host.id, slot: 0))
                            }
                            Divider()
                            Button("编辑…") { onEditHost(host) }
                            Button("删除…", role: .destructive) { onDeleteHost(host) }
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 4) {
                Button(action: onAddHost) {
                    Image(systemName: "plus")
                }
                .help("添加服务器")
                Button(action: onImport) {
                    Image(systemName: "square.and.arrow.down")
                }
                .help("从 ~/.ssh/config 导入")
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(8)
        }
    }

    private func openCount(for hostID: UUID) -> Int {
        workspace.panes.values.filter { $0.kind.hostID == hostID }.count
    }
}

private struct HostRow: View {
    let host: SSHHost
    let openCount: Int

    var body: some View {
        HStack {
            Image(systemName: "server.rack")
                .foregroundStyle(openCount > 0 ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(host.name).lineLimit(1)
                Text("\(host.username)@\(host.hostname)\(host.port == 22 ? "" : ":\(host.port)")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if openCount > 0 {
                Text("\(openCount)")
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 5)
                    .background(.quaternary, in: Capsule())
            }
        }
        .help("双击打开终端;右键查看更多操作")
    }
}

// MARK: - 标签栏

private struct TabStripView: View {
    @ObservedObject var workspace: TerminalWorkspace

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 1) {
                ForEach(Array(workspace.tabs.enumerated()), id: \.element.id) { index, tab in
                    if let pane = workspace.panes[tab.focusedPaneID] {
                        TabButton(
                            pane: pane,
                            paneCount: tab.layout.leaves.count,
                            number: index + 1,
                            isSelected: tab.id == workspace.selectedTabID,
                            onSelect: { workspace.select(tabID: tab.id) },
                            onClose: { workspace.closeTab(tab.id) }
                        )
                    }
                }
                Button {
                    workspace.openLocalTab()
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.borderless)
                .help("新建本机终端 (⌘T)")
            }
            .padding(.horizontal, 6)
        }
        .frame(height: 32)
        .background(.bar)
    }
}

private struct TabButton: View {
    /// 单独观察窗格,终端标题(OSC 0/2)变化时只重绘这一个标签。
    @ObservedObject var pane: TerminalPane
    let paneCount: Int
    let number: Int
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: pane.kind.hostID == nil ? "terminal" : "server.rack")
                .font(.caption)
                .foregroundStyle(statusColor)
            Text(pane.displayTitle + (paneCount > 1 ? " · \(paneCount)" : ""))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 180, alignment: .leading)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
            }
            .buttonStyle(.borderless)
            .opacity(hovering || isSelected ? 1 : 0)
            .help("关闭标签页")
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? Color.primary.opacity(0.12) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering = $0 }
        .help(number <= 9 ? "⌘\(number)" : "")
    }

    private var statusColor: Color {
        switch pane.status {
        case .starting: return .orange
        case .running: return pane.kind.hostID == nil ? .secondary : .green
        case .ended: return .red
        }
    }
}
