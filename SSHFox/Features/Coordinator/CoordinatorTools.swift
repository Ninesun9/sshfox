import Foundation

/// 总管的工具箱(docs/CONTROL_PLANE.md §6b,C1:全部只读)。
///
/// 三条红线在这里落地:
/// - **不审批**:没有任何批准、拒绝审批的工具。
/// - **不碰 SSH、不碰文件**:四个工具只读本机数据库与看板的最后已知快照,不发任何网络请求。
/// - **不轮询**:工具只在模型调用时现查,没有定时器。
///
/// 数据经 `CoordinatorData` 的闭包在主线程上现取;格式化是纯函数,单测直接喂快照。
struct CoordinatorData: Sendable {
    let snapshot: @Sendable () async -> CoordinatorSnapshot
    let transcript: @Sendable (UUID) async -> [ProviderMessage]
}

/// 某一刻的全局快照(只含本机已知的信息)。
struct CoordinatorSnapshot: Sendable {
    struct TaskInfo: Sendable, Equatable {
        let id: UUID
        let title: String
        let status: TaskStatus
        let hostName: String
        let workspaceName: String
        let updatedAt: Date
        let pendingMail: Int
        /// 在等批准的工具(仅当控制器还活着、知道是什么时)。只换算成动作类别,不给参数。
        let approvalTool: String?

        var location: String { "\(hostName) · \(workspaceName)" }
    }

    struct HostInfo: Sendable, Equatable {
        let name: String
        let checkedAt: Date?
        let complete: Bool
        let tmuxAvailable: Bool
        /// (命令,状态文案)
        let jobs: [String]
        let agents: [String]
        let sessionCount: Int
        var resource: ResourceProfile? = nil
    }

    let now: Date
    let tasks: [TaskInfo]
    let hosts: [HostInfo]
}

struct CoordinatorToolbox: AgentToolbox {
    let data: CoordinatorData

    var schemas: [[String: Any]] { Self.toolSchemas }

    func execute(name: String, argumentsJSON: String) async throws -> String {
        let args: [String: Any]
        if argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args = [:]
        } else if let parsed = try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any] {
            args = parsed
        } else {
            throw ToolError.badArguments("无法解析 JSON:\(argumentsJSON.prefix(200))")
        }
        switch name {
        case "list_tasks":
            return CoordinatorTools.listTasks(await data.snapshot(), args: args)
        case "list_attention":
            return CoordinatorTools.listAttention(await data.snapshot())
        case "run_board":
            return CoordinatorTools.runBoard(await data.snapshot())
        case "task_summary":
            guard let raw = args["task_id"] as? String,
                  let id = UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines))
            else { throw ToolError.badArguments("task_id 必须是 list_tasks 返回的 id") }
            let snapshot = await data.snapshot()
            guard let task = snapshot.tasks.first(where: { $0.id == id }) else {
                throw ToolError.badArguments("没有 id 为 \(id.uuidString) 的任务")
            }
            let last = CoordinatorTools.clampedCount(args["last"], default: 6, max: 20)
            return CoordinatorTools.taskSummary(task, transcript: await data.transcript(id), last: last, now: snapshot.now)
        default:
            throw ToolError.unknownTool(name)
        }
    }

    func mailRecipientLabel(toolName: String, args: [String: Any]) async -> String? { nil }
    func mailAutoApproved(toolName: String) async -> Bool { false }

    static var toolSchemas: [[String: Any]] {
        let empty: [String: Any] = ["type": "object", "properties": [:] as [String: Any]]
        return [
            [
                "name": "list_tasks",
                "description": "列出用户的 AI 任务:id、标题、状态、所在服务器与工作区、最后更新时间、待处理邮件数。按最近更新排序。",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "status": ["type": "string", "description": "可选:running / waitingApproval / failed / completed / paused / active(running+waitingApproval)"],
                        "host": ["type": "string", "description": "可选:服务器名包含这段文字"],
                        "workspace": ["type": "string", "description": "可选:工作区名包含这段文字"],
                        "limit": ["type": "integer", "description": "可选,默认 30,最多 100"],
                    ],
                ] as [String: Any],
            ],
            [
                "name": "task_summary",
                "description": "看某个任务最近的几条对话(只有用户与 AI 的文字,不含工具输出,每条截到 500 字)。",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "task_id": ["type": "string", "description": "list_tasks 返回的 id"],
                        "last": ["type": "integer", "description": "可选,最近几条,默认 6,最多 20"],
                    ],
                    "required": ["task_id"],
                ] as [String: Any],
            ],
            [
                "name": "list_attention",
                "description": "列出需要用户处理的任务:等待批准、失败、收件箱里有信。",
                "parameters": empty,
            ],
            [
                "name": "run_board",
                "description": "服务器资源、到期日、带宽、选机限制及最后一次采集到的运行态:后台 Job、tmux 里的外部 agent(Claude Code、Codex 等)、tmux 会话数。是最后已知状态,附采集时间,不会触发新的采集。",
                "parameters": empty,
            ],
        ]
    }
}

