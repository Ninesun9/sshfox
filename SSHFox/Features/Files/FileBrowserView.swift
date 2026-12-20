import SwiftUI
import QuickLook
import UniformTypeIdentifiers

/// 服务器文件管理(SFTP):浏览目录、上传下载、新建/重命名/删除。
///
/// iPhone 与 Mac 共用这一份页面(硬约束 17):平台差异只有入口——iPhone 从服务器详情页的 sheet 打开,
/// Mac 从侧边栏主机的右键菜单打开。上传走「文件」选择器,也可以把文件拖进列表;
/// 文件也能从列表拖出到访达 / 「文件」,放下时才下载(`FileBrowserModel.dragItem`)。
///
/// 刷新时机:进入页面、进入目录、下拉 / 菜单里手动刷新、自己的上传与增删改完成后、App 回到前台。
/// **不轮询**:SFTP 没有目录变更通知,轮询只能靠定时 readdir——蜂窝网下每几秒一趟纯属消耗,
/// Citadel 0.12 每列一次目录还会在服务器上漏一个句柄(见 `CitadelSSHService.listingsPerSFTPSession`)。
/// 目录的变化几乎都发生在用户自己或 AI 动手之后,上面这几个时机已经覆盖。
struct FileBrowserView: View {
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model: FileBrowserModel
    private let start: FileBrowserModel.Start

    @State private var importing = false
    @State private var showingNewFolder = false
    @State private var newFolderName = ""
    @State private var renaming: RemoteFileEntry?
    @State private var renameText = ""
    @State private var deleting: RemoteFileEntry?
    @State private var choosingSendDirectory: PendingSendChoice?
    private let appState: AppState

    init(host: SSHHost, appState: AppState, start: FileBrowserModel.Start = .home) {
        _model = StateObject(wrappedValue: FileBrowserModel(host: host, appState: appState))
        self.appState = appState
        self.start = start
    }

    private var workspaces: [Workspace] {
        db.workspaces.filter { $0.hostID == model.host.id }
    }

