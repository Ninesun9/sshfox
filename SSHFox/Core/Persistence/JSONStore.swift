import Foundation
import Darwin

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
    private static var protectedURLs: Set<URL> = []

    enum LoadResult<T> {
        case value(T)
        case missing
        /// 读取或解码失败。备份地址为空时原件留在原位并禁止覆盖。
        case corrupted(backupURL: URL?)

        var value: T? {
            if case .value(let v) = self { return v }
            return nil
        }
    }

    /// 数据目录。
    ///
    /// 放在 Application Support 而不是 Documents:Documents 默认参与 iCloud 备份,
    /// 而任务转录里有用户的源码内容、grep 结果、命令输出和远端路径——
    /// 设置页写的是「任务记录只保存在本机」,同步进 iCloud 备份与这句话矛盾。
    /// 所以换到 Application Support 并显式标记不参与备份。
    ///
    /// 老版本的数据在 Documents/sshfox-db,首次访问时整体迁移过来;
    /// 迁移失败则继续用老位置,宁可不搬也不能丢。
    static var baseDirectory: URL = {
        let fm = FileManager.default
        #if os(macOS)
        // macOS 端(SSHFoxMac)不在沙盒里:Documents 是用户真实的「文稿」目录,
        // 去探测里面的老数据会触发系统的文件访问授权弹窗,而 macOS 端也根本没有老数据可搬。
        // Application Support 在非沙盒下是所有 App 共用的,所以按 bundle id 再分一层。
        let supportRoot = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return prepared(
            supportRoot
                .appendingPathComponent(Bundle.main.bundleIdentifier ?? "dev.ninesun.SSHFoxMac")
                .appendingPathComponent("sshfox-db", isDirectory: true)
        )
        #else
        let legacy = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("sshfox-db", isDirectory: true)

        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else {
            return prepared(legacy)
        }
        let target = support.appendingPathComponent("sshfox-db", isDirectory: true)

        if migrateIfPossible(from: legacy, to: target) {
            return prepared(target)
        }
        return prepared(legacy)
        #endif
    }()

    /// 确保目录存在并标记为不参与 iCloud / iTunes 备份。
    private static func prepared(_ dir: URL) -> URL {
        var dir = dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }

    /// 把旧目录搬到新位置。返回是否可以使用新位置。
    ///
    /// 三种情况都要能安全落地:没有旧数据(直接用新位置)、只有旧数据(整体搬)、
    /// 两边都有(逐个补齐新位置缺失的文件,已存在的不覆盖——新位置的更新)。
    private static func migrateIfPossible(from legacy: URL, to target: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacy.path) else { return true }

        if !fm.fileExists(atPath: target.path) {
            do {
                try fm.createDirectory(
                    at: target.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try fm.moveItem(at: legacy, to: target)
                return true
            } catch {
                return false
            }
        }

        guard let entries = try? fm.contentsOfDirectory(atPath: legacy.path) else { return false }
        var allMoved = true
        for name in entries {
            let destination = target.appendingPathComponent(name)
            guard !fm.fileExists(atPath: destination.path) else { continue }
            do {
                try fm.moveItem(at: legacy.appendingPathComponent(name), to: destination)
            } catch {
                allMoved = false
            }
        }
        // 有文件没搬成功就继续留在旧位置,避免出现「一半数据在这、一半在那」。
        return allMoved
    }

    /// 记录当前 schema 版本。未来的不兼容迁移在这里分支处理。
    static func migrateIfNeeded() {
        let stored = UserDefaults.standard.integer(forKey: schemaVersionKey)
        guard stored != schemaVersion else { return }
        // stored == 0 表示首次安装或 schema 版本引入之前的旧版本,当前无需转换。
        UserDefaults.standard.set(schemaVersion, forKey: schemaVersionKey)
    }

    // 不让系统根据磁盘状态推断目录并添加尾斜杠，否则移走同名目录会改变写保护键。
    private static func fileURL(_ filename: String) -> URL {
        baseDirectory.appendingPathComponent(filename, isDirectory: false)
    }

    /// 带失败区分的加载。
    static func loadResult<T: Codable>(_ type: T.Type, from filename: String) -> LoadResult<T> {
        let url = fileURL(filename)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return .missing
        } catch {
            // 权限、锁屏和磁盘错误不代表文件损坏。保留原件，本次运行禁止覆盖。
            _ = protectionLock.withLock { protectedURLs.insert(url) }
            return .corrupted(backupURL: nil)
        }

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
            // Set.insert 返回 (inserted:memberAfterInsert:),不丢掉的话 withLock 的返回值会告警。
            protectionLock.withLock {
                _ = protectedURLs.insert(url)
            }
            return nil
        }
    }

    @discardableResult
    static func save<T: Codable>(_ value: T, to filename: String) -> Bool {
        let url = fileURL(filename)
        guard !protectionLock.withLock({ protectedURLs.contains(url) }) else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(value) else { return false }
        // 文件保护沿用系统默认的 UntilFirstUserAuthentication,刻意不升到 complete:
        // complete 在锁屏后连写入都会失败,而任务转录恰恰可能在用户锁屏时被保存,
        // 静默写失败就是丢对话。这与 Keychain 用 AfterFirstUnlock 是同一个取舍。
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch { return false }
    }

    @discardableResult
    static func delete(filename: String) -> Bool {
        let url = fileURL(filename)
        guard !protectionLock.withLock({ protectedURLs.contains(url) }) else { return false }
        // 仅移除单个文件，绝不递归删除占用同名路径的目录。
        return unlink(url.path) == 0 || errno == ENOENT
    }
}
