import Foundation

/// 极简 JSON 文件存储。V0.1 骨架用它代替 SwiftData,把编译风险降到零;
/// 后续可平滑迁移到 SwiftData/SQLite(见 README_DEV)。
///
/// 数据安全约定(重要):
/// 解码失败时**不能**当作"没有数据"静默返回 nil ——上层会以空集合初始化,
/// 下一次保存就会把用户的主机/任务全部覆盖掉。
/// 因此这里区分三种情况:
/// - 文件不存在        → `.missing`,正常的首次启动。
/// - 文件存在但解码失败 → 把原文件重命名隔离为 `<name>.corrupt-<时间戳>.json`,返回 `.corrupted`。
/// - 解码成功          → `.value`。
///
/// 另:给模型加字段时一律用 Optional 或带默认值的属性,旧文件才能继续解码。
enum JSONStore {
    /// 存储格式版本。将来做不兼容迁移时递增,并在 `migrateIfNeeded` 里处理。
    static let schemaVersion = 1
    private static let schemaVersionKey = "sshfox.schemaVersion"
    /// 隔离失败的数据文件绝不能再写入，否则会把尚未备份的原始数据覆盖。
    private static let protectionLock = NSLock()
    private static var writeProtectedFilenames: Set<String> = []

    enum LoadResult<T> {
        case value(T)
        case missing
        /// 解码失败,原文件已隔离备份到 `backupURL`。
        case corrupted(backupURL: URL?)

        var value: T? {
            if case .value(let v) = self { return v }
            return nil
        }
    }

    static var baseDirectory: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("sshfox-db", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// 记录当前 schema 版本。未来的不兼容迁移在这里分支处理。
    static func migrateIfNeeded() {
        let stored = UserDefaults.standard.integer(forKey: schemaVersionKey)
        guard stored != schemaVersion else { return }
        // stored == 0 表示首次安装或 schema 版本引入之前的旧版本,当前无需转换。
        UserDefaults.standard.set(schemaVersion, forKey: schemaVersionKey)
    }

    /// 带失败区分的加载。
    static func loadResult<T: Codable>(_ type: T.Type, from filename: String) -> LoadResult<T> {
        let url = baseDirectory.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url)
        else { return .missing }

        // 空文件视为不存在(上一次写入被中断)。
        if data.isEmpty { return .missing }

        do {
            return .value(try JSONDecoder().decode(T.self, from: data))
        } catch {
            return .corrupted(backupURL: quarantine(url: url))
        }
    }

    /// 兼容旧调用点的便捷版本。解码失败同样会隔离原文件,不会静默丢数据。
    static func load<T: Codable>(_ type: T.Type, from filename: String) -> T? {
        loadResult(type, from: filename).value
    }

    /// 把无法解码的文件改名保留,避免被后续保存覆盖。
    private static func quarantine(url: URL) -> URL? {
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let backup = url.deletingPathExtension()
            .appendingPathExtension("corrupt-\(stamp)")
            .appendingPathExtension("json")
        do {
            try FileManager.default.moveItem(at: url, to: backup)
            return backup
        } catch {
            protectionLock.withLock {
                writeProtectedFilenames.insert(url.lastPathComponent)
            }
            return nil
        }
    }

    static func save<T: Codable>(_ value: T, to filename: String) {
        let isWriteProtected = protectionLock.withLock {
            writeProtectedFilenames.contains(filename)
        }
        guard !isWriteProtected else {
            // 原文件仍在原位且没有可靠备份。宁可拒绝本次保存，也不能覆盖用户数据。
            return
        }
        let url = baseDirectory.appendingPathComponent(filename)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func delete(filename: String) {
        let url = baseDirectory.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: url)
    }
}
