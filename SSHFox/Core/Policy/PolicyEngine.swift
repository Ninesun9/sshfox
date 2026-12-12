import Foundation

/// 工具执行前的权限判定。
enum PolicyDecision {
    case allow
    case ask(risk: RiskLevel, reason: String)
    case block(reason: String)
}

/// V0.1 使用「平衡模式」:只读工具自动执行,写入与命令执行需要用户批准。
///
/// 重要边界说明:一旦用户批准,`run_command` 在远端就是一条普通 shell 命令,
/// 工作区沙盒(PathGuard)**约束不了它**——命令里完全可以 `cd /`。
/// 真正的安全边界是"用户审批"这一步,所以这里的风险识别只用来给用户更醒目的提示,
/// 绝不能被理解为"没标高风险 = 安全"。UI 文案也应如实表达。
struct PolicyEngine {
    static let readOnlyTools: Set<String> = [
        "read_file", "list_directory", "search_files", "git_status", "git_diff", "read_job_log",
        "list_skills", "load_skill", "list_mail_recipients",
        // 总管的四个工具只读本机数据库(docs/CONTROL_PLANE.md §6b)。
        "list_tasks", "task_summary", "list_attention", "run_board",
    ]

    /// 高风险命令识别。
    ///
    /// 用正则而不是子串匹配:旧的 `"curl | sh"` 之类的字面量匹配不到真实写法
    /// `curl -sSL https://x | sh`,`"sudo "` 也会被 tab 或行首换行绕过。
    /// 这里先把命令归一化(小写、空白折叠),再用带词边界的正则匹配。
    struct RiskRule {
        let pattern: String
        let reason: String
    }

    /// 预编译好的规则。
    ///
    /// 原来每次判定都现场编译 22 个 NSRegularExpression,并且用 `try?` 静默跳过
    /// 编译失败的规则——写错一条正则会**无声地少一条防线**。这里启动时编译一次,
    /// 编译不过的直接在 DEBUG 断言出来。
    static let compiledRules: [(regex: NSRegularExpression, reason: String)] = {
        highRiskRules.compactMap { rule in
            guard let regex = try? NSRegularExpression(pattern: rule.pattern) else {
                assertionFailure("高风险规则正则无法编译,该规则不会生效:\(rule.pattern)")
                return nil
            }
            return (regex, rule.reason)
        }
    }()

