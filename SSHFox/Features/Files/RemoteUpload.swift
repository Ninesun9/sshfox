import Foundation

/// 「放进去,但绝不覆盖」的上传:对话附件(传进工作区)和「发送到另一台服务器」共用。
///
/// 这两处的落点里都可能有别人的东西——工作区里是用户的代码,对方服务器的目录里是那边的文件——
/// 所以同名一律改名(`a (1).png`),不给覆盖的选项。要覆盖用文件页的上传,那里会先问。
enum RemoteUpload {
    /// 把本地文件传进 `directory`,返回实际用的文件名。
    ///
    /// - `createWith`:非 nil 时目录不存在就逐级建出来(用这个权限);nil 时目录必须已经存在,
    ///   不替用户在别人的机器上凭空造目录。
    /// - `reserved`:同一批里别的文件已经占了的名字(还在传的也算)。
    ///
    /// 静态、只依赖 `RemoteFileService`,集成测试直接拿真服务器跑。
    static func uploadUnique(
        _ url: URL,
        name: String,
        into directory: String,
        service: RemoteFileService,
        createWith permissions: UInt32? = nil,
        reserved: Set<String> = [],
        progress: @escaping @Sendable (UInt64) -> Void
    ) async throws -> String {
        if let permissions {
            try await service.ensureDirectory(directory, permissions: permissions)
        }
        var existing = Set(try await service.listDirectory(directory).map(\.name)).union(reserved)
        let base = sanitizedName(name)
        // 同时传两个同名文件时,两边列目录看到的是同一个状态、会挑中同一个名字;
        // 后到的那个在改名那一步撞上 alreadyExists,把名字记下来换一个再试。
        for attempt in 0..<4 {
            let remoteName = RemotePath.uniqueName(base, existing: existing)
            do {
                try await service.upload(
                    from: url, to: RemoteFileEntry.join(directory, remoteName),
                    overwrite: false, progress: progress
                )
                return remoteName
            } catch RemoteFileError.alreadyExists where attempt < 3 {
                existing.insert(remoteName)
            }
        }
        throw RemoteFileError.alreadyExists(RemoteFileEntry.join(directory, base))
    }

    /// 远端文件名清洗:去掉 `/`、控制字符、开头的点(上传后变成隐藏文件,列目录时容易漏看)。
    static func sanitizedName(_ name: String) -> String {
        var cleaned = String(name.unicodeScalars.map { scalar -> Character in
            if scalar == "/" || CharacterSet.controlCharacters.contains(scalar) { return "_" }
            return Character(scalar)
        })
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "附件" : cleaned
    }
}

extension RemoteFileService {
    /// `mkdir -p`。SFTP 的 mkdir 只建一层,逐级检查。新建的每一层都用 `permissions`。
    /// 返回是否真的新建了(最后一层原本不存在)。
    @discardableResult
    func ensureDirectory(_ path: String, permissions: UInt32?) async throws -> Bool {
        var created = false
        for directory in RemotePath.cumulativePrefixes(path) {
            if try await !exists(directory) {
                try await createDirectory(directory, permissions: permissions)
                created = true
            }
        }
        return created
    }
}
