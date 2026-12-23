import Foundation
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// 对话附件:把本机文件 / 照片传进**当前任务的工作区**(`sshfox-attachments/`),
/// 发消息时附上工作区内的相对路径,AI 用现有的 `read_file` / `list_directory` 去读
/// (只读自动放行、照样过 PathGuard,不需要给 AI 开任何额外的读取范围)。
///
/// 为什么不直接把文件内容塞进消息:模型上下文贵、图片和二进制塞不进去。
///
/// 目录第一次建出来时(0700)顺手放一个内容为 `*` 的 `.gitignore`,
/// 让附件对 git 隐身——不然用户一传截图,`git status` 里就多出一堆未跟踪文件。
/// 文件名同名时自动改名(`a (1).png`),永远不覆盖工作区里已有的东西。
@MainActor
final class ChatAttachmentModel: ObservableObject {
    struct Item: Identifiable {
        enum State {
            case uploading(done: UInt64, total: UInt64?)
            /// 已传好,`reference` 是给 AI 的工作区相对路径(`sshfox-attachments/…`)。
            case ready(reference: String)
            case failed(String)
        }

        let id = UUID()
        let name: String
        let source: Source
        var state: State
        var task: Task<Void, Never>?

        var isReady: Bool { if case .ready = state { return true } else { return false } }
        var isUploading: Bool { if case .uploading = state { return true } else { return false } }
    }

    enum Source {
        /// 从文件选择器 / 拖拽来的。可能是安全作用域 URL,读的时候再声明访问。
        case picked(URL)
        /// App 自己写的临时副本(照片),传完删掉。
        case temporary(URL)

        var url: URL {
            switch self {
            case .picked(let url), .temporary(let url): return url
            }
        }
    }

    @Published private(set) var items: [Item] = []
    @Published var notice: String?

