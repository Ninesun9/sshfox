import Foundation

/// 把任务上下文同步到**用户自己的服务器**,让另一台设备连过去能接着干。
///
/// 为什么放服务器而不是别的地方:这个 App 没有自建后端,也不做云同步。
/// 但任务本来就属于某台机器上的某个目录——把上下文放回那台机器,
/// 既不引入第三方,又天然解决了"换设备怎么接上"。
///
/// ## 存在哪
///
/// `~/.sshfox/tasks/<taskID>.json`(全文)与 `<taskID>.meta.json`(索引头)。
/// 刻意放家目录而不是工作区:
/// - 工作区在 git 仓库里,对话正文混进去迟早会被误提交
/// - 家目录可以 `chmod 700`,而工作区的权限得跟着项目走
///
/// ## 拆成两个文件的原因
///
/// 列表页要显示"服务器上有哪些任务",只需要标题和时间。
/// 单文件的话列一次就要把每个任务的全文对话拖回手机——几十个任务就是几 MB。
/// meta 只有几百字节,列表一条命令全部取回。
///
/// ## 跨设备靠路径认工作区,不靠 UUID
///
/// 另一台设备上的同一个项目目录,`Workspace.id` 是不同的 UUID。
/// 所以记录里存 `workspacePath`,拉取时按路径在本机找,找不到就照它新建一个。
/// 任务本身的 UUID 是全局稳定的,可以直接复用。
enum RemoteTaskStore {

    // MARK: - 记录

    struct Record: Codable, Equatable {
        /// 格式版本。将来不兼容变更时递增,老客户端据此拒绝而不是误读。
        var schema: Int = 1
        var taskID: UUID
        var title: String
        var status: String
        /// 工作区在这台服务器上的绝对路径——跨设备认领的依据。
        var workspacePath: String
        var workspaceName: String
        var gitRoot: String?
        var tokensIn: Int?
        var tokensOut: Int?
        var enabledSkillKeys: [String]?
        var updatedAt: Date
        /// 最后写入者,用来在 UI 上说清"这是从哪台设备同步过来的"。
        var deviceLabel: String
        var messages: [ProviderMessage]

        /// 索引头:去掉正文的同一条记录。
        var meta: Meta {
            Meta(
                schema: schema, taskID: taskID, title: title, status: status,
                workspacePath: workspacePath, workspaceName: workspaceName,
                updatedAt: updatedAt, deviceLabel: deviceLabel,
                messageCount: messages.count
            )
        }
    }

    struct Meta: Codable, Equatable, Identifiable {
        var schema: Int = 1
        var taskID: UUID
        var title: String
        var status: String
        var workspacePath: String
        var workspaceName: String
        var updatedAt: Date
        var deviceLabel: String
        var messageCount: Int

        var id: UUID { taskID }
        var displayTitle: String { title.isEmpty ? "新对话" : title }
    }

    static let currentSchema = 1
    /// 单个任务全文上限。超过就不再往服务器塞——那种体量应该先让模型做阶段性总结。
    static let maxRecordBytes = 2_000_000
    /// 列表一次最多解析多少条。
    static let maxListedTasks = 100
    /// 列表输出总量上限(meta 很小,这个额度足够)。
    static let maxListBytes = 400_000
    static let listMarker = "===SSHFOX_TASK_META==="

    // MARK: - 本机设备名

    private static let deviceLabelKey = "sshfox.deviceLabel"

    /// 稳定的本机标识。
    ///
    /// 不用 `UIDevice.current.name`:iOS 16 起那个接口对未授权 App 返回的是
    /// 通用机型名,拿不到用户起的名字,还平白牵进一个 UIKit 依赖。
    /// 这里生成一次随机后缀存下来,够用来区分"这条是哪台设备写的"。
    static var deviceLabel: String {
        let defaults = UserDefaults.standard
        if let existing = defaults.string(forKey: deviceLabelKey), !existing.isEmpty {
            return existing
        }
        let suffix = String(UUID().uuidString.prefix(4))
        let label = "iPhone-\(suffix)"
        defaults.set(label, forKey: deviceLabelKey)
        return label
    }

    // MARK: - 编解码

