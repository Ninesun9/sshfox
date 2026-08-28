import Foundation
import Combine

/// 把 AgentRuntime 的事件流桥接到 SwiftUI,并负责任务状态与转录持久化。
@MainActor
final class TaskChatViewModel: ObservableObject {
    @Published var transcript: [ProviderMessage] = []
    @Published var streamingText: String = ""
    @Published var pendingApproval: ApprovalRequest?
    @Published var isRunning = false
    @Published var setupError: String?
    @Published var skillLoadWarning: String?
    @Published var lastRunNote: String?
    @Published var tokensIn: Int
    @Published var tokensOut: Int
    /// 同步到服务器的结果提示。成功不打扰,只在失败时说一声。
    @Published var syncNote: String?
    /// 工具正在远端执行时的人类可读描述(例如"读取 routes/auth.js"),用于聊天页里
    /// "对方正在输入"式的执行中反馈。工具执行完(不论成功/拒绝)或整轮结束就清空。
    @Published private(set) var currentActivity: String?
    /// 已经成功同步到服务器的转录,截止到这一条消息(含)。
    ///
    /// 只在 `push` 真正成功后才推进,不是乐观更新——避免网络失败时用户消息却带着
    /// "已送达"的勾,那是在撒谎。`nil` 表示这台主机没开同步,或者还没同步成功过一次。
    @Published private(set) var syncedThroughUID: UUID?

    private(set) var task: TaskRecord
    private(set) var workspace: Workspace
    private(set) var host: SSHHost
    private let appState: AppState
    private var runtime: AgentRuntime?
    private var eventTask: Task<Void, Never>?
    /// 工作区 skill 正文缓存(键 → 片段)。skill 文件在任务生命周期内基本不变,
    /// 不缓存的话每发一条消息都要对每个 ws: skill 跑 4 条 SSH 命令。
    /// 选择变更(updateEnabledSkills)时整体失效。
    private var workspaceSkillCache: [String: SkillSnippet] = [:]
    /// skill 选择变更时若任务正在执行,不打断;当前轮跑完后再重建 runtime。
    private var needsRuntimeRebuild = false

    init?(task: TaskRecord, appState: AppState) {
        guard let workspace = appState.database.workspace(id: task.workspaceID),
              let host = appState.database.host(id: workspace.hostID)
        else { return nil }
        self.task = task
        self.workspace = workspace
        self.host = host
        self.appState = appState
        self.transcript = appState.database.loadTranscript(taskID: task.id)
        self.tokensIn = task.tokensIn ?? 0
        self.tokensOut = task.tokensOut ?? 0
    }

    /// 用量摘要,例如 "12.3k 入 / 4.5k 出 · 约 ¥0.08"。单价为 0 时不显示费用。
    var usageSummary: String? {
        guard tokensIn + tokensOut > 0 else { return nil }
        func fmt(_ n: Int) -> String {
            n >= 10_000 ? String(format: "%.1fk", Double(n) / 1000) : "\(n)"
        }
        var text = "\(fmt(tokensIn)) 入 / \(fmt(tokensOut)) 出"
        let priceIn = UserDefaults.standard.double(forKey: "sshfox.priceInPerM")
        let priceOut = UserDefaults.standard.double(forKey: "sshfox.priceOutPerM")
        if priceIn > 0 || priceOut > 0 {
            let cost = Double(tokensIn) / 1_000_000 * priceIn
                + Double(tokensOut) / 1_000_000 * priceOut
            text += String(format: " · 约 ¥%.2f", cost)
        }
        return text
    }

    var workspaceName: String { workspace.name }
    var hostName: String { host.name }
    var workspaceRoot: String { workspace.remotePath }
    var modelName: String { appState.database.defaultModelConfig?.name ?? "未配置" }
    /// 这台主机开没开任务同步。聊天页据此决定要不要显示"已送达"标记——
    /// 没开的主机上显示打钩,等于承诺了一个不存在的能力。
    var syncEnabled: Bool { host.syncsTasksToServer }

    // MARK: - Runtime 装配

