import Foundation

struct ToolContext {
    let ssh: SSHService
    let workspaceRoot: String
    /// 本机 skill 库(只读工具 list/load 用)。
    var localSkills: [LocalSkill] = []
    /// 当前任务已启用的 skill 稳定键。
    var activeSkillKeys: [String] = []
    /// 后台 Job 启动后的回调。
    ///
    /// 工具层不认识数据库,也不该认识——它只知道"起了一个 Job",
    /// 由构造 ToolContext 的那一层(TaskChatViewModel,它才知道 taskID)负责落库。
    var onJobStarted: (@Sendable (JobLaunch) -> Void)?
    /// 能否启动新的后台 Job(Pro 权益,见 `Entitlements`)。
    /// 关掉时只撤 `start_background_job`:查询和终止已有 Job 永远可用,
    /// 不能让人买过又退订之后,眼看着远端还在跑的 Job 却停不掉。
    var backgroundJobsEnabled = true
    /// 任务间邮件的收件人查询与投递(见 `MailTools`)。nil 表示不支持写信。
    var mail: MailBridge?
    var pathGuard: PathGuard { PathGuard(workspaceRoot: workspaceRoot) }
}

enum ToolError: LocalizedError {
    case unknownTool(String)
    case badArguments(String)
    case requiresPro(String)

    var errorDescription: String? {
        switch self {
        case .unknownTool(let name): return "未知工具:\(name)"
        case .badArguments(let detail): return "工具参数无效:\(detail)"
        case .requiresPro(let detail): return detail
        }
    }
}

/// 工具路由:模型可用的全部工具在这里注册,并暴露给模型 JSON Schema。
struct ToolRouter {
    let context: ToolContext

    /// 本次请求实际暴露给模型的工具——按权益裁掉不可用的,模型就不会去调、也不会弹无用的审批卡片。
    var schemas: [[String: Any]] {
        var hidden: Set<String> = []
        if !context.backgroundJobsEnabled { hidden.insert("start_background_job") }
        // 不支持写信时撤掉这两个工具,模型就不会去想这条路。
        if context.mail == nil {
            hidden.formUnion(["list_mail_recipients", "send_mail"])
        }
        return Self.toolSchemas.filter { !hidden.contains($0["name"] as? String ?? "") }
    }

    /// 用户给这个任务开了「自动批准写信」。只对 `send_mail` 生效,其余工具照常审批。
    func mailAutoApproved(toolName: String) async -> Bool {
        guard toolName == "send_mail", let mail = context.mail else { return false }
        return await mail.autoApprove()
    }

    /// 审批卡片上的收件人写法。不是写信或 id 认不出时为 nil。
    func mailRecipientLabel(toolName: String, args: [String: Any]) async -> String? {
        guard toolName == "send_mail" else { return nil }
        return await MailTools.recipientLabel(args: args, context: context)
    }

