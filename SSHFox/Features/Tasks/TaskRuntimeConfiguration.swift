import Foundation

/// 一次任务运行时绑定的配置。只在内存中保留，丢弃运行时时同时释放。
@MainActor
struct TaskRuntimeConfiguration {
    let modelConfig: ModelConfiguration
    let apiKey: String
    let host: SSHHost
    let hostSecret: String
    let isPro: Bool

    /// 指纹和上次连接时间可能随首次连接更新，端点判断与会话管理保持一致。
    func matches(host current: SSHHost, appState: AppState) -> Bool {
        isPro == appState.store.isPro
            && modelConfig == appState.database.defaultModelConfig
            && apiKey == appState.providerIdentity(for: modelConfig)
            && host.id == current.id
            && SSHSessionManager.sameEndpoint(host, current)
            && hostSecret == appState.hostSecret(for: current)
    }

    /// 调用方先获取任务独占的命令通道，再用最新的工作区和 Skill 选择装配工具。
    func makeRuntime(
        task: TaskRecord, workspace: Workspace, ssh: SSHService,
        appState: AppState, transcript: [ProviderMessage]
    ) -> AgentRuntime {
        let provider = appState.makeProvider(config: modelConfig, apiKey: apiKey)
        let activeKeys = SkillCatalog.resolvedKeys(
            taskKeys: task.enabledSkillKeys,
            localSkills: appState.database.localSkills
        )
        // Job 登记:工具层只报告"起了一个 Job",taskID / workspaceID 只有这里知道。
        let taskID = task.id
        let workspaceID = workspace.id
        let database = appState.database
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
        return AgentRuntime(
            provider: provider, router: router,
            workspaceRoot: workspace.remotePath, initialTranscript: transcript
        )
    }
}
