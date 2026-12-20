import Foundation
import Combine

/// 把 AgentRuntime 的事件流桥接到 SwiftUI,并负责任务状态与转录持久化。
@MainActor
final class TaskChatViewModel: ObservableObject {
    /// 对话转录。**只能通过 `setTranscript(_:)` 写**,见那个方法的注释。
    @Published private(set) var transcript: [ProviderMessage] = []
    /// 聊天流的渲染计划(分组、日期分隔线),**缓存**而不是每次渲染重算。
    ///
    /// 这是个性能修复,不是整洁癖。之前它是视图里的一个 computed property,
    /// 于是每个流式 token 都会重算一遍:先 `filter` 出一份新数组,再对**每条消息**
    /// 做一次 `Calendar.startOfDay`。Calendar 运算很贵,转录一长就压在主线程上,
    /// 表现是打字明显卡顿——而这份计划跟流式文字**毫无关系**,它只依赖 transcript。
    @Published private(set) var renderPlan: [ChatLayout.Item] = []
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
    @Published private(set) var syncedThroughUID: UUID? {
        didSet { rebuildDeliveryIndex() }
    }
    private(set) var deliveredUserIDs = Set<UUID>()

    private func rebuildDeliveryIndex() {
        guard let id = syncedThroughUID, let end = transcript.firstIndex(where: { $0.uid == id }) else {
            deliveredUserIDs = []
            return
        }
        deliveredUserIDs = Set(transcript[...end].lazy.filter { $0.role == "user" }.map(\.uid))
    }

    private(set) var task: TaskRecord
    private(set) var workspace: Workspace
    private(set) var host: SSHHost
    private let appState: AppState
    private var runtime: AgentRuntime?
    @Published var unsentDraft: String?
    private var releasing: Task<Void, Never>?
    private var control: ControlSession?
    private var preparation: Task<Void, Never>?
    var onIdle: (() -> Void)?
    private var eventTask: Task<Void, Never>?
    /// 攒着还没刷进 `streamingText` 的增量。
    private var pendingDelta = ""
    /// 正在等待的那次刷新。非 nil 表示已经排过队,不用再排。
    private var streamFlushTask: Task<Void, Never>?
    /// 工作区 skill 正文缓存(键 → 片段)。skill 文件在任务生命周期内基本不变,
    /// 不缓存的话每发一条消息都要对每个 ws: skill 跑 4 条 SSH 命令。
    /// 选择变更(updateEnabledSkills)时整体失效。
    private var workspaceSkillCache: [String: SkillSnippet] = [:]
    /// skill 选择变更时若任务正在执行,不打断;当前轮跑完后再重建 runtime。
    private var needsRuntimeRebuild = false
    /// 构建 runtime 时的 Pro 状态。工具集固化在 runtime 的 ToolContext 里,
    /// 任务中途买了(或订阅过期了)要在下一次 send 前重建,否则后台 Job 的开关不会跟着变。
    private var runtimeBuiltWithPro: Bool?
    /// 构建 runtime 时用的模型(配置 + API Key)。Provider 固化在 runtime 里,
    /// 用户在设置里换了默认模型、改了地址或 Key 之后,不重建的话任务会一直打旧模型——
    /// 旧模型不可用时表现为「切了模型也推进不了」。
    private var runtimeBuiltWithModel: ModelSignature?
    /// 构建 runtime 时的主机凭据。runtime 的 ToolContext 固化着当时那条 SSH 通道;
    /// 控制器现在由 `TaskRunHub` 托管、可以跨页面存活,用户中途改了密码 / 私钥,
    /// 不重建就会一直拿旧 secret 去连(硬约束 4b)。
    private var runtimeBuiltWithHostSecret: String?
    private var runtimeHost: SSHHost?

    /// 有页面挂着、正在跑、或有待批审批时,`TaskRunHub` 不回收它。
    var isBusy: Bool { isRunning || pendingApproval != nil }

