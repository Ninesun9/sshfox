import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// 文件管理页的状态:当前目录、列表、进行中的传输。
///
/// 只在文件页打开时才连 SFTP(服务器列表页一个请求都不发,硬约束 4c)。
/// 走的是 `CitadelSSHService` 里独立的第三条连接,和 AI 的命令、终端互不影响。
@MainActor
final class FileBrowserModel: ObservableObject {
    enum Start: Equatable {
        case home
        case cache
        case path(String)
    }

    struct Transfer: Identifiable {
        enum Direction { case upload, download }
        let id = UUID()
        let name: String
        let direction: Direction
        let total: UInt64?
        var canResume = false
        var paused = false
        var done: UInt64 = 0
        var task: Task<Void, Never>?
        /// 失败原因。失败的传输留在列表里等用户重试或移除,不能一闪就没了——
        /// 用户可能根本没看到那条红字,以为文件已经传上去了。
        var failure: String?
        /// 重新发起同一个传输(新开一条,旧的这条移除)。
        var retry: (@MainActor () -> Void)?

        var fraction: Double? {
            guard let total, total > 0 else { return nil }
            return min(1, Double(done) / Double(total))
        }
    }

    /// 上传遇到同名文件时,等用户决定怎么办。
    struct UploadBatch: Identifiable {
        let id = UUID()
        let files: [URL]
        let conflicts: [String]
        let destination: String
    }

    enum UploadConflictPolicy {
        case replace
        case keepBoth
        case skip
    }

    /// 下载完之后做什么。
    enum DownloadIntent {
        /// 用 Quick Look 打开(iOS 上预览页自带分享按钮)。
        case preview
        /// 存到用户选的位置。
        case export
    }

    let host: SSHHost
    private let appState: AppState

    @Published private(set) var path: String?
    @Published private(set) var entries: [RemoteFileEntry] = []
    @Published private(set) var isLoading = false
    @Published private(set) var transfers: [Transfer] = []
    /// 缓存文件夹 realpath 之后的绝对路径,用来判断「当前在不在缓存文件夹里」。
    @Published private(set) var cacheRealRoot: String?
    @Published var errorMessage: String?
    /// 成功类的一次性提示(比如「已发送到 B」)。传输行成功后就消失了,不留一句话用户不知道去哪找。
    @Published var statusMessage: String?
    @Published var showHidden = false
    @Published var exchange: FileExchange?
    @Published var editingFile: RemoteFileEntry?
    @Published var previewURL: URL?
    @Published var exportURL: URL?
    @Published var pendingUpload: UploadBatch?

    /// 每次发起加载自增;结果回来时对不上号就丢掉——用户已经点进别的目录了。
    private var loadGeneration = 0
    private let downloadDirectory: URL

    init(host: SSHHost, appState: AppState) {
        self.host = host
        self.appState = appState
        self.downloadDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sshfox-downloads", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    deinit {
        // 下载的临时副本只为预览 / 导出服务,页面关了就清掉——里面可能是用户的源码或日志。
        try? FileManager.default.removeItem(at: downloadDirectory)
    }

    var visibleEntries: [RemoteFileEntry] {
        RemoteFileEntry.sorted(showHidden ? entries : entries.filter { !$0.isHidden })
    }

    var isInCacheFolder: Bool {
        guard let path, let cacheRealRoot else { return false }
        return RemotePath.isInside(path, root: cacheRealRoot)
    }

    var hasActiveTransfers: Bool { !transfers.isEmpty }

    /// 列某个目录但不切换当前目录——给目录树展开子节点用。失败时记下错误并返回 nil。
    func children(of directory: String) async -> [RemoteFileEntry]? {
        do {
            let list = try await fileService().listDirectory(directory)
            return RemoteFileEntry.sorted(showHidden ? list : list.filter { !$0.isHidden })
        } catch {
            handle(error)
            return nil
        }
    }

    // MARK: - 连接

    private func fileService() async throws -> RemoteFileService {
        guard let live = appState.database.host(id: host.id),
              SSHSessionManager.sameEndpoint(live, host) else {
            throw RemoteFileError.operationFailed("连接设置已变化，请关闭后重新打开文件管理。")
        }
        guard let secret = appState.hostSecret(for: live) else {
            throw RemoteFileError.operationFailed("主机「\(live.name)」缺少凭据,请先在连接设置里保存密码或私钥。")
        }
        // 会话复用由管理器负责，避免在面板里长期持有改密前的实例。
        return await appState.sshSessions.fileService(for: live, secret: secret)
    }

