import SwiftUI
import QuickLook
import UniformTypeIdentifiers

/// 文件浏览器和缓存面板分别持有自己的弹窗状态。
struct FileDialogState {
    var importing = false
    var showingNewFolder = false
    var newFolderName = ""
    var renaming: RemoteFileEntry?
    var renameText = ""
    var deleting: RemoteFileEntry?
}

struct FileOperationDialogs: ViewModifier {
    @ObservedObject var model: FileBrowserModel
    @Binding var dialogs: FileDialogState

    func body(content: Content) -> some View {
        content
            .fileImporter(
                isPresented: $dialogs.importing,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls): model.upload(urls)
                case .failure(let error): model.errorMessage = error.localizedDescription
                }
            }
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
            .alert("新建文件夹", isPresented: $dialogs.showingNewFolder) {
                TextField("名称", text: $dialogs.newFolderName)
                Button("创建") {
                    let name = dialogs.newFolderName
                    Task { await model.createFolder(named: name) }
                }
                Button("取消", role: .cancel) {}
            }
            .alert(
                "重命名",
                isPresented: .init(get: { dialogs.renaming != nil }, set: { if !$0 { dialogs.renaming = nil } }),
                presenting: dialogs.renaming
            ) { entry in
                TextField("新名称", text: $dialogs.renameText)
                Button("确定") {
                    let name = dialogs.renameText
                    Task { await model.rename(entry, to: name) }
                }
                Button("取消", role: .cancel) {}
            }
            .alert(
                "删除「\(dialogs.deleting?.name ?? "")」?",
                isPresented: .init(get: { dialogs.deleting != nil }, set: { if !$0 { dialogs.deleting = nil } }),
                presenting: dialogs.deleting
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

    private var uploadConflictTitle: String {
        guard let batch = model.pendingUpload else { return "" }
        if batch.conflicts.count == 1 {
            return "「\(batch.conflicts[0])」已存在"
        }
        return "\(batch.conflicts.count) 个文件已存在"
    }
}

/// 文件页、目录树和缓存面板共用预览、导出、编辑和跨服务器发送入口。
struct FileBrowserSheets: ViewModifier {
    @ObservedObject var model: FileBrowserModel
    let appState: AppState
    @Binding var choosing: PendingSendChoice?

    func body(content: Content) -> some View {
        content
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
            .sheet(item: $choosing) { choice in
                SendDirectoryPicker(host: choice.target, appState: appState, fileName: choice.entry.name) { path in
                    model.send(choice.entry, to: choice.target, destination: .directory(path))
                }
            }
    }
}

// MARK: - 拖出到访达 / 文件

extension FileBrowserModel {
    /// 拖拽起点。文件在**放下时**才下载(`registerFileRepresentation` 的加载闭包),
    /// 拖起来的那一刻不发任何请求——用户可能只是拖着看看又放回去。
    /// 目录不支持拖出(SFTP 没有递归下载,一棵大目录树也不该在一次拖拽里拉下来)。
    func dragItem(for entry: RemoteFileEntry) -> NSItemProvider {
        let provider = NSItemProvider()
        guard entry.kind == .file || entry.kind == .symlink else { return provider }
        provider.suggestedName = entry.name
        let type = UTType(filenameExtension: (entry.name as NSString).pathExtension) ?? .data
        provider.registerFileRepresentation(
            forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all
        ) { [weak self] completion in
            let progress = Progress(totalUnitCount: 1)
            Task { @MainActor in
                guard let self, let url = await self.fetch(entry) else {
                    completion(nil, false, RemoteFileError.operationFailed("下载「\(entry.name)」失败"))
                    return
                }
                progress.completedUnitCount = 1
                // false = 不是原地打开,系统会把文件拷到放下的位置。
                completion(url, false, nil)
            }
            return progress
        }
        return provider
    }
}
