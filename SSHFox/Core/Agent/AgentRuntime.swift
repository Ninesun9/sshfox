import Foundation

// MARK: - Agent 事件(UI 消费)

struct ApprovalRequest: Identifiable, Sendable {
    let id: String              // tool call id
    let toolName: String
    let preview: String         // 展示给用户的命令/修改摘要
    let cwd: String
    let risk: RiskLevel
    let reason: String
    /// 写入类工具将要写下的内容(`apply_patch` 的逐处替换、`create_file` 的正文)。
    ///
    /// 审批是唯一真实的安全边界,而 `preview` 只有「修改 package.json(1 处变更)」——
    /// 用户看不到内容就等于盲批。`apply_patch` 是精确字符串替换,
    /// 所以把 old/new 原样摆出来就是这次改动的全部,不需要先去远端算 diff。
    var detail: String? = nil
}

enum AgentEvent: Sendable {
    case assistantDelta(String)
    case assistantMessage(ProviderMessage)
    case toolStarted(id: String, name: String, preview: String)
    case toolFinished(id: String, name: String, output: String, denied: Bool)
    case approvalRequired(ApprovalRequest)
    case transcriptUpdated([ProviderMessage])
    case usage(prompt: Int, completion: Int)   // 单轮请求的 token 用量增量
    case runFinished(TaskStatus, note: String?)
    case runError(String)
}

// MARK: - Agent Runtime

