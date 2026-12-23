import Foundation

extension FileBrowserModel {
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

        enum Action { case pause, resume, retry }

        /// 确认暂停前仍有数据在传输，此时不能开始下一次传输。
        var action: Action? {
            if failure != nil {
                guard retry != nil else { return nil }
                return paused ? .resume : .retry
            }
            return canResume ? .pause : nil
        }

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

    nonisolated static func relayTotal(_ size: UInt64?) -> UInt64? {
        guard let size, size <= UInt64.max / 2 else { return nil }
        return size * 2
    }

    nonisolated static func relayProgress(_ size: UInt64?, _ uploading: Bool, _ bytes: UInt64) -> UInt64 {
        guard uploading, let size, size <= UInt64.max - bytes else { return bytes }
        return size + bytes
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
