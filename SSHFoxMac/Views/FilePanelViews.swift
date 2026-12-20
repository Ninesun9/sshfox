import SwiftUI
import UniformTypeIdentifiers

// 右侧面板的上两段:某台服务器的目录树 + 它的缓存文件夹。
//
// 主机由面板顶部的下拉**手动选**,不跟随当前标签页(用户定的:开着本机终端时也想看服务器上的文件)。
// 默认不选任何主机——面板打开不等于要连 SFTP,选了才建文件连接(和文件页一样只在用到时才连)。
// 不轮询:选中 / 展开 / 刷新按钮 / 自己的上传与增删改之后才列目录(硬约束 6c)。

/// 每台主机一对 `FileBrowserModel`(树、缓存文件夹各一个),切走再切回来时保留展开状态与进行中的传输。
@MainActor
final class FilePanelState: ObservableObject {
    struct Models {
        let tree: FileBrowserModel
        let cache: FileBrowserModel
    }

    private var cache: [UUID: Models] = [:]

    func models(for host: SSHHost, appState: AppState) -> Models {
        if let made = cache[host.id] { return made }
        let made = Models(
            tree: FileBrowserModel(host: host, appState: appState),
            cache: FileBrowserModel(host: host, appState: appState)
        )
        cache[host.id] = made
        return made
    }

    /// 主机被删了就丢掉它的模型(连带临时下载目录)。
    func prune(keeping ids: Set<UUID>) {
        cache = cache.filter { ids.contains($0.key) }
    }
}

/// 面板最上面那条:选主机。与顶栏同高,三栏上沿对齐。
struct FilePanelHostBar: View {
    @EnvironmentObject private var hosts: HostStore
    @Binding var hostID: String
    let height: CGFloat

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "server.rack")
                .font(.system(size: 11))
                .foregroundStyle(Palette.textSecondary)
            Menu {
                if hosts.hosts.isEmpty {
                    Text("还没有服务器")
                }
                ForEach(hosts.hosts) { host in
                    Button(host.name) { hostID = host.id.uuidString }
                }
                if !hostID.isEmpty {
                    Divider()
                    Button("不显示文件") { hostID = "" }
                }
            } label: {
                Text(selectedName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(hostID.isEmpty ? Palette.textSecondary : Palette.textPrimary)
                    .lineLimit(1)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("默认跟随左侧当前的服务器(本机终端时不显示);在这里换的,左侧切换时会再跟过去")
            Spacer()
        }
        .padding(.horizontal, 12)
        .frame(height: height)
        .background(Color.clear.windowDragArea())
    }

    private var selectedName: String {
        hosts.hosts.first { $0.id.uuidString == hostID }?.name ?? "选择服务器…"
    }
}

/// 两段共用的小标题行。
private struct SectionBar<Trailing: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Palette.textSecondary)
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer(minLength: 4)
            trailing()
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: 28)
    }
}

/// 一行文件。树和缓存文件夹共用,树会带缩进与展开箭头。
private struct FileRow: View {
    let entry: RemoteFileEntry
    var depth = 0
    var isExpanded: Bool?
    var isLoading = false
    var onToggle: (() -> Void)?
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Group {
                if isLoading {
                    ProgressView().controlSize(.mini)
                } else if let isExpanded {
                    Button(action: { onToggle?() }) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: 12, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.textTertiary)
                } else {
                    Color.clear
                }
            }
            .frame(width: 14)
            Image(systemName: entry.symbolName)
                .font(.system(size: 11))
                .foregroundStyle(entry.isDirectory ? Color.accentColor : Palette.textSecondary)
                .frame(width: 16)
            Text(entry.name)
                .font(.system(size: 12))
                .foregroundStyle(entry.isHidden ? Palette.textSecondary : Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if !entry.isDirectory, let size = entry.size {
                Text(RemotePath.formatBytes(size))
                    .font(.system(size: 10))
                    .foregroundStyle(Palette.textTertiary)
            }
        }
        .padding(.leading, 6 + CGFloat(depth) * 14)
        .padding(.trailing, 10)
        .frame(height: 22)
        .background(hovering ? Palette.hover : .clear)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// 段内的错误条:可关掉,不挡列表。
private struct PanelErrorBar: View {
    @Binding var message: String?

    var body: some View {
        if let text = message {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button { message = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.textTertiary)
            }
            .font(.system(size: 11))
            .padding(8)
            .background(Palette.raised)
        }
    }
}

/// 成功类提示(「已发送到 B」),可关掉。
private struct PanelStatusBar: View {
    @Binding var message: String?