    private func ensureRuntime(initialTranscript: [ProviderMessage]? = nil) async -> AgentRuntime? {
        if let runtime { return runtime }

        guard let modelConfig = appState.database.defaultModelConfig else {
            setupError = "还没有配置模型。请到「设置」里添加模型 API(支持 DeepSeek 预设)。"
            return nil
        }
        guard let apiKey = appState.modelAPIKey(for: modelConfig), !apiKey.isEmpty else {
            setupError = "模型「\(modelConfig.name)」缺少 API Key,请到「设置」里补充。"
            return nil
        }
        guard let hostSecret = appState.hostSecret(for: host) else {
            setupError = "主机「\(host.name)」缺少凭据,请到「设置 → SSH 主机」重新保存。"
            return nil
        }

        let ssh = await appState.sshSessions.service(for: host, secret: hostSecret)
        let provider = OpenAICompatibleProvider(config: modelConfig, apiKey: apiKey)
        let activeKeys = SkillCatalog.resolvedKeys(
            taskKeys: task.enabledSkillKeys,
            localSkills: appState.database.localSkills
        )
        // Job 登记:工具层只报告"起了一个 Job",taskID / workspaceID 只有这里知道。
        let taskID = task.id
        let workspaceID = workspace.id
        let database = appState.database
        let router = ToolRouter(
            context: ToolContext(
                ssh: ssh,
                workspaceRoot: workspace.remotePath,
                localSkills: appState.database.localSkills,
                activeSkillKeys: activeKeys,
                onJobStarted: { launch in
                    Task { @MainActor in
                        database.recordJob(
                            JobRecord(
                                id: launch.jobID,
                                taskID: taskID,
                                workspaceID: workspaceID,
                                command: launch.command,
                                cwd: launch.cwd,
                                pid: launch.pid
                            )
                        )
                    }
                }
            )
        )
        let newRuntime = AgentRuntime(
            provider: provider,
            router: router,
            workspaceRoot: workspace.remotePath,
            initialTranscript: initialTranscript ?? transcript
        )
        runtime = newRuntime
        // 必须在首次 send 之前完成事件流注册，否则用户消息可能已写入 Runtime，
        // 但当前页面错过 transcriptUpdated，只能退出重进后从磁盘看到。
        await subscribeToEvents(of: newRuntime)
        return newRuntime
    }

