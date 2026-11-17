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
    /// 这台服务器的公共文件夹(`SSHHost.sharedFolder`),nil 表示关闭。
    var sharedRoot: String? = nil
    var pathGuard: PathGuard { PathGuard(workspaceRoot: workspaceRoot, sharedRoot: sharedRoot) }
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
        guard !context.backgroundJobsEnabled else { return Self.toolSchemas }
        return Self.toolSchemas.filter { ($0["name"] as? String) != "start_background_job" }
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
        default:
            throw ToolError.unknownTool(name)
        }
    }
}