    func browserService() async throws -> BrowserFileService {
        guard let service = try await fileService() as? BrowserFileService else {
            throw RemoteFileError.operationFailed("当前连接不支持远程编辑。")
        }
        return service
    }

    private func handle(_ error: Error) {
        if error is CancellationError { return }
        errorMessage = error.localizedDescription
    }

    // MARK: - 浏览

    func start(_ start: Start) async {
        guard path == nil else { return }
        switch start {
        case .home: await open(".")
        case .cache: await openCacheFolder()
        case .path(let p): await open(p)
        }
        await resolveCacheRoot()
    }

    func open(_ target: String) async {
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        defer { if generation == loadGeneration { isLoading = false } }
        do {
            let service = try await fileService()
            let resolved = try await service.realPath(target)
            let list = try await service.listDirectory(resolved)
            guard generation == loadGeneration else { return }
            path = resolved
            entries = list
            errorMessage = nil
        } catch {
            guard generation == loadGeneration else { return }
            handle(error)
        }
    }

    /// 静默刷新:回到前台、传输完成后用,失败不弹错(列表还是上一次的,不影响继续操作)。
    func refresh(silent: Bool = false) async {
        guard let path else { return }
        if silent {
            guard !isLoading else { return }
            let generation = loadGeneration
            guard let service = try? await fileService(),
                  let list = try? await service.listDirectory(path),
                  generation == loadGeneration, self.path == path
            else { return }
            if list != entries { entries = list }
        } else {
            await open(path)
        }
    }

    func goUp() async {
        guard let path, let parent = RemotePath.parent(of: path) else { return }
        await open(parent)
    }

    func activate(_ entry: RemoteFileEntry) async {
        switch entry.kind {
        case .directory:
            await open(entry.path)
        case .symlink:
            // 链接可能指向目录也可能指向文件,点到时才 stat 一次(列表时不逐个查)。
            do {
                let kind = try await fileService().itemKind(entry.path)
                if kind == .directory {
                    await open(entry.path)
                } else {
                    download(entry, intent: .preview)
                }
            } catch {
                handle(error)
            }
        case .file, .other:
            download(entry, intent: .preview)
        }
    }

    /// 打开缓存文件夹,不存在就建出来(0700,相当于 `mkdir -p`)。
    func openCacheFolder() async {
        let cache = (appState.database.host(id: host.id) ?? host).cacheFolder
        do {
            let service = try await fileService()
            try await service.ensureDirectory(cache, permissions: CacheFolder.directoryPermissions)
            await open(cache)
            await resolveCacheRoot()
        } catch {
            handle(error)
        }
    }

    private func resolveCacheRoot() async {
        let cache = (appState.database.host(id: host.id) ?? host).cacheFolder
        guard let service = try? await fileService() else {
            cacheRealRoot = nil
            return
        }
        cacheRealRoot = try? await service.realPath(cache)
    }

    // MARK: - 下载

    func download(_ entry: RemoteFileEntry, intent: DownloadIntent) {
        fetch(entry, retryIntent: intent) { [weak self] url in
            guard let url else { return }
            switch intent {
            case .preview: self?.previewURL = url
            case .export: self?.exportURL = url
            }
        }
    }

    /// 下载到本机临时目录,传完(或失败、取消)后回调;失败时回调 nil。
    /// 拖拽到访达(`dragItem`)要等文件真正落地,所以单独暴露成 async。
    func fetch(_ entry: RemoteFileEntry) async -> URL? {
        await withCheckedContinuation { continuation in
            fetch(entry) { continuation.resume(returning: $0) }
        }
    }

    private func fetch(
        _ entry: RemoteFileEntry, retryIntent: DownloadIntent = .preview,
        destination: URL? = nil, checkpoint: FileCheckpoint = FileCheckpoint(),
        then: @escaping @MainActor (URL?) -> Void
    ) {
        let destination = destination ?? downloadDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(entry.name)
        let transfer = Transfer(name: entry.name, direction: .download, total: entry.size,
                                canResume: entry.kind == .file)
        // 拖出到访达的回调只能恢复一次，重试改走预览。普通下载保留原来的导出意图。
        run(transfer, retry: { [weak self] in
            self?.fetch(entry, retryIntent: retryIntent, destination: destination, checkpoint: checkpoint) { url in
                guard let url else { return }
                switch retryIntent {
                case .preview: self?.previewURL = url
                case .export: self?.exportURL = url
                }
            }
        }) { service, progress in
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            if entry.kind == .file, let browser = service as? BrowserFileService {
                try await browser.resumeDownload(entry.path, to: destination, checkpoint: checkpoint, progress: progress)
            } else {
                try await service.download(entry.path, to: destination, progress: progress)
            }
        } onEnd: { succeeded in
            then(succeeded ? destination : nil)
        }
    }

