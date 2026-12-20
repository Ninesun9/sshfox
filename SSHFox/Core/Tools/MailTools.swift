import Foundation

/// 任务间邮件(docs/CONTROL_PLANE.md §6):一个任务的 AI 给另一个任务、或给某个工作区写信。
///
/// 写给工作区 = 在那里新建一个任务,这封信是它收件箱里的第一封。
///
/// 三条边界:
/// - 默认每封信都要用户批准,审批卡片上是收件人、主题、全文与附件清单(硬约束 8e)。
/// - 默认收到的信不自动处理:进收件箱,用户点「交给 AI」才作为一条消息发进对话。
///   开启自动化后由轮数和频率上限限制往来。
/// - **不给收件方开发件方的读取范围**(硬约束 6d)。附件被**复制**进收件工作区的
///   `sshfox-attachments/`,对方用普通文件工具读;跨服务器由 App 中转,两台机器之间不建连接。
///
/// 工具层不认识数据库:收件人列表、投递都经 `MailBridge` 交给上层(`TaskMailCourier`)。
/// 收件人是**现查**的,不是装配 runtime 时的快照——对话开着的时候新建的任务也要能收信。
struct MailRecipient: Sendable, Hashable {
    enum Kind: Sendable { case task, workspace }

    let id: UUID
    let kind: Kind
    /// 任务标题,或工作区名。
    let name: String
    /// 「服务器 · 工作区」。
    let location: String

    /// 审批卡片与工具输出里的写法。
    var label: String {
        switch kind {
        case .task: return "任务「\(name)」(\(location))"
        case .workspace: return "工作区 \(location)(会新建一个任务)"
        }
    }
}

struct MailRequest: Sendable {
    let to: UUID
    let subject: String
    let body: String
    let inReplyTo: UUID?
    /// 发信工作区里的文件(已过 PathGuard)。
    let files: [MailFile]
}

struct MailFile: Sendable, Hashable {
    let absolute: String
    /// 模型给的原样路径,给人看。
    let relative: String
}

/// 工具层通往收发信实现的口子。nil 表示当前环境不支持写信(两个工具会从声明里撤掉)。
struct MailBridge: Sendable {
    /// 当前能写信的对象(不含自己)。
    let recipients: @Sendable () async -> [MailRecipient]
    /// 用户批准后投递,返回给模型的结果说明。
    let send: @Sendable (MailRequest) async throws -> String
    /// 只给出一个工作区建议，不创建任务或传输文件。
    var recommend: (@Sendable (ResourceUse, Int) async -> String)? = nil
    /// 发信任务开了「自动批准写信」。**现查**:用户在对话开着时改开关,下一封就生效。
    var autoApprove: @Sendable () async -> Bool = { false }
}

enum MailTools {
    // 只沿本次工具调用传递实际审批结果，不能用投递时的开关倒推。
    @TaskLocal static var autoApproved: Bool?
    static let maxFiles = 5
    static let maxBodyChars = 6_000
    static let maxSubjectChars = 60

    static func listRecipients(context: ToolContext, args: [String: Any] = [:]) async -> String {
        guard let mail = context.mail else { return "当前环境不支持写信。" }
        if let raw = args["purpose"] {
            guard let purpose = raw as? String, let use = ResourceUse(rawValue: purpose),
                  let size = (args["size_gib"] ?? 0) as? Int, size >= 0 else {
                return "请指定用途（下载、计算、归档）和非负整数大小（GiB）。"
            }
            guard let recommend = mail.recommend else { return "当前任务暂不支持跨主机选机。" }
            return await recommend(use, size)
        }
        let all = await mail.recipients()
        let tasks = all.filter { $0.kind == .task }
        let workspaces = all.filter { $0.kind == .workspace }
        guard !all.isEmpty else { return "没有可以写信的对象。" }
        var lines: [String] = []
        if !tasks.isEmpty {
            lines.append("已有任务(信进它的收件箱):")
            lines += tasks.map { "- id: \($0.id.uuidString)\n  「\($0.name)」 \($0.location)" }
        }
        if !workspaces.isEmpty {
            if !lines.isEmpty { lines.append("") }
            lines.append("工作区(会在那里新建一个任务,这封信是它的第一封):")
            lines += workspaces.map { "- id: \($0.id.uuidString)\n  \($0.location)" }
        }
        lines.append("\n写信时把 id 填进 send_mail 的 to。")
        return lines.joined(separator: "\n")
    }

    /// 参数校验(纯逻辑,可测)。收件人是否存在由投递方现查;文件路径此时还没过 PathGuard。
    static func parse(args: [String: Any]) throws
        -> (to: UUID, subject: String, body: String, inReplyTo: UUID?, files: [String])
    {
        guard let to = uuid(args["to"]) else {
            throw ToolError.badArguments("to 必须是 list_mail_recipients 返回的 id,或来信里给出的发信任务 id")
        }
        let subject = (args["subject"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !subject.isEmpty else { throw ToolError.badArguments("send_mail 需要 subject") }
        guard subject.count <= maxSubjectChars else {
            throw ToolError.badArguments("subject 不能超过 \(maxSubjectChars) 字")
        }
        let body = (args["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { throw ToolError.badArguments("send_mail 需要 body") }
        guard body.count <= maxBodyChars else {
            throw ToolError.badArguments("body 不能超过 \(maxBodyChars) 字;细节放进附件")
        }
        var inReplyTo: UUID?
        if let raw = args["in_reply_to"], !(raw is NSNull), !((raw as? String) ?? "x").isEmpty {
            guard let id = uuid(raw) else { throw ToolError.badArguments("in_reply_to 必须是来信的邮件 id") }
            inReplyTo = id
        }
        var files: [String] = []
        for case let raw as String in args["files"] as? [Any] ?? [] {
            let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty, !files.contains(path) { files.append(path) }
        }
        guard files.count <= maxFiles else {
            throw ToolError.badArguments("最多附带 \(maxFiles) 个文件")
        }
        return (to, subject, body, inReplyTo, files)
    }

    static func send(args: [String: Any], context: ToolContext) async throws -> String {
        let parsed = try parse(args: args)
        guard let mail = context.mail else {
            throw ToolError.badArguments("当前环境不支持写信")
        }
        // 与 read_file 同一道关:工作区边界、符号链接逃逸、敏感文件(.env、私钥)。
        // 附件会进另一个工作区、被另一个 AI 读到,不能比 read_file 更松。
        var files: [MailFile] = []
        for raw in parsed.files {
            let absolute = try await context.pathGuard.resolveCanonical(raw, ssh: context.ssh)
            files.append(MailFile(absolute: absolute, relative: raw))
        }
        return try await mail.send(MailRequest(
            to: parsed.to, subject: parsed.subject, body: parsed.body,
            inReplyTo: parsed.inReplyTo, files: files
        ))
    }

    /// 审批卡片上的收件人写法。认不出来时为 nil(批准也会失败,卡片要照实说)。
    static func recipientLabel(args: [String: Any], context: ToolContext) async -> String? {
        guard let id = uuid(args["to"]), let mail = context.mail else { return nil }
        return await mail.recipients().first { $0.id == id }?.label
    }

    private static func uuid(_ value: Any?) -> UUID? {
        guard let raw = value as? String else { return nil }
        return UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
