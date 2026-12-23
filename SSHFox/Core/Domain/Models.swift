import Foundation

// MARK: - Host

enum AuthMethodKind: String, Codable, CaseIterable, Identifiable {
    case password
    /// 私钥登录。具体算法(Ed25519 / RSA / ECDSA)在连接时从密钥内容自动识别,
    /// 不让用户选——见 `PrivateKeyAuthentication`。
    ///
    /// rawValue 保持历史值 `ed25519Key`:早期版本只支持 Ed25519,已经落库的主机记录里
    /// 存的就是这个字符串。改了会让老用户的主机全部反序列化失败。
    case privateKey = "ed25519Key"

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .password: return "密码"
        case .privateKey: return "私钥"
        }
    }
}

struct SSHHost: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var hostname: String
    var port: Int = 22
    var username: String
    var authMethod: AuthMethodKind = .password
    /// 旧版本(单 key)遗留字段,只为兼容已有数据保留,新代码请用 `hostKeyFingerprints`。
    var hostKeyFingerprint: String?
    /// 旧版本(单 key)遗留字段,只为兼容已有数据保留,新代码请用 `hostPublicKeys`。
    var hostPublicKey: String?
    /// TOFU 记录的全部 OpenSSH 公钥行("类型 base64")。非空时每次连接强校验。
    ///
    /// 存全部类型而不是一把:握手协商用哪种算法由双方共同决定,
    /// 只信任一把会在服务器协商出另一种算法时误报"主机身份已变化"。
    var hostPublicKeys: [String]?
    /// 与 `hostPublicKeys` 一一对应的展示用指纹("ssh-ed25519 SHA256:xxx")。
    var hostKeyFingerprints: [String]?
    var lastConnectedAt: Date?
    /// 是否把任务上下文同步到这台服务器的 `~/.sshfox/tasks/`。
    ///
    /// 默认关闭,而且是**按主机**而不是全局开关:同步意味着把对话正文
    /// (含源码片段与命令输出)写到远端磁盘上。自己的 Mac mini 上无所谓,
    /// 多人共用的机器上就是另一回事了——这个判断只有用户能做。
    /// Optional 是为了老数据能继续解码(见 AGENTS.md 硬约束 2)。
    var syncTasksToServer: Bool?

    var syncsTasksToServer: Bool { syncTasksToServer ?? false }

    /// 缓存文件夹位置(`~/…` 或绝对路径),nil 或空串 = 默认位置。见 `CacheFolder`。
    /// 字段名沿用早先「公共文件夹」时的名字:JSON 键改了老数据就读不回来(硬约束 2)。
    /// Optional 同样是为了老数据能解码。
    var sharedFolderPath: String?
    var jumpHostID: UUID?

    /// 连接时应当强校验的公钥集合(自动兼容旧的单 key 数据)。
    var trustedPublicKeys: [String] {
        if let hostPublicKeys, !hostPublicKeys.isEmpty { return hostPublicKeys }
        if let hostPublicKey, !hostPublicKey.isEmpty { return [hostPublicKey] }
        return []
    }

    /// UI 展示用指纹列表(自动兼容旧的单 key 数据)。
    var displayFingerprints: [String] {
        if let hostKeyFingerprints, !hostKeyFingerprints.isEmpty { return hostKeyFingerprints }
        if let hostKeyFingerprint, !hostKeyFingerprint.isEmpty { return [hostKeyFingerprint] }
        return []
    }

    var hasTrustedHostKey: Bool { !trustedPublicKeys.isEmpty }
}

// MARK: - 本机

/// Mac 上的「本机」:一台**虚拟**主机,让 AI 任务也能在这台 Mac 上跑。
///
/// 它不进 `hosts.json`(不能删、不能改、不进备份),由 `AppDatabase.host(id:)` 按固定 id 现造;
/// 执行与文件走 `LocalExecService`(`SSHSessionManager` 按 `isLocal` 分派),不经 SSH、没有凭据。
/// 工作区、任务、Job 仍是普通记录,`hostID` 指向这个固定 id。iPhone 上不存在本机——
/// 那边 `host(id:)` 查不到它,备份导入时挂在它上面的工作区按孤儿丢弃。
extension SSHHost {
    static let localID = UUID(uuidString: "10CA1000-0000-4000-8000-000000000001")!

    var isLocal: Bool { id == Self.localID }