    var body: some View {
        if let text = message {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button { message = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.textTertiary)
            }
            .font(.system(size: 11))
            .padding(8)
            .background(Palette.raised)
        }
    }
}

/// 面板里的「发送到另一台服务器」:包一层共用的 `SendToMenu`,选目录时交给段自己弹选择器。
private struct PanelSendMenu: View {
    @ObservedObject var model: FileBrowserModel
    let entry: RemoteFileEntry
    @Binding var choosing: PendingSendChoice?

    var body: some View {
        SendToMenu(
            targets: model.sendTargets,
            chooseStorage: entry.kind == .file && entry.size != nil ? { model.exchange = .store(entry) } : nil,
            send: { target, destination in model.send(entry, to: target, destination: destination) },
            chooseDirectory: { target in choosing = PendingSendChoice(entry: entry, target: target) }
        )
    }
}

/// 选目录发送的弹窗,两段共用。
private struct SendDirectorySheet: ViewModifier {
    @ObservedObject var model: FileBrowserModel
    @Binding var choosing: PendingSendChoice?
    @EnvironmentObject private var appState: AppState

    func body(content: Content) -> some View {
        content.sheet(item: $model.exchange) { action in
            FileExchangeSheet(model: model, action: action)
        }.sheet(item: $model.editingFile) { entry in
            RemoteTextEditor(model: model, entry: entry)
        }.sheet(item: $choosing) { choice in
            SendDirectoryPicker(host: choice.target, appState: appState, fileName: choice.entry.name) { path in
                model.send(choice.entry, to: choice.target, destination: .directory(path))
            }
        }
    }
}

/// 段底部的传输列表:进度、失败原因、重试、取消。
private struct PanelTransferList: View {
    @ObservedObject var model: FileBrowserModel

    var body: some View {
        if !model.transfers.isEmpty {
            Hairline()
            VStack(spacing: 4) {
                ForEach(model.transfers) { transfer in
                    HStack(spacing: 6) {
                        Image(systemName: transfer.direction == .upload ? "arrow.up.circle" : "arrow.down.circle")
                            .foregroundStyle(transfer.failure == nil ? Palette.textSecondary : .orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(transfer.name).lineLimit(1).truncationMode(.middle)
                            if let failure = transfer.failure {
                                Text(failure).foregroundStyle(.orange).lineLimit(2)
                            } else {
                                ProgressView(value: transfer.fraction ?? 0).controlSize(.mini)
                            }
                        }
                        if transfer.failure != nil, transfer.retry != nil {
                            Button { model.retry(transfer.id) } label: {
                                Image(systemName: transfer.paused ? "play.fill" : "arrow.clockwise")
                            }
                            .buttonStyle(.hoverIcon)
                            .help(transfer.paused ? "继续" : "重试")
                        } else if transfer.canResume {
                            Button { model.pause(transfer.id) } label: { Image(systemName: "pause.fill") }
                                .buttonStyle(.hoverIcon)
                                .help("暂停传输")
                                .disabled(transfer.paused)
                        }
                        Button { model.cancel(transfer.id) } label: { Image(systemName: "xmark") }
                            .buttonStyle(.hoverIcon)
                            .help(transfer.failure == nil ? "取消" : "移除")
                    }
                    .font(.system(size: 11))
                }
            }
            .padding(8)
        }
    }
}

