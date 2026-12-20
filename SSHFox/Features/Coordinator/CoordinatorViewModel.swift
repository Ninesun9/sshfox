import Foundation

/// 总管的对话控制器(docs/CONTROL_PLANE.md §6b)。由 `AppState.coordinator` 持有,页面关了对话照跑。
///
/// 与 `TaskChatViewModel` 的区别:没有工作区、主机、SSH、skill、同步;工具箱是 `CoordinatorToolbox`。
/// 运行时、审批、裁剪、流式节流的做法与任务一致(硬约束 5、5a、5d),改一边时看看另一边。
@MainActor
final class CoordinatorViewModel: ObservableObject {
    @Published private(set) var transcript: [ProviderMessage] = []
    @Published private(set) var renderPlan: [ChatLayout.Item] = []
    @Published private(set) var streamingText = ""
    @Published private(set) var currentActivity: String?
    @Published private(set) var pendingApproval: ApprovalRequest?
    @Published private(set) var isRunning = false
    @Published var setupError: String?
    @Published private(set) var lastRunNote: String?

    private unowned let appState: AppState
    private var runtime: AgentRuntime?
    private var runtimeBuiltWith: (config: ModelConfiguration, apiKey: String)?
    private var eventTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?
    private var pendingDelta = ""
    private var streamFlushTask: Task<Void, Never>?

    init(appState: AppState) {
        self.appState = appState
        setTranscript(appState.database.loadTranscript(taskID: CoordinatorState.id))
    }

    var isBusy: Bool { isRunning || pendingApproval != nil }
    var modelName: String { appState.database.coordinatorModelConfig?.name ?? "未配置" }

    private func setTranscript(_ messages: [ProviderMessage]) {
        transcript = messages
        renderPlan = ChatLayout.plan(for: messages.filter { $0.role != "system" })
    }

    // MARK: - 用户操作

    func send(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isBusy else { return }
        setupError = nil
        lastRunNote = nil
        let before = transcript
        if runtime != nil, !matchesCurrentModel { discardRuntime() }
        setTranscript(transcript + [.user(trimmed)])
        appState.database.saveTranscript(transcript, taskID: CoordinatorState.id)
        isRunning = true
        streamingText = ""
        sendTask = Task {
            guard !Task.isCancelled else { return }
            guard let runtime = await ensureRuntime(initialTranscript: before) else {
                guard !Task.isCancelled else { return }
                isRunning = false
                return
            }
            let prompt = CoordinatorTools.systemPrompt(
                now: Date(), name: appState.database.coordinator.displayName
            )
            await runtime.send(userMessage: trimmed, systemPrompt: prompt)
        }
    }

    func stop() {
        discardRuntime()
        flushPendingDelta()
        cancelStreamFlush()
        isRunning = false
        pendingApproval = nil
        currentActivity = nil
    }

    func resolveApproval(approved: Bool) {
        guard let approval = pendingApproval else { return }
        pendingApproval = nil
        Task { [runtime] in await runtime?.resolveApproval(id: approval.id, approved: approved) }
    }

    /// 清空对话。总管的价值在「现在」,旧问答只会白占上下文。
    func clear() {
        guard !isBusy else { return }
        discardRuntime()
        streamingText = ""
        lastRunNote = nil
        setupError = nil
        setTranscript([])
        appState.database.saveTranscript([], taskID: CoordinatorState.id)
    }

    /// 改名。空字符串恢复默认名;超长截断。只影响显示与提示词里的自称,不重建运行时。
    func rename(_ newName: String) {
        let trimmed = String(newName.trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(CoordinatorState.maxNameChars))
        appState.database.updateCoordinator { $0.name = trimmed.isEmpty ? nil : trimmed }
    }

    func selectModel(_ id: UUID?) {
        appState.database.updateCoordinator { $0.modelConfigID = id }
        if !isBusy { discardRuntime() }
    }

    // MARK: - 运行时

    private var matchesCurrentModel: Bool {
        guard let built = runtimeBuiltWith,
              let config = appState.database.coordinatorModelConfig,
              let key = appState.providerIdentity(for: config)
        else { return false }
        return built.config == config && built.apiKey == key
    }

    private func ensureRuntime(initialTranscript: [ProviderMessage]) async -> AgentRuntime? {
        if let runtime { return runtime }
        guard let config = appState.database.coordinatorModelConfig else {
            setupError = "还没有配置模型。请到「设置」里添加模型 API。"
            return nil
        }
        guard let apiKey = appState.providerIdentity(for: config), !apiKey.isEmpty else {
            setupError = "模型「\(config.name)」缺少 API Key,请到「设置」里补充。"
            return nil
        }
        let appState = self.appState
        let toolbox = CoordinatorToolbox(data: CoordinatorData(
            snapshot: { @Sendable in await MainActor.run { CoordinatorSnapshot.make(appState: appState) } },
            transcript: { @Sendable id in await MainActor.run { appState.database.loadTranscript(taskID: id) } }
        ))
        let newRuntime = AgentRuntime(
            provider: appState.makeProvider(config: config, apiKey: apiKey),
            router: toolbox,
            workspaceRoot: "总管",
            initialTranscript: initialTranscript
        )
        runtime = newRuntime
        runtimeBuiltWith = (config, apiKey)
        let stream = await newRuntime.events()
        // 等待事件流期间可能已经停止并开始了下一轮。
        guard !Task.isCancelled, runtime === newRuntime else { return nil }
        eventTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                self.handle(event)
            }
        }
        return newRuntime
    }

    private func discardRuntime() {
        sendTask?.cancel()
        sendTask = nil
        let old = runtime
        runtime = nil
        runtimeBuiltWith = nil
        eventTask?.cancel()
        eventTask = nil
        Task { await old?.cancel() }
    }

    private func handle(_ event: AgentEvent) {
        switch event {
        case .assistantDelta(let chunk):
            pendingDelta += chunk
            scheduleStreamFlush()
        case .assistantMessage:
            cancelStreamFlush()
            streamingText = ""
        case .toolStarted(_, _, let preview):
            currentActivity = preview
        case .toolFinished:
            currentActivity = nil
        case .approvalRequired(let request):
            pendingApproval = request
        case .transcriptUpdated(let messages):
            setTranscript(messages)
            appState.database.saveTranscript(messages, taskID: CoordinatorState.id)
        case .usage(let prompt, let completion):
            appState.database.updateCoordinator {
                $0.tokensIn = ($0.tokensIn ?? 0) + prompt
                $0.tokensOut = ($0.tokensOut ?? 0) + completion
            }
        case .runFinished(_, let note):
            flushPendingDelta()
            cancelStreamFlush()
            isRunning = false
            pendingApproval = nil
            currentActivity = nil
            lastRunNote = note == AgentRuntime.stoppedNote ? nil : note
        case .runError(let message):
            lastRunNote = message
        }
    }

    // MARK: - 流式节流(同 TaskChatViewModel,硬约束 5a)

    private func scheduleStreamFlush() {
        guard streamFlushTask == nil else { return }
        streamFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, !Task.isCancelled else { return }
            self.streamFlushTask = nil
            self.flushPendingDelta()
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
}