    /// 由页面在出现时绑定(`@StateObject` 只能无参构造,EnvironmentObject 在 init 里还拿不到)。
    private var appState: AppState?
    private var hostID: UUID?
    private var workspacePath: String?
    private var service: RemoteFileService?
    private let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("sshfox-attachments", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    func bind(appState: AppState, hostID: UUID, workspacePath: String) {
        guard self.appState == nil else { return }
        self.appState = appState
        self.hostID = hostID
        self.workspacePath = workspacePath
    }

    /// 工作区里放附件的目录名。
    nonisolated static let directoryName = "sshfox-attachments"

    deinit {
        try? FileManager.default.removeItem(at: scratch)
    }

    var isEmpty: Bool { items.isEmpty }
    var hasUploading: Bool { items.contains(where: \.isUploading) }
    var readyReferences: [String] {
        items.compactMap { if case .ready(let reference) = $0.state { return reference } else { return nil } }
    }

    private var host: SSHHost? {
        guard let appState, let hostID else { return nil }
        return appState.database.host(id: hostID)
    }

    /// 传不了时的说明;能传返回 nil。
    var unavailableReason: String? {
        guard host != nil else { return "找不到这台服务器。" }
        guard let workspacePath, !workspacePath.isEmpty, workspacePath != "/" else {
            return "这个任务的工作区不可用,附件没有地方放。"
        }
        return nil
    }

    // MARK: - 添加

    func add(urls: [URL]) {
        if let reason = unavailableReason {
            notice = reason
            return
        }
        let folders = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        if !folders.isEmpty {
            notice = "暂不支持把文件夹作为附件,可以先压缩成一个文件。"
        }
        for url in urls where !folders.contains(url) {
            start(Item(name: url.lastPathComponent, source: .picked(url), state: .uploading(done: 0, total: nil)))
        }
    }

    /// 相册里选的照片:先落成临时文件再上传。
    func add(photos: [PhotosPickerItem]) {
        if let reason = unavailableReason {
            notice = reason
            return
        }
        for (index, photo) in photos.enumerated() {
            Task {
                do {
                    guard let data = try await photo.loadTransferable(type: Data.self) else {
                        notice = "有一张照片读取失败。"
                        return
                    }
                    let ext = photo.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                    let name = Self.photoFileName(date: Date(), index: index, ext: ext)
                    let dir = scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let url = dir.appendingPathComponent(name)
                    try data.write(to: url)
                    start(Item(name: name, source: .temporary(url), state: .uploading(done: 0, total: nil)))
                } catch {
                    notice = "照片读取失败:\(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - 移除 / 重试

    /// 上传中的取消;已传好的只从这条消息里拿掉(文件留在工作区里,不去删用户可能已经在用的东西)。
    func remove(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].task?.cancel()
        discard(items.remove(at: index))
    }

    func retry(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }),
              case .failed = items[index].state
        else { return }
        let old = items.remove(at: index)
        start(Item(name: old.name, source: old.source, state: .uploading(done: 0, total: nil)), at: index)
    }

    /// 发送之后清掉已附上的;还在传的、失败的留着。
    func takeReadyReferences() -> [String] {
        let references = readyReferences
        let sent = items.filter(\.isReady)
        items.removeAll(where: \.isReady)
        sent.forEach(discard)
        return references
    }

    private func discard(_ item: Item) {
        if case .temporary(let url) = item.source {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }

    // MARK: - 上传

    private func start(_ initial: Item, at position: Int? = nil) {
        var item = initial
        let id = item.id
        let source = item.source
        let size = (try? source.url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64($0) }
        item.state = .uploading(done: 0, total: size)
        item.task = Task { [weak self] in
            guard let self else { return }
            let background = PlatformBackgroundTask(name: "sshfox-attachment") { [weak self] in
                self?.items.first { $0.id == id }?.task?.cancel()
            }
            defer { background.end() }
            do {
                guard let workspace = self.workspacePath else {
                    throw RemoteFileError.operationFailed("这个任务的工作区不可用。")
                }
                let service = try await self.fileService()
                let scoped = source.url.startAccessingSecurityScopedResource()
                defer { if scoped { source.url.stopAccessingSecurityScopedResource() } }
                let reference = try await Self.upload(
                    source.url, name: initial.name, workspace: workspace, service: service,
                    scratch: self.scratch, reserved: self.reservedNames(excluding: id)
                ) { [weak self] bytes in
                    Task { @MainActor [weak self] in
                        self?.update(id) { item in
                            guard case .uploading = item.state else { return }
                            item.state = .uploading(done: bytes, total: size)
                        }
                    }
                }
                self.update(id) {
                    $0.state = .ready(reference: reference)
                    $0.task = nil
                }
                if case .temporary(let url) = source {
                    try? FileManager.default.removeItem(at: url)
                }
            } catch is CancellationError {
                // remove() 已经把它拿掉了。
            } catch {
                if case RemoteFileError.connectionLost = error { self.service = nil }
                if error is SSHServiceError { self.service = nil }
                self.update(id) {
                    $0.state = .failed(error.localizedDescription)
                    $0.task = nil
                }
                // 失败原因在附件条上只有一个图标,手机上没有悬停提示,这里弹出来说清楚。
                self.notice = "「\(initial.name)」上传失败:\(error.localizedDescription)"
            }
        }
        if let position, position <= items.count {
            items.insert(item, at: position)
        } else {
            items.append(item)
        }
    }

    /// 同一批里其他附件已经占用的远端名字(还在传的也算),避免两张同名截图互相改名打架。
    private func reservedNames(excluding id: UUID) -> Set<String> {
        Set(items.filter { $0.id != id }.compactMap { item -> String? in
            if case .ready(let reference) = item.state { return (reference as NSString).lastPathComponent }
            return nil
        })
    }

    private func update(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    private func fileService() async throws -> RemoteFileService {
        if let service { return service }
        guard let host, let appState else { throw RemoteFileError.operationFailed("找不到这台服务器。") }
        guard let secret = appState.hostSecret(for: host) else {
            throw RemoteFileError.operationFailed("主机「\(host.name)」缺少凭据,请先在连接设置里保存密码或私钥。")
        }
        let made = await appState.sshSessions.fileService(for: host, secret: secret)
        service = made
        return made
    }

    // MARK: - 纯逻辑(可测)

    /// 把一个本地文件传进工作区的 `sshfox-attachments/`,返回给 AI 的相对路径。
    ///
    /// 目录不存在就建(0700),新建时顺手写一个 `*` 的 `.gitignore`;同名时改名,绝不覆盖。
    /// 静态、只依赖 `RemoteFileService`,集成测试直接拿真服务器跑它。
    nonisolated static func upload(
        _ url: URL, name: String, workspace: String, service: RemoteFileService,
        scratch: URL, reserved: Set<String> = [],
        progress: @escaping @Sendable (UInt64) -> Void
    ) async throws -> String {
        let directory = RemoteFileEntry.join(workspace, directoryName)
        if try await service.ensureDirectory(directory, permissions: 0o700) {
            await writeGitIgnore(in: directory, service: service, scratch: scratch)
        }
        let remoteName = try await RemoteUpload.uploadUnique(
            url, name: name, into: directory, service: service, reserved: reserved, progress: progress
        )
        return directoryName + "/" + remoteName
    }

    /// 目录里放一个内容为 `*` 的 `.gitignore`:连它自己在内整个目录对 git 隐身。
    /// 写不进去不算失败——附件本身照样能传。
    private nonisolated static func writeGitIgnore(
        in directory: String, service: RemoteFileService, scratch: URL
    ) async {
        let local = scratch.appendingPathComponent("gitignore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: local) }
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            try Data("*\n".utf8).write(to: local)
            try await service.upload(
                from: local, to: RemoteFileEntry.join(directory, ".gitignore"), overwrite: false
            ) { _ in }
        } catch {}
    }

    /// 照片没有文件名(相册给的是资源 id),按时间起一个,同一批用序号区分。
    nonisolated static func photoFileName(date: Date, index: Int, ext: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let suffix = index == 0 ? "" : "-\(index + 1)"
        return "照片-\(formatter.string(from: date))\(suffix).\(ext)"
    }

    /// 发给 AI 的正文:用户的话 + 附件清单。只附件不打字时给一句默认的开场。
    nonisolated static func compose(text: String, references: [String]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !references.isEmpty else { return trimmed }
        let list = references.map { "- \($0)" }.joined(separator: "\n")
        let body = trimmed.isEmpty ? "请先看一下我上传的附件。" : trimmed
        return body + "\n\n附件(已上传到工作区,文件工具可直接用这些路径):\n" + list
    }
}
