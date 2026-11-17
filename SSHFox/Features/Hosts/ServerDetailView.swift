import SwiftUI

/// 一台服务器的全部内容:实时状态、终端、工作区、后台 Job、连接设置。
///
/// 这一页回答的是「**这台机器**怎么样、我要不要手动进去敲两下、我在它上面开了哪些目录」。
/// 全都是围绕机器本身的问题,所以放在一起才成立。
///
/// ## 这一页不列任务,也不跳进对话
///
/// 曾经这里按工作区分组列出全部任务,点一下直接进对话。两个问题:
///
/// 1. **重复**——任务页已经是跨服务器的平铺列表,每行都标了「服务器 · 工作区」,
///    这里再列一遍没有新增信息。
/// 2. **跳转错位**——人在「服务器」标签页里点一下,却落进了对话,而标签栏纹丝不动。
///    这正是当初撤掉「＋新任务」要治的病(见 AGENTS.md 4e),当时只治了创建、没治查看。
///
/// 所以任务列表整块撤掉,`ServerRoute` 里那个 `.task` 也一并删了——
/// 让这条路径在**编译期**就不存在,比写一条注释叮嘱后人不要加回来管用。
/// 需要落到某个任务时(拉取远端任务)走 `AppState.pendingTaskID` + `selectedTab`,
/// 标签栏会跟着切过去。
///
/// 工作区仍然留在这里,因为它问的是「这台机器上开了哪些目录」,是机器的属性;
/// 而且这是**唯一**能看到并删掉工作区的地方。
struct ServerDetailView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @EnvironmentObject private var store: PurchaseManager
    @State private var paywall: ProFeature?

    let host: SSHHost

    @State private var showingTerminal = false
    /// 文件管理从哪里开始;nil = 没打开。
    @State private var fileBrowserStart: FileBrowserModel.Start?
    @State private var showingEdit = false
    @State private var pickingWorkspace = false
    /// 等待确认删除的工作区。删除会级联清掉任务与转录,必须先让用户确认。
    @State private var pendingWorkspaceDeletion: Workspace?
    @State private var remoteTasks: [RemoteTaskStore.Meta]?
    @State private var loadingRemoteTasks = false
    @State private var remoteTaskError: String?
    @State private var pullingTaskID: UUID?
    @State private var refreshingJobs = false
    @State private var killingJobID: String?
    @State private var jobError: String?

    /// 监控状态由详情页持有:概览与流量被拆成两段渲染(中间夹着终端和工作台),
    /// 两段必须共用同一份轮询数据,否则会变成每 2 秒两条 SSH 命令。
    @StateObject private var metrics: ServerMetricsModel

    init(host: SSHHost) {
        self.host = host
        self._metrics = StateObject(wrappedValue: ServerMetricsModel(host: host))
    }

    /// 始终以数据库里的最新记录为准:编辑连接、TOFU 采集指纹之后,
    /// 传进来的这份 `host` 就是旧快照了。
    private var live: SSHHost { db.host(id: host.id) ?? host }

    private var workspaces: [Workspace] {
        db.workspaces.filter { $0.hostID == host.id }
    }

    var body: some View {
        List {
            // 顺序是刻意的:一眼要看的指标(到系统负载为止)在最上,
            // 紧接着是可操作的东西——终端与工作台,
            // 流量数值和两张趋势图加起来接近一屏高、又不是每次都读,放到它们之后。
            Section {
                ServerMetricsOverviewSection(model: metrics)
                    .listRowInsets(EdgeInsets(top: 12, leading: 0, bottom: 12, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }

            Section {
                Button {
                    showingTerminal = true
                } label: {
                    Label("打开终端", systemImage: "terminal.fill")
                        .font(.body.weight(.medium))
                }
                Button {
                    fileBrowserStart = .home
                } label: {
                    Label("文件", systemImage: "folder")
                        .font(.body.weight(.medium))
                }
                if live.sharedFolder != nil {
                    Button {
                        fileBrowserStart = .shared
                    } label: {
                        Label("公共文件夹", systemImage: "tray.full")
                    }
                }
            } footer: {
                if live.sharedFolder != nil {
                    Text("公共文件夹里的文件,这台服务器上的所有任务都能用 @shared/文件名 访问。")
                }
            }

            workspaceSection

            // 连不上时整节不渲染:只让内部返回空视图的话,
            // Section 本身还在,List 里会多出一条空白行。
            if metrics.hasSnapshot {
                Section {
                    ServerMetricsTrafficSection(model: metrics)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 12, trailing: 0))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }

            jobsSection

            remoteTasksSection

            connectionSection
        }
        .navigationTitle(live.name)
        .navigationBarTitleDisplayMode(.inline)
        // 轮询绑在页面上,离开即取消。
        .task { await metrics.run(appState: appState) }
        .sheet(isPresented: $showingTerminal) {
            NavigationStack { ConsoleView(host: live) }
        }
        .sheet(
            isPresented: .init(
                get: { fileBrowserStart != nil },
                set: { if !$0 { fileBrowserStart = nil } }
            )
        ) {
            NavigationStack {
                FileBrowserView(host: live, appState: appState, start: fileBrowserStart ?? .home)
            }
        }
        .sheet(isPresented: $showingEdit) {
            NavigationStack { HostEditView(host: live) }
        }
        .sheet(isPresented: $pickingWorkspace) {
            NavigationStack { RemoteDirectoryPickerView(host: live) }
        }
        .sheet(item: $paywall) { PaywallView(trigger: $0) }
        // 删工作区是**不可恢复**的级联删除,所以确认框里必须把连带后果说成具体数字,
        // 而不是一句笼统的「确定删除吗」——用户对"3 个任务"有感觉,对"相关数据"没有。
        .alert(
            "删除工作区?",
            isPresented: .init(
                get: { pendingWorkspaceDeletion != nil },
                set: { if !$0 { pendingWorkspaceDeletion = nil } }
            ),
            presenting: pendingWorkspaceDeletion
        ) { workspace in
            Button("删除", role: .destructive) {
                db.deleteWorkspace(workspace)
                pendingWorkspaceDeletion = nil
            }
            Button("取消", role: .cancel) { pendingWorkspaceDeletion = nil }
        } message: { workspace in
            let count = taskCount(in: workspace)
            Text(
                count == 0
                    ? "「\(workspace.name)」会从本机移除。服务器上的文件不受影响。"
                    : "「\(workspace.name)」下的 \(count) 个任务和它们的对话记录会一并删除,无法恢复。"
                        + "服务器上的文件不受影响。"
            )
        }
    }

    // MARK: - 工作台

    /// 这台机器上开了哪些目录。**只管工作区本身,不列任务**——理由见类型顶部注释。
    ///
    /// 每行标出该工作区下的任务数,不是为了让人点进去,而是因为删除会连带删掉它们,
    /// 用户得先看见这个数字。
    @ViewBuilder
    private var workspaceSection: some View {
        Section {
            if workspaces.isEmpty {
                Text("还没有工作区。AI 只能读写你选定的目录,先添加一个。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(workspaces) { workspace in
                VStack(alignment: .leading, spacing: 3) {
                    Text(workspace.name)
                    Text(workspace.remotePath)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                    if taskCount(in: workspace) > 0 {
                        Text("\(taskCount(in: workspace)) 个任务")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            // 不用 `.onDelete` 直接删:删工作区会连带抹掉它下面的全部任务与对话转录,
            // 而且不可恢复。滑动删除在 iOS 上是"轻量、可撤销"的语义,配不上这个后果,
            // 所以滑动只是**发起**删除,真正执行要过下面那道确认。
            .onDelete { indexSet in
                pendingWorkspaceDeletion = indexSet.map { workspaces[$0] }.first
            }

            Button {
                if Entitlements.canAddWorkspace(isPro: store.isPro, currentCount: db.workspaces.count) {
                    pickingWorkspace = true
                } else {
                    paywall = .moreWorkspaces
                }
            } label: {
                Label("添加工作区", systemImage: "plus")
            }
        } header: {
            Text("工作区")
        } footer: {
            Text("AI 只能读写你选定的目录。任务在「任务」页里查看。")
        }
    }

    private func taskCount(in workspace: Workspace) -> Int {
        db.tasks.count { $0.workspaceID == workspace.id }
    }

    // MARK: - 后台任务

    /// 「我这台机器上现在有什么在跑」。
    ///
    /// 显示的是**最后一次已知**的状态,不是实时的——真实状态在服务器上,
    /// 要连上去才知道。所以这一节默认只渲染本地登记,刷新由用户点。
    /// 这与第一页不发 SSH 是同一条原则:代价只在你主动要看的时候才付。
    @ViewBuilder
    private var jobsSection: some View {
        let items = db.jobs(hostID: live.id)
        if !items.isEmpty {
            Section {
                ForEach(items) { job in
                    JobRowView(job: job, isKilling: killingJobID == job.id) {
                        Task { await kill(job) }
                    }
                    .swipeActions(edge: .trailing) {
                        // 只删本地登记,不动远端进程——那是两件事,别混在一个手势里。
                        Button("移除记录", role: .destructive) { db.deleteJob(job) }
                    }
                }

                Button {
                    Task { await refreshJobs() }
                } label: {
                    if refreshingJobs {
                        HStack { ProgressView(); Text("正在查询…") }
                    } else {
                        Label("刷新状态", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(refreshingJobs)

                if let jobError {
                    Text(jobError)
                        .font(.caption)
                        .foregroundStyle(Color.caution)
                }
            } header: {
                Text("后台任务")
            } footer: {
                Text("手机断开后仍在服务器上运行。状态为上次查询的结果。")
            }
        }
    }

    private func refreshJobs() async {
        refreshingJobs = true
        jobError = nil
        defer { refreshingJobs = false }
        guard let secret = appState.hostSecret(for: live) else {
            jobError = "找不到该主机的凭据。"
            return
        }
        let ssh = await appState.sshSessions.service(for: live, secret: secret)
        do {
            let states = try await JobTools.fetchStatuses(ssh: ssh)
            // 查询没提到的 Job 说明远端目录没了,交给 db 标成「记录已清理」。
            db.updateJobStates(states, onHostJobIDs: Set(db.jobs(hostID: live.id).map(\.id)))
        } catch {
            jobError = error.localizedDescription
        }
    }

    private func kill(_ job: JobRecord) async {
        killingJobID = job.id
        jobError = nil
        defer { killingJobID = nil }
        guard let secret = appState.hostSecret(for: live) else {
            jobError = "找不到该主机的凭据。"
            return
        }
        let ssh = await appState.sshSessions.service(for: live, secret: secret)
        do {
            _ = try await ssh.run(JobTools.killScript(jobID: job.id), cwd: nil, timeout: 15)
            // 终止信号发出去不代表进程立刻没了,拉一次真实状态再更新,别自己猜。
            await refreshJobs()
        } catch {
            jobError = error.localizedDescription
        }
    }

    // MARK: - 服务器上的任务(跨设备接续)

    /// 刻意做成**按需加载**而不是进页面就拉。
    ///
    /// 大多数时候用户进详情页是要看状态或开终端,不是来找旧任务的。
    /// 自动拉一次等于给每次进页面加一趟往返,换来一个多数时候没人看的列表。
    @ViewBuilder
    private var remoteTasksSection: some View {
        if live.syncsTasksToServer {
            Section {
                if let remoteTasks {
                    if remoteTasks.isEmpty {
                        Text("这台服务器上还没有同步过的任务。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(remoteTasks) { meta in
                        RemoteTaskRow(
                            meta: meta,
                            existsLocally: db.tasks.contains { $0.id == meta.taskID },
                            isPulling: pullingTaskID == meta.taskID
                        ) {
                            Task { await pull(meta) }
                        }
                    }
                }

                Button {
                    Task { await loadRemoteTasks() }
                } label: {
                    if loadingRemoteTasks {
                        HStack { ProgressView(); Text("正在读取…") }
                    } else {
                        Label(
                            remoteTasks == nil ? "查看服务器上的任务" : "刷新",
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                    }
                }
                .disabled(loadingRemoteTasks)

                if let remoteTaskError {
                    Text(remoteTaskError)
                        .font(.caption)
                        .foregroundStyle(Color.caution)
                }
            } header: {
                Text("服务器上的任务")
            } footer: {
                Text("从其他设备同步上来的任务,拉下来即可继续。")
            }
        }
    }

    private func loadRemoteTasks() async {
        loadingRemoteTasks = true
        remoteTaskError = nil
        defer { loadingRemoteTasks = false }
        guard let secret = appState.hostSecret(for: live) else {
            remoteTaskError = "找不到该主机的凭据。"
            return
        }
        let ssh = await appState.sshSessions.service(for: live, secret: secret)
        do {
            remoteTasks = try await RemoteTaskStore.list(ssh: ssh)
        } catch {
            remoteTaskError = error.localizedDescription
        }
    }

    /// 拉一条远端任务到本机。
    ///
    /// 本地已有同一个任务时**合并**而不是覆盖:转录是只追加的,
    /// 取公共前缀加两边的尾巴就不会丢消息(见 `RemoteTaskStore.mergeTranscripts`)。
    private func pull(_ meta: RemoteTaskStore.Meta) async {
        pullingTaskID = meta.taskID
        remoteTaskError = nil
        defer { pullingTaskID = nil }

        guard let secret = appState.hostSecret(for: live) else {
            remoteTaskError = "找不到该主机的凭据。"
            return
        }
        let ssh = await appState.sshSessions.service(for: live, secret: secret)
        do {
            let record = try await RemoteTaskStore.pull(taskID: meta.taskID, ssh: ssh)
            // 跨设备靠**路径**认工作区:同一个目录在另一台设备上是另一个 UUID。
            let workspace = db.workspaces.first {
                $0.hostID == live.id && $0.remotePath == record.workspacePath
            } ?? {
                let created = Workspace(
                    hostID: live.id,
                    name: record.workspaceName,
                    remotePath: record.workspacePath,
                    gitRoot: record.gitRoot
                )
                db.upsertWorkspace(created)
                return created
            }()

            let merged = RemoteTaskStore.mergeTranscripts(
                local: db.loadTranscript(taskID: record.taskID),
                remote: record.messages
            )
            db.saveTranscript(merged, taskID: record.taskID)

            var task = db.tasks.first { $0.id == record.taskID }
                ?? TaskRecord(id: record.taskID, workspaceID: workspace.id, title: record.title)
            task.workspaceID = workspace.id
            if task.title.isEmpty { task.title = record.title }
            task.tokensIn = record.tokensIn
            task.tokensOut = record.tokensOut
            task.enabledSkillKeys = record.enabledSkillKeys
            // 拉下来的任务一律是暂停态:那台设备上的 AgentRuntime 不在这里,
            // 直接标成「执行中」会是个谎。用户发下一条消息就会重新起来。
            task.status = .paused
            db.upsertTask(task)

            // 拉取的目的就是"接着聊",所以照样落进对话——但要**先把标签栏切过去**。
            // 以前这里是 `path.append(.task(...))`,人在服务器页却打开了一个对话,
            // 标签栏还停在「服务器」,像走错了房间。
            appState.selectedTab = .tasks
            appState.pendingTaskID = task.id
        } catch {
            remoteTaskError = error.localizedDescription
        }
    }

    // MARK: - 连接

    private var connectionSection: some View {
        Section {
            LabeledContent("地址") {
                Text("\(live.username)@\(live.hostname):\(String(live.port))")
                    .font(.caption.monospaced())
            }

            if live.displayFingerprints.isEmpty {
                Label(
                    "尚未记录主机指纹。首次成功连接后自动采集;若一直为空,主机身份校验未启用。",
                    systemImage: "exclamationmark.shield"
                )
                .font(.caption)
                .foregroundStyle(Color.caution)
            } else {
                ForEach(live.displayFingerprints, id: \.self) { fingerprint in
                    Text(fingerprint)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            if let warning = db.hostKeyWarnings[live.id] {
                Text(warning)
                    .font(.caption)
                    .foregroundStyle(Color.caution)
                Button("知道了") { db.dismissHostKeyWarning(hostID: live.id) }
            }

            Button {
                showingEdit = true
            } label: {
                Label("编辑连接", systemImage: "slider.horizontal.3")
            }
        } header: {
            Text("连接")
        }
    }
}

// MARK: - 远端任务行

private struct RemoteTaskRow: View {
    let meta: RemoteTaskStore.Meta
    let existsLocally: Bool
    let isPulling: Bool
    let onPull: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(meta.displayTitle)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                Text("\(meta.workspaceName) · \(meta.messageCount) 条消息")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("来自 \(meta.deviceLabel) · \(meta.updatedAt.formatted(.relative(presentation: .named)))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            if isPulling {
                ProgressView().controlSize(.small)
            } else {
                Button(existsLocally ? "合并" : "拉取") { onPull() }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 后台任务行

private struct JobRowView: View {
    let job: JobRecord
    let isKilling: Bool
    let onKill: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(job.command)
                .font(.caption.monospaced())
                .lineLimit(2)

            HStack(spacing: 8) {
                Label(stateText, systemImage: icon)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(tint)
                Text(job.startedAt.formatted(.relative(presentation: .named)) + "启动")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
                if job.state.isActive {
                    if isKilling {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("终止", role: .destructive) { onKill() }
                            .font(.caption.weight(.medium))
                            .buttonStyle(.bordered)
                    }
                }
            }

            if let checkedAt = job.checkedAt {
                Text("状态更新于 " + checkedAt.formatted(.relative(presentation: .named)))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                Text("尚未查询过状态")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 3)
    }

    private var stateText: String {
        if job.state == .finished, let code = job.exitCode {
            return code == 0 ? "已结束 · 成功" : "已结束 · 退出码 \(code)"
        }
        return job.state.displayName
    }

    private var icon: String {
        switch job.state {
        case .running: return "circle.dotted"
        case .finished: return job.didFail ? "xmark.circle.fill" : "checkmark.circle.fill"
        case .zombie, .unknown: return "questionmark.circle"
        case .gone: return "trash.circle"
        }
    }

    private var tint: Color {
        switch job.state {
        case .running: return .blue
        case .finished: return job.didFail ? .red : .green
        case .zombie, .unknown: return .caution
        case .gone: return .secondary
        }
    }
}