    static var local: SSHHost {
        SSHHost(id: localID, name: "本机", hostname: "localhost", username: NSUserName())
    }
}

// MARK: - Workspace

struct Workspace: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var hostID: UUID
    var name: String
    var remotePath: String
    var gitRoot: String?
}

// MARK: - Task

enum TaskStatus: String, Codable {
    case running
    case waitingApproval
    case completed
    case failed
    case paused

    var displayName: String {
        switch self {
        case .running: return "执行中"
        case .waitingApproval: return "等待确认"
        case .completed: return "完成"
        case .failed: return "失败"
        case .paused: return "暂停"
        }
    }

    /// 需要一个存活的 AgentRuntime 才成立的状态。
    /// Runtime 不跨启动存活,所以这些状态在冷启动时必须被回收(见 AppDatabase)。
    var isActive: Bool {
        self == .running || self == .waitingApproval
    }
}

struct TaskRecord: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var workspaceID: UUID
    var title: String
    var status: TaskStatus = .paused
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    /// 累计 token 用量(输入/输出)。
    var tokensIn: Int?
    var tokensOut: Int?
    /// 本任务启用的 skill 稳定键。
    /// - `nil`: 使用本机「默认启用」的 skill(不含工作区 skill,需显式勾选或模型 load_skill)
    /// - `[]`: 明确不启用任何 skill
    /// - 非空: 仅启用列出的键(`local:<uuid>` / `ws:<相对路径>`)
    var enabledSkillKeys: [String]?
    /// 由另一个任务发邮件到工作区(`send_mail`)而建出来时,发信任务的 id。
    /// 这类任务**不自动开跑**:首封邮件躺在收件箱里,由用户点「交给 AI」才开始。
    var parentTaskID: UUID?
    var displayTitle: String { title.isEmpty ? "新对话" : title }
    // 邮件主题可能直接成为任务名，所有锁屏通知统一隐藏它。
    var notificationTitle: String { parentTaskID == nil ? title : "邮件任务" }
    /// 收到的信自动交给 AI,不等用户点(有往来轮数与频率上限,见 `MailAutomation`)。默认关。
    var mailAutoDeliver: Bool?
    /// 本任务的 AI 写信不弹审批卡片。默认关。
    var mailAutoApprove: Bool?
    #if os(macOS)
    /// 对话启动时的连接信息，不含钥匙串中的登录凭据。
    var lockedConnection: SSHHost?
    #endif
}

// MARK: - 任务间邮件

/// 一个任务的 AI 写给另一个任务的信(docs/CONTROL_PLANE.md §6)。
///
/// 收件任务的 AI **看不到**这封信,直到用户在收件箱里点「交给 AI」——那一刻正文作为一条
/// 用户消息发进对话。发信时已经过一次审批(写什么、附什么,用户都看过),收信时再过一次人手,
/// 两个 AI 之间就不会在没人看着的情况下来回对话。
///
/// 附件在投递时已**复制**进收件工作区的 `sshfox-attachments/`,这里存的是收件工作区的相对路径;
/// 收件方的 AI 用普通文件工具读,不需要任何额外的读取范围(硬约束 6d)。
struct TaskMail: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var fromTaskID: UUID
    /// 发信时的「任务标题 · 服务器 · 工作区」快照。发信任务被删了也还看得出是谁写的。
    var fromLabel: String
    var toTaskID: UUID
    var subject: String
    var body: String
    var attachments: [String] = []
    /// 回的是哪一封。
    var inReplyTo: UUID?
    var sentAt: Date = Date()
    /// 交给 AI 或忽略的时间。nil = 还在收件箱里等处理。
    var handledAt: Date?
    /// true = 用户选了「忽略」而不是交给 AI。
    var dismissed: Bool?
    /// 这一来一回是第几轮:新起的信是 1,回信是被回那封 + 1。自动转交的上限按它算。
    var hop: Int?
    /// 旧邮件没有审批来源，保持未知。
    var autoApproved: Bool?
    /// 是自动交给 AI 的(没经过用户的手)。
    var autoDelivered: Bool?

    var isPending: Bool { handledAt == nil }
}

// MARK: - 后台 Job

/// 后台 Job 在远端的运行状态。
enum JobState: String, Codable {
    /// 还在跑。
    case running
    /// 已结束,`exitCode` 有值。
    case finished
    /// 进程成了僵尸,但没有退出码。
    case zombie
    /// 进程不在、也没有退出码——多半是被系统杀掉了。
    case unknown
    /// 远端目录已经不存在:日志被清理,或者机器重装过。
    case gone