private struct PanelHint: View {
    let symbol: String
    let text: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(Palette.textTertiary)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(Palette.textTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 目录树

struct RemoteTreeSection: View {
    @ObservedObject var model: FileBrowserModel
    let onBrowseFiles: (FileBrowserModel.Start) -> Void

    @State private var expanded: Set<String> = []
    @State private var children: [String: [RemoteFileEntry]] = [:]
    @State private var loading: Set<String> = []
    @State private var choosingSendDirectory: PendingSendChoice?

    var body: some View {
        VStack(spacing: 0) {
            SectionBar(title: "目录", subtitle: model.path) {
                Button { Task { await goUp() } } label: { Image(systemName: "arrow.turn.left.up") }
                    .buttonStyle(.hoverIcon)
                    .disabled(model.path == nil || model.path == "/")
                    .help("上一级")
                Button { Task { await reload() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.hoverIcon)
                    .help("刷新")
                Menu {
                    Toggle("显示隐藏文件", isOn: Binding(
                        get: { model.showHidden },
                        set: { model.showHidden = $0; Task { await reload() } }
                    ))
                    Button("从其他主机取回…") { if let path = model.path { model.exchange = .collect(path) } }
                        .disabled(model.path == nil)
                    Button("回到家目录") { Task { await reroot(".") } }
                    if let path = model.path {
                        Button("复制当前路径") { PlatformClipboard.copy(path) }
                        Button("在文件管理中打开") { onBrowseFiles(.path(path)) }
                    }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            Hairline()
            PanelErrorBar(message: $model.errorMessage)
            PanelStatusBar(message: $model.statusMessage)

            if model.path == nil {
                if model.isLoading {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    PanelHint(symbol: "folder", text: "连不上这台服务器的文件服务。")
                }
            } else if model.visibleEntries.isEmpty {
                PanelHint(symbol: "folder", text: "空目录")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows, id: \.entry.path) { row in
                            treeRow(row.entry, depth: row.depth)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            PanelTransferList(model: model)
        }
        .task { await model.start(.home) }
        .modifier(SendDirectorySheet(model: model, choosing: $choosingSendDirectory))
        .quickLookPreview($model.previewURL)
        .fileMover(
            isPresented: .init(get: { model.exportURL != nil }, set: { if !$0 { model.exportURL = nil } }),
            file: model.exportURL
        ) { result in
            if case .failure(let error) = result { model.errorMessage = "保存失败:\(error.localizedDescription)" }
            model.exportURL = nil
        }
    }

    private func treeRow(_ entry: RemoteFileEntry, depth: Int) -> some View {
        FileRow(
            entry: entry,
            depth: depth,
            isExpanded: entry.isDirectory ? expanded.contains(entry.path) : nil,
            isLoading: loading.contains(entry.path),
            onToggle: { Task { await toggle(entry) } }
        )
        .onTapGesture(count: 2) {
            if entry.isDirectory {
                Task { await toggle(entry) }
            } else {
                Task { await model.activate(entry) }
            }
        }
        .onDrag { model.dragItem(for: entry) }
        .contextMenu {
            if entry.isDirectory {
                Button("以此为根") { Task { await reroot(entry.path) } }
                Button("在文件管理中打开") { onBrowseFiles(.path(entry.path)) }
            } else {
                if entry.kind == .file { Button("编辑文本") { model.editingFile = entry } }
                Button("预览") { model.download(entry, intent: .preview) }
                Button("下载到…") { model.download(entry, intent: .export) }
                PanelSendMenu(model: model, entry: entry, choosing: $choosingSendDirectory)
            }
            Divider()
            Button("复制路径") { PlatformClipboard.copy(entry.path) }
        }
        .help(entry.path)
    }

    /// 把展开的子树摊平成一列,带深度。
    private var rows: [(entry: RemoteFileEntry, depth: Int)] {
        var out: [(entry: RemoteFileEntry, depth: Int)] = []
        func walk(_ list: [RemoteFileEntry], _ depth: Int) {
            for entry in list {
                out.append((entry, depth))
                if expanded.contains(entry.path), let kids = children[entry.path] {
                    walk(kids, depth + 1)
                }
            }
        }
        walk(model.visibleEntries, 0)
        return out
    }

    private func toggle(_ entry: RemoteFileEntry) async {
        if expanded.contains(entry.path) {
            expanded.remove(entry.path)
            return
        }
        expanded.insert(entry.path)
        guard children[entry.path] == nil else { return }
        await load(entry.path)
    }

    private func load(_ path: String) async {
        loading.insert(path)
        defer { loading.remove(path) }
        if let list = await model.children(of: path) {
            children[path] = list
        } else {
            // 列不出来(没权限等)就收起,错误由错误条显示。
            expanded.remove(path)
        }
    }

    /// 刷新根目录,并重新列出所有展开着的目录(只列展开的,不顺手扫整棵树)。
    private func reload() async {
        await model.refresh()
        let open = expanded
        children = [:]
        for path in open { await load(path) }
    }

    private func reroot(_ path: String) async {
        expanded = []
        children = [:]
        await model.open(path)
    }

    private func goUp() async {
        expanded = []
        children = [:]
        await model.goUp()
    }
}

// MARK: - 缓存文件夹

/// 这台服务器的缓存文件夹:服务器之间收发文件的落脚点。拖进来 = 上传,拖出去 = 下载,
/// 右键可以发到别的服务器。AI 不会自动读这里(要给 AI 用,走对话附件)。
struct CacheFolderPanelSection: View {
    @ObservedObject var model: FileBrowserModel
    let onBrowseFiles: (FileBrowserModel.Start) -> Void
    @EnvironmentObject private var appState: AppState

    @State private var importing = false
    @State private var dropTargeted = false
    @State private var showingNewFolder = false
    @State private var newFolderName = ""
    @State private var renaming: RemoteFileEntry?
    @State private var renameText = ""
    @State private var deleting: RemoteFileEntry?
    @State private var choosingSendDirectory: PendingSendChoice?

    private var host: SSHHost { appState.database.host(id: model.host.id) ?? model.host }

    var body: some View {
        VStack(spacing: 0) {
            SectionBar(title: "缓存文件夹", subtitle: nil) {
                if canGoUp {
                    Button { Task { await model.goUp() } } label: { Image(systemName: "arrow.turn.left.up") }
                        .buttonStyle(.hoverIcon)
                        .help("上一级")
                }
                Button { importing = true } label: { Image(systemName: "square.and.arrow.up") }
                    .buttonStyle(.hoverIcon)
                    .disabled(model.path == nil)
                    .help("上传文件(也可以直接拖进来)")
                Button { Task { await model.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.hoverIcon)
                    .help("刷新")
                Menu {
                    Button("新建文件夹") {
                        newFolderName = ""
                        showingNewFolder = true
                    }
                    .disabled(model.path == nil)
                    Button("从其他主机取回…") { if let path = model.path { model.exchange = .collect(path) } }
                        .disabled(model.path == nil)
                    Button("复制位置(\(host.cacheFolder))") { PlatformClipboard.copy(host.cacheFolder) }
                    Button("在文件管理中打开") { onBrowseFiles(.cache) }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            Hairline()
            PanelErrorBar(message: $model.errorMessage)
            PanelStatusBar(message: $model.statusMessage)
            content
            PanelTransferList(model: model)
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(2)
                    .allowsHitTesting(false)
            }
        }
        .localFileDrop(isTargeted: $dropTargeted) { files in model.upload(files) }
        .task(id: host.cacheFolder) { await model.openCacheFolder() }
        .modifier(SendDirectorySheet(model: model, choosing: $choosingSendDirectory))
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): model.upload(urls)
            case .failure(let error): model.errorMessage = error.localizedDescription
            }
        }
        .quickLookPreview($model.previewURL)
        .fileMover(
            isPresented: .init(get: { model.exportURL != nil }, set: { if !$0 { model.exportURL = nil } }),
            file: model.exportURL
        ) { result in
            if case .failure(let error) = result { model.errorMessage = "保存失败:\(error.localizedDescription)" }
            model.exportURL = nil
        }
        .confirmationDialog(
            conflictTitle,
            isPresented: .init(get: { model.pendingUpload != nil }, set: { if !$0 { model.pendingUpload = nil } }),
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
            Button("删除", role: .destructive) { Task { await model.delete(entry) } }
            Button("取消", role: .cancel) {}
        } message: { entry in
            Text(entry.isDirectory ? "只能删除空目录。服务器上的删除无法撤销。" : "文件会从服务器上直接删除,无法撤销。")
        }
    }

    @ViewBuilder
    private var content: some View {
        if model.path == nil {
            if model.isLoading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                PanelHint(symbol: "tray", text: "打不开缓存文件夹。")
            }
        } else if model.visibleEntries.isEmpty {
            PanelHint(
                symbol: "tray",
                text: "把文件拖到这里就上传到这台服务器;右键文件可以发送到另一台服务器。"
            )
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.visibleEntries) { entry in
                        cacheRow(entry)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func cacheRow(_ entry: RemoteFileEntry) -> some View {
        FileRow(entry: entry)
            .onTapGesture(count: 2) { Task { await model.activate(entry) } }
            .onDrag { model.dragItem(for: entry) }
            .contextMenu {
                if entry.isDirectory {
                    Button("打开") { Task { await model.activate(entry) } }
                } else {
                    if entry.kind == .file { Button("编辑文本") { model.editingFile = entry } }
                    Button("预览") { model.download(entry, intent: .preview) }
                    Button("下载到…") { model.download(entry, intent: .export) }
                    PanelSendMenu(model: model, entry: entry, choosing: $choosingSendDirectory)
                }
                Button("复制路径") { PlatformClipboard.copy(entry.path) }
                Divider()
                Button("重命名…") {
                    renameText = entry.name
                    renaming = entry
                }
                Button("删除…", role: .destructive) { deleting = entry }
            }
            .help(entry.path)
    }

    /// 这一段不往缓存文件夹以上走:要看别处用上面的目录树。
    private var canGoUp: Bool {
        guard let path = model.path, let root = model.cacheRealRoot else { return false }
        return path != root
    }

    private var conflictTitle: String {
        guard let batch = model.pendingUpload else { return "" }
        return batch.conflicts.count == 1 ? "「\(batch.conflicts[0])」已存在" : "\(batch.conflicts.count) 个文件已存在"
    }
}