    private func subscribeToEvents(of runtime: AgentRuntime) async {
        let stream = await runtime.events()
        eventTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                self.handle(event: event)
            }
        }
    }

    private func handle(event: AgentEvent) {
        switch event {
        case .assistantDelta(let chunk):
            streamingText += chunk

        case .assistantMessage:
            streamingText = ""

        case .toolStarted(_, _, let preview):
            // 这里发生在审批(如果需要)已经通过之后——AgentRuntime 先拿到用户批准
            // 才 emit toolStarted,所以不会和 pendingApproval 卡片同时出现。
            currentActivity = preview

        case .toolFinished:
            currentActivity = nil

        case .approvalRequired(let request):
            pendingApproval = request
            appState.database.updateTaskStatus(task.id, status: .waitingApproval)

        case .transcriptUpdated(let messages):
            transcript = messages
            appState.database.saveTranscript(messages, taskID: task.id)

        case .usage(let prompt, let completion):
            tokensIn += prompt
            tokensOut += completion
            task.tokensIn = tokensIn
            task.tokensOut = tokensOut
            appState.database.upsertTask(task)

        case .runFinished(let status, let note):
            isRunning = false
            pendingApproval = nil
            currentActivity = nil
            lastRunNote = note
            appState.database.updateTaskStatus(task.id, status: status)
            // 一轮跑完是同步的自然时机:此刻转录是完整的,而且用户多半要走开了。
            syncToServerIfEnabled()
            // 执行中收到过 skill 选择变更:此刻安全地重建 runtime(转录仍在 ViewModel)。
            if needsRuntimeRebuild {
                needsRuntimeRebuild = false
                discardRuntime(cancel: false)
            }

        case .runError(let message):
            lastRunNote = message
        }
    }

    // MARK: - 用户操作

    func send(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isRunning else { return }
        if task.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            task.title = String(trimmed.prefix(60))
            appState.database.upsertTask(task)
        }
        setupError = nil
        lastRunNote = nil
        // 用户按下发送后立即把消息显示并持久化。即使模型、API Key 或 SSH
        // 凭据配置有误，输入内容也不能随着输入框清空而丢失。
        let transcriptBeforeSend = transcript
        transcript.append(.user(trimmed))
        appState.database.saveTranscript(transcript, taskID: task.id)
        isRunning = true
        Task {
            // Runtime 必须从发送前的转录装配；send() 会正式追加本条用户消息。
            // 否则首次创建 Runtime 时会把乐观显示的消息重复追加一次。
            guard let runtime = await ensureRuntime(initialTranscript: transcriptBeforeSend) else {
                isRunning = false
                return
            }
            appState.database.updateTaskStatus(task.id, status: .running)
            let snippets = await resolveSkillSnippets()
            let prompt = SystemPrompt.build(workspace: workspace, host: host, skills: snippets)
            await runtime.send(userMessage: trimmed, systemPrompt: prompt)
        }
    }

    /// 解析任务启用的 skill(本机立即取,工作区经 SSH 加载)。
    private func resolveSkillSnippets() async -> [SkillSnippet] {
        skillLoadWarning = nil
        let localSkills = appState.database.localSkills
        let keys = SkillCatalog.resolvedKeys(
            taskKeys: task.enabledSkillKeys,
            localSkills: localSkills
        )
        guard !keys.isEmpty else { return [] }

        var workspaceBodies: [String: SkillSnippet] = [:]
        var failures: [String] = []
        let needsWorkspace = keys.contains { $0.hasPrefix("ws:") }
        if needsWorkspace, let hostSecret = appState.hostSecret(for: host) {
            let ssh = await appState.sshSessions.service(for: host, secret: hostSecret)
            let context = ToolContext(
                ssh: ssh,
                workspaceRoot: workspace.remotePath,
                localSkills: localSkills,
                activeSkillKeys: keys
            )
            for key in keys {
                guard key.hasPrefix("ws:"),
                      let ref = SkillRef.parse(stableKey: key),
                      case .workspace(let path) = ref
                else {
                    if key.hasPrefix("ws:") { failures.append(key) }
                    continue
                }
                // 命中缓存就不走 SSH;失败的不缓存,下次发送自动重试。
                if let cached = workspaceSkillCache[key] {
                    workspaceBodies[key] = cached
                    continue
                }
                do {
                    let snippet = try await SkillCatalog.loadWorkspaceSkill(
                        relativePath: path,
                        context: context
                    )
                    workspaceSkillCache[key] = snippet
                    workspaceBodies[key] = snippet
                } catch {
                    failures.append("\(path): \(error.localizedDescription)")
                    continue
                }
            }
        } else if needsWorkspace {
            failures.append("缺少主机凭据，无法加载工作区 Skill")
        }

        if !failures.isEmpty {
            let preview = failures.prefix(3).joined(separator: "；")
            let suffix = failures.count > 3 ? "；其他 \(failures.count - 3) 项已省略" : ""
            skillLoadWarning = "有 \(failures.count) 个 Skill 未能加载：\(preview)\(suffix)"
        }

        return SkillCatalog.assembleSnippets(
            keys: keys,
            localSkills: localSkills,
            workspaceBodies: workspaceBodies
        )
    }

    /// 更新本任务 skill 选择并持久化。下次发送时写入 system prompt。
    ///
    /// 任务正在执行时**不打断**:system prompt 本来就在每次 send 时刷新,
    /// 唯一固化在 runtime 里的是 ToolContext 的 activeSkillKeys/localSkills
    /// (只影响 list_skills 的"已启用"展示),不值得为它掐掉用户跑到一半的任务。
    /// 标记 needsRuntimeRebuild,当前轮 runFinished 后再重建。
    func updateEnabledSkills(keys: [String]?) {
        task.enabledSkillKeys = keys
        appState.database.upsertTask(task)
        workspaceSkillCache.removeAll()
        guard runtime != nil else { return }
        if isRunning {
            needsRuntimeRebuild = true
        } else {
            discardRuntime(cancel: true)
        }
    }

    /// 丢弃 runtime 与事件订阅;转录仍在 ViewModel,下次 send 用新 context 重建。
    private func discardRuntime(cancel: Bool) {
        let old = runtime
        runtime = nil
        eventTask?.cancel()
        eventTask = nil
        if cancel {
            Task { await old?.cancel() }
        }
    }

    func resolveApproval(approved: Bool) {
        guard let approval = pendingApproval else { return }
        pendingApproval = nil
        appState.database.updateTaskStatus(task.id, status: .running)
        Task {
            await runtime?.resolveApproval(id: approval.id, approved: approved)
        }
    }

    func stop() {
        Task {
            await runtime?.cancel()
        }
        isRunning = false
        pendingApproval = nil
        currentActivity = nil
        if isTaskActive {
            appState.database.updateTaskStatus(task.id, status: .paused)
        }
    }

    /// 离开任务页时调用。
    ///
    /// AgentRuntime 的生命周期绑在本 ViewModel 上,页面销毁后不会再有事件推进任务。
    /// 如果不在这里收敛状态,任务列表会永远停在"执行中"/"等待确认",
    /// 而那个审批请求其实已经随 runtime 一起消失了。
    func detach() {
        // 先同步再拆:离开页面是最可能"这台设备到此为止、换台设备接着干"的时刻。
        syncToServerIfEnabled()
        let runtime = self.runtime
        self.runtime = nil
        eventTask?.cancel()
        eventTask = nil
        Task { await runtime?.cancel() }
        isRunning = false
        pendingApproval = nil
        if isTaskActive {
            appState.database.updateTaskStatus(task.id, status: .paused)
        }
    }

    private var isTaskActive: Bool {
        appState.database.tasks.first(where: { $0.id == task.id })?.status.isActive ?? false
    }

    // MARK: - 同步到服务器

    /// 把当前上下文推到服务器,供其他设备接着干。
    ///
    /// 时机只有两个:一轮跑完、离开页面。**不按消息推**——每条消息一次
    /// 就是每条消息三次 SSH 往返,而本地那份早就逐条落盘了,
    /// 手机自己从来不会丢东西(见 `saveTranscript`)。同步是给别的设备用的,
    /// 差几十秒无所谓。
    ///
    /// 失败不打断任何事:没网、服务器关机都属正常,下一轮跑完会再试。
    func syncToServerIfEnabled() {
        guard host.syncsTasksToServer,
              let workspaceSnapshot = appState.database.workspace(id: task.workspaceID),
              let hostSecret = appState.hostSecret(for: host)
        else { return }

        let record = RemoteTaskStore.Record(
            taskID: task.id,
            title: task.title,
            status: task.status.rawValue,
            workspacePath: workspaceSnapshot.remotePath,
            workspaceName: workspaceSnapshot.name,
            gitRoot: workspaceSnapshot.gitRoot,
            tokensIn: tokensIn,
            tokensOut: tokensOut,
            enabledSkillKeys: task.enabledSkillKeys,
            updatedAt: Date(),
            deviceLabel: RemoteTaskStore.deviceLabel,
            messages: transcript
        )
        // 这次推送覆盖到哪条消息为止,在发起时就定下来——`transcript` 之后可能继续追加,
        // 不能等 push 返回时再读「最新」的 last,那样会把这次并没有推上去的消息也标成已送达。
        let pushedThroughUID = transcript.last?.uid
        let sessions = appState.sshSessions
        let currentHost = host

        // 不捕获 self:离开页面时 ViewModel 可能马上就被释放,
        // 但这次推送应该继续跑完。
        Task.detached {
            let ssh = await sessions.service(for: currentHost, secret: hostSecret)
            do {
                try await RemoteTaskStore.push(record, ssh: ssh)
                await MainActor.run { [weak self] in
                    self?.syncedThroughUID = pushedThroughUID
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.syncNote = "同步到服务器失败:\(error.localizedDescription)"
                }
            }
        }
    }

    func fetchDiff() async -> String {
        guard let hostSecret = appState.hostSecret(for: host) else {
            return "找不到主机凭据。"
        }
        let ssh = await appState.sshSessions.service(for: host, secret: hostSecret)
        let context = ToolContext(ssh: ssh, workspaceRoot: workspace.remotePath)
        do {
            return try await ExecTools.gitDiff(args: [:], context: context)
        } catch {
            return "获取 Diff 失败:\(error.localizedDescription)"
        }
    }

    deinit {
        eventTask?.cancel()
    }
}