    static func encode(_ record: Record) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(record)
    }

    static func decode(_ text: String) throws -> Record {
        guard let data = text.data(using: .utf8) else {
            throw StoreError.malformed("不是合法 UTF-8")
        }
        let record = try JSONDecoder().decode(Record.self, from: data)
        guard record.schema <= currentSchema else {
            throw StoreError.newerSchema(record.schema)
        }
        return record
    }

    enum StoreError: LocalizedError {
        case malformed(String)
        case newerSchema(Int)
        case tooLarge(Int)
        case homeUnavailable

        var errorDescription: String? {
            switch self {
            case .malformed(let detail):
                return "服务器上的任务记录无法解析:\(detail)"
            case .newerSchema(let version):
                return "这条任务是更新版本的 SSHFox 写的(格式 v\(version)),请先升级 App。"
            case .tooLarge(let size):
                return "任务上下文过大(\(size) 字节),没有同步到服务器。"
            case .homeUnavailable:
                return "无法确定远端家目录,同步已跳过。"
            }
        }
    }

    // MARK: - 远端路径

    static func directory(home: String) -> String {
        let base = home.hasSuffix("/") ? String(home.dropLast()) : home
        return base + "/.sshfox/tasks"
    }

    static func recordPath(home: String, taskID: UUID) -> String {
        "\(directory(home: home))/\(taskID.uuidString).json"
    }

    static func metaPath(home: String, taskID: UUID) -> String {
        "\(directory(home: home))/\(taskID.uuidString).meta.json"
    }

    /// 建目录并回传家目录,一次往返做两件事。
    ///
    /// `mkdir -m 700`:对话正文里有源码和命令输出,在多用户服务器上不该对别人可读。
    /// 这里用双引号让 `$HOME` 展开——命令里没有任何用户输入,不存在注入面。
    static let ensureDirectoryCommand =
        "mkdir -p -m 700 \"$HOME/.sshfox/tasks\" && printf '%s' \"$HOME\""

    private static func ensureDirectory(ssh: SSHService) async throws -> String {
        let result = try await ssh.run(ensureDirectoryCommand, cwd: nil, timeout: 20)
        let home = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.succeeded, !home.isEmpty, home.hasPrefix("/") else {
            throw StoreError.homeUnavailable
        }
        return home
    }

    // MARK: - 推送

    /// 把一条任务写到服务器。全文先写,meta 后写:
    /// 中途失败时宁可"列表里看不到",也不要"列表里有、点开是半截"。
    static func push(_ record: Record, ssh: SSHService) async throws {
        let data = try encode(record)
        guard data.count <= maxRecordBytes else {
            throw StoreError.tooLarge(data.count)
        }
        let home = try await ensureDirectory(ssh: ssh)

        try await RemoteFile.write(
            data: data, to: recordPath(home: home, taskID: record.taskID), ssh: ssh
        )
        let metaData = try JSONEncoder().encode(record.meta)
        try await RemoteFile.write(
            data: metaData, to: metaPath(home: home, taskID: record.taskID), ssh: ssh
        )
    }

    // MARK: - 拉取

    static func pull(taskID: UUID, ssh: SSHService) async throws -> Record {
        let home = try await ensureDirectory(ssh: ssh)
        switch try await RemoteFile.readText(
            path: recordPath(home: home, taskID: taskID),
            maxBytes: maxRecordBytes,
            ssh: ssh
        ) {
        case .text(let text, _):
            return try decode(text)
        case .tooLarge(let size):
            throw StoreError.tooLarge(size)
        case .notUTF8:
            throw StoreError.malformed("不是 UTF-8 文本")
        case .unreadable(let detail):
            throw StoreError.malformed(detail)
        }
    }

    // MARK: - 列表

    /// 一条命令取回全部 meta。
    ///
    /// 与 `SkillCatalog.discoverWorkspaceSkills` 同样的理由:逐文件读会变成
    /// N 次网络往返,蜂窝网下不可接受。这里用标记分隔,本地切分。
    static let listCommand =
        "for f in \"$HOME\"/.sshfox/tasks/*.meta.json; do "
        + "[ -f \"$f\" ] || continue; printf '\\n\(listMarker)\\n'; cat \"$f\"; "
        + "done 2>/dev/null | head -c \(maxListBytes)"

    static func list(ssh: SSHService) async throws -> [Meta] {
        let result = try await ssh.run(listCommand, cwd: nil, timeout: 30)
        // 目录不存在时 for 循环没有任何输出,退出码也可能非 0——那只代表"还没同步过"。
        guard !result.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        return parseList(result.output)
    }

    /// 切分列表输出(纯逻辑,便于单测)。单条解析失败只跳过它,不拖垮整个列表。
    static func parseList(_ output: String) -> [Meta] {
        var metas: [Meta] = []
        var seen = Set<UUID>()
        let decoder = JSONDecoder()

        for chunk in output.components(separatedBy: listMarker).dropFirst() {
            guard metas.count < maxListedTasks else { break }
            let trimmed = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { continue }
            guard let meta = try? decoder.decode(Meta.self, from: data) else { continue }
            guard meta.schema <= currentSchema, seen.insert(meta.taskID).inserted else { continue }
            metas.append(meta)
        }
        return metas.sorted { $0.updatedAt > $1.updatedAt }
    }

    // MARK: - 合并

    /// 合并两份转录。
    ///
    /// 转录天然是**只追加**的——消息只会被 append,不会被就地修改
    /// (上下文裁剪只作用于发给模型的副本,不动本地存的这份)。
    /// 所以取「公共前缀 + 远端独有的尾巴 + 本地独有的尾巴」就不会丢消息,
    /// 最坏情况只是两边并发产生的消息交错在一起。
    ///
    /// 交错有可能让某个 `assistant.tool_calls` 和它的结果分开,
    /// 但 `AgentRuntime.repairingDanglingToolCalls` 在每次请求前都会补齐,能自愈。
    static func mergeTranscripts(
        local: [ProviderMessage],
        remote: [ProviderMessage]
    ) -> [ProviderMessage] {
        var commonPrefix = 0
        while commonPrefix < local.count,
              commonPrefix < remote.count,
              local[commonPrefix].uid == remote[commonPrefix].uid {
            commonPrefix += 1
        }

        var merged = Array(local.prefix(commonPrefix))
        var seen = Set(merged.map(\.uid))

        for message in remote.dropFirst(commonPrefix) where seen.insert(message.uid).inserted {
            merged.append(message)
        }
        for message in local.dropFirst(commonPrefix) where seen.insert(message.uid).inserted {
            merged.append(message)
        }
        // system 消息只留第一条。旧版本每次发送都给 system 换新 uid,两台设备的
        // 第 0 条对不上,另一份会被当成「独有的尾巴」接到末尾——留着它,
        // 对话中间就多了一份过期的 prompt(过期的 skill、Pro 状态),而且每拉一次多一条。
        // `AgentRuntime.send` 每次都会刷新第一条 system,所以丢掉其余的不损失任何东西。
        var keptSystem = false
        return merged.filter { message in
            guard message.role == "system" else { return true }
            defer { keptSystem = true }
            return !keptSystem
        }
    }
}