/// 多轮工具调用循环:模型流式输出 → 工具调用 → 权限判定 → 执行 → 回填结果 → 继续。
actor AgentRuntime {
    private let provider: ModelProvider
    private let router: ToolRouter
    private let policy = PolicyEngine()
    private let workspaceRoot: String
    private let maxSteps = 24

    /// 上下文控制:只有最近 N 条工具结果按原样发给模型,更早的压缩成摘要。
    /// 工具结果(文件内容、grep、diff)是 prompt 膨胀的主要来源,而模型通常只需要最近几条。
    /// 注意:压缩只作用于**发送给模型的副本**,本地保存的完整转录不受影响。
    static let fullToolResultWindow = 6
    static let prunedToolResultChars = 400

    private var transcript: [ProviderMessage]
    private var approvalContinuations: [String: CheckedContinuation<ApprovalOutcome, Never>] = [:]

    /// 审批的三种结局。
    ///
    /// 「取消」必须和「拒绝」分开:曾经 `cancel()` 用 `false` 恢复等待中的审批,
    /// 于是用户点「停止」会在转录里留下一条「用户拒绝了此操作」——模型此后每一轮
    /// 都会看到这条假消息,以为用户否决了它的方案。
    private enum ApprovalOutcome {
        case approved
        case denied
        case cancelled
    }
    private var eventContinuation: AsyncStream<AgentEvent>.Continuation?
    private var runTask: Task<Void, Never>?

    init(
        provider: ModelProvider,
        router: ToolRouter,
        workspaceRoot: String,
        initialTranscript: [ProviderMessage]
    ) {
        self.provider = provider
        self.router = router
        self.workspaceRoot = workspaceRoot
        self.transcript = initialTranscript
    }

    var currentTranscript: [ProviderMessage] { transcript }

    /// 构造本轮请求实际发送的消息:保留全部对话结构,只压缩较早的工具结果正文。
    ///
    /// 不能直接丢弃工具消息——OpenAI 兼容接口要求每个 assistant.tool_calls
    /// 都有对应的 tool 结果,少一条整轮请求就会被拒绝。所以这里只截断正文。
    static func pruneForRequest(_ messages: [ProviderMessage]) -> [ProviderMessage] {
        let toolIndices = messages.indices.filter { messages[$0].role == "tool" }
        guard toolIndices.count > fullToolResultWindow else { return messages }
        let keepIntact = Set(toolIndices.suffix(fullToolResultWindow))

        return messages.enumerated().map { index, message in
            guard message.role == "tool", !keepIntact.contains(index) else { return message }
            guard let content = message.content, content.count > prunedToolResultChars else {
                return message
            }
            var pruned = message
            pruned.content = String(content.prefix(prunedToolResultChars))
                + "\n…[较早的工具结果已省略 \(content.count - prunedToolResultChars) 字符。"
                + "如仍需要完整内容,请重新调用对应工具。]"
            return pruned
        }
    }

    /// 修复旧版本或中途取消留下的不完整工具调用轮次。
    ///
    /// OpenAI-compatible 接口要求 assistant.tool_calls 后面必须紧跟每个 call id
    /// 对应的 tool 消息。只要少一条，下一次请求就会直接返回 HTTP 400。
    /// 这里在发送前补齐缺失结果，并把它们放在下一条非 tool 消息之前。
    static func repairingDanglingToolCalls(_ messages: [ProviderMessage]) -> [ProviderMessage] {
        var repaired: [ProviderMessage] = []
        var pending: [ToolCallPayload] = []

        func appendMissingResults() {
            guard !pending.isEmpty else { return }
            let answered = Set(
                repaired.suffix(pending.count).compactMap {
                    $0.role == "tool" ? $0.toolCallID : nil
                }
            )
            for call in pending where !answered.contains(call.id) {
                repaired.append(.toolResult(
                    callID: call.id,
                    name: call.function.name,
                    output: "该工具调用在上次会话中断，未执行完成。请根据当前状态决定是否重试。"
                ))
            }
            pending.removeAll()
        }

        for message in messages {
            if message.role != "tool" {
                appendMissingResults()
            }
            repaired.append(message)
            if message.role == "assistant", let calls = message.toolCalls, !calls.isEmpty {
                pending = calls
            } else if message.role == "tool", let id = message.toolCallID {
                pending.removeAll { $0.id == id }
            }
        }
        appendMissingResults()
        return repaired
    }

    /// UI 订阅事件流。
    func events() -> AsyncStream<AgentEvent> {
        AsyncStream { continuation in
            self.eventContinuation = continuation
        }
    }

    private func emit(_ event: AgentEvent) {
        eventContinuation?.yield(event)
    }

    // MARK: 用户交互入口

    func send(userMessage: String, systemPrompt: String) {
        // 兼容之前因退出页面、取消审批或异常中断而保存下来的不完整转录。
        transcript = Self.repairingDanglingToolCalls(transcript)
        // 每次发送都刷新 system(含 Skills 启用变更),保证任务中改 skill 能生效。
        if let idx = transcript.firstIndex(where: { $0.role == "system" }) {
            // 沿用原来的 uid。跨设备合并转录(`RemoteTaskStore.mergeTranscripts`)靠 uid
            // 认公共前缀;每次换新 uid 的话,两台设备第 0 条就对不上,旧 system 消息
            // 会被当成「本地独有」追加到末尾,每拉取一次多一条过期的 prompt。
            var refreshed = ProviderMessage.system(systemPrompt)
            refreshed.uid = transcript[idx].uid
            transcript[idx] = refreshed
        } else {
            transcript.insert(.system(systemPrompt), at: 0)
        }
        transcript.append(.user(userMessage))
        emit(.transcriptUpdated(transcript))
        startRunLoop()
    }

    func resolveApproval(id: String, approved: Bool) {
        if let continuation = approvalContinuations.removeValue(forKey: id) {
            continuation.resume(returning: approved ? .approved : .denied)
        }
    }

    func cancel() {
        runTask?.cancel()
        runTask = nil
        for (_, continuation) in approvalContinuations {
            continuation.resume(returning: .cancelled)
        }
        approvalContinuations.removeAll()
        emit(.runFinished(.paused, note: "已停止"))
    }

    // MARK: 主循环

    private func startRunLoop() {
        runTask?.cancel()
        runTask = Task { await self.runLoop() }
    }

    private func runLoop() async {
        var steps = 0
        while steps < maxSteps {
            // 被取消后不能再起下一轮:`cancel()` 已经发过 `.paused`,
            // 这里再跑一轮只会在后面补发一个 `.completed` 把状态盖掉。
            if Task.isCancelled { return }
            steps += 1
            do {
                let outcome = try await streamOneRound()
                switch outcome {
                case .finished:
                    emit(.runFinished(.completed, note: nil))
                    return
                case .toolCalls(let calls):
                    try await handleToolCalls(calls)
                    // 继续下一轮
                }
            } catch is CancellationError {
                return
            } catch {
                emit(.runError(error.localizedDescription))
                emit(.runFinished(.failed, note: error.localizedDescription))
                return
            }
        }
        emit(.runFinished(.paused, note: "达到单次任务最大步数(\(maxSteps)),已暂停。发送新消息可继续。"))
    }

    private enum RoundOutcome {
        case finished
        case toolCalls([ToolCallPayload])
    }

    private func streamOneRound() async throws -> RoundOutcome {
        var text = ""
        var toolCalls: [ToolCallPayload] = []

        for try await event in provider.stream(
            messages: Self.pruneForRequest(Self.repairingDanglingToolCalls(transcript)),
            tools: router.schemas
        ) {
            try Task.checkCancellation()
            switch event {
            case .delta(let chunk):
                text += chunk
                emit(.assistantDelta(chunk))
            case .toolCalls(let calls):
                toolCalls = calls
            case .usage(let prompt, let completion):
                emit(.usage(prompt: prompt, completion: completion))
            case .finished:
                break
            }
        }
        // ⚠️ 这一行不能省。消费方被取消时,`AsyncThrowingStream` 的 `for try await`
        // 是**正常结束**(next() 返回 nil),不会抛 CancellationError。
        // 不在这里检查的话,用户点「停止」后会照常追加一条空的(或半截的)assistant 消息,
        // 并且返回 `.finished`,让 runLoop 发出 `.completed`,把刚设好的「已暂停」盖掉。
        try Task.checkCancellation()

        let assistantMessage = ProviderMessage.assistant(
            text.isEmpty ? nil : text,
            toolCalls: toolCalls.isEmpty ? nil : toolCalls
        )
        transcript.append(assistantMessage)
        emit(.assistantMessage(assistantMessage))
        emit(.transcriptUpdated(transcript))

        return toolCalls.isEmpty ? .finished : .toolCalls(toolCalls)
    }

    private func handleToolCalls(_ calls: [ToolCallPayload]) async throws {
        // 无论正常结束、用户取消还是页面退出，都保证这一轮的每个 tool_call_id
        // 有对应结果，避免下次请求因转录结构不完整而被接口拒绝。
        defer { appendMissingToolResults(for: calls) }
        for call in calls {
            try Task.checkCancellation()
            let name = call.function.name
            let argsJSON = call.function.arguments
            let args = (try? JSONSerialization.jsonObject(
                with: Data(argsJSON.utf8)
            ) as? [String: Any]) ?? [:]

            let preview = Self.preview(toolName: name, args: args)
            let decision = policy.evaluate(
                toolName: name, arguments: args, workspaceRoot: workspaceRoot
            )

            var approved = true
            switch decision {
            case .allow:
                break
            case .block(let reason):
                appendToolResult(call: call, output: "已被安全策略阻止:\(reason)", denied: true)
                continue
            case .ask(let risk, let reason):
                let request = ApprovalRequest(
                    id: call.id, toolName: name, preview: preview,
                    cwd: workspaceRoot, risk: risk, reason: reason,
                    detail: Self.approvalDetail(toolName: name, args: args)
                )
                emit(.approvalRequired(request))
                let outcome = await withCheckedContinuation { continuation in
                    approvalContinuations[call.id] = continuation
                }
                switch outcome {
                case .approved:
                    approved = true
                case .denied:
                    approved = false
                case .cancelled:
                    // 交给外层按取消收尾,由 `appendMissingToolResults` 写入中断说明。
                    throw CancellationError()
                }
            }

            guard approved else {
                appendToolResult(call: call, output: "用户拒绝了此操作。请调整方案或询问用户意见。", denied: true)
                continue
            }

            emit(.toolStarted(id: call.id, name: name, preview: preview))
            do {
                var output = try await router.execute(name: name, argumentsJSON: argsJSON)
                if output.count > 8_000 {
                    output = String(output.prefix(8_000)) + "\n…[结果已截断]"
                }
                appendToolResult(call: call, output: output, denied: false)
            } catch is CancellationError {
                // ⚠️ 取消**不是**工具失败,必须往上抛,不能写进转录。
                //
                // 这里曾经被 catch-all 吞掉,于是用户一切屏(或退出页面)就会在转录里
                // 永久留下一条「工具执行失败:…CancellationError()」。那是假消息,
                // 而转录是只追加的——模型在此后**每一轮**都会看到它,并据此以为
                // 远端在坏掉。真实使用里出现过这种记录。
                //
                // 抛出去之后,外层的 `catch is CancellationError` 会正常收尾,
                // 由 `appendMissingToolResults` 写入正确的中断说明。
                throw CancellationError()
            } catch {
                appendToolResult(call: call, output: "工具执行失败:\(error.localizedDescription)", denied: false)
            }
        }
    }

    private func appendMissingToolResults(for calls: [ToolCallPayload]) {
        let answered = Set(transcript.compactMap { $0.role == "tool" ? $0.toolCallID : nil })
        for call in calls where !answered.contains(call.id) {
            appendToolResult(
                call: call,
                output: "该工具调用因任务中断而取消，未执行完成。",
                denied: true
            )
        }
    }

    private func appendToolResult(call: ToolCallPayload, output: String, denied: Bool) {
        transcript.append(.toolResult(callID: call.id, name: call.function.name, output: output))
        emit(.toolFinished(id: call.id, name: call.function.name, output: output, denied: denied))
        emit(.transcriptUpdated(transcript))
    }

    /// 审批卡片上展示的内容上限。超出部分明确标注省略,而不是悄悄截掉——
    /// 用户看到「已省略」至少知道自己没看全,可以选择拒绝。
    static let approvalDetailLimit = 8_000

    /// 写入类工具的审批详情(纯逻辑,便于单测)。其他工具返回 nil。
    static func approvalDetail(toolName: String, args: [String: Any]) -> String? {
        var text: String
        switch toolName {
        case "apply_patch":
            guard let edits = args["edits"] as? [[String: Any]], !edits.isEmpty else { return nil }
            text = edits.enumerated().map { index, edit in
                let old = edit["old_string"] as? String ?? ""
                let new = edit["new_string"] as? String ?? ""
                let removed = old.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { "- " + $0 }.joined(separator: "\n")
                let added = new.isEmpty
                    ? "+ (删除,替换为空)"
                    : new.split(separator: "\n", omittingEmptySubsequences: false)
                        .map { "+ " + $0 }.joined(separator: "\n")
                return "── 第 \(index + 1) 处 ──\n\(removed)\n\(added)"
            }.joined(separator: "\n")
        case "create_file":
            let content = args["content"] as? String ?? ""
            text = content.isEmpty ? "(空文件)" : content
        default:
            return nil
        }
        if text.count > approvalDetailLimit {
            let omitted = text.count - approvalDetailLimit
            text = String(text.prefix(approvalDetailLimit))
                + "\n…[以下省略 \(omitted) 字符,未在此展示。没看全就不要批准]"
        }
        // 写进公共文件夹的东西,这台服务器上的其他任务都会读到、而且读取不需要审批。
        // 放在最前面,超长截断也截不掉它。
        if let path = args["path"] as? String,
           PathGuard.isSharedReference(path.trimmingCharacters(in: .whitespacesAndNewlines)) {
            text = sharedWriteNotice + "\n\n" + text
        }
        return text
    }

    static let sharedWriteNotice = "⚠️ 写入公共文件夹:这台服务器上的其他任务都能读到这个文件,且读取不需要你批准。"

    private static func preview(toolName: String, args: [String: Any]) -> String {
        switch toolName {
        case "run_command":
            return args["command"] as? String ?? "?"
        case "apply_patch":
            let path = args["path"] as? String ?? "?"
            let count = (args["edits"] as? [[String: Any]])?.count ?? 0
            return "修改 \(path)(\(count) 处变更)"
        case "create_file":
            let path = args["path"] as? String ?? "?"
            let bytes = Data((args["content"] as? String ?? "").utf8).count
            return "新建 \(path)(\(bytes) 字节)"
        case "read_file":
            return "读取 \(args["path"] as? String ?? "?")"
        case "search_files":
            return "搜索「\(args["query"] as? String ?? "?")」"
        case "list_directory":
            return "浏览 \(args["path"] as? String ?? "工作区根目录")"
        case "git_status":
            return "git status"
        case "git_diff":
            return "git diff"
        case "start_background_job":
            return "后台运行:\(args["command"] as? String ?? "?")"
        case "read_job_log":
            return "查询 Job \(args["job_id"] as? String ?? "?")"
        case "kill_job":
            return "终止 Job \(args["job_id"] as? String ?? "?")"
        case "list_skills":
            return "列出可用 Skills"
        case "load_skill":
            let key = args["key"] as? String
                ?? args["path"] as? String
                ?? args["name"] as? String
                ?? "?"
            return "加载 Skill \(key)"
        default:
            return toolName
        }
    }
}