    /// 上传 / 下载共用的执行流程:进度、取消、失败留档、切后台时争取收尾时间。
    private func run(
        _ initial: Transfer,
        retry: @escaping @MainActor () -> Void,
        work: @escaping (RemoteFileService, @escaping @Sendable (UInt64) -> Void) async throws -> Void,
        onEnd: @escaping @MainActor (_ succeeded: Bool) -> Void
    ) {
        var transfer = initial
        transfer.retry = retry
        let id = transfer.id
        transfer.task = Task { [weak self] in
            guard let self else { return }
            let background = PlatformBackgroundTask(name: "sshfox-transfer") { [weak self] in
                if initial.canResume { self?.pause(id) } else { self?.cancel(id) }
            }
            defer { background.end() }
            do {
                let service = try await self.fileService()
                try await work(service) { [weak self] bytes in
                    Task { @MainActor [weak self] in self?.updateProgress(id, bytes) }
                }
                self.finishTransfer(id)
                onEnd(true)
            } catch {
                if let index = self.transfers.firstIndex(where: { $0.id == id }), self.transfers[index].paused {
                    self.transfers[index].failure = "已暂停 · " + RemotePath.formatBytes(self.transfers[index].done)
                    self.transfers[index].task = nil
                } else if Task.isCancelled || error is CancellationError {
                    self.finishTransfer(id)
                } else {
                    self.failTransfer(id, error)
                }
                onEnd(false)
            }
        }
        transfers.append(transfer)
    }

    // MARK: - 上传

    /// 从「文件」选回来的 URL。先查同名,有冲突就交给用户决定。
    func upload(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard let destination = path else {
            // 不能静默丢掉:用户刚拖进来,什么都没发生只会以为拖放坏了。
            errorMessage = "还没连上这个目录,等列表出来后再拖进来。"
            return
        }
        let folders = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        if !folders.isEmpty {
            errorMessage = "暂不支持上传文件夹(\(folders.map(\.lastPathComponent).joined(separator: "、")))。"
                + "可以先压缩成一个文件再传。"
        }
        let urls = urls.filter { !folders.contains($0) }
        guard !urls.isEmpty else { return }
        let existing = Set(entries.map(\.name))
        let conflicts = urls.map(\.lastPathComponent).filter { existing.contains($0) }
        if conflicts.isEmpty {
            perform(UploadBatch(files: urls, conflicts: [], destination: destination), policy: .keepBoth)
        } else {
            pendingUpload = UploadBatch(files: urls, conflicts: conflicts, destination: destination)
        }
    }

    func resolvePendingUpload(_ policy: UploadConflictPolicy) {
        guard let batch = pendingUpload else { return }
        pendingUpload = nil
        perform(batch, policy: policy)
    }

    private func perform(_ batch: UploadBatch, policy: UploadConflictPolicy) {
        var taken = Set(entries.map(\.name))
        for url in batch.files {
            var name = url.lastPathComponent
            var overwrite = false
            if taken.contains(name) {
                switch policy {
                case .skip: continue
                case .replace: overwrite = true
                case .keepBoth: name = RemotePath.uniqueName(name, existing: taken)
                }
            }
            taken.insert(name)
            startUpload(url, to: RemoteFileEntry.join(batch.destination, name), overwrite: overwrite)
        }
    }