    var body: some View {
        List {
            if let error = model.errorMessage {
                Section {
                    HStack(alignment: .top) {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(Color.caution)
                        Spacer()
                        Button("关闭") { model.errorMessage = nil }
                            .font(.caption)
                            .buttonStyle(.borderless)
                    }
                }
            }

            if let status = model.statusMessage {
                Section {
                    HStack(alignment: .top) {
                        Label(status, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .textSelection(.enabled)
                        Spacer()
                        Button("关闭") { model.statusMessage = nil }
                            .font(.caption)
                            .buttonStyle(.borderless)
                    }
                }
            }

            if !model.transfers.isEmpty {
                Section("传输") {
                    ForEach(model.transfers) { transfer in
                        TransferRow(
                            transfer: transfer,
                            onPause: { model.pause(transfer.id) },
                            onCancel: { model.cancel(transfer.id) },
                            onRetry: { model.retry(transfer.id) }
                        )
                    }
                }
            }

            if let path = model.path {
                Section {
                    if RemotePath.parent(of: path) != nil {
                        Button {
                            Task { await model.goUp() }
                        } label: {
                            Label("上一级", systemImage: "arrow.turn.left.up")
                        }
                    }
                    ForEach(model.visibleEntries) { entry in
                        entryRow(entry)
                    }
                    if model.visibleEntries.isEmpty, !model.isLoading {
                        Text(model.entries.isEmpty ? "空目录" : "只有隐藏文件")
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    breadcrumbs(path)
                } footer: {
                    if model.isInCacheFolder {
                        Text("这是缓存文件夹:服务器之间收发文件的落脚点。长按文件可以把它发送到另一台服务器。")
                    }
                }
            }
        }
        .overlay {
            if model.isLoading, model.path == nil {
                ProgressView("正在连接…")
            }
        }
        .refreshable { await model.refresh() }
        .navigationTitle(title)
        .inlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("完成") { dismiss() }
            }
            ToolbarItem(placement: .trailingBar) {
                actionsMenu
            }
        }
        .task { await model.start(start) }
        .onChange(of: scenePhase) { _, phase in
            // 切回前台时补一次:离开的这段时间里 AI 或别的终端可能已经改过目录。
            guard phase == .active else { return }
            Task { await model.refresh(silent: true) }
        }
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls): model.upload(urls)
            case .failure(let error): model.errorMessage = error.localizedDescription
            }
        }
        .fileMover(
            isPresented: .init(
                get: { model.exportURL != nil },
                set: { if !$0 { model.exportURL = nil } }
            ),
            file: model.exportURL
        ) { result in
            if case .failure(let error) = result {
                model.errorMessage = "保存失败:\(error.localizedDescription)"
            }
            model.exportURL = nil
        }
        .quickLookPreview($model.previewURL)
        .sheet(item: $model.exchange) { action in
            FileExchangeSheet(model: model, action: action)
        }.sheet(item: $model.editingFile) { entry in
            RemoteTextEditor(model: model, entry: entry)
        }
        .sheet(item: $choosingSendDirectory) { choice in
            SendDirectoryPicker(host: choice.target, appState: appState, fileName: choice.entry.name) { path in
                model.send(choice.entry, to: choice.target, destination: .directory(path))
            }
        }
        .localFileDrop { files in model.upload(files) }
        .confirmationDialog(
            uploadConflictTitle,
            isPresented: .init(
                get: { model.pendingUpload != nil },
                set: { if !$0 { model.pendingUpload = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("替换") { model.resolvePendingUpload(.replace) }
            Button("保留两者(自动改名)") { model.resolvePendingUpload(.keepBoth) }
            Button("跳过同名文件") { model.resolvePendingUpload(.skip) }
            Button("取消", role: .cancel) { model.pendingUpload = nil }
        }
        .alert("新建文件夹", isPresented: $showingNewFolder) {
            TextField("名称", text: $newFolderName)
            Button("创建") {
                let name = newFolderName
                Task { await model.createFolder(named: name) }
            }
            Button("取消", role: .cancel) {}
        }
        .alert(
            "重命名",
            isPresented: .init(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
            presenting: renaming
        ) { entry in
            TextField("新名称", text: $renameText)
            Button("确定") {
                let name = renameText
                Task { await model.rename(entry, to: name) }
            }
            Button("取消", role: .cancel) {}
        }
        .alert(
            "删除「\(deleting?.name ?? "")」?",
            isPresented: .init(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            presenting: deleting
        ) { entry in
            Button("删除", role: .destructive) {
                Task { await model.delete(entry) }
            }
            Button("取消", role: .cancel) {}
        } message: { entry in
            Text(entry.isDirectory
                 ? "只能删除空目录。服务器上的删除无法撤销。"
                 : "文件会从服务器上直接删除,无法撤销。")
        }
    }

    private var title: String {
        guard let path = model.path else { return model.host.name }
        return path == "/" ? "/" : (path as NSString).lastPathComponent
    }

    private var uploadConflictTitle: String {
        guard let batch = model.pendingUpload else { return "" }
        if batch.conflicts.count == 1 {
            return "「\(batch.conflicts[0])」已存在"
        }
        return "\(batch.conflicts.count) 个文件已存在"
    }

    // MARK: - 组件

    private var actionsMenu: some View {
        Menu {
            Button {
                importing = true
            } label: {
                Label("上传文件", systemImage: "square.and.arrow.up")
            }
            .disabled(model.path == nil)
            Button {
                newFolderName = ""
                showingNewFolder = true
            } label: {
                Label("新建文件夹", systemImage: "folder.badge.plus")
            }
            .disabled(model.path == nil)

            Divider()

            Button {
                if let path = model.path { model.exchange = .collect(path) }
            } label: {
                Label("从其他主机取回…", systemImage: "tray.and.arrow.down")
            }
            .disabled(model.path == nil)
            Button {
                Task { await model.openCacheFolder() }
            } label: {
                Label("缓存文件夹", systemImage: "tray.full")
            }
            Button {
                Task { await model.open(".") }
            } label: {
                Label("家目录", systemImage: "house")
            }
            if !workspaces.isEmpty {
                Menu {
                    ForEach(workspaces) { workspace in
                        Button(workspace.name) {
                            Task { await model.open(workspace.remotePath) }
                        }
                    }
                } label: {
                    Label("工作区", systemImage: "folder")
                }
            }

            Divider()

            Toggle(isOn: $model.showHidden) {
                Label("显示隐藏文件", systemImage: "eye")
            }
            if let path = model.path {
                Button {
                    PlatformClipboard.copy(path)
                } label: {
                    Label("复制当前路径", systemImage: "doc.on.doc")
                }
            }
            Button {
                Task { await model.refresh() }
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            .keyboardShortcut("r", modifiers: .command)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
    }

    private func breadcrumbs(_ path: String) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                let crumbs = RemotePath.breadcrumbs(path)
                ForEach(Array(crumbs.enumerated()), id: \.offset) { index, crumb in
                    if index > 1 {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Button(crumb.name) {
                        Task { await model.open(crumb.path) }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.monospaced())
                    .disabled(index == crumbs.count - 1)
                }
            }
        }
        .textCase(nil)
    }

    private func entryRow(_ entry: RemoteFileEntry) -> some View {
        Button {
            Task { await model.activate(entry) }
        } label: {
            FileEntryRow(entry: entry)
        }
        .buttonStyle(.plain)
        .onDrag { model.dragItem(for: entry) }
        .contextMenu { entryMenu(entry) }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                deleting = entry
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                renameText = entry.name
                renaming = entry
            } label: {
                Label("重命名", systemImage: "pencil")
            }
        }
    }

    @ViewBuilder
    private func entryMenu(_ entry: RemoteFileEntry) -> some View {
        if entry.isDirectory {
            Button {
                Task { await model.open(entry.path) }
            } label: {
                Label("打开", systemImage: "folder")
            }
        } else {
            if entry.kind == .file {
                Button { model.editingFile = entry } label: {
                    Label("编辑文本", systemImage: "square.and.pencil")
                }
            }
            Button {
                model.download(entry, intent: .preview)
            } label: {
                Label("预览", systemImage: "eye")
            }
            Button {
                model.download(entry, intent: .export)
            } label: {
                Label("保存到…", systemImage: "square.and.arrow.down")
            }
            SendToMenu(
                targets: model.sendTargets,
                chooseStorage: entry.kind == .file && entry.size != nil ? { model.exchange = .store(entry) } : nil,
                send: { target, destination in model.send(entry, to: target, destination: destination) },
                chooseDirectory: { target in choosingSendDirectory = PendingSendChoice(entry: entry, target: target) }
            )
        }
        Button {
            PlatformClipboard.copy(entry.path)
        } label: {
            Label("复制路径", systemImage: "doc.on.doc")
        }
        Button {
            renameText = entry.name
            renaming = entry
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        Button(role: .destructive) {
            deleting = entry
        } label: {
            Label("删除", systemImage: "trash")
        }
    }
}

// MARK: - 行

private struct FileEntryRow: View {
    let entry: RemoteFileEntry

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(entry.isDirectory ? Color.accentColor : .secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(entry.isHidden ? .secondary : .primary)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if entry.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
    }

    private var icon: String { entry.symbolName }

    private var subtitle: String {
        var parts: [String] = []
        if !entry.isDirectory, let size = entry.size {
            parts.append(RemotePath.formatBytes(size))
        }
        if let date = entry.modifiedAt {
            parts.append(date.formatted(date: .abbreviated, time: .shortened))
        }
        return parts.joined(separator: " · ")
    }
}

private struct TransferRow: View {
    let transfer: FileBrowserModel.Transfer
    let onPause: () -> Void
    let onCancel: () -> Void
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(transfer.failure == nil ? Color.accentColor : Color.caution)
            VStack(alignment: .leading, spacing: 4) {
                Text(transfer.name).lineLimit(1).truncationMode(.middle)
                if let failure = transfer.failure {
                    Text(failure)
                        .font(.caption)
                        .foregroundStyle(Color.caution)
                        .lineLimit(3)
                } else {
                    if let fraction = transfer.fraction {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                    Text(progressText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if transfer.failure != nil {
                Button(transfer.paused ? "继续" : "重试", action: onRetry)
                    .buttonStyle(.borderless)
                    .font(.callout)
            } else if transfer.canResume {
                Button(action: onPause) { Image(systemName: "pause.circle") }
                    .buttonStyle(.borderless)
                    .disabled(transfer.paused)
                    .accessibilityLabel("暂停传输")
            }
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(transfer.failure == nil ? "取消传输" : "移除")
        }
    }

    private var icon: String {
        if transfer.failure != nil { return "exclamationmark.circle" }
        return transfer.direction == .upload ? "arrow.up.circle" : "arrow.down.circle"
    }

    private var progressText: String {
        let done = RemotePath.formatBytes(transfer.done)
        guard let total = transfer.total else { return done }
        return "\(done) / \(RemotePath.formatBytes(total))"
    }
}