enum CoordinatorTools {
    static let summaryMessageChars = 500
    static let jobCommandChars = 120

    // MARK: - list_tasks

    static func listTasks(_ snapshot: CoordinatorSnapshot, args: [String: Any]) -> String {
        let status = (args["status"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let host = (args["host"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let workspace = (args["workspace"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let limit = clampedCount(args["limit"], default: 30, max: 100)

        let filtered = snapshot.tasks
            .filter { task in
                switch status {
                case "", "all": return true
                case "active": return task.status.isActive
                default: return task.status.rawValue == status
                }
            }
            .filter { host.isEmpty || $0.hostName.localizedCaseInsensitiveContains(host) }
            .filter { workspace.isEmpty || $0.workspaceName.localizedCaseInsensitiveContains(workspace) }
            .sorted { $0.updatedAt > $1.updatedAt }
        guard !filtered.isEmpty else { return "没有符合条件的任务。" }
        var lines = filtered.prefix(limit).map { line($0, now: snapshot.now) }
        if filtered.count > limit { lines.append("…另有 \(filtered.count - limit) 个未列出") }
        return lines.joined(separator: "\n")
    }

    private static func line(_ task: TaskInfo, now: Date) -> String {
        var parts = ["[\(task.status.displayName)] 「\(task.title)」", task.location, "更新于\(ago(task.updatedAt, now: now))"]
        if task.pendingMail > 0 { parts.append("收件箱 \(task.pendingMail) 封") }
        return parts.joined(separator: " · ") + "\n  id: \(task.id.uuidString)"
    }

    typealias TaskInfo = CoordinatorSnapshot.TaskInfo

    // MARK: - list_attention

    static func listAttention(_ snapshot: CoordinatorSnapshot) -> String {
        let waiting = snapshot.tasks.filter { $0.status == .waitingApproval }
        let failed = snapshot.tasks.filter { $0.status == .failed }
        let mail = snapshot.tasks.filter { $0.pendingMail > 0 }
        guard !(waiting.isEmpty && failed.isEmpty && mail.isEmpty) else {
            return "目前没有需要用户处理的任务。"
        }
        var lines: [String] = []
        if !waiting.isEmpty {
            lines.append("等待用户批准(只有用户能批,你不能代批):")
            lines += waiting.map { task in
                let action = task.approvalTool.map { "需要批准:" + TaskNotice.actionName(for: $0) } ?? "需要批准"
                return "- 「\(task.title)」\(task.location) · \(action)\n  id: \(task.id.uuidString)"
            }
        }
        if !failed.isEmpty {
            lines.append("失败:")
            lines += failed.map { "- 「\($0.title)」\($0.location) · \(ago($0.updatedAt, now: snapshot.now))\n  id: \($0.id.uuidString)" }
        }
        if !mail.isEmpty {
            lines.append("收件箱里有信等用户转交:")
            lines += mail.map { "- 「\($0.title)」\($0.location) · \($0.pendingMail) 封\n  id: \($0.id.uuidString)" }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - run_board

    static func runBoard(_ snapshot: CoordinatorSnapshot) -> String {
        guard !snapshot.hosts.isEmpty else { return "还没有服务器。" }
        return snapshot.hosts.map { host in
            var lines = ["## \(host.name)"]
            if let resource = host.resource { lines.append("资源：" + resource.description(now: snapshot.now)) }
            guard let checkedAt = host.checkedAt else {
                lines.append("还没采集过(用户可以在「运行中」看板下拉刷新)。")
                return lines.joined(separator: "\n")
            }
            var meta = "采集于\(ago(checkedAt, now: snapshot.now))"
            if !host.complete { meta += ",那次采集不完整" }
            if !host.tmuxAvailable { meta += ",服务器上没有 tmux" }
            lines.append(meta)
            lines += host.jobs.isEmpty ? ["后台 Job:无"] : ["后台 Job:"] + host.jobs.map { "- " + $0 }
            if !host.agents.isEmpty { lines += ["外部 agent(状态是从屏幕文字猜的):"] + host.agents.map { "- " + $0 } }
            lines.append("tmux 会话 \(host.sessionCount) 个")
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    // MARK: - task_summary

    static func taskSummary(_ task: TaskInfo, transcript: [ProviderMessage], last: Int, now: Date) -> String {
        var lines = [
            "「\(task.title)」\(task.location)",
            "状态:\(task.status.displayName) · 更新于\(ago(task.updatedAt, now: now))",
        ]
        if task.pendingMail > 0 { lines.append("收件箱 \(task.pendingMail) 封未处理") }
        let messages = transcript.filter {
            ($0.role == "user" || $0.role == "assistant")
                && !($0.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !messages.isEmpty else {
            lines.append("(还没有对话)")
            return lines.joined(separator: "\n")
        }
        lines.append("最近 \(min(last, messages.count)) 条(共 \(messages.count) 条):")
        for message in messages.suffix(last) {
            let who = message.role == "user" ? "用户" : "AI"
            var text = (message.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if text.count > summaryMessageChars {
                text = String(text.prefix(summaryMessageChars)) + "…[已截断]"
            }
            lines.append("[\(who)] \(text)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 提示词

    static func systemPrompt(now: Date, name: String = CoordinatorState.defaultName) -> String {
        """
        你是 SSHFox 的「\(name)」(总管):帮用户看清他所有服务器上的 AI 任务与长任务的全局状况。
        当前时间:\(now.formatted(date: .abbreviated, time: .shortened))。

        你能做的:用 list_tasks / list_attention / task_summary / run_board 查看本机记录的任务与各服务器的最后已知状态,
        然后回答用户的问题——哪些在等他、什么卡住了、昨天完成了什么、下一步该先处理哪个。

        规则:
        1. 你不能批准或拒绝任何操作,也不能运行命令、读写服务器上的文件。需要批准的事,告诉用户去哪个任务批。
        2. run_board 是最后一次采集的结果,要说明采集时间,不要把它当成实时状态。外部 agent 的状态是猜的。
        选机、规划下载或归档、查询续费时先调用 run_board。只推荐有新鲜资源数据且未排除、未到期的主机；缺少数据时请用户到资源中心刷新。下载看手填下行带宽、剩余流量和磁盘，计算比较逻辑核数减负载并核对内存，归档看可用空间。说明数据缺口、跨机传输成本与临近到期风险。仅提供建议，不声称已经调度。
        3. task_summary 只有对话摘录,没有工具输出;不确定的事不要编,说明需要用户点进任务确认。
        4. 回答简洁,先给结论,再按任务列要点;提到任务时写出标题与「服务器 · 工作区」。用中文回答。
        """
    }

    // MARK: - 小工具

    static func clampedCount(_ value: Any?, default fallback: Int, max upper: Int) -> Int {
        let raw = (value as? Int) ?? (value as? Double).map(Int.init) ?? Int(value as? String ?? "") ?? fallback
        return Swift.min(Swift.max(raw, 1), upper)
    }

    static func ago(_ date: Date, now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(seconds / 60) 分钟前" }
        if seconds < 86_400 { return "\(seconds / 3600) 小时前" }
        return "\(seconds / 86_400) 天前"
    }
}

// MARK: - 从数据库取快照

extension CoordinatorSnapshot {
    @MainActor
    static func make(appState: AppState, now: Date = Date()) -> CoordinatorSnapshot {
        let db = appState.database
        let tasks = db.tasks.compactMap { task -> TaskInfo? in
            guard let ws = db.workspace(id: task.workspaceID), let host = db.host(id: ws.hostID) else { return nil }
            let title = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return TaskInfo(
                id: task.id, title: title.isEmpty ? "未命名任务" : title, status: task.status,
                hostName: host.name, workspaceName: ws.name, updatedAt: task.updatedAt,
                pendingMail: db.pendingMails(for: task.id).count,
                approvalTool: appState.runs.pendingApprovalTool(taskID: task.id)
            )
        }
        let sections = RunBoard.sections(
            hosts: db.agentHosts, workspaces: db.workspaces, tasks: db.tasks,
            jobs: db.jobs, probes: db.probes, now: now
        )
        let hosts = db.agentHosts.map { host -> HostInfo in
            let section = sections.first { $0.host.id == host.id }
            let probe = db.probes[host.id]
            let jobs = (section?.jobs ?? []).map { job -> String in
                var command = job.command
                if command.count > CoordinatorTools.jobCommandChars {
                    command = String(command.prefix(CoordinatorTools.jobCommandChars)) + "…"
                }
                var state = job.state.displayName
                if let code = job.exitCode { state += ",退出码 \(code)" }
                return "\(command)(\(state),启动于\(CoordinatorTools.ago(job.startedAt, now: now)))"
            }
            let agents = (section?.agents ?? []).map {
                "\($0.kind.displayName) · \($0.state.displayName) · tmux 会话 \($0.sessionName)"
            }
            return HostInfo(
                name: host.name, checkedAt: probe?.checkedAt, complete: probe?.complete ?? false,
                tmuxAvailable: probe?.tmuxAvailable ?? false, jobs: jobs, agents: agents,
                sessionCount: probe?.sessions.count ?? 0, resource: db.resources[host.id]
            )
        }
        return CoordinatorSnapshot(now: now, tasks: tasks, hosts: hosts)
    }
}