    /// 一轮跑完时回调(`TaskRunHub` 用它回收已无页面挂着的控制器)。
    var onRunFinished: (() -> Void)?

    /// 任务需要用户的时刻(等审批、完成、失败、自己停下)。`TaskRunHub` 据此发本机通知,
    /// 第二个参数是等审批时的工具名。用户主动停止不算。
    var onAttention: ((TaskNoticeKind, String?) -> Void)?

    private struct ModelSignature: Equatable {
        let config: ModelConfiguration
        let apiKey: String
    }

    /// 当前设置下应该使用的模型。拿不到(未配置或缺 Key)时返回 nil,交给 ensureRuntime 报错。
    private var currentModelSignature: ModelSignature? {
        guard let config = appState.database.defaultModelConfig,
              let key = appState.providerIdentity(for: config), !key.isEmpty
        else { return nil }
        return ModelSignature(config: config, apiKey: key)
    }

    init?(task: TaskRecord, appState: AppState) {
        guard let workspace = appState.database.workspace(id: task.workspaceID),
              let host = appState.database.host(id: workspace.hostID)
        else { return nil }
        self.task = task
        self.workspace = workspace
        self.host = host
        self.appState = appState
        self.tokensIn = task.tokensIn ?? 0
        self.tokensOut = task.tokensOut ?? 0
        setTranscript(appState.database.loadTranscript(taskID: task.id))
    }

    /// 转录的**唯一写入口**。
    ///
    /// `renderPlan` 是 `transcript` 的派生值,两者必须一起更新——所以入口只留一个。
    ///
    /// 曾经的写法是给 `transcript` 挂 `didSet` 去重建 `renderPlan`。那是错的:
    /// Swift 的属性观察器**在 init 期间不触发**,于是 `init` 里那次赋值不会重建,
    /// 打开任何有历史的任务都是一片空白。当时的补法是在 init 末尾再补调一次——
    /// 同一个不变式散在两个地方,下一个改动的人只会再踩一遍。
    /// 现在把写入收成一个方法,不变式就只有一处可能出错。
    private func setTranscript(_ messages: [ProviderMessage]) {
        transcript = messages
        rebuildDeliveryIndex()
        // system 消息永远不进聊天流。分组与日期分隔线的计算对**每条消息**都要做一次
        // `Calendar.startOfDay`(很贵),所以这里算一次存下来,绝不能放回视图里当
        // computed property——那会让每个流式 token 都重算一遍,表现为打字卡顿。
        renderPlan = ChatLayout.plan(for: messages.filter { $0.role != "system" })
    }