    private func startUpload(_ url: URL, to remotePath: String, overwrite: Bool, checkpoint: FileCheckpoint = FileCheckpoint()) {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64($0) }
        let transfer = Transfer(
            name: (remotePath as NSString).lastPathComponent, direction: .upload, total: size, canResume: !overwrite
        )
        run(transfer, retry: { [weak self] in
            self?.startUpload(url, to: remotePath, overwrite: overwrite, checkpoint: checkpoint)
        }) { service, progress in
            // 从「文件」App 选回来的是安全作用域 URL,读之前必须声明访问,传完再释放。
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if !overwrite, let browser = service as? BrowserFileService {
                try await browser.resumeUpload(from: url, to: remotePath, checkpoint: checkpoint, progress: progress)
            } else {
                // 覆盖写入保留原文件权限与属主，失败后整份重传。
                try await service.upload(from: url, to: remotePath, overwrite: overwrite, progress: progress)
            }
        } onEnd: { [weak self] _ in
            // 失败也刷新:覆盖写入失败时,远端文件可能已经被截断了一部分。
            Task { await self?.refresh(silent: true) }
        }
    }

    func pause(_ transferID: UUID) {
        guard let index = transfers.firstIndex(where: { $0.id == transferID }),
              transfers[index].canResume, transfers[index].failure == nil else { return }
        transfers[index].paused = true
        transfers[index].task?.cancel()
    }

    /// 进行中的取消;已失败的直接从列表移除。
    func cancel(_ transferID: UUID) {
        guard let transfer = transfers.first(where: { $0.id == transferID }) else { return }
        if transfer.failure != nil {
            finishTransfer(transferID)
        } else {
            if let index = transfers.firstIndex(where: { $0.id == transferID }) { transfers[index].paused = false }
            transfer.task?.cancel()
        }
    }

    func retry(_ transferID: UUID) {
        guard let transfer = transfers.first(where: { $0.id == transferID }),
              transfer.failure != nil, let retry = transfer.retry
        else { return }
        finishTransfer(transferID)
        retry()
    }

    private func failTransfer(_ id: UUID, _ error: Error) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        transfers[index].failure = error.localizedDescription
        transfers[index].task = nil
    }

    private func updateProgress(_ id: UUID, _ bytes: UInt64) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        transfers[index].done = bytes
    }

    private func finishTransfer(_ id: UUID) {
        transfers.removeAll { $0.id == id }
    }

    // MARK: - 增删改

    func createFolder(named name: String) async {
        guard let path else { return }
        if let problem = RemotePath.nameProblem(name) {
            errorMessage = problem
            return
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await fileService().createDirectory(RemoteFileEntry.join(path, trimmed))
            await refresh()
        } catch {
            handle(error)
        }
    }

    func rename(_ entry: RemoteFileEntry, to newName: String) async {
        guard let path else { return }
        if let problem = RemotePath.nameProblem(newName) {
            errorMessage = problem
            return
        }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != entry.name else { return }
        do {
            try await fileService().rename(entry.path, to: RemoteFileEntry.join(path, trimmed))
            await refresh()
        } catch {
            handle(error)
        }
    }

    func delete(_ entry: RemoteFileEntry) async {
        do {
            try await fileService().remove(entry.path, isDirectory: entry.isDirectory)
            await refresh()
        } catch RemoteFileError.operationFailed(let detail) where entry.isDirectory {
            // SFTP 的 rmdir 只删空目录,服务器回的原因往往只是一句 "Failure"。
            errorMessage = "目录不是空的,只能删除空目录。(\(detail))"
        } catch {
            handle(error)
        }
    }
}

// MARK: - 发送到另一台服务器

/// 发到对方的哪里。
enum SendDestination: Equatable {
    /// 对方的缓存文件夹(不存在就建,0700)。
    case cacheFolder
    /// 对方的家目录。
    case home
    /// 用户在目录选择器里挑的目录(必须已存在,不替用户在别人机器上造目录)。
    case directory(String)
}

extension FileBrowserModel {
    /// 能发往的服务器:除自己以外的全部。
    var sendTargets: [SSHHost] {
        CacheFolder.sendTargets(from: appState.database.hosts, excluding: host.id)
    }

    func store(_ entry: RemoteFileEntry, on target: SSHHost) {
        guard entry.kind == .file, let size = entry.size,
              FileExchange.eligible(appState.database.resources[target.id] ?? ResourceProfile(), bytes: size, now: Date()) else {
            errorMessage = "目标条件已变化，请重新选择存储。"
            return
        }
        send(entry, to: target, destination: .cacheFolder, automatic: true)
    }

    /// 从其他主机缓存取回。重试沿用原目标目录，重新检查两端配置与源文件。
    func collect(_ entry: RemoteFileEntry, from peer: SSHHost, into directory: String) {
        guard entry.kind == .file, !entry.isHidden, !entry.name.contains("/"),
              peer.id != host.id, let live = appState.database.host(id: peer.id),
              SSHSessionManager.sameEndpoint(live, peer), live.cacheFolder == peer.cacheFolder,
              let secret = appState.hostSecret(for: live) else {
            errorMessage = "来源已变化或缺少凭据，请重新打开跨服务器文件。"
            return
        }
        let sessions = appState.sshSessions
        let scratch = downloadDirectory
        let transfer = Transfer(name: "\(live.name) → \(entry.name)", direction: .download,
                                total: Self.relayTotal(entry.size))
        run(transfer, retry: { [weak self] in
            self?.collect(entry, from: peer, into: directory)
        }) { [weak self] destination, progress in
            let source = await sessions.fileService(for: live, secret: secret)
            guard try await source.listDirectory(live.cacheFolder).contains(entry) else {
                throw RemoteFileError.operationFailed("缓存文件已变化，请重新选择。")
            }
            let name = try await Self.relay(entry, from: source, to: destination, directory: directory,
                                            createWith: nil, scratch: scratch) { uploading, bytes in
                progress(Self.relayProgress(entry.size, uploading, bytes))
            }
            self?.statusMessage = "已从「\(live.name)」取回到 \(RemoteFileEntry.join(directory, name))"
            if self?.path == directory { await self?.refresh(silent: true) }
        } onEnd: { _ in }
    }