    /// OpenAI function-calling 格式的工具声明(全集)。
    static var toolSchemas: [[String: Any]] {
        [
            [
                "name": "read_file",
                "description": "读取工作区内一个文本文件的内容。路径相对于工作区根目录。",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "文件路径"],
                    ],
                    "required": ["path"],
                ] as [String: Any],
            ],
            [
                "name": "list_directory",
                "description": "列出工作区内一个目录的内容。目录项以 / 结尾表示子目录。",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "目录路径,留空表示工作区根目录"],
                    ],
                ] as [String: Any],
            ],
            [
                "name": "search_files",
                "description": "在工作区内用文本模式递归搜索(grep)。返回 文件:行号:内容 格式。",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string", "description": "要搜索的文本或正则"],
                        "path": ["type": "string", "description": "限定搜索的子目录,留空为全工作区"],
                    ],
                    "required": ["query"],
                ] as [String: Any],
            ],
            [
                "name": "run_command",
                "description": "在远程主机的工作区内执行一条 shell 命令,返回合并输出与退出码。需要用户批准。",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "command": ["type": "string", "description": "要执行的命令"],
                        "cwd": ["type": "string", "description": "相对工作区的工作目录,留空为工作区根目录"],
                    ],
                    "required": ["command"],
                ] as [String: Any],
            ],
            [
                "name": "apply_patch",
                "description": "对工作区内一个文件应用结构化修改。每个 edit 的 old_string 必须在文件中唯一出现,将被替换为 new_string。修改前会自动备份,修改后返回该文件的 git diff。需要用户批准。",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "要修改的文件路径"],
                        "edits": [
                            "type": "array",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "old_string": ["type": "string"],
                                    "new_string": ["type": "string"],
                                ],
                                "required": ["old_string", "new_string"],
                            ] as [String: Any],
                        ] as [String: Any],
                    ],
                    "required": ["path", "edits"],
                ] as [String: Any],
            ],
            [
                "name": "create_file",
                "description": "在工作区内创建一个新的文本文件。只能创建不存在的文件——要修改已有文件请用 apply_patch。父目录必须已存在,不存在时请先用 run_command 执行 mkdir -p。需要用户批准。",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "新文件路径,相对工作区根目录"],
                        "content": ["type": "string", "description": "文件完整内容"],
                    ],
                    "required": ["path", "content"],
                ] as [String: Any],
            ],
            [
                "name": "start_background_job",
                "description": "把预计超过 60 秒的长命令(测试套件、构建、依赖安装等)作为远程后台任务启动,立即返回 job_id。手机断开连接后任务仍会继续运行。需要用户批准。",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "command": ["type": "string", "description": "要后台执行的命令"],
                        "cwd": ["type": "string", "description": "相对工作区的工作目录,留空为工作区根目录"],
                    ],
                    "required": ["command"],
                ] as [String: Any],
            ],
            [
                "name": "read_job_log",
                "description": "查询后台 Job 的运行状态、退出码和日志末尾。",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "job_id": ["type": "string", "description": "start_background_job 返回的 job_id"],
                        "tail_bytes": ["type": "integer", "description": "读取日志末尾的字节数,默认 4000"],
                    ],
                    "required": ["job_id"],
                ] as [String: Any],
            ],
            [
                "name": "kill_job",
                "description": "终止一个后台 Job。需要用户批准。",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "job_id": ["type": "string", "description": "要终止的 job_id"],
                    ],
                    "required": ["job_id"],
                ] as [String: Any],
            ],
            [
                "name": "git_status",
                "description": "查看工作区 git 状态(分支与变更文件)。",
                "parameters": ["type": "object", "properties": [:] as [String: Any]] as [String: Any],
            ],
            [
                "name": "git_diff",
                "description": "查看工作区当前未提交的 git diff。可用 path 限定单个文件。",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "限定文件,留空为全部变更"],
                    ],
                ] as [String: Any],
            ],
            [
                "name": "list_skills",
                "description": "列出本机已配置的 Skills 与工作区目录中发现的 SKILL.md(只读)。返回名称、稳定键 key、摘要。",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "include_workspace": [
                            "type": "boolean",
                            "description": "是否扫描工作区 skill 目录,默认 true",
                        ],
                    ],
                ] as [String: Any],
            ],
            [
                "name": "load_skill",
                "description": "按 key(推荐,形如 local:<uuid> 或 ws:<相对路径>)、工作区相对路径或名称加载 skill 全文。只读;工作区 skill 必须位于约定目录且已由用户在本任务中启用。",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "key": ["type": "string", "description": "list_skills 返回的稳定键"],
                        "path": ["type": "string", "description": "工作区相对路径,例如 .agents/skills/foo/SKILL.md"],
                        "name": ["type": "string", "description": "按显示名称匹配"],
                    ],
                ] as [String: Any],
            ],
            [
                "name": "list_mail_recipients",
                "description": "只读。用户要其他机器承担工作时，指定 purpose 自动推荐一个其他主机的工作区，然后用 send_mail 发请求。大文件下载优先发送公开来源和要求，让对方下载，不传凭据。无参数则列全部收件人。",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "purpose": ["type": "string", "enum": ResourceUse.allCases.map(\.rawValue)],
                        "size_gib": ["type": "integer", "minimum": 0, "description": "预计所需空间，GiB 向上取整。未知填 0。"],
                    ] as [String: Any],
                ] as [String: Any],
            ],
            [
                "name": "send_mail",
                "description": "给另一个任务写信,或写给某个工作区(在那里新建一个任务)。用于需要别的项目配合时(例如后端改了接口,前端要同步),或回复别的任务的来信。信进对方的收件箱,要等用户转交给那边的 AI 才会处理,不会立即得到回复;对方的回信也会进本任务的收件箱、由用户转交给你。files 里的文件会复制到对方工作区的 sshfox-attachments/;你无法读写对方工作区。需要用户批准。",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "to": ["type": "string", "description": "收件人 id:list_mail_recipients 返回的任务或工作区 id;回信时填来信里的发信任务 id"],
                        "subject": ["type": "string", "description": "主题,不超过 60 字。写给工作区时它也是新任务的标题"],
                        "body": ["type": "string", "description": "正文:背景、需要对方做什么、验收标准。对方看不到本对话,要写完整"],
                        "in_reply_to": ["type": "string", "description": "可选,回信时填来信的邮件 id"],
                        "files": [
                            "type": "array",
                            "items": ["type": "string"],
                            "description": "可选,本工作区内要随信附上的文件路径(最多 5 个),例如变更后的接口定义",
                        ] as [String: Any],
                    ],
                    "required": ["to", "subject", "body"],
                ] as [String: Any],
            ],
        ]
    }

    func execute(name: String, argumentsJSON: String) async throws -> String {
        let args: [String: Any]
        if argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args = [:]
        } else if let data = argumentsJSON.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            args = parsed
        } else {
            throw ToolError.badArguments("无法解析 JSON:\(argumentsJSON.prefix(200))")
        }

        switch name {
        case "read_file":
            return try await FileTools.readFile(args: args, context: context)
        case "list_directory":
            return try await FileTools.listDirectory(args: args, context: context)
        case "search_files":
            return try await FileTools.searchFiles(args: args, context: context)
        case "run_command":
            return try await ExecTools.runCommand(args: args, context: context)
        case "git_status":
            return try await ExecTools.gitStatus(context: context)
        case "git_diff":
            return try await ExecTools.gitDiff(args: args, context: context)
        case "apply_patch":
            return try await PatchTool.applyPatch(args: args, context: context)
        case "create_file":
            return try await CreateFileTool.createFile(args: args, context: context)
        case "start_background_job":
            // schemas 已经撤掉这个工具,这里是兜底:转录里残留的旧调用或模型幻觉。
            guard context.backgroundJobsEnabled else {
                throw ToolError.requiresPro("后台 Job 需要 SSHFox Pro。请改用 run_command(最长 60 秒),或请用户自行在终端运行长命令。")
            }
            return try await JobTools.startBackgroundJob(args: args, context: context)
        case "read_job_log":
            return try await JobTools.readJobLog(args: args, context: context)
        case "kill_job":
            return try await JobTools.killJob(args: args, context: context)
        case "list_skills":
            return try await SkillTools.listSkills(args: args, context: context)
        case "load_skill":
            return try await SkillTools.loadSkill(args: args, context: context)
        case "list_mail_recipients":
            return await MailTools.listRecipients(context: context, args: args)
        case "send_mail":
            return try await MailTools.send(args: args, context: context)
        default:
            throw ToolError.unknownTool(name)
        }
    }
}