    /// 任务字段的**唯一写入口**:本地副本与数据库一起改,而且数据库那边只改这几个字段。
    ///
    /// `task` 是打开页面时拷的副本。状态曾经只写数据库、不回写副本,
    /// 而记 token 时又把整份副本 upsert 回去——于是每轮请求结束,任务列表里的状态
    /// 都会被打回打开页面那一刻的值,同步到服务器的状态也一直是旧的。
    private func updateTask(_ change: (inout TaskRecord) -> Void) {
        change(&task)
        appState.database.updateTask(task.id, change)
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
    var syncEnabled: Bool {
        #if os(macOS)
        guard targetStillMatches else { return false }
        #endif
        guard currentHost.syncsTasksToServer else { return false }
        do { return try ControlPair.load(host: currentHost, keychain: appState.keychain) == nil }
        catch { return false }
    }

    /// 数据库里这台主机的最新记录。取 SSH 会话时一律用它,不用 init 时的快照 `host`:
    /// 快照里可能还没有首次连接采到的指纹,拿它去取会话会和别处互相顶掉连接。
    #if os(macOS)
    private var targetStillMatches: Bool {
        guard let locked = task.lockedConnection else { return true }
        guard let live = appState.database.host(id: locked.id),
              appState.database.workspace(id: workspace.id) == workspace else { return false }
        return live.sameResourceTarget(locked) && live.trustedPublicKeys == locked.trustedPublicKeys && workspace.hostID == locked.id
    }
    #endif

    private var currentHost: SSHHost { appState.database.host(id: host.id) ?? host }

    // MARK: - Runtime 装配

    private func ensureRuntime(initialTranscript: [ProviderMessage]? = nil) async -> AgentRuntime? {
        #if os(macOS)
        guard targetStillMatches else { setupError = "已锁定的目标发生变化，请新建对话。"; return nil }
        #endif
        if let runtime { return runtime }

        guard let modelConfig = appState.database.defaultModelConfig else {
            setupError = "还没有配置模型。请到「设置」里添加模型 API(支持 DeepSeek 预设)。"
            return nil
        }
        guard let apiKey = appState.providerIdentity(for: modelConfig), !apiKey.isEmpty else {
            setupError = "模型「\(modelConfig.name)」缺少 API Key,请到「设置」里补充。"
            return nil
        }
        let host = currentHost
        guard let hostSecret = appState.hostSecret(for: host) else {
            setupError = "主机「\(host.name)」缺少凭据,请到「设置 → SSH 主机」重新保存。"
            return nil
        }

        // 任务专属通道:并行任务之间、与指标 / 终端之间互不掐断(docs/CONTROL_PLANE.md §2)。
        let ssh = await appState.sshSessions.agentService(
            for: host, secret: hostSecret, taskID: task.id
        )
        guard !Task.isCancelled else { return nil }
        let provider = appState.makeProvider(config: modelConfig, apiKey: apiKey)
        let activeKeys = SkillCatalog.resolvedKeys(
            taskKeys: task.enabledSkillKeys,
            localSkills: appState.database.localSkills
        )
        // Job 登记:工具层只报告"起了一个 Job",taskID / workspaceID 只有这里知道。
        let taskID = task.id
        let workspaceID = workspace.id
        let database = appState.database
        let isPro = appState.store.isPro
        var bridge: MailBridge? = TaskMailCourier.bridge(appState: appState, senderTaskID: taskID)
        #if os(macOS)
        if task.lockedConnection != nil { bridge = nil }
        #endif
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
                },
                backgroundJobsEnabled: isPro,
                mail: bridge
            )
        )
        runtimeBuiltWithPro = isPro
        runtimeBuiltWithModel = ModelSignature(config: modelConfig, apiKey: apiKey)
        runtimeBuiltWithHostSecret = hostSecret
        runtimeHost = host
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
        guard !Task.isCancelled else { return }
        eventTask = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled, let self else { return }
                self.handle(event: event)
            }
        }
    }

    // MARK: - 流式刷新节流

    /// 每 `streamFlushInterval` 把攒下的增量刷进 `streamingText`。
    ///
    /// 50ms ≈ 20 次/秒,肉眼看已经是连续流动的了,再快只是白烧主线程。
    /// 取舍点在于:太长会让文字一跳一跳(像在分段蹦字),太短就回到每 token 一次重绘。
    private static let streamFlushInterval = Duration.milliseconds(50)

    private func scheduleStreamFlush() {
        // 已经排过一次就不再排——这才是节流的关键,不然每个 delta 都起一个 Task,
        // 等于没节流还多了一堆任务调度开销。
        guard streamFlushTask == nil else { return }
        streamFlushTask = Task { [weak self] in
            try? await Task.sleep(for: Self.streamFlushInterval)
            guard let self, !Task.isCancelled else { return }
            self.streamFlushTask = nil
            self.flushPendingDelta()
            // 这一轮刷完后如果又攒了新的(刷新期间模型还在吐),立刻排下一轮。
            if !self.pendingDelta.isEmpty { self.scheduleStreamFlush() }
        }
    }

    private func flushPendingDelta() {
        guard !pendingDelta.isEmpty else { return }
        streamingText += pendingDelta
        pendingDelta = ""
    }

    private func cancelStreamFlush() {
        streamFlushTask?.cancel()
        streamFlushTask = nil
        pendingDelta = ""
    }

    private func handle(event: AgentEvent) {
        switch event {
        case .assistantDelta(let chunk):
            // 不直接写 streamingText:模型一秒能吐几十个 delta,每个都发一次
            // objectWillChange 会把整个聊天页重绘几十次,打字就卡在这上面。
            // 攒起来按固定节奏刷,见 `scheduleStreamFlush`。
            pendingDelta += chunk
            scheduleStreamFlush()

        case .assistantMessage:
            // 整条消息已经进 transcript 了,攒着的碎片直接丢掉,否则会重复显示一段。
            cancelStreamFlush()
            streamingText = ""

        case .toolStarted(_, _, let preview):
            // 这里发生在审批(如果需要)已经通过之后——AgentRuntime 先拿到用户批准
            // 才 emit toolStarted,所以不会和 pendingApproval 卡片同时出现。
            currentActivity = preview

        case .toolFinished:
            currentActivity = nil

        case .approvalRequired(let request):
            pendingApproval = request
            updateTask { $0.status = .waitingApproval }
            onAttention?(.waitingApproval, request.toolName)

        case .transcriptUpdated(let messages):
            if control != nil { unsentDraft = nil }
            setTranscript(messages)
            appState.database.saveTranscript(messages, taskID: task.id)

        case .usage(let prompt, let completion):
            tokensIn += prompt
            tokensOut += completion
            let (newIn, newOut) = (tokensIn, tokensOut)
            updateTask {
                $0.tokensIn = newIn
                $0.tokensOut = newOut
            }

        case .runFinished(let status, let note):
            // 先把攒着的最后一批增量刷出来。模型在最后一个 delta 之后可能直接结束,
            // 不刷就等于凭空少一截正文。
            flushPendingDelta()
            cancelStreamFlush()
            isRunning = false
            pendingApproval = nil
            currentActivity = nil
            lastRunNote = note
            updateTask { $0.status = status }
            finishControl(status)

            // 一轮跑完是同步的自然时机:此刻转录是完整的,而且用户多半要走开了。
            syncToServerIfEnabled()
            // 执行中收到过 skill 选择变更:此刻安全地重建 runtime(转录仍在 ViewModel)。
            if needsRuntimeRebuild {
                needsRuntimeRebuild = false
                discardRuntime(cancel: false)
            }
            switch status {
            case .completed: onAttention?(.completed, nil)
            case .failed: onAttention?(.failed, nil)
            // 被叫停(用户点停止、后台宽限期到了)不通知:前者用户就在跟前,
            // 后者由 TaskRunHub 发 `.suspended`。只有自己停下来的(达到最大步数)才说一声。
            case .paused where note != AgentRuntime.stoppedNote: onAttention?(.paused, nil)
            default: break
            }
            onRunFinished?()

        case .runError(let message):
            lastRunNote = message
        }
    }

    // MARK: - 用户操作

    func send(_ text: String) {
        prepareSend(text, mail: nil, automatic: false)
    }

    private func prepareSend(_ text: String, mail: TaskMail?, automatic: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isRunning else { return }
        #if os(macOS)
        if let locked = task.lockedConnection {
            guard targetStillMatches else {
                setupError = "目标连接已变更，请新建对话并重新核对。"
                if mail == nil { unsentDraft = trimmed }
                return
            }
            if mail == nil, trimmed.hasPrefix("@") || trimmed.hasPrefix("＠") {
                setupError = "当前对话已锁定「" + locked.name + "」。继续操作请去掉 @，切换服务器请新建对话。"
                unsentDraft = trimmed
                return
            }
        }
        #endif
        if mail == nil, task.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let title = String(trimmed.prefix(60))
            updateTask { $0.title = title }
        }
        setupError = nil
        lastRunNote = nil
        // 用户按下发送后立即把消息显示并持久化。即使模型、API Key 或 SSH
        // 凭据配置有误，输入内容也不能随着输入框清空而丢失。
        let transcriptBeforeSend = transcript
        if runtime != nil,
           runtimeBuiltWithPro != appState.store.isPro
            || runtimeBuiltWithModel != currentModelSignature
            || runtimeHost.map({ !SSHSessionManager.sameEndpoint($0, currentHost) }) == true
            || runtimeBuiltWithHostSecret != appState.hostSecret(for: currentHost) {
            workspaceSkillCache.removeAll()
            discardRuntime(cancel: false)
        }
        let prepared = ProviderMessage.user(trimmed)
        if mail == nil { unsentDraft = trimmed }
        let paired: Bool
        do { paired = try ControlPair.load(host: currentHost, keychain: appState.keychain) != nil }
        catch { setupError = error.localizedDescription; onIdle?(); return }
        // 已配对任务必须先取得执行权，避免另一端运行时在本地产生分叉。
        if mail == nil && !paired {
            unsentDraft = nil
            setTranscript(transcript + [prepared])
            appState.database.saveTranscript(transcript, taskID: task.id)
        }
        isRunning = true
        // 第一次发任务时向系统要通知权限:此刻用户一定在前台,而且刚好知道为什么要。
        appState.notifier.requestAuthorizationIfNeeded()
        preparation = Task {
            guard !Task.isCancelled else { return }
            // Runtime 必须从发送前的转录装配；send() 会正式追加本条用户消息。
            // 否则首次创建 Runtime 时会把乐观显示的消息重复追加一次。
            guard let runtime = await ensureRuntime(initialTranscript: transcriptBeforeSend) else {
                guard !Task.isCancelled else { return }
                preparation = nil
                isRunning = false
                if automatic { onAttention?(.mail, nil) }
                onIdle?()
                return
            }
            guard !Task.isCancelled else { return }
            let snippets = await resolveSkillSnippets()
            guard !Task.isCancelled else { return }
            if paired {
                do {
                    let session = try await beginControl(messages: transcriptBeforeSend + [prepared])
                    try Task.checkCancellation()
                    control = session
                    session.attach(self)
                } catch {
                    guard !Task.isCancelled else { return }
                    setupError = error.localizedDescription
                    preparation = nil
                    isRunning = false
                    if automatic { onAttention?(.mail, nil) }
                    onIdle?()
                    return
                }
            }
            preparation = nil
            if let mail {
                // 准备期间用户可能已经忽略邮件或关闭自动处理。
                let db = appState.database
                guard db.mail(id: mail.id)?.isPending == true,
                      !automatic || (db.tasks.first { $0.id == task.id }?.mailAutoDeliver == true
                        && MailAutomation.canAutoDeliver(mail, history: db.mails, now: Date()))
                else {
                    finishControl(.paused)
                    isRunning = false
                    onIdle?()
                    return
                }
                setTranscript(transcript + [prepared])
                db.saveTranscript(transcript, taskID: task.id)
                db.markMailHandled(mail.id, dismissed: false, automatic: automatic)
            }
            updateTask { $0.status = .running }
            let prompt = SystemPrompt.build(
                workspace: workspace, host: host, skills: snippets,
                backgroundJobs: runtimeBuiltWithPro ?? appState.store.isPro
            )
            await runtime.send(userMessage: trimmed, systemPrompt: prompt, control: control, prepared: prepared)
        }
    }

    /// 收件箱里的一封信交给 AI:正文作为一条用户消息发出去,信标记为已处理。
    /// 正在跑或等审批时不接(按钮也是禁用的),否则这条消息会被 `send` 静默丢掉。
    func deliverMailToAI(_ mail: TaskMail, automatic: Bool = false) {
        guard !isBusy else { return }
        guard mail.toTaskID == task.id, appState.database.mail(id: mail.id)?.isPending == true else { return }
        prepareSend(TaskMailCourier.compose(mail), mail: mail, automatic: automatic)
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
        let host = currentHost
        if needsWorkspace, let hostSecret = appState.hostSecret(for: host) {
            let ssh = await appState.sshSessions.service(for: host, secret: hostSecret)
            let context = ToolContext(
                ssh: ssh,
                workspaceRoot: workspace.remotePath,
                localSkills: localSkills,
                activeSkillKeys: keys
            )
            for key in keys {
                guard !Task.isCancelled else { return [] }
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
                    guard !Task.isCancelled else { return [] }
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
        updateTask { $0.enabledSkillKeys = keys }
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
        #if os(macOS)
        if approved && !targetStillMatches {
            setupError = "目标连接已变化，已停止任务。"
            stop()
            return
        }
        #endif
        pendingApproval = nil
        updateTask { $0.status = .running }
        Task {
            await runtime?.resolveApproval(id: approval.id, approved: approved)
        }
    }

    private func beginControl(messages: [ProviderMessage]) async throws -> ControlSession {
        await releasing?.value
        try Task.checkCancellation()
        let link = try await ControlLink.connect(currentHost, app: appState)
        let previous = try await link.read(task.id)
        let record = RemoteTaskStore.Record(taskID: task.id, title: task.title, status: TaskStatus.paused.rawValue,
            workspacePath: workspace.remotePath, workspaceName: workspace.name, gitRoot: workspace.gitRoot,
            tokensIn: tokensIn, tokensOut: tokensOut, enabledSkillKeys: task.enabledSkillKeys,
            updatedAt: Date(), deviceLabel: RemoteTaskStore.deviceLabel, messages: messages, parentTaskID: task.parentTaskID)
        try RemoteTaskStore.validate(record, expectedID: task.id)
        if let previous {
            guard !previous.active, previous.mine, previous.uncertain == nil, !previous.needsResume,
                  RemoteTaskStore.canPush(record, over: previous.record) else {
                throw RemoteTaskStore.StoreError.conflict("请先在「跨设备接续 → 远程控制」查看执行端或核查并接管任务。")
            }
        }
        var frame = ControlFrame(owner: link.pair.localID, record: record)
        frame.jobs = appState.database.jobs(taskID: task.id)
        frame.step = previous?.step ?? 0
        try Task.checkCancellation()
        try link.check(appState)
        try await link.store.claim(task.id, previous: previous?.revision, run: frame.run,
                                   revision: frame.revision, bytes: frame.encoded(link.pair))
        return ControlSession(link: link, frame: frame, app: appState)
    }

    func resumePaired(_ session: ControlSession) {
        guard !isBusy else { return }
        isRunning = true
        setupError = nil
        control = session
        session.attach(self)
        updateTask { $0.status = .running }
        preparation = Task {
            guard !Task.isCancelled else { return }
            guard let runtime = await ensureRuntime(initialTranscript: transcript) else {
                guard !Task.isCancelled else { return }
                stop()
                return
            }
            guard !Task.isCancelled else { return }
            let snippets = await resolveSkillSnippets()
            guard !Task.isCancelled else { return }
            preparation = nil
            let prompt = SystemPrompt.build(workspace: workspace, host: currentHost, skills: snippets,
                backgroundJobs: runtimeBuiltWithPro ?? appState.store.isPro)
            await runtime.resumeCheckpoint(systemPrompt: prompt, calls: session.frame.outstanding, control: session)
        }
    }

    private func finishControl(_ status: TaskStatus) {
        if let control { releasing = control.finish(messages: transcript, status: status) }
        control = nil
    }

    func stop() {
        finishControl(.paused)
        preparation?.cancel()
        preparation = nil
        discardRuntime(cancel: true)
        // 用户主动停:已经吐出来的字是有效内容,留在屏幕上;只停掉后续节流。
        flushPendingDelta()
        cancelStreamFlush()
        isRunning = false
        pendingApproval = nil
        currentActivity = nil
        if isTaskActive {
            updateTask { $0.status = .paused }
        }
        syncToServerIfEnabled()
        onIdle?()
    }

    /// 控制器被 `TaskRunHub` 回收前调用。**页面消失不再直接调它**——那会让任务随页面一起停,
    /// 正是控制台改造要去掉的限制(docs/CONTROL_PLANE.md §2)。
    ///
    /// 走到这里有两种情况:空闲且没有页面挂着(正常回收),或者任务被删 / iOS 后台宽限期到了
    /// (强制停)。后者 runtime 还在跑,必须在这里收敛状态,否则任务列表会永远停在
    /// "执行中"/"等待确认",而那个审批请求其实已经随 runtime 一起消失了。
    func detach() {
        finishControl(.paused)
        preparation?.cancel()
        preparation = nil
        // 先同步再拆:离开页面是最可能"这台设备到此为止、换台设备接着干"的时刻。
        syncToServerIfEnabled()
        let runtime = self.runtime
        self.runtime = nil
        eventTask?.cancel()
        eventTask = nil
        Task { await runtime?.cancel() }
        cancelStreamFlush()
        isRunning = false
        pendingApproval = nil
        if isTaskActive {
            updateTask { $0.status = .paused }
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
        guard syncEnabled, !isBusy, !task.status.isActive, !transcript.isEmpty,
              syncedThroughUID != transcript.last?.uid, !syncing else { return }
        Task {
            guard !syncing else { return }
            do { try await uploadSnapshot() }
            catch { syncNote = "接续同步失败：\(error.localizedDescription)" }
        }
    }

    private(set) var syncing = false

    func uploadSnapshot() async throws {
        let db = appState.database
        guard syncEnabled, !syncing, !isBusy, !task.status.isActive,
              let live = db.host(id: host.id), live.syncsTasksToServer, !live.isLocal,
              let workspaceSnapshot = db.workspace(id: task.workspaceID),
              workspaceSnapshot.hostID == live.id, workspaceSnapshot.remotePath == workspace.remotePath,
              db.tasks.contains(where: { $0.id == task.id }),
              let hostSecret = appState.hostSecret(for: live) else {
            throw RemoteTaskStore.StoreError.conflict("请确认同步已开启、凭据有效，且任务和上一次同步已结束。")
        }
        syncing = true
        defer { syncing = false }
        let record = RemoteTaskStore.Record(
            taskID: task.id, title: task.title, status: task.status.rawValue,
            workspacePath: workspaceSnapshot.remotePath, workspaceName: workspaceSnapshot.name,
            gitRoot: workspaceSnapshot.gitRoot, tokensIn: tokensIn, tokensOut: tokensOut,
            enabledSkillKeys: task.enabledSkillKeys, updatedAt: Date(),
            deviceLabel: RemoteTaskStore.deviceLabel, messages: transcript, parentTaskID: task.parentTaskID
        )
        let ssh = await appState.sshSessions.service(for: live, secret: hostSecret)
        try await RemoteTaskStore.push(record, ssh: ssh)
        syncedThroughUID = record.messages.last?.uid
        syncNote = nil
        if transcript.last?.uid != syncedThroughUID {
            Task { syncToServerIfEnabled() }
        }
    }

    /// Mac 上同一对话可一直开着，合并后让视图与下一轮模型上下文一起刷新。
    func reloadSnapshot(task: TaskRecord, messages: [ProviderMessage]) {
        guard !isBusy else { return }
        discardRuntime(cancel: false)
        self.task = task
        tokensIn = task.tokensIn ?? 0
        tokensOut = task.tokensOut ?? 0
        syncedThroughUID = nil
        syncNote = nil
        streamingText = ""
        lastRunNote = nil
        setTranscript(messages)
    }

    func fetchDiff() async -> String {
        #if os(macOS)
        guard targetStillMatches else { return "连接已变更，无法读取原工作区的差异。" }
        #endif
        let host = currentHost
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