    nonisolated static func relayTotal(_ size: UInt64?) -> UInt64? {
        guard let size, size <= UInt64.max / 2 else { return nil }
        return size * 2
    }

    nonisolated static func relayProgress(_ size: UInt64?, _ uploading: Bool, _ bytes: UInt64) -> UInt64 {
        guard uploading, let size, size <= UInt64.max - bytes else { return bytes }
        return size + bytes
    }

    /// 把一个文件发到另一台服务器。
    ///
    /// 由 App 中转(先下到本机临时目录,再传上去),两台服务器之间不建任何连接、不交换凭据。
    /// 同名自动改名,**永不覆盖**——对方目录里的东西不是这边能做主的。
    func send(_ entry: RemoteFileEntry, to target: SSHHost, destination: SendDestination, automatic: Bool = false) {
        guard entry.kind == .file || entry.kind == .symlink else {
            errorMessage = "只能发送文件。目录可以先在终端里压缩成一个文件再发。"
            return
        }
        guard let live = appState.database.host(id: target.id), SSHSessionManager.sameEndpoint(live, target),
              destination != .cacheFolder || live.cacheFolder == target.cacheFolder else {
            errorMessage = "目标主机或缓存目录已变化，请重新选择。"
            return
        }
        guard let secret = appState.hostSecret(for: live) else {
            errorMessage = "「\(live.name)」缺少凭据,请先在连接设置里保存密码或私钥。"
            return
        }
        let (directory, permissions, label): (String, UInt32?, String) = {
            switch destination {
            case .cacheFolder: return (live.cacheFolder, CacheFolder.directoryPermissions, "缓存文件夹")
            case .home: return ("~", nil, "家目录")
            case .directory(let path): return (path, nil, path)
            }
        }()
        let sessions = appState.sshSessions
        let scratch = downloadDirectory
        let size = entry.size
        let transfer = Transfer(
            name: "\(entry.name) → \(live.name)", direction: .upload, total: Self.relayTotal(size)
        )
        run(transfer, retry: { [weak self] in
            if automatic { self?.store(entry, on: live) }
            else { self?.send(entry, to: live, destination: destination) }
        }) { [weak self] source, progress in
            let service = await sessions.fileService(for: live, secret: secret)
            let name = try await Self.relay(
                entry, from: source, to: service, directory: directory,
                createWith: permissions, scratch: scratch
            ) { uploading, bytes in
                // 进度条一半是下载、一半是上传。
                progress(Self.relayProgress(size, uploading, bytes))
            }
            await MainActor.run {
                self?.statusMessage = "已发送到「\(live.name)」的\(label):\(name)"
            }
        } onEnd: { _ in }
    }

    /// 中转的纯流程,只依赖两个 `RemoteFileService`,集成测试直接拿真服务器跑。
    /// 返回对方那边实际用的文件名。本机临时副本无论成败都删掉。
    nonisolated static func relay(
        _ entry: RemoteFileEntry,
        from source: RemoteFileService,
        to destination: RemoteFileService,
        directory: String,
        createWith permissions: UInt32?,
        scratch: URL,
        progress: @escaping @Sendable (_ uploading: Bool, _ bytes: UInt64) -> Void
    ) async throws -> String {
        let folder = scratch.appendingPathComponent("relay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let local = folder.appendingPathComponent("payload")
        try await source.download(entry.path, to: local) { progress(false, $0) }
        try Task.checkCancellation()
        if entry.kind == .file, let expected = entry.size,
           try local.resourceValues(forKeys: [.fileSizeKey]).fileSize.map({ UInt64($0) }) != expected {
            throw RemoteFileError.operationFailed("文件大小已变化，请刷新后重试。")
        }
        return try await RemoteUpload.uploadUnique(
            local, name: entry.name, into: directory, service: destination, createWith: permissions
        ) { progress(true, $0) }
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