    var displayName: String {
        switch self {
        case .running: return "运行中"
        case .finished: return "已结束"
        case .zombie: return "僵尸进程"
        case .unknown: return "状态未知"
        case .gone: return "记录已清理"
        }
    }

    var isActive: Bool { self == .running }
}

/// 一个远端后台 Job 的本地登记。
///
/// 为什么要在本地存一份:Job 用 `nohup` 起在远端,手机断线、锁屏、App 被杀之后它照跑不误——
/// 可原先 job_id 只出现在对话转录的一段文本里,除了让模型再去读一次日志,
/// 用户没有任何界面能知道"我的机器上现在有什么在跑"。
///
/// 这里存的状态是**最后一次已知**的,不是实时的:真实状态在服务器上,
/// 要连上去才知道。列表页照样不发 SSH,进到有连接的页面再刷新(见 AGENTS.md 硬约束 4c)。
struct JobRecord: Codable, Identifiable, Hashable {
    #if os(macOS)
    /// 只用于本机任务列表，旧作业回退到工作区名称。
    var dispatchTitle: String?
    #endif
    /// 远端目录名,同时是模型看到的 job_id。
    var id: String
    var taskID: UUID
    var workspaceID: UUID
    var command: String
    /// 启动时的工作目录。
    var cwd: String
    var startedAt: Date = Date()
    var pid: String?

    var state: JobState = .running
    var exitCode: Int?
    /// 上次刷新状态的时间。用来如实告诉用户这份状态有多旧。
    var checkedAt: Date?

    var succeeded: Bool? {
        guard state == .finished, let exitCode else { return nil }
        return exitCode == 0
    }

    /// 结束且退出码非 0——这是用户真正需要被提醒的情况。
    var didFail: Bool { succeeded == false }
}

// MARK: - Skills(混合:本机 + 工作区)

/// Skill 引用。本机用 UUID,工作区用相对工作区根的 SKILL.md 路径。
enum SkillRef: Codable, Hashable {
    case local(UUID)
    case workspace(relativePath: String)

    /// 持久化与 UI 共用的稳定键。
    var stableKey: String {
        switch self {
        case .local(let id):
            return "local:\(id.uuidString)"
        case .workspace(let path):
            return "ws:\(SkillRef.normalizeWorkspacePath(path))"
        }
    }

    static func normalizeWorkspacePath(_ path: String) -> String {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while p.hasPrefix("./") { p = String(p.dropFirst(2)) }
        while p.hasPrefix("/") { p = String(p.dropFirst()) }
        return p
    }

    static func parse(stableKey: String) -> SkillRef? {
        if stableKey.hasPrefix("local:") {
            let raw = String(stableKey.dropFirst("local:".count))
            guard let id = UUID(uuidString: raw) else { return nil }
            return .local(id)
        }
        if stableKey.hasPrefix("ws:") {
            let path = normalizeWorkspacePath(String(stableKey.dropFirst("ws:".count)))
            guard !path.isEmpty else { return nil }
            return .workspace(relativePath: path)
        }
        return nil
    }
}

/// 本机持久化的 Skill。
struct LocalSkill: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var summary: String
    var body: String
    /// 新建任务时是否默认勾选。
    var enabledByDefault: Bool = false
    /// 从链接导入的来源 URL(手动创建为 nil)。
    /// 非 nil 意味着内容由第三方编写,注入 prompt 时按第三方内容加围栏。
    var sourceURL: String? = nil
    var updatedAt: Date = Date()

    var isImported: Bool { sourceURL != nil }
}

/// 工作区扫描到的 Skill 摘要(正文按需加载)。
struct WorkspaceSkillInfo: Identifiable, Hashable {
    var id: String { relativePath }
    /// 相对工作区根,例如 `.agents/skills/review/SKILL.md`。
    var relativePath: String
    var name: String
    var summary: String
}

/// 注入 system prompt 或展示用的已解析片段。
struct SkillSnippet: Hashable, Identifiable {
    var id: String { ref.stableKey }
    var ref: SkillRef
    var name: String
    var summary: String
    var body: String
    var sourceLabel: String
    /// 第三方内容(工作区文件或链接导入):注入与 load_skill 输出时必须加围栏。
    var isThirdParty: Bool = false
}

// MARK: - Model Configuration

