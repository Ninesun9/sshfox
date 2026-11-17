import Foundation
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// 对话附件:把本机文件 / 照片传进这台服务器的**公共文件夹**,发消息时附上 `@shared/…` 引用。
///
/// 为什么不直接把文件内容塞进消息:模型上下文贵、图片和二进制塞不进去,而且发出去就只属于这一个任务。
/// 放进公共文件夹,AI 用现有的 `read_file` / `list_directory` 去读(只读自动放行、照样过 PathGuard),
/// 别的任务也能接着用——这正是公共文件夹要解决的「对话之间互传文件」。
///
/// 所以附件**依赖公共文件夹开启**。关着的时候不偷偷替用户打开:那等于替用户扩大了 AI 的可读范围
/// (公共文件夹默认关闭的理由,见 AGENTS.md 6d)。
///
/// 文件名同名时自动改名(`a (1).png`),永远不覆盖公共文件夹里已有的东西——那可能是别的任务的产出。
@MainActor
final class ChatAttachmentModel: ObservableObject {
    struct Item: Identifiable {
        enum State {
            case uploading(done: UInt64, total: UInt64?)
            /// 已传好,`reference` 是给 AI 的 `@shared/…`。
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
    private var service: RemoteFileService?
    private let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("sshfox-attachments", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)

    func bind(appState: AppState, hostID: UUID) {
        guard self.appState == nil else { return }
        self.appState = appState
        self.hostID = hostID
    }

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

    /// 公共文件夹没开时的说明;开着返回 nil。
    var unavailableReason: String? {
        guard let host else { return "找不到这台服务器。" }
        guard host.sharedFolder != nil else {
            return "附件会放进这台服务器的公共文件夹,再让 AI 用 @shared/文件名 去读。"
                + "「\(host.name)」还没有开启公共文件夹,可以在服务器的连接设置里打开。"
        }
        if SharedFolder.isReadOnlyOnThisDevice {
            return "附件要上传到公共文件夹。" + SharedFolder.readOnlyNotice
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

    /// 上传中的取消;已传好的只从这条消息里拿掉(文件留在公共文件夹,别的任务可能已经在用)。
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
                guard let shared = self.host?.sharedFolder else {
                    throw RemoteFileError.operationFailed("公共文件夹已关闭。")
                }
                let service = try await self.fileService()
                let scoped = source.url.startAccessingSecurityScopedResource()
                defer { if scoped { source.url.stopAccessingSecurityScopedResource() } }
                let reference = try await Self.upload(
                    source.url, name: initial.name, sharedRoot: shared, service: service,
                    reserved: self.reservedNames(excluding: id)
                ) { bytes in
                    Task { @MainActor [weak self] in self?.update(id) { $0.state = .uploading(done: bytes, total: size) } }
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

    /// 把一个本地文件传进公共文件夹根,返回 `@shared/<实际文件名>`。
    ///
    /// 公共文件夹不存在就先建(0700);同名时改名,绝不覆盖。
    /// 静态、只依赖 `RemoteFileService`,集成测试直接拿真服务器跑它。
    nonisolated static func upload(
        _ url: URL, name: String, sharedRoot: String, service: RemoteFileService,
        reserved: Set<String> = [],
        progress: @escaping @Sendable (UInt64) -> Void
    ) async throws -> String {
        try await service.ensureDirectory(sharedRoot, permissions: SharedFolder.directoryPermissions)
        var existing = Set(try await service.listDirectory(sharedRoot).map(\.name)).union(reserved)
        let base = sanitizedName(name)
        // 同时传两个同名文件时,两边列目录看到的是同一个状态、会挑中同一个名字;
        // 后到的那个在改名那一步撞上 alreadyExists,把名字记下来换一个再试。
        for attempt in 0..<4 {
            let remoteName = RemotePath.uniqueName(base, existing: existing)
            do {
                try await service.upload(
                    from: url, to: RemoteFileEntry.join(sharedRoot, remoteName),
                    overwrite: false, progress: progress
                )
                return SharedFolder.pathPrefix + "/" + remoteName
            } catch RemoteFileError.alreadyExists where attempt < 3 {
                existing.insert(remoteName)
            }
        }
        throw RemoteFileError.alreadyExists(RemoteFileEntry.join(sharedRoot, base))
    }

    /// 远端文件名清洗:去掉 `/`、控制字符、开头的点(上传后变成隐藏文件,AI 列目录时容易漏看)。
    nonisolated static func sanitizedName(_ name: String) -> String {
        var cleaned = String(name.unicodeScalars.map { scalar -> Character in
            if scalar == "/" || CharacterSet.controlCharacters.contains(scalar) { return "_" }
            return Character(scalar)
        })
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "附件" : cleaned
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
        return body + "\n\n附件(已放在公共文件夹,文件工具可直接用这些 @shared 路径):\n" + list
    }
}

extension RemoteFileService {
    /// `mkdir -p`。SFTP 的 mkdir 只建一层,逐级检查。新建的每一层都用 `permissions`。
    func ensureDirectory(_ path: String, permissions: UInt32?) async throws {
        for directory in RemotePath.cumulativePrefixes(path) {
            if try await !exists(directory) {
                try await createDirectory(directory, permissions: permissions)
            }
        }
    }
}