    static let highRiskRules: [RiskRule] = [
        .init(pattern: #"\brm\b[^|;&]*\s-[a-z]*r[a-z]*f|\brm\b[^|;&]*\s-[a-z]*f[a-z]*r"#,
              reason: "递归强制删除(rm -rf)"),
        .init(pattern: #"\brm\b[^|;&]*(\s-[a-z]*r[a-z]*\b|\s--recursive\b)[^|;&]*(\s-[a-z]*f[a-z]*\b|\s--force\b)"#,
              reason: "递归强制删除(rm -r -f 分开写)"),
        .init(pattern: #"\brm\b[^|;&]*\s(/|~|\$home|\*)(\s|$)"#,
              reason: "删除根目录/家目录/通配路径"),
        .init(pattern: #"\|\s*(sudo\s+)?(sh|bash|zsh|python3?|perl|ruby)\b"#,
              reason: "把下载内容直接管道给解释器执行"),
        .init(pattern: #"(^|[;&|]\s*)sudo\b"#,
              reason: "以 root 权限执行(sudo)"),
        .init(pattern: #"\bmkfs(\.[a-z0-9]+)?\b"#, reason: "格式化文件系统(mkfs)"),
        .init(pattern: #"\bdd\b[^|;&]*\b(if|of)="#, reason: "块设备读写(dd)"),
        .init(pattern: #"\b(shutdown|reboot|halt|poweroff)\b"#, reason: "关机或重启主机"),
        .init(pattern: #":\s*\(\s*\)\s*\{.*\|.*&\s*\}"#, reason: "疑似 fork 炸弹"),
        .init(pattern: #">\s*/dev/(sd|nvme|disk|hd)"#, reason: "直接写入块设备"),
        .init(pattern: #"\bchmod\b[^|;&]*\s-r[^|;&]*\s(777|a\+rwx)"#, reason: "递归放开全部权限"),
        .init(pattern: #"\bchown\b[^|;&]*\s-r\s"#, reason: "递归修改属主"),
        .init(pattern: #"\bgit\b[^|;&]*\bpush\b[^|;&]*\s(--force\b|-f\b)"#,
              reason: "强制推送(会覆盖远端历史)"),
        .init(pattern: #"\bgit\b[^|;&]*\breset\b[^|;&]*\s--hard\b"#,
              reason: "丢弃未提交改动(git reset --hard)"),
        .init(pattern: #"\bgit\b[^|;&]*\bclean\b[^|;&]*\s-[a-z]*f"#,
              reason: "删除未跟踪文件(git clean -f)"),
        .init(pattern: #"\b(drop|truncate)\s+(table|database)\b"#, reason: "删除数据库表或库"),
        .init(pattern: #"\bfind\b[^|;&]*\s-delete\b"#, reason: "find 批量删除"),
        .init(pattern: #"\bxargs\b[^|;&]*\brm\b"#, reason: "xargs 批量删除"),
        .init(pattern: #"(\.ssh/|id_rsa|id_ed25519|\.aws/credentials|\.env\b)"#,
              reason: "触碰凭据类文件"),
        .init(pattern: #"\bcrontab\b[^|;&]*\s-r\b"#, reason: "清空 crontab"),
        .init(pattern: #"\bkillall\b|\bpkill\b[^|;&]*\s-9\b"#, reason: "批量强杀进程"),
    ]

    func evaluate(toolName: String, arguments: [String: Any], workspaceRoot: String) -> PolicyDecision {
        if Self.readOnlyTools.contains(toolName) {
            return .allow
        }

        switch toolName {
        case "apply_patch":
            let path = arguments["path"] as? String ?? "?"
            return .ask(risk: .medium, reason: "修改文件 \(path)")

        case "create_file":
            let path = arguments["path"] as? String ?? "?"
            return .ask(risk: .medium, reason: "创建文件 \(path)")

        case "run_command":
            return Self.evaluateCommand(
                arguments["command"] as? String ?? "",
                askReason: "在远程主机执行命令"
            )

        case "start_background_job":
            return Self.evaluateCommand(
                arguments["command"] as? String ?? "",
                askReason: "启动远程后台任务(断开连接后仍会继续运行)"
            )

        case "kill_job":
            return .ask(risk: .medium, reason: "终止一个后台任务")

        case "send_mail":
            let files = (arguments["files"] as? [Any])?.count ?? 0
            let suffix = files > 0 ? ",并复制 \(files) 个文件过去" : ""
            return .ask(risk: .medium, reason: "给另一个任务写信(对方要等你转交才会处理)\(suffix)")

        default:
            return .ask(risk: .medium, reason: "未知工具 \(toolName)")
        }
    }

    /// 归一化命令:小写 + 空白(含 tab/换行)折叠为单空格。
    static func normalize(_ rawCommand: String) -> String {
        let lowered = rawCommand.lowercased()
        let collapsed = lowered.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return collapsed
    }

    /// 命中高风险规则时返回原因,否则返回 nil。
    static func highRiskReason(for rawCommand: String) -> String? {
        let command = normalize(rawCommand)
        guard !command.isEmpty else { return nil }
        let range = NSRange(command.startIndex..., in: command)
        for rule in compiledRules where rule.regex.firstMatch(in: command, range: range) != nil {
            return rule.reason
        }
        return nil
    }

    private static func evaluateCommand(
        _ rawCommand: String, askReason: String
    ) -> PolicyDecision {
        let command = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return .block(reason: "空命令") }

        if let reason = highRiskReason(for: command) {
            return .ask(risk: .high, reason: "命令包含高风险操作:\(reason)")
        }

        // shell 命令的副作用不能由首词可靠判断(例如 `find . -delete`),
        // 因此不做任何"安全命令自动放行",所有任意命令一律需要审批。
        return .ask(risk: .medium, reason: askReason)
    }
}