enum LocalCLI: String, Codable, CaseIterable {
    case codex, claude
}

struct ModelConfiguration: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var baseURL: String        // 以 /v1 结尾,例如 https://api.deepseek.com/v1
    var modelID: String        // 例如 deepseek-chat
    var isDefault: Bool = false

    /// 仅本机启用，不导出 CLI 的程序路径和本机登录信息。
    var localCLI: LocalCLI?

    static func deepSeekPreset() -> ModelConfiguration {
        ModelConfiguration(
            name: "DeepSeek",
            baseURL: "https://api.deepseek.com/v1",
            modelID: "deepseek-chat",
            isDefault: true
        )
    }
}

// MARK: - Provider 消息(既是 API 报文也是任务持久化记录)

struct FunctionCallPayload: Codable, Hashable {
    var name: String
    var arguments: String
}

struct ToolCallPayload: Codable, Hashable, Identifiable {
    var id: String
    var type: String = "function"
    var function: FunctionCallPayload
}

struct ProviderMessage: Codable, Hashable, Identifiable {
    var uid: UUID = UUID()
    var role: String            // system | user | assistant | tool
    var content: String?
    var toolCalls: [ToolCallPayload]?
    var toolCallID: String?     // role == tool 时对应的调用 id
    var toolName: String?       // 冗余记录,便于 UI 展示
    /// 消息创建时间,用于聊天页的时间戳与日期分隔线。
    ///
    /// Optional 而不是带默认值:Swift 的 `Codable` 自动合成不支持"字段缺失时用属性默认值",
    /// 只有 Optional 才能让老转录(这个字段加入之前存的)继续解码成功(同 `SSHHost.syncTasksToServer`
    /// 的先例)。老消息解出来是 nil——聊天页据此跳过它们的时间戳与日期分隔,不编造一个假时间。
    var createdAt: Date? = nil

    var id: UUID { uid }

    static func system(_ text: String) -> ProviderMessage {
        ProviderMessage(role: "system", content: text, createdAt: Date())
    }
    static func user(_ text: String) -> ProviderMessage {
        ProviderMessage(role: "user", content: text, createdAt: Date())
    }
    static func assistant(_ text: String?, toolCalls: [ToolCallPayload]? = nil) -> ProviderMessage {
        ProviderMessage(role: "assistant", content: text, toolCalls: toolCalls, createdAt: Date())
    }
    static func toolResult(callID: String, name: String, output: String) -> ProviderMessage {
        ProviderMessage(role: "tool", content: output, toolCallID: callID, toolName: name, createdAt: Date())
    }

    /// 转成 OpenAI-compatible 请求报文字典。
    var asRequestDictionary: [String: Any] {
        var dict: [String: Any] = ["role": role]
        dict["content"] = content ?? ""
        if let toolCalls, !toolCalls.isEmpty {
            dict["tool_calls"] = toolCalls.map { call in
                [
                    "id": call.id,
                    "type": call.type,
                    "function": ["name": call.function.name, "arguments": call.function.arguments],
                ] as [String: Any]
            }
        }
        if let toolCallID {
            dict["tool_call_id"] = toolCallID
        }
        return dict
    }
}

// MARK: - 风险等级

enum RiskLevel: String, Codable {
    case low, medium, high

    var displayName: String {
        switch self {
        case .low: return "低风险"
        case .medium: return "中风险"
        case .high: return "高风险"
        }
    }
}

// MARK: - 总管

/// 总管(docs/CONTROL_PLANE.md §6b)的设置与用量。每台设备一个,存 `coordinator.json`。
///
/// 它不是 `TaskRecord`:任务一定属于某个工作区,总管不属于任何工作区。
/// 全部字段 Optional(同硬约束 2;Codable 自动合成不支持「缺字段用默认值」)。
struct CoordinatorState: Codable, Equatable {
    /// 固定 id:转录文件名、将来收发邮件都用它。合法 UUID,不会与随机生成的任务 id 撞上。
    static let id = UUID(uuidString: "C0000000-0000-4000-8000-000000000001")!

    /// 总管用的模型。nil 或已被删 = 跟随默认模型。
    var modelConfigID: UUID?
    var tokensIn: Int?
    var tokensOut: Int?
    /// 用户起的名字。nil 或空 = 「总管」。
    var name: String?

    static let defaultName = "总管"
    static let maxNameChars = 20

    var displayName: String {
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultName : trimmed
    }
}
